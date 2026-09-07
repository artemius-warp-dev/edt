defmodule EncryptDecryptTool.Prompt do
  @moduledoc """
  Resolves the encryption passphrase: `--password` flag (warned about —
  visible in shell history/process list) > `EDT_PASSWORD` env var >
  `password:` in a config file > interactive hidden prompt.
  """

  alias EncryptDecryptTool.Config

  @doc "Resolves a password for `project_dir` (its `.edt.exs`, if any) via the precedence above."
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
