defmodule EncryptDecryptTool.ArchiveTest do
  use ExUnit.Case, async: true

  alias EncryptDecryptTool.Archive

  setup do
    root = tmp_path()
    src = Path.join(root, "src")
    File.mkdir_p!(Path.join(src, "nested"))
    File.write!(Path.join(src, "a.txt"), "hello")
    File.write!(Path.join(src, "nested/b.txt"), "world")

    on_exit(fn -> File.rm_rf!(root) end)

    %{root: root, src: src}
  end

  test "pack then unpack round-trips file contents", %{root: root, src: src} do
    zip_path = Path.join(root, "out.zip")
    extract_dir = Path.join(root, "extracted")

    assert {:ok, ^zip_path} = Archive.pack(src, zip_path)
    assert File.regular?(zip_path)

    assert {:ok, files} = Archive.unpack(zip_path, extract_dir)
    assert length(files) == 2

    assert File.read!(Path.join(extract_dir, "a.txt")) == "hello"
    assert File.read!(Path.join(extract_dir, "nested/b.txt")) == "world"
  end

  test "pack rejects a non-existent directory", %{root: root} do
    assert {:error, reason} = Archive.pack(Path.join(root, "nope"), Path.join(root, "out.zip"))
    assert reason =~ "not a directory"
  end

  test "pack excludes a top-level directory matched by basename", %{root: root, src: src} do
    File.mkdir_p!(Path.join(src, "deps/pkg"))
    File.write!(Path.join(src, "deps/pkg/x.txt"), "junk")

    zip_path = Path.join(root, "out.zip")
    extract_dir = Path.join(root, "extracted")

    assert {:ok, ^zip_path} = Archive.pack(src, zip_path, ["deps"])
    assert {:ok, files} = Archive.unpack(zip_path, extract_dir)

    assert length(files) == 2
    refute Enum.any?(files, &(&1 =~ "deps"))
  end

  test "pack excludes a nested directory matched by basename at any depth", %{
    root: root,
    src: src
  } do
    File.mkdir_p!(Path.join(src, "nested/deps"))
    File.write!(Path.join(src, "nested/deps/x.txt"), "junk")

    zip_path = Path.join(root, "out.zip")
    extract_dir = Path.join(root, "extracted")

    assert {:ok, ^zip_path} = Archive.pack(src, zip_path, ["deps"])
    assert {:ok, files} = Archive.unpack(zip_path, extract_dir)

    assert length(files) == 2
    refute Enum.any?(files, &(&1 =~ "nested/deps"))
  end

  test "pack excludes only the anchored path when the pattern contains a slash", %{
    root: root,
    src: src
  } do
    File.mkdir_p!(Path.join(src, "nested"))
    File.write!(Path.join(src, "nested/keep.txt"), "keep me")

    zip_path = Path.join(root, "out.zip")
    extract_dir = Path.join(root, "extracted")

    assert {:ok, ^zip_path} = Archive.pack(src, zip_path, ["nested/b.txt"])
    assert {:ok, files} = Archive.unpack(zip_path, extract_dir)

    assert length(files) == 2
    refute Enum.any?(files, &String.ends_with?(&1, "nested/b.txt"))
    assert Enum.any?(files, &String.ends_with?(&1, "nested/keep.txt"))
  end

  test "pack fails when every file is excluded", %{root: root, src: src} do
    assert {:error, reason} = Archive.pack(src, Path.join(root, "out.zip"), ["*"])
    assert reason =~ "no files found"
  end

  defp tmp_path do
    path = Path.join(System.tmp_dir!(), "edt-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(path)
    path
  end
end
