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

  @doc """
  Writes string `settings` (a keyword list) into the user config file,
  creating it (mode 0600) if absent. An existing `key: "..."` entry is
  replaced in place and a missing key is appended, so comments and other
  keys survive. The result is re-read to verify it; if that fails the
  original file is restored. Returns `{:ok, path}` or `{:error, reason}`.
  """
  def put_user_settings(settings) do
    p = path()
    original = if File.exists?(p), do: File.read!(p)
    updated = Enum.reduce(settings, original, fn {k, v}, acc -> upsert_entry(acc, k, v) end)

    with :ok <- File.mkdir_p(Path.dirname(p)),
         :ok <- File.write(p, updated),
         :ok <- File.chmod(p, 0o600) do
      written = file()

      if Enum.all?(settings, fn {k, v} -> Map.get(written, k) == v end) do
        {:ok, p}
      else
        if original, do: File.write!(p, original), else: File.rm(p)
        {:error, "could not update #{p} automatically — edit it by hand"}
      end
    else
      {:error, reason} -> {:error, "could not write #{p}: #{:file.format_error(reason)}"}
    end
  end

  defp upsert_entry(nil, key, value), do: "%{\n  #{key}: #{inspect(value)}\n}\n"

  defp upsert_entry(contents, key, value) do
    entry = ~r/(^|[\s,{])#{key}:\s*"(?:[^"\\]|\\.)*"/
    closing_brace = Regex.run(~r/}\s*$/, contents, return: :index)

    cond do
      Regex.match?(entry, contents) ->
        Regex.replace(entry, contents, fn _, lead -> "#{lead}#{key}: #{inspect(value)}" end,
          global: false
        )

      # Append before the map's closing brace, adding a comma after the
      # previous entry unless the map is empty or already ends with one.
      closing_brace ->
        [{pos, _}] = closing_brace
        head = contents |> binary_part(0, pos) |> String.trim_trailing()
        sep = if String.ends_with?(head, ["{", ","]), do: "", else: ","
        "#{head}#{sep}\n  #{key}: #{inspect(value)}\n}\n"

      # Not a shape we recognise — leave it; put_user_settings/1's
      # verification then reports it can't update the file.
      true ->
        contents
    end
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

  @doc """
  `key`'s value from the config files only (project, then user), ignoring
  env vars — what a background service, which doesn't inherit this
  shell's environment, would actually see. `nil` if unset or empty.
  """
  def stored_setting(project_dir, key) do
    case Map.get(merged(project_dir), key) do
      "" -> nil
      value -> value
    end
  end

  @doc """
  `false` when `EDT_NONINTERACTIVE` is set (`1`/`true`), as the scheduled
  service does: nothing may then prompt or wait on a browser.
  """
  def interactive?, do: System.get_env("EDT_NONINTERACTIVE") not in ["1", "true"]

  @doc """
  Absolute path of the `edt` executable that is running, for a service to
  call: `EDT_SELF` (exported by the release/standalone wrappers), else the
  escript's own path. `nil` when neither applies (e.g. under `mix run`).
  """
  def executable_path do
    case System.get_env("EDT_SELF") do
      nil -> escript_path()
      self -> Path.expand(self)
    end
  end

  defp escript_path do
    path = List.to_string(:escript.script_name())
    if File.regular?(path), do: Path.expand(path)
  rescue
    _ -> nil
  end

  @doc """
  Environment a scheduled service needs to behave like this shell: `PATH`
  (an escript needs `escript` on it, which may live in a version manager's
  dir the systemd user manager doesn't know) plus the `EDT_*` locations
  that are set. Secrets such as `EDT_PASSWORD` are deliberately left out.
  """
  def service_environment do
    for name <- ["PATH", "EDT_CONFIG_FILE", "EDT_CACHE_DIR"],
        value = System.get_env(name),
        do: {name, value}
  end

  @doc "Where systemd looks for user units: `$XDG_CONFIG_HOME/systemd/user`."
  def systemd_user_dir do
    base = System.get_env("XDG_CONFIG_HOME") || Path.expand("~/.config")
    Path.join(base, "systemd/user")
  end

  @doc "Where edt keeps scratch data: `EDT_CACHE_DIR`, else `~/.cache/edt`."
  def cache_dir, do: System.get_env("EDT_CACHE_DIR") || Path.expand("~/.cache/edt")

  @doc """
  Git remote URL `push`/`pull` store the encrypted archive in instead of
  Google Drive (e.g. `git@github.com:me/vault.git`), `nil` if unset.
  """
  def git_remote(project_dir \\ nil), do: get(merged(project_dir), :git_remote, "EDT_GIT_REMOTE")

  @doc "Branch of `git_remote/1` to use, `nil` if unset (callers default it)."
  def git_branch(project_dir \\ nil), do: get(merged(project_dir), :git_branch, "EDT_GIT_BRANCH")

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
