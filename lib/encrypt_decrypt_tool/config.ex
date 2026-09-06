defmodule EncryptDecryptTool.Config do
  @moduledoc """
  Resolves settings with precedence: environment variable > project config
  file > user config file > built-in default. CLI flags (handled in
  `EncryptDecryptTool.CLI`) always win over all of these.

  Both config files are plain Elixir files evaluating to a map — not `.exs`
  app-config files, just scripts that return a map — so they work
  identically whether the tool runs via `mix run`, `iex -S mix`, or the
  built `edt` escript. Same shape for both:

      %{
        smtp_host: "smtp.gmail.com",
        smtp_port: 587,
        smtp_user: "me@gmail.com",
        smtp_pass: "app-specific-password",
        from_email: "me@gmail.com",
        kdf_iterations: 600_000,
        password: "a default encryption password, see default_password/1",
        exclude: ["deps", "_build", ".git", "**/priv/checkpoints"],
        to: "recipient@example.com",
        subject: "default subject",
        google_client_id: "...apps.googleusercontent.com",
        google_client_secret: "...",
        google_refresh_token: "...",
        google_drive_folder_id: "..."
      }

  User config file: `~/.config/encrypt_decrypt_tool/config.exs`, override
  the path with `EDT_CONFIG_FILE`.

  Project config file: `.edt.exs` at the root of the directory passed via
  `--dir` (only `pack`/`push`/`pull` have a directory to look in — commands
  that take a plain FILE argument instead don't consult a project file).
  Values there win over the user config file, so a project can override
  SMTP creds, the exclude list, or supply a default `to`/`subject` —
  anything not set falls back to the user config file, then the built-in
  default.

  Both files can hold secrets (`smtp_pass` especially) just like any
  plaintext credentials file — `chmod 600` them, and if `.edt.exs` lives
  inside a git repo, add it to that repo's `.gitignore`.
  """

  @default_path Path.expand("~/.config/encrypt_decrypt_tool/config.exs")
  @project_filename ".edt.exs"

  @doc "Path to the user config file currently in effect."
  def path, do: System.get_env("EDT_CONFIG_FILE") || @default_path

  @doc "Loads and evaluates the user config file, returning `%{}` if absent or invalid."
  def file, do: load(path())

  @doc """
  Loads and evaluates the project config file (`.edt.exs`) at the root of
  `dir`, returning `%{}` if `dir` is `nil` or the file is absent/invalid.
  """
  def project_file(nil), do: %{}
  def project_file(dir), do: dir |> Path.join(@project_filename) |> load()

  defp load(p) do
    if File.exists?(p) do
      case Code.eval_file(p) do
        {%{} = map, _bindings} -> map
        _ -> %{}
      end
    else
      %{}
    end
  rescue
    error ->
      IO.warn("could not read config file #{p}: #{Exception.message(error)}")
      %{}
  end

  # Project file wins over user file; env vars (handled by each getter) win over both.
  defp merged(project_dir), do: Map.merge(file(), project_file(project_dir))

  @doc """
  SMTP settings as a keyword list ready to merge into the Swoosh SMTP adapter
  config. Missing required fields are left `nil` — callers must validate
  before sending. `project_dir` is the `--dir` in effect, if any.
  """
  def smtp_settings(project_dir \\ nil) do
    f = merged(project_dir)

    %{
      relay: get(f, :smtp_host, "EDT_SMTP_HOST"),
      port: get_int(f, :smtp_port, "EDT_SMTP_PORT", 587),
      username: get(f, :smtp_user, "EDT_SMTP_USER"),
      password: get(f, :smtp_pass, "EDT_SMTP_PASS"),
      from: get(f, :from_email, "EDT_FROM_EMAIL")
    }
  end

  @doc "PBKDF2 iteration count for key derivation (default: 600,000, OWASP's 2023 floor for PBKDF2-HMAC-SHA256)."
  def kdf_iterations(project_dir \\ nil) do
    f = merged(project_dir)
    Map.get(f, :kdf_iterations) || env_int("EDT_KDF_ITERATIONS") || 600_000
  end

  @doc """
  Glob patterns excluded from every `pack`/`push`, see `EncryptDecryptTool.Archive.pack/3`
  for matching rules. `EDT_EXCLUDE` (comma-separated) overrides the merged config entirely
  rather than merging with it, consistent with every other setting here. Default: `[]`.
  """
  def exclude_patterns(project_dir \\ nil) do
    case System.get_env("EDT_EXCLUDE") do
      nil ->
        merged(project_dir) |> Map.get(:exclude) |> List.wrap()

      csv ->
        csv |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
    end
  end

  @doc """
  Default `--to` recipient for `push` (to also email the Drive link) when
  the flag is omitted. `nil` if unset anywhere, in which case `push` just
  uploads without emailing anyone.
  """
  def default_to(project_dir \\ nil), do: get(merged(project_dir), :to, "EDT_TO")

  @doc "Default `--subject` for `push`'s email when the flag is omitted. `nil` if unset anywhere."
  def default_subject(project_dir \\ nil), do: get(merged(project_dir), :subject, "EDT_SUBJECT")

  @doc """
  Default encryption/decryption password for `EncryptDecryptTool.Prompt.resolve/3`
  when neither the `--password` flag nor `EDT_PASSWORD` is set. `nil` if
  unset anywhere, in which case `Prompt` falls back to an interactive
  hidden prompt.

  Storing a password in a config file is the same trade-off as `smtp_pass`
  above: anyone who can read the file can read the password — `chmod 600`
  it, and never commit it if `.edt.exs` lives in a git repo.
  """
  def default_password(project_dir \\ nil), do: get(merged(project_dir), :password, "EDT_PASSWORD")

  @doc """
  Google Drive OAuth settings + destination folder, as a map. Missing fields
  are left `nil` — `EncryptDecryptTool.GoogleDrive` validates before use.
  `client_id`/`client_secret` come from a one-time Google Cloud Console
  OAuth client; `refresh_token` comes from running `edt drive-auth` once;
  `folder_id` is the destination Drive folder (omit for Drive's root).
  """
  def google_drive_settings(project_dir \\ nil) do
    f = merged(project_dir)

    %{
      client_id: get(f, :google_client_id, "EDT_GOOGLE_CLIENT_ID"),
      client_secret: get(f, :google_client_secret, "EDT_GOOGLE_CLIENT_SECRET"),
      refresh_token: get(f, :google_refresh_token, "EDT_GOOGLE_REFRESH_TOKEN"),
      folder_id: get(f, :google_drive_folder_id, "EDT_GOOGLE_DRIVE_FOLDER_ID")
    }
  end

  defp get(f, key, env_name), do: System.get_env(env_name) || Map.get(f, key)

  defp get_int(f, key, env_name, default) do
    env_int(env_name) || Map.get(f, key) || default
  end

  defp env_int(name) do
    case System.get_env(name) do
      nil -> nil
      v -> String.to_integer(v)
    end
  end
end
