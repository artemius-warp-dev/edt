defmodule EncryptDecryptTool.Crypto do
  @moduledoc """
  Password-based file encryption: AES-256-GCM with a PBKDF2-HMAC-SHA256
  derived key. Both primitives come from Erlang's built-in `:crypto` — no
  external crypto dependency.

  File format (all fields but ciphertext fixed-length, big-endian):

      "EDT1" (4 bytes magic) | salt (16 bytes) | iv (12 bytes) | tag (16 bytes) | ciphertext

  The magic bytes, salt and iv are passed as AEAD associated data (AAD), so
  tampering with any of them (not just the ciphertext) invalidates the GCM
  tag and decryption fails closed.

  Note: PBKDF2 is CPU-hard, not memory-hard. Argon2 would resist GPU/ASIC
  cracking better; left as a documented future improvement (see README) to
  avoid pulling in a NIF/Rust dependency for a first version.
  """

  @magic "EDT1"
  @salt_len 16
  @iv_len 12
  @tag_len 16
  @key_len 32

  @doc "Encrypts the file at `in_path`, writing the result to `out_path`."
  def encrypt_file(in_path, out_path, password, iterations) do
    plaintext = File.read!(in_path)
    salt = :crypto.strong_rand_bytes(@salt_len)
    iv = :crypto.strong_rand_bytes(@iv_len)
    key = derive_key(password, salt, iterations)
    aad = @magic <> salt <> iv

    {ciphertext, tag} =
      :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, plaintext, aad, true)

    File.write!(out_path, aad <> tag <> ciphertext)
    :ok
  end

  @doc "Decrypts the file at `in_path` (produced by `encrypt_file/4`), writing plaintext to `out_path`."
  def decrypt_file(in_path, out_path, password, iterations) do
    with {:ok, raw} <- File.read(in_path),
         {:ok, magic, salt, iv, tag, ciphertext} <- parse(raw) do
      key = derive_key(password, salt, iterations)
      aad = magic <> salt <> iv

      case :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, ciphertext, aad, tag, false) do
        :error ->
          {:error, "decryption failed — wrong password or corrupted/tampered file"}

        plaintext ->
          File.write!(out_path, plaintext)
          :ok
      end
    end
  end

  defp parse(
         <<magic::binary-size(4), salt::binary-size(@salt_len), iv::binary-size(@iv_len),
           tag::binary-size(@tag_len), ciphertext::binary>>
       )
       when magic == @magic do
    {:ok, magic, salt, iv, tag, ciphertext}
  end

  defp parse(_), do: {:error, "not a valid encrypt-decrypt-tool file (bad header)"}

  defp derive_key(password, salt, iterations) do
    :crypto.pbkdf2_hmac(:sha256, password, salt, iterations, @key_len)
  end
end
