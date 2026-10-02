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

  test "round-trips a multi-chunk file", %{root: root} do
    plain = Path.join(root, "big.bin")
    enc = Path.join(root, "big.bin.enc")
    out = Path.join(root, "big.out.bin")
    # Spans 3 chunks (4 MiB each), last one partial.
    content = :crypto.strong_rand_bytes(9 * 1024 * 1024 + 123)

    File.write!(plain, content)

    assert :ok = Crypto.encrypt_file(plain, enc, "pw", @iterations)
    assert :ok = Crypto.decrypt_file(enc, out, "pw", @iterations)
    assert File.read!(out) == content
  end

  test "round-trips an empty file", %{root: root} do
    plain = Path.join(root, "empty")
    enc = Path.join(root, "empty.enc")
    out = Path.join(root, "empty.out")

    File.write!(plain, "")

    assert :ok = Crypto.encrypt_file(plain, enc, "pw", @iterations)
    assert :ok = Crypto.decrypt_file(enc, out, "pw", @iterations)
    assert File.read!(out) == ""
  end

  test "truncating at a chunk boundary fails closed", %{root: root} do
    plain = Path.join(root, "big.bin")
    enc = Path.join(root, "big.bin.enc")
    out = Path.join(root, "big.out.bin")

    File.write!(plain, :crypto.strong_rand_bytes(5 * 1024 * 1024))
    assert :ok = Crypto.encrypt_file(plain, enc, "pw", @iterations)

    # Keep header (31B) + first full sealed chunk only, dropping the final one.
    <<kept::binary-size(31 + 4 * 1024 * 1024 + 16), _::binary>> = File.read!(enc)
    File.write!(enc, kept)

    assert {:error, reason} = Crypto.decrypt_file(enc, out, "pw", @iterations)
    assert reason =~ "decryption failed"
    refute File.exists?(out)
  end

  test "a flipped ciphertext byte fails closed", %{root: root} do
    plain = Path.join(root, "plain.txt")
    enc = Path.join(root, "plain.txt.enc")
    out = Path.join(root, "plain.out.txt")

    File.write!(plain, "secret contents")
    assert :ok = Crypto.encrypt_file(plain, enc, "pw", @iterations)

    <<head::binary-size(31), byte, rest::binary>> = File.read!(enc)
    File.write!(enc, <<head::binary, Bitwise.bxor(byte, 1), rest::binary>>)

    assert {:error, reason} = Crypto.decrypt_file(enc, out, "pw", @iterations)
    assert reason =~ "decryption failed"
    refute File.exists?(out)
  end

  test "still decrypts legacy single-shot EDT1 files", %{root: root} do
    enc = Path.join(root, "legacy.enc")
    out = Path.join(root, "legacy.out")
    content = "written by an older edt"

    salt = :crypto.strong_rand_bytes(16)
    iv = :crypto.strong_rand_bytes(12)
    key = :crypto.pbkdf2_hmac(:sha256, "pw", salt, @iterations, 32)
    aad = "EDT1" <> salt <> iv
    {ct, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, content, aad, true)
    File.write!(enc, aad <> tag <> ct)

    assert :ok = Crypto.decrypt_file(enc, out, "pw", @iterations)
    assert File.read!(out) == content
  end
end
