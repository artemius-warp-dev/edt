defmodule EncryptDecryptTool.CryptoTest do
  use ExUnit.Case, async: true

  alias EncryptDecryptTool.Crypto

  # Low iteration count in tests only — keeps the suite fast. Real usage goes
  # through EncryptDecryptTool.Config.kdf_iterations/0 (default 600_000).
  @iterations 100

  setup do
    root = Path.join(System.tmp_dir!(), "edt-crypto-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  test "encrypt then decrypt round-trips the original bytes", %{root: root} do
    plain = Path.join(root, "plain.txt")
    enc = Path.join(root, "plain.txt.enc")
    out = Path.join(root, "plain.out.txt")
    content = "the quick brown fox jumps over the lazy dog\n" <> :crypto.strong_rand_bytes(64)

    File.write!(plain, content)

    assert :ok = Crypto.encrypt_file(plain, enc, "correct horse battery staple", @iterations)
    assert :ok = Crypto.decrypt_file(enc, out, "correct horse battery staple", @iterations)
    assert File.read!(out) == content
  end

  test "decrypting with the wrong password fails closed", %{root: root} do
    plain = Path.join(root, "plain.txt")
    enc = Path.join(root, "plain.txt.enc")
    out = Path.join(root, "plain.out.txt")

    File.write!(plain, "secret contents")

    assert :ok = Crypto.encrypt_file(plain, enc, "correct-password", @iterations)
    assert {:error, reason} = Crypto.decrypt_file(enc, out, "wrong-password", @iterations)
    assert reason =~ "decryption failed"
    refute File.exists?(out)
  end

  test "decrypting a non-EDT file fails with a clear error", %{root: root} do
    junk = Path.join(root, "junk.enc")
    out = Path.join(root, "junk.out")
    File.write!(junk, "not an encrypt-decrypt-tool file at all")

    assert {:error, reason} = Crypto.decrypt_file(junk, out, "whatever", @iterations)
    assert reason =~ "bad header"
  end
end
