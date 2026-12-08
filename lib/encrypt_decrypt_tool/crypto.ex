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
    with_files(in_path, out_path, fn input, output ->
      encrypt_loop(input, output, encryptor(password, iterations))
    end)
  end

  defp encrypt_loop(input, output, enc) do
    case read!(input, @chunk_size) do
      :eof ->
        :file.write(output, encrypt_final(enc))

      data ->
        {sealed, enc} = encrypt_update(enc, data)
        :ok = :file.write(output, sealed)
        encrypt_loop(input, output, enc)
    end
  end

  @doc "Decrypts the file at `in_path` (produced by `encrypt_file/4`), writing plaintext to `out_path`."
  def decrypt_file(in_path, out_path, password, iterations) do
    result =
      with_files(in_path, out_path, fn input, output ->
        decrypt_loop(input, output, decryptor(password, iterations))
      end)

    # Never leave partially-decrypted (unauthenticated) plaintext behind.
    if result != :ok, do: File.rm(out_path)
    result
  end

  defp decrypt_loop(input, output, dec) do
    case read!(input, @chunk_size) do
      :eof ->
        with {:ok, plaintext} <- decrypt_final(dec), do: :file.write(output, plaintext)

      data ->
        with {:ok, plaintext, dec} <- decrypt_update(dec, data) do
          :ok = :file.write(output, plaintext)
          decrypt_loop(input, output, dec)
        end
    end
  end

  @doc """
  Lazily encrypts an enumerable of iodata into an `EDT2` stream, emitting
  each sealed chunk as soon as its plaintext is in — memory stays at about
  one chunk. A fresh salt and nonce prefix are drawn every time the stream
  is enumerated, so re-running it never reuses a nonce.
  """
  def encrypt_stream(enumerable, password, iterations) do
    Stream.transform(
      enumerable,
      fn -> encryptor(password, iterations) end,
      fn data, enc ->
        {sealed, enc} = encrypt_update(enc, data)
        {[sealed], enc}
      end,
      fn enc -> {[encrypt_final(enc)], enc} end,
      fn _enc -> :ok end
    )
  end

  defp encryptor(password, iterations) do
    salt = :crypto.strong_rand_bytes(@salt_len)
    prefix = :crypto.strong_rand_bytes(@prefix_len)
    header = @magic <> salt <> prefix <> <<@chunk_size::32>>

    %{
      key: derive_key(password, salt, iterations),
      prefix: prefix,
      aad: header,
      index: 0,
      buf: <<>>,
      pending: [header]
    }
  end

  # Seals full chunks only while more plaintext is buffered behind them:
  # the last chunk must carry the `final?` flag, and until the input ends
  # there's no telling which one that is.
  defp encrypt_update(enc, data) do
    seal_full_chunks(%{enc | buf: enc.buf <> IO.iodata_to_binary(data)}, [])
  end

  defp seal_full_chunks(%{buf: buf} = enc, acc) when byte_size(buf) > @chunk_size do
    <<chunk::binary-size(@chunk_size), rest::binary>> = buf
    sealed = seal(enc, chunk, false)
    seal_full_chunks(%{enc | buf: rest, index: enc.index + 1}, [acc, sealed])
  end

  defp seal_full_chunks(enc, acc), do: {[enc.pending, acc], %{enc | pending: []}}

  defp encrypt_final(enc), do: [enc.pending, seal(enc, enc.buf, true)]

  defp seal(enc, plaintext, final?) do
    {ciphertext, tag} =
      :crypto.crypto_one_time_aead(
        :aes_256_gcm,
        enc.key,
        nonce(enc.prefix, enc.index, final?),
        plaintext,
        enc.aad,
        true
      )

    [ciphertext, tag]
  end

  @doc """
  A fresh push-style decryptor: feed it ciphertext in any-sized pieces with
  `decrypt_update/2`, then call `decrypt_final/1`. Every chunk it releases
  is authenticated, but only `decrypt_final/1` succeeding proves nothing
  was cut off the end. Legacy `EDT1` input is buffered whole and decrypted
  at the end (those files are < 2 GiB by construction).
  """
  def decryptor(password, iterations) do
    %{password: password, iterations: iterations, stage: :header, buf: <<>>}
  end

  @doc "Returns `{:ok, plaintext_iodata, decryptor}` or `{:error, reason}`."
  def decrypt_update(dec, data), do: open_buffered(%{dec | buf: dec.buf <> data}, [])

  defp open_buffered(%{stage: :header, buf: buf} = dec, acc) do
    case buf do
      <<@magic, _::binary>> when byte_size(buf) >= @header_len ->
        with {:ok, header, salt, prefix, chunk_size} <- parse_header(buf) do
          dec = %{
            stage: :chunks,
            key: derive_key(dec.password, salt, dec.iterations),
            prefix: prefix,
            aad: header,
            sealed_size: chunk_size + @tag_len,
            index: 0,
            buf: binary_part(buf, @header_len, byte_size(buf) - @header_len)
          }

          open_buffered(dec, acc)
        end

      <<@magic, _::binary>> ->
        {:ok, acc, dec}

      <<@legacy_magic, _::binary>> ->
        {:ok, acc, %{dec | stage: :legacy}}

      _ when byte_size(buf) < 4 ->
        {:ok, acc, dec}

      _ ->
        {:error, bad_header()}
    end
  end

  # Like sealing, a full chunk is only opened once more data follows it —
  # otherwise it might be the final one.
  defp open_buffered(%{stage: :chunks, buf: buf, sealed_size: size} = dec, acc)
       when byte_size(buf) > size do
    <<sealed::binary-size(size), rest::binary>> = buf

    with {:ok, plaintext} <- open(dec, sealed, false) do
      open_buffered(%{dec | buf: rest, index: dec.index + 1}, [acc, plaintext])
    end
  end

  defp open_buffered(dec, acc), do: {:ok, acc, dec}

  @doc "Returns `{:ok, plaintext_iodata}` or `{:error, reason}` — e.g. on truncated input."
  def decrypt_final(%{stage: :chunks} = dec), do: open(dec, dec.buf, true)

  def decrypt_final(%{stage: :legacy} = dec) do
    with {:ok, magic, salt, iv, tag, ciphertext} <- parse_legacy(dec.buf) do
      key = derive_key(dec.password, salt, dec.iterations)
      aad = magic <> salt <> iv

      case :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, ciphertext, aad, tag, false) do
        :error -> {:error, @decrypt_error}
        plaintext -> {:ok, plaintext}
      end
    end
  end

  def decrypt_final(%{stage: :header}), do: {:error, bad_header()}

  defp open(dec, sealed, final?) do
    with {:ok, ciphertext, tag} <- split_tag(sealed),
         plaintext when is_binary(plaintext) <-
           :crypto.crypto_one_time_aead(
             :aes_256_gcm,
             dec.key,
             nonce(dec.prefix, dec.index, final?),
             ciphertext,
             dec.aad,
             tag,
             false
           ) do
      {:ok, plaintext}
    else
      _ -> {:error, @decrypt_error}
    end
  end

  defp parse_header(buf) do
    case buf do
      <<@magic, salt::binary-size(@salt_len), prefix::binary-size(@prefix_len), chunk_size::32,
        _::binary>>
      when chunk_size > 0 and chunk_size <= @max_chunk_size ->
        {:ok, binary_part(buf, 0, @header_len), salt, prefix, chunk_size}

      _ ->
        {:error, bad_header()}
    end
  end

  defp split_tag(sealed) when byte_size(sealed) >= @tag_len do
    ct_len = byte_size(sealed) - @tag_len
    <<ciphertext::binary-size(ct_len), tag::binary-size(@tag_len)>> = sealed
    {:ok, ciphertext, tag}
  end

  defp split_tag(_), do: :error

  defp nonce(prefix, index, final?), do: prefix <> <<index::32, if(final?, do: 1, else: 0)>>

  defp parse_legacy(
         <<magic::binary-size(4), salt::binary-size(@salt_len), iv::binary-size(@iv_len),
           tag::binary-size(@tag_len), ciphertext::binary>>
       )
       when magic == @legacy_magic do
    {:ok, magic, salt, iv, tag, ciphertext}
  end

  defp parse_legacy(_), do: {:error, bad_header()}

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
