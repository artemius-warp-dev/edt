defmodule EncryptDecryptTool.GitRemoteTest do
  # Not async: sets EDT_CACHE_DIR/EDT_NONINTERACTIVE for the whole VM.
  use ExUnit.Case, async: false

  alias EncryptDecryptTool.{DirState, Sync}

  @moduletag :git

  setup do
    root = Path.join(System.tmp_dir!(), "edt-git-test-#{System.unique_integer([:positive])}")
    remote = Path.join(root, "remote.git")
    src = Path.join(root, "src")
    File.mkdir_p!(Path.join(src, "nested"))
    File.write!(Path.join(src, "a.txt"), "hello")
    File.write!(Path.join(src, "nested/b.bin"), :crypto.strong_rand_bytes(300_000))
    {_, 0} = System.cmd("git", ["init", "--bare", "--quiet", remote])

    System.put_env("EDT_CACHE_DIR", Path.join(root, "cache"))
    System.put_env("EDT_NONINTERACTIVE", "1")
    System.put_env("EDT_KDF_ITERATIONS", "100")

    on_exit(fn ->
      Enum.each(~w(EDT_CACHE_DIR EDT_NONINTERACTIVE EDT_KDF_ITERATIONS), &System.delete_env/1)
      File.rm_rf!(root)
    end)

    %{root: root, remote: remote, src: src}
  end

  defp tree(remote, branch) do
    {out, 0} = System.cmd("git", ["--git-dir", remote, "ls-tree", "--name-only", branch])
    String.split(out, "\n", trim: true)
  end

  defp commit_count(remote, branch) do
    {out, 0} = System.cmd("git", ["--git-dir", remote, "rev-list", "--count", branch])
    String.trim(out)
  end

  test "push then pull round-trips a folder through split encrypted parts", ctx do
    assert {:ok, msg} =
             Sync.push(ctx.src, git: ctx.remote, password: "pw", part_size: 100_000)

    assert msg =~ "4 part(s)"
    assert tree(ctx.remote, "main") == Enum.map(0..3, &"edt-part-0000#{&1}")

    # The repo holds only ciphertext: no plaintext names or contents leak.
    {blob, 0} =
      System.cmd("git", ["--git-dir", ctx.remote, "cat-file", "-p", "main:edt-part-00000"])

    refute blob =~ "a.txt"
    refute blob =~ "hello"

    out = Path.join(ctx.root, "out")
    assert {:ok, _} = Sync.pull(out, git: ctx.remote, password: "pw")
    assert File.read!(Path.join(out, "a.txt")) == "hello"

    assert File.read!(Path.join(out, "nested/b.bin")) ==
             File.read!(Path.join(ctx.src, "nested/b.bin"))
  end

  test "the remote is remembered and later pushes replace the snapshot", ctx do
    assert {:ok, _} = Sync.push(ctx.src, git: ctx.remote, password: "pw")
    assert DirState.get(ctx.src, :git_remote) == ctx.remote
    assert Sync.target(ctx.src) == {:git, ctx.remote, "main"}

    File.write!(Path.join(ctx.src, "a.txt"), "changed")
    assert {:ok, _} = Sync.push(ctx.src, password: "pw")
    assert commit_count(ctx.remote, "main") == "1"

    assert {:ok, msg} = Sync.push(ctx.src, password: "pw", if_changed: true)
    assert msg =~ "skipped"

    assert Sync.target(ctx.src, drive: true) == :drive
  end

  test "branches keep separate projects in one repo", ctx do
    assert {:ok, _} = Sync.push(ctx.src, git: ctx.remote, branch: "proj-a", password: "pw")
    out = Path.join(ctx.root, "out")
    assert {:ok, _} = Sync.pull(out, git: ctx.remote, branch: "proj-a", password: "pw")
    assert File.read!(Path.join(out, "a.txt")) == "hello"

    assert {:error, reason} = Sync.pull(Path.join(ctx.root, "x"), git: ctx.remote, password: "pw")
    assert reason =~ "git fetch failed"
  end

  test "a wrong password fails without restoring anything", ctx do
    assert {:ok, _} = Sync.push(ctx.src, git: ctx.remote, password: "pw")
    out = Path.join(ctx.root, "out")
    assert {:error, reason} = Sync.pull(out, git: ctx.remote, password: "nope")
    assert reason =~ "decryption failed"
    refute File.exists?(Path.join(out, "a.txt"))
  end

  test "Drive-only options are rejected for git pushes", ctx do
    assert {:error, reason} = Sync.push(ctx.src, git: ctx.remote, password: "pw", to: "x@y.z")
    assert reason =~ "only apply to Google Drive"
  end

  test "scratch repos are cleaned up", ctx do
    assert {:ok, _} = Sync.push(ctx.src, git: ctx.remote, password: "pw")
    assert File.ls!(Path.join(ctx.root, "cache")) == []
  end
end
