defmodule EncryptDecryptTool.CLI do
  @moduledoc """
  Console entry point, built as the `edt` escript. Parses args, resolves the
  password/config, and delegates to `Archive`/`Crypto`/`Sync` — no business
  logic lives here.
  """

  alias EncryptDecryptTool.{Archive, Config, Crypto, GoogleDrive, Prompt, Sync}

  def main(args) do
    case args do
      ["pack" | rest] -> pack(rest)
      ["unpack" | rest] -> unpack(rest)
      ["encrypt" | rest] -> encrypt(rest)
      ["decrypt" | rest] -> decrypt(rest)
      ["drive-auth" | rest] -> drive_auth(rest)
      ["push" | rest] -> push(rest)
      ["pull" | rest] -> pull(rest)
      ["help"] -> usage()
      [] -> usage()
      _ -> usage(1)
    end
  end

  defp pack(args) do
    {opts, _, _} =
      OptionParser.parse(args, strict: [dir: :string, out: :string], aliases: [d: :dir, o: :out])

    dir = require!(opts[:dir], "--dir")
    out = opts[:out] || Sync.default_zip_name(dir)

    case Archive.pack(dir, out, Config.exclude_patterns(dir)) do
      {:ok, path} -> ok("packed #{dir} -> #{path}")
      {:error, reason} -> fail(reason)
    end
  end

  defp unpack(args) do
    {opts, _, _} =
      OptionParser.parse(args, strict: [zip: :string, out: :string], aliases: [z: :zip, o: :out])

    zip = require!(opts[:zip], "--zip")
    out = opts[:out] || Path.rootname(zip)

    case Archive.unpack(zip, out) do
      {:ok, files} -> ok("unpacked #{length(files)} file(s) -> #{out}/")
      {:error, reason} -> fail(reason)
    end
  end

  defp encrypt(args) do
    {opts, positional, _} =
      OptionParser.parse(args,
        strict: [in: :string, out: :string, password: :string],
        aliases: [i: :in, o: :out, p: :password]
      )

    in_path = opts[:in] || List.first(positional) || fail("missing FILE argument")
    out = opts[:out] || in_path <> ".enc"
    password = Prompt.resolve(opts[:password], "Encryption password: ")

    case Crypto.encrypt_file(in_path, out, password, Config.kdf_iterations()) do
      :ok -> ok("encrypted #{in_path} -> #{out}")
      {:error, reason} -> fail(reason)
    end
  end

  defp decrypt(args) do
    {opts, positional, _} =
      OptionParser.parse(args,
        strict: [in: :string, out: :string, password: :string],
        aliases: [i: :in, o: :out, p: :password]
      )

    in_path = opts[:in] || List.first(positional) || fail("missing FILE argument")
    out = opts[:out] || Path.rootname(in_path)
    password = Prompt.resolve(opts[:password], "Decryption password: ")

    case Crypto.decrypt_file(in_path, out, password, Config.kdf_iterations()) do
      :ok -> ok("decrypted #{in_path} -> #{out}")
      {:error, reason} -> fail(reason)
    end
  end

  defp drive_auth(args) do
    {opts, _, _} =
      OptionParser.parse(args,
        strict: [client_id: :string, client_secret: :string, port: :integer]
      )

    client_id = require!(opts[:client_id], "--client-id")
    client_secret = require!(opts[:client_secret], "--client-secret")

    case GoogleDrive.authorize(client_id, client_secret, opts[:port]) do
      {:ok, refresh_token} ->
        ok("""
        Authorized — this refresh token doesn't expire until you revoke it. Save it:

          google_client_id: #{inspect(client_id)},
          google_client_secret: #{inspect(client_secret)},
          google_refresh_token: #{inspect(refresh_token)}

        in a config file (see README), or export:
          export EDT_GOOGLE_CLIENT_ID=#{client_id}
          export EDT_GOOGLE_CLIENT_SECRET=#{client_secret}
          export EDT_GOOGLE_REFRESH_TOKEN=#{refresh_token}\
        """)

      {:error, reason} ->
        fail(reason)
    end
  end

  defp push(args) do
    {opts, positional, _} =
      OptionParser.parse(args,
        strict: [
          dir: :string,
          folder: :string,
          file_id: :string,
          password: :string,
          to: :string,
          subject: :string,
          keep: :boolean
        ],
        aliases: [d: :dir, f: :folder, p: :password, t: :to]
      )

    dir = opts[:dir] || List.first(positional) || fail("missing DIR argument")
    password = Prompt.resolve(opts[:password], "Encryption password: ", dir)

    sync_opts = [
      folder: opts[:folder],
      file_id: opts[:file_id],
      password: password,
      to: opts[:to],
      subject: opts[:subject],
      keep: opts[:keep] || false
    ]

    case Sync.push(dir, sync_opts) do
      {:ok, msg} -> ok(msg)
      {:error, reason} -> fail(reason)
    end
  end

  defp pull(args) do
    {opts, positional, _} =
      OptionParser.parse(args,
        strict: [dir: :string, file_id: :string, name: :string, password: :string, keep: :boolean],
        aliases: [d: :dir, f: :file_id, n: :name, p: :password]
      )

    dir = opts[:dir] || List.first(positional) || fail("missing DIR argument")
    password = Prompt.resolve(opts[:password], "Decryption password: ", dir)

    sync_opts = [
      file_id: opts[:file_id],
      name: opts[:name],
      password: password,
      keep: opts[:keep] || false
    ]

    case Sync.pull(dir, sync_opts) do
      {:ok, msg} -> ok(msg)
      {:error, reason} -> fail(reason)
    end
  end

  defp require!(nil, flag), do: fail("missing required flag #{flag}")
  defp require!(value, _flag), do: value

  defp ok(msg) do
    IO.puts(msg)
    :ok
  end

  defp fail(reason) do
    IO.puts(:stderr, "error: #{reason}")
    System.halt(1)
  end

  defp usage(code \\ 0) do
    IO.puts("""
    edt — encrypt a file or folder and push it to Google Drive (and pull it back)

    Usage:
      edt pack     --dir DIR [--out FILE.zip]
      edt unpack   --zip FILE.zip [--out DIR]
      edt encrypt  FILE [--out FILE.enc] [--password PASS]
      edt decrypt  FILE.enc [--out FILE] [--password PASS]
      edt drive-auth --client-id ID --client-secret SECRET [--port PORT]
      edt push  DIR [--folder FOLDER_ID] [--file-id ID] [--password PASS]
                [--to EMAIL] [--subject S] [--keep]
      edt pull  DIR [--name NAME | --file-id ID] [--password PASS] [--keep]

    Typical workflow:
      edt push ~/Documents/big-project   # creates/updates a Drive file
      edt push ~/Documents/big-project   # later pushes update it in place
      edt pull ~/Documents/big-project   # finds it, decrypts, unpacks

    Simplest form, once a password is in your config file:
      edt encrypt secret.txt          # -> secret.txt.enc
      edt decrypt secret.txt.enc      # -> secret.txt

    Password precedence: --password flag > EDT_PASSWORD env var > config file > prompt.

    See README.md for Google Drive setup and the full config schema.
    """)

    System.halt(code)
  end
end
