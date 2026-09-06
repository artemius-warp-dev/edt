defmodule EncryptDecryptTool.Prompt do
  @moduledoc """
  Resolves the encryption passphrase with precedence: `--password` flag
  (least safe — visible in shell history/process list, warned about) >
  `EDT_PASSWORD` env var > `password:` in a config file > interactive
  hidden prompt. See `EncryptDecryptTool.Config.default_password/1` for the
  config-file/env-var lookup.
  """

  alias EncryptDecryptTool.Config

  @doc """
  Resolves a password from a CLI flag, an env var, a config file, then
  finally a hidden prompt. `project_dir` is the `--dir` in effect, if any,
  so a `.edt.exs` there can set a project-specific default password.
  """
  def resolve(flag_value, prompt_text \\ "Password: ", project_dir \\ nil)

  def resolve(flag_value, _prompt_text, _project_dir) when is_binary(flag_value) do
    IO.warn("--password on the command line is visible in shell history and process listings")
    flag_value
  end

  def resolve(nil, prompt_text, project_dir) do
    Config.default_password(project_dir) || read_hidden(prompt_text)
  end

  defp read_hidden(prompt_text) do
    IO.write(prompt_text)

    case System.cmd("stty", ["-echo"], stderr_to_stdout: true) do
      {_, 0} ->
        try do
          IO.gets("") |> normalize()
        after
          System.cmd("stty", ["echo"])
          IO.write("\n")
        end

      _ ->
        # Not an interactive tty (piped input, unsupported platform, etc.) —
        # fall back to a visible read rather than failing outright.
        IO.gets("") |> normalize()
    end
  end

  defp normalize(:eof), do: ""
  defp normalize(line) when is_binary(line), do: String.trim_trailing(line, "\n")
end
