defmodule EncryptDecryptTool.CLI do
  @moduledoc """
  Console entry point, built as the `edt` escript. Parses args, resolves the
  password/config, and delegates to `Archive`/`Crypto`/`Sync` — no business
  logic lives here.
  """

  alias EncryptDecryptTool.{Archive, Config, Crypto, GoogleDrive, Prompt, Schedule, Sync}

  def main(args) do
    case args do
      ["pack" | rest] -> pack(rest)
      ["unpack" | rest] -> unpack(rest)
      ["encrypt" | rest] -> encrypt(rest)
      ["decrypt" | rest] -> decrypt(rest)
      ["drive-auth" | rest] -> drive_auth(rest)
      ["push" | rest] -> push(rest)
      ["pull" | rest] -> pull(rest)
      ["schedule" | rest] -> schedule(rest)
      ["unschedule" | rest] -> unschedule(rest)
      ["schedules"] -> schedules()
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
    password = password!(opts[:password], "Encryption password: ")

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
    password = password!(opts[:password], "Decryption password: ")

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

    # Re-auth only needs the command name: the client ID/secret saved by the
    # first run are reused unless overridden.
    saved = Config.google_drive_settings()
    client_id = require!(opts[:client_id] || saved.client_id, "--client-id")
    client_secret = require!(opts[:client_secret] || saved.client_secret, "--client-secret")

    case GoogleDrive.authorize_and_save(client_id, client_secret, port: opts[:port]) do
      {:ok, msg} -> ok(msg)
      {:error, reason} -> fail(reason)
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
          if_changed: :boolean,
          git: :string,
          branch: :string,
          drive: :boolean
        ],
        aliases: [d: :dir, f: :folder, p: :password, t: :to]
      )

    dir = opts[:dir] || List.first(positional) || fail("missing DIR argument")
    password = password!(opts[:password], "Encryption password: ", dir)

    sync_opts = [
      folder: opts[:folder],
      file_id: opts[:file_id],
      password: password,
      to: opts[:to],
      subject: opts[:subject],
      if_changed: opts[:if_changed] || false,
      git: opts[:git],
      branch: opts[:branch],
      drive: opts[:drive] || false,
      on_progress: progress("uploaded")
    ]

    case with_progress(fn -> Sync.push(dir, sync_opts) end) do
      {:ok, msg} -> ok(msg)
      {:error, reason} -> fail(reason)
    end
  end

  defp pull(args) do
    {opts, positional, _} =
      OptionParser.parse(args,
        strict: [
          dir: :string,
          file_id: :string,
          name: :string,
          password: :string,
          git: :string,
          branch: :string,
          drive: :boolean
        ],
        aliases: [d: :dir, f: :file_id, n: :name, p: :password]
      )

    dir = opts[:dir] || List.first(positional) || fail("missing DIR argument")
    password = password!(opts[:password], "Decryption password: ", dir)

    sync_opts = [
      file_id: opts[:file_id],
      name: opts[:name],
      password: password,
      git: opts[:git],
      branch: opts[:branch],
      drive: opts[:drive] || false,
      on_progress: progress("downloaded")
    ]

    case with_progress(fn -> Sync.pull(dir, sync_opts) end) do
      {:ok, msg} -> ok(msg)
      {:error, reason} -> fail(reason)
    end
  end

  defp schedule(args) do
    {opts, positional, _} =
      OptionParser.parse(args,
        strict: [dir: :string, every: :string, on_calendar: :string, bin: :string],
        aliases: [d: :dir]
      )

    dir = opts[:dir] || List.first(positional) || fail("missing DIR argument")

    case Schedule.schedule(dir, opts) do
      {:ok, msg} -> ok(msg)
      {:error, reason} -> fail(reason)
    end
  end

  defp unschedule(args) do
    {opts, positional, _} = OptionParser.parse(args, strict: [dir: :string], aliases: [d: :dir])
    dir = opts[:dir] || List.first(positional) || fail("missing DIR argument")

    case Schedule.unschedule(dir) do
      {:ok, msg} -> ok(msg)
      {:error, reason} -> fail(reason)
    end
  end

  defp schedules do
    case Schedule.list() do
      {:ok, output} -> ok(output)
      {:error, reason} -> fail(reason)
    end
  end

  # Transfer progress goes to stderr on one self-overwriting line, cleared
  # again once the command is done, so stdout keeps just the result. Off in
  # non-interactive runs, where it would only litter the journal.
  defp progress(verb) do
    if Config.interactive?() do
      fn bytes -> IO.write(:stderr, "\r#{verb} #{Float.round(bytes / 1_000_000, 1)} MB") end
    end
  end

  defp with_progress(fun) do
    result = fun.()
    if Config.interactive?(), do: IO.write(:stderr, "\r\e[K")
    result
  end

  defp password!(flag_value, prompt_text, dir \\ nil) do
    case Prompt.resolve(flag_value, prompt_text, dir) do
      {:ok, password} -> password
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
    edt — encrypt a file or folder and push it to Google Drive or a git repo (and pull it back)

    Usage:
      edt pack     --dir DIR [--out FILE.zip]
      edt unpack   --zip FILE.zip [--out DIR]
      edt encrypt  FILE [--out FILE.enc] [--password PASS]
      edt decrypt  FILE.enc [--out FILE] [--password PASS]
      edt drive-auth [--client-id ID --client-secret SECRET] [--port PORT]
      edt push  DIR [--folder FOLDER_ID] [--file-id ID] [--password PASS]
                [--to EMAIL] [--subject S] [--if-changed]
      edt pull  DIR [--name NAME | --file-id ID] [--password PASS]
      edt push  DIR --git REMOTE_URL [--branch B] [--password PASS] [--if-changed]
      edt pull  DIR --git REMOTE_URL [--branch B] [--password PASS]
      edt schedule DIR [--every 1h | --on-calendar SPEC] [--bin PATH]
      edt unschedule DIR
      edt schedules

    Typical workflow:
      edt push ~/Documents/big-project   # creates/updates a Drive file
      edt push ~/Documents/big-project   # later pushes update it in place
      edt pull ~/Documents/big-project   # finds it, decrypts, unpacks

    To a private GitHub repo instead (remembered after the first time;
    --drive goes back to Google Drive):
      edt push ~/Documents/big-project --git git@github.com:me/vault.git
      edt push ~/Documents/big-project   # same repo again
      edt pull ~/elsewhere/big-project --git git@github.com:me/vault.git

    Simplest form, once a password is in your config file:
      edt encrypt secret.txt          # -> secret.txt.enc
      edt decrypt secret.txt.enc      # -> secret.txt

    Background pushes (systemd user timer, runs `push --if-changed`):
      edt schedule ~/Documents/big-project --every 30min
      edt schedule ~/Documents/big-project --on-calendar daily

    Password precedence: --password flag > EDT_PASSWORD env var > config file > prompt.

    See README.md for Google Drive setup and the full config schema.
    """)

    System.halt(code)
  end
end
