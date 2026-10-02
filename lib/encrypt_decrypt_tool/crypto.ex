defmodule EncryptDecryptTool.Crypto do
  @moduledoc """
  Password-based file encryption: AES-256-GCM with a PBKDF2-HMAC-SHA256
  derived key, via Erlang's built-in `:crypto`.

  OpenSSL's AEAD API takes `int` lengths, so a single
  `:crypto.crypto_one_time_aead/6` call can't take more than ~2 GiB. Files
  are therefore encrypted as a stream of independently-sealed chunks (the
  STREAM construction), read and written incrementally so memory use stays
  flat regardless of file size.

  File format (`EDT2`):

      "EDT2" magic (4B) | salt (16B) | nonce prefix (7B) | chunk size (4B, BE)
      | chunk_0 | chunk_1 | ... | chunk_n

  Each chunk is `ciphertext | tag (16B)`, with ciphertext exactly
  `chunk size` bytes except the last (which may be shorter, or empty for an
  empty file). Chunk `i` uses nonce `prefix | i (4B, BE) | final?` where
  `final?` is 1 for the last chunk and 0 otherwise, and the whole header as
  AEAD associated data — so tampering with the header, reordering, dropping,
  or truncating chunks all fail closed.

  Legacy single-shot `EDT1` files
  (`"EDT1" | salt (16B) | iv (12B) | tag (16B) | ciphertext`) can still be
  decrypted; new files are always written as `EDT2`.
  """

  @magic "EDT2"
  @legacy_magic "EDT1"
  @salt_len 16
  @iv_len 12
  @prefix_len 7
  @tag_len 16
  @key_len 32
  @header_len 4 + @salt_len + @prefix_len + 4
  @chunk_size 4 * 1024 * 1024
  # Upper bound accepted when reading a header, so a corrupt/hostile chunk
  # size can't make decryption allocate an arbitrarily large read buffer.
  @max_chunk_size 64 * 1024 * 1024
  @decrypt_error "decryption failed — wrong password or corrupted/tampered file"

  @doc "Encrypts the file at `in_path`, writing the result to `out_path`."
  def encrypt_file(in_path, out_path, password, iterations) do
    salt = :crypto.strong_rand_bytes(@salt_len)
    prefix = :crypto.strong_rand_bytes(@prefix_len)
    key = derive_key(password, salt, iterations)
    header = @magic <> salt <> prefix <> <<@chunk_size::32>>

    with_files(in_path, out_path, fn input, output ->
      :ok = :file.write(output, header)
      encrypt_chunks(input, output, key, prefix, header, 0, read!(input, @chunk_size))
    end)
  end

  @doc "Decrypts the file at `in_path` (produced by `encrypt_file/4`), writing plaintext to `out_path`."
  def decrypt_file(in_path, out_path, password, iterations) do
    with {:ok, magic} <- read_magic(in_path) do
      case magic do
        @magic -> decrypt_stream(in_path, out_path, password, iterations)
        @legacy_magic -> decrypt_legacy(in_path, out_path, password, iterations)
        _ -> {:error, bad_header()}
      end
    end
  end

  defp encrypt_chunks(input, output, key, prefix, aad, index, chunk) do
    next = read!(input, @chunk_size)
    final? = next == :eof
    plaintext = if chunk == :eof, do: <<>>, else: chunk

    {ciphertext, tag} =
      :crypto.crypto_one_time_aead(
        :aes_256_gcm,
        key,
        nonce(prefix, index, final?),
        plaintext,
        aad,
        true
      )

    :ok = :file.write(output, [ciphertext, tag])

    if final?, do: :ok, else: encrypt_chunks(input, output, key, prefix, aad, index + 1, next)
  end

  defp decrypt_stream(in_path, out_path, password, iterations) do
    result =
      with_files(in_path, out_path, fn input, output ->
        with {:ok, header, salt, prefix, chunk_size} <- read_header(input) do
          key = derive_key(password, salt, iterations)
          sealed_size = chunk_size + @tag_len

          decrypt_chunks(
            input,
            output,
            key,
            prefix,
            header,
            sealed_size,
            0,
            read!(input, sealed_size)
          )
        end
      end)

    # Never leave partially-decrypted (unauthenticated) plaintext behind.
    if result != :ok, do: File.rm(out_path)
    result
  end

  defp decrypt_chunks(input, output, key, prefix, aad, sealed_size, index, sealed) do
    next = read!(input, sealed_size)
    final? = next == :eof

    with {:ok, ciphertext, tag} <- split_tag(sealed),
         plaintext when is_binary(plaintext) <-
           :crypto.crypto_one_time_aead(
             :aes_256_gcm,
             key,
             nonce(prefix, index, final?),
             ciphertext,
             aad,
             tag,
             false
           ) do
      :ok = :file.write(output, plaintext)

      if final?,
        do: :ok,
        else: decrypt_chunks(input, output, key, prefix, aad, sealed_size, index + 1, next)
    else
      _ -> {:error, @decrypt_error}
    end
  end

  defp read_header(input) do
    case read!(input, @header_len) do
      <<@magic, salt::binary-size(@salt_len), prefix::binary-size(@prefix_len), chunk_size::32>> =
          header
      when chunk_size > 0 and chunk_size <= @max_chunk_size ->
        {:ok, header, salt, prefix, chunk_size}

      _ ->
        {:error, bad_header()}
    end
  end

  defp split_tag(sealed) when is_binary(sealed) and byte_size(sealed) >= @tag_len do
    ct_len = byte_size(sealed) - @tag_len
    <<ciphertext::binary-size(ct_len), tag::binary-size(@tag_len)>> = sealed
    {:ok, ciphertext, tag}
  end

  defp split_tag(_), do: :error

  defp nonce(prefix, index, final?), do: prefix <> <<index::32, if(final?, do: 1, else: 0)>>

  # Pre-EDT2 files were sealed in one shot, so they're necessarily < 2 GiB
  # and fine to read whole.
  defp decrypt_legacy(in_path, out_path, password, iterations) do
    with {:ok, raw} <- File.read(in_path),
         {:ok, magic, salt, iv, tag, ciphertext} <- parse_legacy(raw) do
      key = derive_key(password, salt, iterations)
      aad = magic <> salt <> iv

      case :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, ciphertext, aad, tag, false) do
        :error ->
          {:error, @decrypt_error}

        plaintext ->
          File.write!(out_path, plaintext)
          :ok
      end
    end
  end

  defp parse_legacy(
         <<magic::binary-size(4), salt::binary-size(@salt_len), iv::binary-size(@iv_len),
           tag::binary-size(@tag_len), ciphertext::binary>>
       )
       when magic == @legacy_magic do
    {:ok, magic, salt, iv, tag, ciphertext}
  end

  defp parse_legacy(_), do: {:error, bad_header()}

  defp read_magic(path) do
    case File.open(path, [:read, :binary, :raw], &:file.read(&1, 4)) do
      {:ok, {:ok, magic}} -> {:ok, magic}
      {:ok, _eof_or_error} -> {:error, bad_header()}
      {:error, reason} -> {:error, "cannot read #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp with_files(in_path, out_path, fun) do
    with {:ok, input} <- open(in_path, [:read, :read_ahead]) do
      try do
        with {:ok, output} <- open(out_path, [:write, {:delayed_write, @chunk_size, 2000}]) do
          try do
            fun.(input, output)
          after
            :file.close(output)
          end
        end
      after
        :file.close(input)
      end
    end
  end

  defp open(path, modes) do
    case :file.open(path, [:raw, :binary | modes]) do
      {:ok, fd} -> {:ok, fd}
      {:error, reason} -> {:error, "cannot open #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp read!(fd, len) do
    case :file.read(fd, len) do
      {:ok, data} -> data
      :eof -> :eof
      {:error, reason} -> raise File.Error, reason: reason, action: "read", path: "<stream>"
    end
  end

  defp bad_header, do: "not a valid encrypt-decrypt-tool file (bad header)"

  defp derive_key(password, salt, iterations) do
    :crypto.pbkdf2_hmac(:sha256, password, salt, iterations, @key_len)
  end
end
