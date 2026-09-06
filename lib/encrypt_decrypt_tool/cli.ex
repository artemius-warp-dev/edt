defmodule EncryptDecryptTool.CLI do
  @moduledoc """
  Console entry point. Built as the `edt` escript (`mix escript.build`), or
  run directly via `mix run -e 'EncryptDecryptTool.CLI.main(["pack", ...])'`.
  """

  alias EncryptDecryptTool.{Archive, Config, Crypto, Delivery, GoogleDrive, Prompt}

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

  # ── pack: folder -> zip ──────────────────────────────────────────────────

  defp pack(args) do
    {opts, _, _} =
      OptionParser.parse(args, strict: [dir: :string, out: :string], aliases: [d: :dir, o: :out])

    dir = require!(opts[:dir], "--dir")
    out = opts[:out] || default_zip_name(dir)

    case Archive.pack(dir, out, Config.exclude_patterns(dir)) do
      {:ok, path} -> ok("packed #{dir} -> #{path}")
      {:error, reason} -> fail(reason)
    end
  end

  # ── unpack: zip -> folder ────────────────────────────────────────────────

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

  # ── encrypt: any file -> .enc ────────────────────────────────────────────

  defp encrypt(args) do
    {opts, positional, _} =
      OptionParser.parse(args,
        strict: [in: :string, out: :string, password: :string],
        aliases: [i: :in, o: :out, p: :password]
      )

    in_path =
      opts[:in] || List.first(positional) ||
        fail("missing FILE argument — usage: `edt encrypt FILE` or `edt encrypt --in FILE`")
    out = opts[:out] || in_path <> ".enc"
    password = Prompt.resolve(opts[:password], "Encryption password: ")

    case Crypto.encrypt_file(in_path, out, password, Config.kdf_iterations()) do
      :ok -> ok("encrypted #{in_path} -> #{out}")
      {:error, reason} -> fail(reason)
    end
  end

  # ── decrypt: .enc -> plaintext file ──────────────────────────────────────

  defp decrypt(args) do
    {opts, positional, _} =
      OptionParser.parse(args,
        strict: [in: :string, out: :string, password: :string],
        aliases: [i: :in, o: :out, p: :password]
      )

    in_path =
      opts[:in] || List.first(positional) ||
        fail("missing FILE argument — usage: `edt decrypt FILE` or `edt decrypt --in FILE`")
    out = opts[:out] || Path.rootname(in_path)
    password = Prompt.resolve(opts[:password], "Decryption password: ")

    case Crypto.decrypt_file(in_path, out, password, Config.kdf_iterations()) do
      :ok -> ok("decrypted #{in_path} -> #{out}")
      {:error, reason} -> fail(reason)
    end
  end

  # ── drive-auth: one-time OAuth2 setup ────────────────────────────────────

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

  # ── push: dir -> zip -> encrypt -> Google Drive (+ optional email link) ──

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

    dir =
      opts[:dir] || List.first(positional) ||
        fail("missing DIR argument — usage: `edt push DIR` or `edt push --dir DIR`")
    password = Prompt.resolve(opts[:password], "Encryption password: ", dir)
    keep? = opts[:keep] || false
    to = opts[:to] || Config.default_to(dir)

    zip_path = Path.join(System.tmp_dir!(), "edt-#{rand_suffix()}.zip")
    enc_path = zip_path <> ".enc"
    name = default_zip_name(dir) <> ".enc"

    drive_opts = [
      folder_id: opts[:folder],
      project_dir: dir,
      file_id: opts[:file_id],
      name: name
    ]

    result =
      with {:ok, ^zip_path} <- Archive.pack(dir, zip_path, Config.exclude_patterns(dir)),
           :ok <- Crypto.encrypt_file(zip_path, enc_path, password, Config.kdf_iterations(dir)) do
        push_to_drive(enc_path, dir, name, drive_opts, to, opts[:subject])
      end

    cleanup([zip_path, enc_path], keep?)

    case result do
      {:ok, msg} -> ok(msg)
      {:error, reason} -> fail(inspect(reason))
    end
  end

  defp push_to_drive(enc_path, dir, name, drive_opts, nil, _subject) do
    case GoogleDrive.upload_file(enc_path, drive_opts) do
      {:ok, _file_id} ->
        {:ok,
         "packed, encrypted and pushed #{dir} -> Google Drive as #{inspect(name)}. " <>
           "Pull it elsewhere with: edt pull DIR --name #{name}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp push_to_drive(enc_path, dir, name, drive_opts, to, subject) do
    subject = subject || Config.default_subject(dir)

    with {:ok, %{link: link}} <- GoogleDrive.upload_and_share(enc_path, drive_opts),
         :ok <- Delivery.send_link(link, to, subject: subject, project_dir: dir) do
      {:ok,
       "packed, encrypted, pushed #{dir} -> Google Drive as #{inspect(name)}, and mailed " <>
         "the link to #{to}. Pull it elsewhere with: edt pull DIR --name #{name}"}
    end
  end

  # ── pull: Google Drive -> decrypt -> unpack (one shot) ───────────────────

  defp pull(args) do
    {opts, positional, _} =
      OptionParser.parse(args,
        strict: [dir: :string, file_id: :string, name: :string, password: :string, keep: :boolean],
        aliases: [d: :dir, f: :file_id, n: :name, p: :password]
      )

    dir =
      opts[:dir] || List.first(positional) ||
        fail("missing DIR argument — usage: `edt pull DIR` or `edt pull --dir DIR`")
    file_id = resolve_pull_file_id(opts, dir)
    password = Prompt.resolve(opts[:password], "Decryption password: ", dir)
    keep? = opts[:keep] || false

    enc_path = Path.join(System.tmp_dir!(), "edt-#{rand_suffix()}.enc")
    zip_path = Path.rootname(enc_path)

    result =
      with {:ok, ^enc_path} <- GoogleDrive.download_file(file_id, out: enc_path),
           :ok <- Crypto.decrypt_file(enc_path, zip_path, password, Config.kdf_iterations(dir)),
           {:ok, files} <- Archive.unpack(zip_path, dir) do
        {:ok, "pulled, decrypted and unpacked -> #{dir}/ (#{length(files)} file(s))"}
      end

    cleanup([enc_path, zip_path], keep?)

    case result do
      {:ok, msg} -> ok(msg)
      {:error, reason} -> fail(inspect(reason))
    end
  end

  # ── helpers ───────────────────────────────────────────────────────────────

  defp cleanup(_paths, true), do: :ok
  defp cleanup(paths, false), do: Enum.each(paths, &File.rm/1)

  defp rand_suffix, do: :crypto.strong_rand_bytes(6) |> Base.url_encode64(padding: false)

  defp default_zip_name(dir), do: Path.basename(Path.expand(dir)) <> ".zip"

  defp require!(nil, flag) do
    fail("missing required flag #{flag}")
  end

  defp require!(value, _flag), do: value

  defp missing_file_id(dir) do
    fail(
      "no Google Drive file linked to #{dir} yet. Either run `edt push #{dir}` first, " <>
        "or if the file already exists on Drive (pushed from elsewhere), point at it by " <>
        "name: --name #{default_zip_name(dir)}.enc (or whatever `push` printed there)"
    )
  end

  defp resolve_pull_file_id(opts, dir) do
    cond do
      opts[:file_id] -> opts[:file_id]
      id = GoogleDrive.remembered_file_id(dir) -> id
      opts[:name] -> find_by_name(opts[:name], dir)
      true -> missing_file_id(dir)
    end
  end

  defp find_by_name(name, dir) do
    case GoogleDrive.find_file_by_name(normalize_drive_name(name), project_dir: dir) do
      {:ok, file_id} -> file_id
      {:error, reason} -> fail(reason)
    end
  end

  defp normalize_drive_name(name) do
    if String.ends_with?(name, ".zip.enc"), do: name, else: name <> ".zip.enc"
  end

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

    'push' = pack + encrypt + upload to Google Drive, in one step (cleans up temp files
                unless --keep). Names the Drive file after DIR (e.g. pushing
                ~/Documents/big-project creates/updates "big-project.zip.enc" — pull can
                find it by that name later) and remembers which Drive file belongs to DIR
                in an auto-managed .edt-drive.exs written there (like git remembers a
                remote): the first push creates the file; every later push for that same
                DIR updates that same file's content (and name) in place instead of
                creating a new one. Pass --to (or set `to:` in .edt.exs) to also make the
                file link-shareable and email that link — for handing someone a copy
                without Gmail's ~25MB attachment cap getting in the way; omit it to just
                push silently.
    'pull' = the reverse: downloads a Drive file, decrypts, and unpacks it into DIR in
                one step (cleans up the intermediate .enc/.zip unless --keep). Finds the
                file three ways, in order: --file-id if given; else DIR's own
                .edt-drive.exs if it has one (i.e. you already pushed from DIR, or copied
                that file over); else --name (case-sensitive, exactly what `push` named
                it — ".zip.enc" is appended automatically if you leave it off, so
                --name big-project and --name big-project.zip.enc both work). --name is
                the one to reach for when pulling into a *different* directory than the
                one that was pushed, since a fresh DIR has no .edt-drive.exs yet and a
                Drive file ID isn't something you'd otherwise have on hand.
    'drive-auth' = one-time setup 'push'/'pull' both need: opens a browser URL and
                listens on 127.0.0.1 for Google's OAuth redirect (--port to pin one,
                e.g. for an SSH tunnel), so it needs a browser that can reach that
                machine. See README for the full Google Cloud Console walkthrough.

    Typical same-directory workflow, no Drive file IDs to track by hand:
      edt push ~/Documents/big-project   # creates/updates "big-project.zip.enc" on Drive
      # ...edit files...
      edt push ~/Documents/big-project   # updates that same Drive file in place
      edt pull ~/Documents/big-project   # finds it via .edt-drive.exs, decrypts, unpacks
    Pulling into a *different*, fresh directory — no .edt-drive.exs there yet, so name
    the Drive file instead of needing its ID:
      edt pull ~/Documents/big-project-restored --name big-project
    (a real Drive file ID still works too, e.g. from a share link: --file-id 1AbC...xyz)

    Simplest form — no flags at all once a password is in your config file (see below):
      edt encrypt secret.txt          # -> secret.txt.enc
      edt decrypt secret.txt.enc      # -> secret.txt
    `encrypt`/`decrypt` also still accept --in FILE, and `push`/`pull` --dir DIR, instead
    of the plain argument shown above.

    Password precedence: --password flag > EDT_PASSWORD env var > `password:` in a
    config file > hidden interactive prompt.

    --to/--subject/--folder can be omitted if set in a config file (see below); --dir is
    always required since it's what determines the project config file to look for.

    Config, in precedence order (env var > project file > user file > built-in default):
      - env vars: EDT_SMTP_HOST/PORT/USER/PASS, EDT_FROM_EMAIL, EDT_EXCLUDE, EDT_TO,
        EDT_SUBJECT, EDT_KDF_ITERATIONS, EDT_PASSWORD, EDT_GOOGLE_CLIENT_ID,
        EDT_GOOGLE_CLIENT_SECRET, EDT_GOOGLE_REFRESH_TOKEN, EDT_GOOGLE_DRIVE_FOLDER_ID
      - project file: `.edt.exs` at the root of --dir (pack/push/pull only) — put this
        in your project's .gitignore, it can hold secrets just like the user file below
      - user file: ~/.config/encrypt_decrypt_tool/config.exs (override path with
        EDT_CONFIG_FILE) — this is the one `encrypt`/`decrypt` consult too, since they
        take a plain FILE argument instead of --dir
    Both files are a plain Elixir script evaluating to a map, e.g.:
      %{smtp_host: ..., smtp_user: ..., smtp_pass: ..., from_email: ..., to: ...,
        subject: ..., exclude: [...], kdf_iterations: 600_000, password: ...,
        google_client_id: ..., google_client_secret: ..., google_refresh_token: ...,
        google_drive_folder_id: ...}
    A `password:` in a config file is a convenience/security trade-off, same as
    `smtp_pass` above: anyone who can read the file can read the password.
    `chmod 600` it, and never commit it if it lives inside a git repo.
    See README.md and EncryptDecryptTool.Config for the full schema and exclude-pattern syntax.
    """)

    System.halt(code)
  end
end
