defmodule EncryptDecryptTool.Tar do
  @moduledoc """
  Minimal streaming POSIX tar (ustar + pax) writer and reader.

  Erlang's `:erl_tar` can write through a custom sink, but reading needs
  random access (`position`), so it can't extract from a network stream.
  This module does both directions on plain binaries instead:

    * `stream/2` lazily yields a tar archive of regular files, one block or
      file read at a time — nothing is buffered beyond a single read.
    * `reader/1` + `feed/2` + `finish/1` extract an archive pushed to it in
      arbitrary-sized pieces, writing each file as its bytes arrive.

  Paths over 100 bytes and files of 8 GiB or more get a pax extended header
  (`path=` / `size=`) in front of the ustar one, so the output is readable
  by GNU/BSD tar too.
  """

  import Bitwise

  alias EncryptDecryptTool.Archive

  @block 512
  @read_size 1024 * 1024
  # ustar's size field holds 11 octal digits.
  @max_ustar_size 8 ** 11 - 1
  # pax headers are small key=value records; cap them so a corrupt/hostile
  # archive can't make the reader buffer an arbitrarily large one.
  @max_pax_size 1024 * 1024
  @end_marker :binary.copy(<<0>>, 2 * @block)

  @doc """
  Lazily streams `relative_paths` (regular files under `dir`) as a tar
  archive. Each element is a binary; file contents are read
  `#{@read_size}` bytes at a time while the stream is consumed. Raises
  `File.Error` if a file can't be read, or `Archive.Error` if it changes
  size while being read.
  """
  def stream(dir, relative_paths) do
    relative_paths
    |> Stream.flat_map(&entry(dir, &1))
    |> Stream.concat([@end_marker])
  end

  defp entry(dir, rel) do
    path = Path.join(dir, rel)
    %File.Stat{size: size, mode: mode, mtime: mtime} = File.stat!(path, time: :posix)

    Stream.concat([
      [header(rel, size, mode &&& 0o777, max(mtime, 0))],
      content(path, size),
      [padding(size)]
    ])
  end

  defp header(name, size, mode, mtime) do
    pax =
      Enum.reject(
        [
          byte_size(name) > 100 && pax_record("path", name),
          size > @max_ustar_size && pax_record("size", Integer.to_string(size))
        ],
        &(&1 == false)
      )

    ustar = ustar_header(name, min_size(size), mode, mtime, "0")

    case pax do
      [] ->
        ustar

      records ->
        data = IO.iodata_to_binary(records)
        pax_header = ustar_header("PaxHeader", byte_size(data), 0o644, mtime, "x")
        IO.iodata_to_binary([pax_header, data, padding(byte_size(data)), ustar])
    end
  end

  # An oversized file's real size lives in its pax header; the ustar field
  # is just a placeholder then.
  defp min_size(size) when size > @max_ustar_size, do: 0
  defp min_size(size), do: size

  defp ustar_header(name, size, mode, mtime, type) do
    block =
      IO.iodata_to_binary([
        field(truncate(name, 100), 100),
        octal(mode, 8),
        octal(0, 8),
        octal(0, 8),
        octal(size, 12),
        octal(mtime, 12),
        "        ",
        type,
        field("", 100),
        "ustar\0",
        "00",
        field("", 32),
        field("", 32),
        octal(0, 8),
        octal(0, 8),
        field("", 155),
        field("", 12)
      ])

    <<before::binary-size(148), _blank::binary-size(8), rest::binary>> = block
    checksum = block |> :binary.bin_to_list() |> Enum.sum()
    before <> String.pad_leading(Integer.to_string(checksum, 8), 6, "0") <> "\0 " <> rest
  end

  # Each record is "<len> key=value\n", where len counts the whole record,
  # its own digits included.
  defp pax_record(key, value) do
    body = " #{key}=#{value}\n"
    len = byte_size(body) + digits(byte_size(body))
    len = if digits(len) > digits(byte_size(body)), do: len + 1, else: len
    "#{len}#{body}"
  end

  defp digits(n), do: n |> Integer.to_string() |> byte_size()

  defp content(path, size) do
    Stream.resource(
      fn -> {File.open!(path, [:read, :raw, :binary]), size} end,
      fn
        {fd, 0} ->
          {:halt, {fd, 0}}

        {fd, left} ->
          case :file.read(fd, min(left, @read_size)) do
            {:ok, data} -> {[data], {fd, left - byte_size(data)}}
            :eof -> raise Archive.Error, "#{path} shrank while it was being packed"
            {:error, reason} -> raise File.Error, reason: reason, action: "read file", path: path
          end
      end,
      fn {fd, _left} -> File.close(fd) end
    )
  end

  defp padding(size) do
    case rem(size, @block) do
      0 -> <<>>
      r -> :binary.copy(<<0>>, @block - r)
    end
  end

  defp field(value, width), do: value <> :binary.copy(<<0>>, width - byte_size(value))

  defp truncate(value, width) when byte_size(value) > width, do: binary_part(value, 0, width)
  defp truncate(value, _width), do: value

  defp octal(n, width) do
    String.pad_leading(Integer.to_string(n, 8), width - 1, "0") <> "\0"
  end

  ## Reading

  @doc """
  A fresh reader extracting into `out_dir`. Push the archive's bytes in with
  `feed/2`, then call `finish/1`; call `abort/1` instead if the input fails.
  """
  def reader(out_dir) do
    %{dir: out_dir, state: {:header, %{}}, buf: <<>>, files: []}
  end

  @doc """
  Consumes the next piece of the archive, writing any file data it contains.
  Each file is written to a `.edt-partial` sibling and renamed into place
  only once complete, so a stream that breaks off midway never leaves a
  half-written file in place of a good one. Returns `{:ok, reader}` or
  `{:error, reason}` (after cleaning up, as `abort/1`).
  """
  def feed(reader, data) do
    case step(reader, data) do
      {:ok, reader} ->
        {:ok, reader}

      {:error, reason, reader} ->
        abort(reader)
        {:error, reason}
    end
  end

  @doc "Checks the archive ended properly. Returns `{:ok, relative_paths}` or `{:error, reason}`."
  def finish(%{state: :end, files: files}), do: {:ok, Enum.reverse(files)}

  def finish(reader) do
    abort(reader)
    {:error, "archive ended unexpectedly — truncated or corrupted"}
  end

  @doc "Closes and removes a partially-written file, if any."
  def abort(%{state: {:file, file}}) do
    File.close(file.fd)
    File.rm(file.tmp)
    :ok
  end

  def abort(_reader), do: :ok

  defp step(reader, <<>>), do: {:ok, reader}

  # Anything after the end-of-archive blocks is padding.
  defp step(%{state: :end} = reader, _data), do: {:ok, reader}

  defp step(%{state: {:header, pax}, buf: buf} = reader, data) do
    case join(buf, data) do
      <<block::binary-size(@block), rest::binary>> ->
        with {:ok, reader} <- start_entry(%{reader | buf: <<>>}, block, pax) do
          step(reader, rest)
        end

      short ->
        {:ok, %{reader | buf: short}}
    end
  end

  defp step(%{state: {:pax, size, pad}, buf: buf} = reader, data) do
    case join(buf, data) do
      <<records::binary-size(size), rest::binary>> ->
        case parse_pax(records, %{}) do
          {:ok, pax} -> step(%{reader | state: {:skip, pad, {:header, pax}}, buf: <<>>}, rest)
          :error -> {:error, "corrupt archive (bad pax header)", reader}
        end

      short ->
        {:ok, %{reader | buf: short}}
    end
  end

  defp step(%{state: {:skip, n, next}} = reader, data) do
    if byte_size(data) >= n do
      step(%{reader | state: next}, binary_part(data, n, byte_size(data) - n))
    else
      {:ok, %{reader | state: {:skip, n - byte_size(data), next}}}
    end
  end

  defp step(%{state: {:file, file}} = reader, data) do
    take = min(file.left, byte_size(data))
    <<chunk::binary-size(take), rest::binary>> = data

    case :file.write(file.fd, chunk) do
      :ok when take == file.left ->
        with {:ok, reader} <- complete_file(reader, file) do
          step(reader, rest)
        end

      :ok ->
        {:ok, %{reader | state: {:file, %{file | left: file.left - take}}}}

      {:error, reason} ->
        {:error, "cannot write #{file.path}: #{:file.format_error(reason)}", reader}
    end
  end

  defp join(<<>>, data), do: data
  defp join(buf, data), do: buf <> data

  defp start_entry(reader, block, pax) do
    if block == <<0::size(@block)-unit(8)>> do
      {:ok, %{reader | state: :end}}
    else
      with {:ok, entry} <- parse_header(block, pax) do
        start_entry_body(reader, entry)
      else
        :error -> {:error, "corrupt archive (bad tar header)", reader}
      end
    end
  end

  defp start_entry_body(reader, %{type: "x", size: size}) when size <= @max_pax_size do
    {:ok, %{reader | state: {:pax, size, byte_size(padding(size))}}}
  end

  defp start_entry_body(reader, %{type: "x"}),
    do: {:error, "corrupt archive (oversized pax header)", reader}

  defp start_entry_body(reader, %{type: type} = entry) when type in ["0", "\0", "7"] do
    with {:ok, rel} <- safe_path(entry.path, reader) do
      path = Path.join(reader.dir, rel)
      tmp = path <> ".edt-partial"

      with :ok <- File.mkdir_p(Path.dirname(path)),
           {:ok, fd} <-
             :file.open(tmp, [:write, :raw, :binary, {:delayed_write, @read_size, 2000}]) do
        file = %{
          fd: fd,
          tmp: tmp,
          path: path,
          rel: rel,
          size: entry.size,
          left: entry.size,
          mode: entry.mode,
          mtime: entry.mtime
        }

        reader = %{reader | state: {:file, file}}

        if entry.size == 0, do: complete_file(reader, file), else: {:ok, reader}
      else
        {:error, reason} ->
          {:error, "cannot write #{path}: #{:file.format_error(reason)}", reader}
      end
    end
  end

  defp start_entry_body(reader, %{type: "5"} = entry) do
    with {:ok, rel} <- safe_path(entry.path, reader) do
      File.mkdir_p(Path.join(reader.dir, rel))
      skip_body(reader, entry.size)
    end
  end

  # Global pax headers, symlinks, devices, ... — `stream/2` never writes
  # them, so there's nothing meaningful to restore; skip their data.
  defp start_entry_body(reader, entry), do: skip_body(reader, entry.size)

  defp skip_body(reader, size) do
    {:ok, %{reader | state: {:skip, size + byte_size(padding(size)), {:header, %{}}}}}
  end

  defp complete_file(reader, file) do
    with :ok <- File.close(file.fd),
         :ok <- File.rename(file.tmp, file.path) do
      File.chmod(file.path, file.mode)
      File.touch(file.path, file.mtime)

      {:ok,
       %{
         reader
         | state: {:skip, byte_size(padding(file.size)), {:header, %{}}},
           files: [file.rel | reader.files]
       }}
    else
      {:error, reason} ->
        File.rm(file.tmp)

        {:error, "cannot write #{file.path}: #{:file.format_error(reason)}",
         %{reader | state: {:header, %{}}}}
    end
  end

  # Refuses absolute paths and `..` segments, so an archive can't write
  # outside the target directory.
  defp safe_path(path, reader) do
    case Path.safe_relative(String.trim_trailing(path, "/")) do
      {:ok, rel} when rel not in ["", "."] -> {:ok, rel}
      _ -> {:error, "refusing to extract unsafe path #{inspect(path)}", reader}
    end
  end

  defp parse_header(block, pax) do
    <<name::binary-size(100), mode::binary-size(8), _uid::binary-size(8), _gid::binary-size(8),
      size::binary-size(12), mtime::binary-size(12), checksum::binary-size(8),
      type::binary-size(1), _linkname::binary-size(100), _magic::binary-size(8),
      _uname::binary-size(32), _gname::binary-size(32), _dev::binary-size(16),
      prefix::binary-size(155), _pad::binary-size(12)>> = block

    with {:ok, checksum} <- number(checksum),
         true <- checksum == header_checksum(block),
         {:ok, mode} <- number(mode),
         {:ok, size} <- number(size),
         {:ok, mtime} <- number(mtime) do
      name = cstring(name)
      prefix = cstring(prefix)
      ustar_path = if prefix == "", do: name, else: prefix <> "/" <> name

      {:ok,
       %{
         type: type,
         path: Map.get(pax, "path", ustar_path),
         size: pax_integer(pax, "size", size),
         mode: mode &&& 0o777,
         mtime: pax_integer(pax, "mtime", mtime)
       }}
    else
      _ -> :error
    end
  end

  defp header_checksum(block) do
    <<before::binary-size(148), _::binary-size(8), rest::binary>> = block
    Enum.sum(:binary.bin_to_list(before <> "        " <> rest))
  end

  # GNU tar writes oversized numbers in base-256, flagged by the high bit.
  defp number(<<0x80, rest::binary>>), do: {:ok, :binary.decode_unsigned(rest)}

  defp number(field) do
    case field |> cstring() |> String.trim() do
      "" ->
        {:ok, 0}

      digits ->
        case Integer.parse(digits, 8) do
          {n, ""} -> {:ok, n}
          _ -> :error
        end
    end
  end

  defp cstring(field), do: field |> :binary.split(<<0>>) |> hd()

  # pax mtimes may carry a fractional part ("1700000000.123"); only the
  # whole seconds matter here.
  defp pax_integer(pax, key, default) do
    with value when is_binary(value) <- pax[key],
         {n, _rest} <- Integer.parse(value) do
      n
    else
      _ -> default
    end
  end

  defp parse_pax(<<>>, acc), do: {:ok, acc}

  defp parse_pax(data, acc) do
    with {len, " " <> _} when len > 0 and len <= byte_size(data) <- Integer.parse(data),
         <<record::binary-size(len), rest::binary>> = data,
         [_len, keyvalue] <- :binary.split(record, " "),
         [key, value] <- :binary.split(String.trim_trailing(keyvalue, "\n"), "=") do
      parse_pax(rest, Map.put(acc, key, value))
    else
      _ -> :error
    end
  end
end
