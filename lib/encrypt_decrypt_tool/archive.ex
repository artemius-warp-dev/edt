defmodule EncryptDecryptTool.Archive do
  @moduledoc """
  Packs a folder into an archive and unpacks it back.

  `push`/`pull` use a gzip-compressed tar, streamed end to end (`stream/2`,
  `unpacker/1`) so no archive-sized temp file or buffer is ever needed. The
  local `pack`/`unpack` commands, and archives pushed before streaming
  existed, use zip via Erlang's built-in `:zip`.
  """

  alias EncryptDecryptTool.Tar

  defmodule Error do
    defexception [:message]
  end

  @gzip_magic <<0x1F, 0x8B>>
  @zip_magic "PK"

  @doc """
  Zips `dir` into `out`. `exclude` is a list of glob patterns relative to
  `dir` (see `EncryptDecryptTool.Config.exclude_patterns/0`) — a pattern with
  no `/` matches its basename at any depth, one containing `/` is anchored to
  `dir`. Matching a directory excludes everything under it.
  """
  def pack(dir, out, exclude \\ []) do
    dir = Path.expand(dir)

    with {:ok, relative} <- list_files(dir, exclude) do
      label = "packing #{length(relative)} file(s), #{human_size(total_size(dir, relative))}"
      files = Enum.map(relative, &String.to_charlist/1)

      with_heartbeat(label, fn ->
        out
        |> String.to_charlist()
        |> :zip.create(files, cwd: String.to_charlist(dir))
      end)
      |> case do
        {:ok, _} -> {:ok, out}
        {:error, reason} -> {:error, inspect(reason)}
      end
    end
  end

  @doc """
  Lazily streams `dir` as a gzip-compressed tar (same `exclude` rules as
  `pack/3`). Files are read and compressed only as the stream is consumed,
  so memory use stays flat and nothing touches disk. Returns
  `{:ok, stream}` or `{:error, reason}`; consuming the stream raises
  `File.Error` or `Archive.Error` if a file can't be read or changes size.
  """
  def stream(dir, exclude \\ []) do
    dir = Path.expand(dir)

    with {:ok, relative} <- list_files(dir, exclude) do
      {:ok, dir |> Tar.stream(relative) |> gzip()}
    end
  end

  @doc """
  A hash of what `stream/2` would pack right now — each file's relative
  path, size, mtime and mode — without reading any contents. Equal
  fingerprints mean nothing worth re-pushing changed. Returns
  `{:ok, hex}` or `{:error, reason}`.
  """
  def fingerprint(dir, exclude \\ []) do
    dir = Path.expand(dir)

    with {:ok, relative} <- list_files(dir, exclude) do
      digest =
        relative
        |> Enum.sort()
        |> Enum.reduce(:crypto.hash_init(:sha256), fn rel, acc ->
          stat = stat_signature(Path.join(dir, rel))
          :crypto.hash_update(acc, :erlang.term_to_binary({rel, stat}))
        end)
        |> :crypto.hash_final()

      {:ok, Base.encode16(digest, case: :lower)}
    end
  end

  defp stat_signature(path) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{size: size, mtime: mtime, mode: mode}} -> {size, mtime, mode}
      {:error, reason} -> {:error, reason}
    end
  end

  defp gzip(stream) do
    Stream.transform(
      stream,
      fn ->
        z = :zlib.open()
        :ok = :zlib.deflateInit(z, :default, :deflated, 31, 8, :default)
        z
      end,
      fn data, z -> {[:zlib.deflate(z, data)], z} end,
      fn z -> {[:zlib.deflate(z, [], :finish)], z} end,
      &:zlib.close/1
    )
  end

  @doc """
  A fresh push-style unpacker into `out_dir`: feed it an archive's bytes in
  any-sized pieces with `feed/2`, then `finish/1` (or `abort/1` if the input
  fails). Detects the format from the first bytes — a gzip'd tar from
  `stream/2` is extracted as it arrives; a zip (archives pushed before
  streaming) is spooled to a temp file and unpacked at `finish/1`, since
  zip's index sits at the end.
  """
  def unpacker(out_dir), do: %{out: out_dir, mode: :detect, buf: <<>>}

  @doc """
  Consumes the next piece of the archive. Returns `{:ok, unpacker}` or
  `{:error, reason}`; after an error, pass the last good unpacker to
  `abort/1`.
  """
  def feed(unpacker, data) when not is_binary(data), do: feed(unpacker, IO.iodata_to_binary(data))
  def feed(unpacker, <<>>), do: {:ok, unpacker}

  def feed(%{mode: :detect, buf: buf} = unpacker, data) do
    case buf <> data do
      <<@gzip_magic::binary, _::binary>> = bytes ->
        z = :zlib.open()
        :ok = :zlib.inflateInit(z, 31)
        feed(%{unpacker | mode: {:tar_gz, z, Tar.reader(unpacker.out)}, buf: <<>>}, bytes)

      <<@zip_magic::binary, _::binary>> = bytes ->
        tmp = Path.join(System.tmp_dir!(), "edt-#{System.unique_integer([:positive])}.zip")

        case :file.open(tmp, [:write, :raw, :binary]) do
          {:ok, fd} -> feed(%{unpacker | mode: {:zip, fd, tmp}, buf: <<>>}, bytes)
          {:error, reason} -> {:error, "cannot write #{tmp}: #{:file.format_error(reason)}"}
        end

      short when byte_size(short) < 2 ->
        {:ok, %{unpacker | buf: short}}

      _ ->
        {:error, "unknown archive format (neither tar.gz nor zip)"}
    end
  end

  def feed(%{mode: {:tar_gz, z, reader}} = unpacker, data) do
    with {:ok, reader} <- inflate(z, :zlib.safeInflate(z, data), reader) do
      {:ok, %{unpacker | mode: {:tar_gz, z, reader}}}
    end
  rescue
    ErlangError -> {:error, "corrupt archive (bad gzip data)"}
  end

  def feed(%{mode: {:zip, fd, _tmp}} = unpacker, data) do
    case :file.write(fd, data) do
      :ok ->
        {:ok, unpacker}

      {:error, reason} ->
        {:error, "cannot spool zip archive: #{:file.format_error(reason)}"}
    end
  end

  # `safeInflate` hands output back in bounded pieces, so a highly
  # compressible chunk can't balloon into one huge binary in memory.
  defp inflate(z, {status, out}, reader) do
    with {:ok, reader} <- Tar.feed(reader, IO.iodata_to_binary(out)) do
      case status do
        :continue -> inflate(z, :zlib.safeInflate(z, []), reader)
        :finished -> {:ok, reader}
      end
    end
  end

  @doc "Completes unpacking. Returns `{:ok, files}` or `{:error, reason}`."
  def finish(%{mode: :detect}), do: {:error, "empty archive"}

  def finish(%{mode: {:tar_gz, z, reader}}) do
    :zlib.close(z)
    Tar.finish(reader)
  end

  def finish(%{mode: {:zip, fd, tmp}, out: out}) do
    :file.close(fd)

    try do
      unpack(tmp, out)
    after
      File.rm(tmp)
    end
  end

  @doc "Releases an unpacker after a failure, removing any partial output it owns."
  def abort(%{mode: {:tar_gz, z, reader}}) do
    :zlib.close(z)
    Tar.abort(reader)
  end

  def abort(%{mode: {:zip, fd, tmp}}) do
    :file.close(fd)
    File.rm(tmp)
    :ok
  end

  def abort(_unpacker), do: :ok

  @doc "Extracts `zip_path` into `out_dir`."
  def unpack(zip_path, out_dir) do
    if not File.regular?(zip_path) do
      {:error, "not a file: #{zip_path}"}
    else
      File.mkdir_p!(out_dir)

      zip_path
      |> String.to_charlist()
      |> :zip.extract(cwd: String.to_charlist(out_dir))
      |> case do
        {:ok, extracted} -> {:ok, Enum.map(extracted, &List.to_string/1)}
        {:error, reason} -> {:error, inspect(reason)}
      end
    end
  end

  defp list_files(dir, exclude) do
    if File.dir?(dir) do
      case list_files_relative(dir, exclude) do
        [] -> {:error, "no files found under #{dir}"}
        relative -> {:ok, relative}
      end
    else
      {:error, "not a directory: #{dir}"}
    end
  end

  defp list_files_relative(dir, exclude) do
    excluded = excluded_paths(dir, exclude)

    dir
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.reject(&MapSet.member?(excluded, &1))
    |> Enum.map(&Path.relative_to(&1, dir))
  end

  defp excluded_paths(_dir, []), do: MapSet.new()

  defp excluded_paths(dir, patterns) do
    patterns
    |> Enum.flat_map(&matching_paths(dir, &1))
    |> Enum.flat_map(&with_descendants/1)
    |> MapSet.new()
  end

  # A pattern with no "/" matches its basename at any depth ("deps" catches
  # both "deps/" and "sub/deps/"); a pattern containing "/" is anchored to
  # `dir` only.
  defp matching_paths(dir, pattern) do
    pattern = String.trim_trailing(pattern, "/")
    glob = if String.contains?(pattern, "/"), do: pattern, else: Path.join("**", pattern)

    dir
    |> Path.join(glob)
    |> Path.wildcard(match_dot: true)
  end

  defp with_descendants(path) do
    if File.dir?(path) do
      [path | Path.wildcard(Path.join(path, "**"), match_dot: true)]
    else
      [path]
    end
  end

  defp total_size(dir, relative_paths) do
    Enum.reduce(relative_paths, 0, fn rel, acc ->
      case File.stat(Path.join(dir, rel)) do
        {:ok, %File.Stat{size: size}} -> acc + size
        _ -> acc
      end
    end)
  end

  defp human_size(bytes) when bytes >= 1_000_000_000,
    do: "#{Float.round(bytes / 1_000_000_000, 2)} GB"

  defp human_size(bytes) when bytes >= 1_000_000, do: "#{Float.round(bytes / 1_000_000, 1)} MB"
  defp human_size(bytes) when bytes >= 1_000, do: "#{Float.round(bytes / 1_000, 1)} KB"
  defp human_size(bytes), do: "#{bytes} B"

  # `:zip.create/3` is a single blocking call with no progress callback, so
  # this can't show real per-file percentage — it runs the work in a Task
  # and prints an elapsed-time heartbeat on the same line until it returns.
  # Silent for fast packs: nothing is printed before the first 250ms tick.
  defp with_heartbeat(label, fun) do
    fun
    |> Task.async()
    |> await_with_heartbeat(label, System.monotonic_time(:millisecond), false)
  end

  defp await_with_heartbeat(task, label, started_at, printed?) do
    case Task.yield(task, 250) do
      {:ok, result} ->
        if printed?, do: IO.write(:stderr, "\r" <> String.duplicate(" ", 80) <> "\r")
        result

      nil ->
        elapsed = Float.round((System.monotonic_time(:millisecond) - started_at) / 1000, 1)
        IO.write(:stderr, "\r#{label} — #{elapsed}s elapsed")
        await_with_heartbeat(task, label, started_at, true)
    end
  end
end
