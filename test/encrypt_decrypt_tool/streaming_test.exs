defmodule EncryptDecryptTool.StreamingTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias EncryptDecryptTool.{Archive, Crypto, Tar}

  @iterations 100

  setup do
    root = Path.join(System.tmp_dir!(), "edt-stream-test-#{System.unique_integer([:positive])}")
    src = Path.join(root, "src")
    File.mkdir_p!(Path.join(src, "nested"))
    File.write!(Path.join(src, "a.txt"), "hello")
    File.write!(Path.join(src, "nested/b.txt"), "world")
    File.write!(Path.join(src, "empty"), "")
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root, src: src}
  end

  # Feeds `chunks` through the same decrypt -> unpack path `pull` uses.
  defp restore(chunks, out, password \\ "pw") do
    feed(chunks, Crypto.decryptor(password, @iterations), Archive.unpacker(out))
  end

  defp feed([data | rest], dec, unpacker) do
    with {:ok, plain, dec} <- Crypto.decrypt_update(dec, data),
         {:ok, unpacker} <- Archive.feed(unpacker, plain) do
      feed(rest, dec, unpacker)
    else
      error -> abort(error, unpacker)
    end
  end

  defp feed([], dec, unpacker) do
    with {:ok, plain} <- Crypto.decrypt_final(dec),
         {:ok, unpacker} <- Archive.feed(unpacker, plain) do
      Archive.finish(unpacker)
    else
      error -> abort(error, unpacker)
    end
  end

  defp abort(error, unpacker) do
    Archive.abort(unpacker)
    error
  end

  defp encrypted(src) do
    {:ok, archive} = Archive.stream(src)
    archive |> Crypto.encrypt_stream("pw", @iterations) |> Enum.map(&IO.iodata_to_binary/1)
  end

  # Re-splits a byte stream at arbitrary points, like a network would.
  defp rechunk(chunks, size) do
    bin = IO.iodata_to_binary(chunks)
    for i <- 0..(byte_size(bin) - 1)//size, do: binary_part(bin, i, min(size, byte_size(bin) - i))
  end

  test "stream -> encrypt -> decrypt -> unpack round-trips a folder", %{root: root, src: src} do
    out = Path.join(root, "out")

    for size <- [1, 7, 512, 4096] do
      File.rm_rf!(out)
      assert {:ok, files} = restore(rechunk(encrypted(src), size), out)
      assert Enum.sort(files) == ["a.txt", "empty", "nested/b.txt"]
      assert File.read!(Path.join(out, "a.txt")) == "hello"
      assert File.read!(Path.join(out, "nested/b.txt")) == "world"
      assert File.read!(Path.join(out, "empty")) == ""
    end
  end

  test "round-trips multi-chunk content, long paths and file modes", %{root: root, src: src} do
    long_dir = Path.join(src, String.duplicate("d", 80))
    long_name = String.duplicate("long-name-", 12) <> ".bin"
    File.mkdir_p!(long_dir)
    big = :crypto.strong_rand_bytes(9 * 1024 * 1024 + 123)
    File.write!(Path.join(long_dir, long_name), big)
    File.write!(Path.join(src, "run.sh"), "#!/bin/sh\n")
    File.chmod!(Path.join(src, "run.sh"), 0o755)

    out = Path.join(root, "out")
    assert {:ok, _files} = restore(encrypted(src), out)

    assert File.read!(Path.join([out, String.duplicate("d", 80), long_name])) == big
    assert (File.stat!(Path.join(out, "run.sh")).mode &&& 0o777) == 0o755
  end

  test "the tar.gz is readable by the system tar", %{root: root, src: src} do
    if System.find_executable("tar") do
      long_name = String.duplicate("x", 150) <> ".txt"
      File.write!(Path.join(src, long_name), "long")
      {:ok, archive} = Archive.stream(src)
      tgz = Path.join(root, "a.tar.gz")
      File.write!(tgz, Enum.to_list(archive))
      out = Path.join(root, "sys")
      File.mkdir_p!(out)

      assert {_, 0} = System.cmd("tar", ["-xzf", tgz, "-C", out])
      assert File.read!(Path.join(out, "nested/b.txt")) == "world"
      assert File.read!(Path.join(out, long_name)) == "long"
    end
  end

  test "wrong password fails before anything is written", %{root: root, src: src} do
    out = Path.join(root, "out")
    assert {:error, reason} = restore(encrypted(src), out, "wrong")
    assert reason =~ "decryption failed"
    refute File.exists?(Path.join(out, "a.txt"))
  end

  test "a truncated stream fails and leaves no partial file", %{root: root} do
    src = Path.join(root, "bigsrc")
    File.mkdir_p!(src)
    File.write!(Path.join(src, "big.bin"), :crypto.strong_rand_bytes(10 * 1024 * 1024))
    bin = src |> encrypted() |> IO.iodata_to_binary()
    out = Path.join(root, "out")

    assert {:error, _} = restore([binary_part(bin, 0, div(byte_size(bin), 2))], out)
    assert File.ls!(out) == []
  end

  test "still restores a legacy zip payload", %{root: root, src: src} do
    zip = Path.join(root, "legacy.zip")
    enc = zip <> ".enc"
    {:ok, ^zip} = Archive.pack(src, zip)
    :ok = Crypto.encrypt_file(zip, enc, "pw", @iterations)

    out = Path.join(root, "out")
    assert {:ok, files} = restore(rechunk([File.read!(enc)], 1000), out)
    assert length(files) == 3
    assert File.read!(Path.join(out, "nested/b.txt")) == "world"
  end

  test "refuses paths escaping the target directory", %{root: root} do
    out = Path.join(root, "out")
    File.mkdir_p!(out)
    evil = Path.join(root, "evil")
    File.mkdir_p!(evil)
    File.write!(Path.join(evil, "x"), "pwned")

    [header | rest] = Tar.stream(evil, ["x"]) |> Enum.to_list()
    # Rewrite the name to "../x" and fix up the checksum.
    <<_name::binary-size(100), tail::binary>> = header
    name = String.pad_trailing("../x", 100, <<0>>)
    <<pre::binary-size(148), _::binary-size(8), post::binary>> = name <> tail
    sum = Enum.sum(:binary.bin_to_list(pre <> "        " <> post))
    header = pre <> String.pad_leading(Integer.to_string(sum, 8), 6, "0") <> "\0 " <> post

    reader = Tar.reader(out)
    assert {:error, reason} = Tar.feed(reader, IO.iodata_to_binary([header | rest]))
    assert reason =~ "unsafe path"
    refute File.exists?(Path.join(root, "x"))
  end

  test "encrypt_stream output matches the EDT2 file format", %{root: root} do
    plain = :crypto.strong_rand_bytes(4 * 1024 * 1024)
    enc = Path.join(root, "s.enc")
    out = Path.join(root, "s.out")
    File.write!(enc, Crypto.encrypt_stream([plain], "pw", @iterations) |> Enum.to_list())

    assert :ok = Crypto.decrypt_file(enc, out, "pw", @iterations)
    assert File.read!(out) == plain
  end
end
