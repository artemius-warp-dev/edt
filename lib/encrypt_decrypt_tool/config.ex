defmodule EncryptDecryptTool.Config do
  @moduledoc """
  Resolves settings with precedence: environment variable > project config
  file (`.edt.exs` at the root of `--dir`) > user config file
  (`~/.config/encrypt_decrypt_tool/config.exs`, override with
  `EDT_CONFIG_FILE`) > built-in default. CLI flags always win over all of
  these. Both files are plain Elixir scripts evaluating to a map — see
  README for the full schema.
  """

  @default_path Path.expand("~/.config/encrypt_decrypt_tool/config.exs")
  @project_filename ".edt.exs"

  @doc "Path to the user config file currently in effect."
  def path, do: System.get_env("EDT_CONFIG_FILE") || @default_path

  @doc "Loads the user config file, `%{}` if absent or invalid."
  def file, do: load(path())

  @doc "Loads the project config file (`.edt.exs`) at the root of `dir`, `%{}` if absent/invalid/nil."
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

  @doc "SMTP settings for the Swoosh adapter. Missing fields are `nil` — callers must validate."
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

  @doc "Glob patterns excluded from pack/push (see `EncryptDecryptTool.Archive.pack/3`). Default `[]`."
  def exclude_patterns(project_dir \\ nil) do
    case System.get_env("EDT_EXCLUDE") do
      nil ->
        merged(project_dir) |> Map.get(:exclude) |> List.wrap()

      csv ->
        csv |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
    end
  end

  @doc "Default `--to` recipient for `push`'s email, `nil` if unset anywhere."
  def default_to(project_dir \\ nil), do: get(merged(project_dir), :to, "EDT_TO")

  @doc "Default `--subject` for `push`'s email, `nil` if unset anywhere."
  def default_subject(project_dir \\ nil), do: get(merged(project_dir), :subject, "EDT_SUBJECT")

  @doc "Default password for `EncryptDecryptTool.Prompt.resolve/3`, `nil` if unset anywhere."
  def default_password(project_dir \\ nil),
    do: get(merged(project_dir), :password, "EDT_PASSWORD")

  @doc "Google Drive OAuth settings + destination folder. Missing fields are `nil`."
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
