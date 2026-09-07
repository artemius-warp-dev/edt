defmodule EncryptDecryptTool.ConfigTest do
  # Manipulates process-global env vars (EDT_CONFIG_FILE etc.) — not safe to
  # run concurrently with other tests that touch the same vars.
  use ExUnit.Case, async: false

  alias EncryptDecryptTool.Config

  @env_vars ~w(EDT_CONFIG_FILE EDT_EXCLUDE EDT_TO EDT_SUBJECT EDT_KDF_ITERATIONS
               EDT_GOOGLE_CLIENT_ID EDT_GOOGLE_CLIENT_SECRET EDT_GOOGLE_REFRESH_TOKEN
               EDT_GOOGLE_DRIVE_FOLDER_ID EDT_PASSWORD)

  setup do
    root = tmp_path()

    on_exit(fn ->
      File.rm_rf!(root)
      Enum.each(@env_vars, &System.delete_env/1)
    end)

    %{root: root}
  end

  test "falls back to the user config file when no project file exists", %{root: root} do
    user_config = Path.join(root, "user.exs")
    File.write!(user_config, ~s(%{smtp_host: "user-host", exclude: ["deps"]}))
    System.put_env("EDT_CONFIG_FILE", user_config)

    project_dir = Path.join(root, "project-without-edt-exs")
    File.mkdir_p!(project_dir)

    assert Config.smtp_settings(project_dir).relay == "user-host"
    assert Config.exclude_patterns(project_dir) == ["deps"]
  end

  test "project config file overrides the user config file key-by-key", %{root: root} do
    user_config = Path.join(root, "user.exs")

    File.write!(
      user_config,
      ~s(%{smtp_host: "user-host", smtp_user: "user@example.com"})
    )

    System.put_env("EDT_CONFIG_FILE", user_config)

    project_dir = Path.join(root, "project")
    File.mkdir_p!(project_dir)
    File.write!(Path.join(project_dir, ".edt.exs"), ~s(%{smtp_host: "project-host"}))

    settings = Config.smtp_settings(project_dir)
    assert settings.relay == "project-host"
    assert settings.username == "user@example.com"
  end

  test "env var overrides both config files", %{root: root} do
    user_config = Path.join(root, "user.exs")
    File.write!(user_config, ~s(%{exclude: ["from-user"]}))
    System.put_env("EDT_CONFIG_FILE", user_config)

    project_dir = Path.join(root, "project")
    File.mkdir_p!(project_dir)
    File.write!(Path.join(project_dir, ".edt.exs"), ~s(%{exclude: ["from-project"]}))

    System.put_env("EDT_EXCLUDE", "from-env")

    assert Config.exclude_patterns(project_dir) == ["from-env"]
  end

  test "default_to/default_subject read from the project file", %{root: root} do
    project_dir = Path.join(root, "project")
    File.mkdir_p!(project_dir)

    File.write!(
      Path.join(project_dir, ".edt.exs"),
      ~s(%{to: "me@example.com", subject: "hi"})
    )

    assert Config.default_to(project_dir) == "me@example.com"
    assert Config.default_subject(project_dir) == "hi"
  end

  test "no project dir and no config files gives all nils / empty exclude", %{root: root} do
    # Point EDT_CONFIG_FILE at a path that doesn't exist so this doesn't
    # accidentally read the real ~/.config/encrypt_decrypt_tool/config.exs.
    System.put_env("EDT_CONFIG_FILE", Path.join(root, "does-not-exist.exs"))

    assert Config.default_to() == nil
    assert Config.default_subject() == nil
    assert Config.exclude_patterns() == []
  end

  test "google_drive_settings/1 reads project file, user file, and env vars with the usual precedence",
       %{root: root} do
    user_config = Path.join(root, "user.exs")

    File.write!(
      user_config,
      ~s(%{google_client_id: "user-id", google_drive_folder_id: "user-folder"})
    )

    System.put_env("EDT_CONFIG_FILE", user_config)

    project_dir = Path.join(root, "project")
    File.mkdir_p!(project_dir)

    File.write!(
      Path.join(project_dir, ".edt.exs"),
      ~s(%{google_client_id: "project-id", google_client_secret: "project-secret"})
    )

    System.put_env("EDT_GOOGLE_REFRESH_TOKEN", "env-refresh-token")

    settings = Config.google_drive_settings(project_dir)
    assert settings.client_id == "project-id"
    assert settings.client_secret == "project-secret"
    assert settings.refresh_token == "env-refresh-token"
    assert settings.folder_id == "user-folder"
  end

  test "google_drive_settings/1 is all nils with no config anywhere", %{root: root} do
    System.put_env("EDT_CONFIG_FILE", Path.join(root, "does-not-exist.exs"))

    assert Config.google_drive_settings() == %{
             client_id: nil,
             client_secret: nil,
             refresh_token: nil,
             folder_id: nil
           }
  end

  test "default_password/1 falls back from project file to user file, and env var wins over both",
       %{root: root} do
    user_config = Path.join(root, "user.exs")
    File.write!(user_config, ~s(%{password: "user-password"}))
    System.put_env("EDT_CONFIG_FILE", user_config)

    project_dir = Path.join(root, "project-without-password")
    File.mkdir_p!(project_dir)
    assert Config.default_password(project_dir) == "user-password"

    project_with_password = Path.join(root, "project-with-password")
    File.mkdir_p!(project_with_password)
    File.write!(Path.join(project_with_password, ".edt.exs"), ~s(%{password: "project-password"}))
    assert Config.default_password(project_with_password) == "project-password"

    System.put_env("EDT_PASSWORD", "env-password")
    assert Config.default_password(project_with_password) == "env-password"
  end

  test "default_password/1 is nil with no config anywhere", %{root: root} do
    System.put_env("EDT_CONFIG_FILE", Path.join(root, "does-not-exist.exs"))
    assert Config.default_password() == nil
  end

  defp tmp_path do
    path = Path.join(System.tmp_dir!(), "edt-config-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(path)
    path
  end
end
