defmodule EncryptDecryptTool.GoogleDriveTest do
  # Reads Google Drive config via env vars — not safe to run concurrently
  # with other tests touching the same vars (see ConfigTest).
  use ExUnit.Case, async: false

  alias EncryptDecryptTool.GoogleDrive

  @env_vars ~w(EDT_CONFIG_FILE EDT_GOOGLE_CLIENT_ID EDT_GOOGLE_CLIENT_SECRET EDT_GOOGLE_REFRESH_TOKEN EDT_GOOGLE_DRIVE_FOLDER_ID)

  setup do
    # Point EDT_CONFIG_FILE at a path that doesn't exist so these tests
    # never accidentally pick up a real ~/.config/encrypt_decrypt_tool/config.exs.
    System.put_env("EDT_CONFIG_FILE", Path.join(System.tmp_dir!(), "edt-no-such-config.exs"))

    tmp_file =
      Path.join(System.tmp_dir!(), "edt-drive-upload-test-#{System.unique_integer([:positive])}")

    File.write!(tmp_file, "content")

    on_exit(fn ->
      File.rm(tmp_file)
      Enum.each(@env_vars, &System.delete_env/1)
    end)

    %{tmp_file: tmp_file}
  end

  describe "upload_file/2" do
    test "errors when the source file doesn't exist, before ever checking config or touching the network" do
      # No Google config set at all — if file-existence weren't checked
      # first, this would fail on missing config instead of the (more
      # actionable, checked-first) missing-file error.
      assert {:error, reason} = GoogleDrive.upload_file("/nonexistent/path/x.enc")
      assert reason =~ "not a file"
    end

    test "errors with a clear message when no Google Drive config is set at all", %{
      tmp_file: tmp_file
    } do
      assert {:error, reason} = GoogleDrive.upload_file(tmp_file)
      assert reason =~ "missing Google Drive config"
      assert reason =~ "client_id"
      assert reason =~ "client_secret"
      assert reason =~ "refresh_token"
    end

    test "errors naming only the specific fields that are missing", %{tmp_file: tmp_file} do
      System.put_env("EDT_GOOGLE_CLIENT_ID", "id")
      System.put_env("EDT_GOOGLE_CLIENT_SECRET", "secret")
      # refresh_token intentionally left unset

      assert {:error, reason} = GoogleDrive.upload_file(tmp_file)
      assert reason =~ "refresh_token"
      refute reason =~ "client_id,"
    end
  end

  describe "upload_and_share/2" do
    test "runs the same validation as upload_file/2 before ever touching the network" do
      assert {:error, reason} = GoogleDrive.upload_and_share("/nonexistent/path/x.enc")
      assert reason =~ "not a file"
    end
  end
end
