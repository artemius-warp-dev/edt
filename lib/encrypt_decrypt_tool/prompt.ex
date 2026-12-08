defmodule EncryptDecryptTool.Prompt do
  @moduledoc """
  Resolves the encryption passphrase: `--password` flag (warned about —
  visible in shell history/process list) > `EDT_PASSWORD` env var >
  `password:` in a config file > interactive hidden prompt. In
  non-interactive mode (`Config.interactive?/0`) there's no prompt: no
  configured password is an error rather than a read from a stdin that
  isn't there.
  """

  alias EncryptDecryptTool.Config

  @doc """
  Resolves a password for `project_dir` (its `.edt.exs`, if any) via the
  precedence above. Returns `{:ok, password}` or `{:error, reason}`.
  """
  def resolve(flag_value, prompt_text \\ "Password: ", project_dir \\ nil)

  def resolve(flag_value, _prompt_text, _project_dir) when is_binary(flag_value) do
    IO.warn("--password on the command line is visible in shell history and process listings")
    {:ok, flag_value}
  end

  def resolve(nil, prompt_text, project_dir) do
    cond do
      password = Config.default_password(project_dir) ->
        {:ok, password}

      Config.interactive?() ->
        read_hidden(prompt_text)

      true ->
        {:error,
         "no password configured and running non-interactively — set `password:` in " <>
           "the folder's .edt.exs or the user config file"}
    end
  end

  defp read_hidden(prompt_text) do
    IO.write(prompt_text)

    case terminal() do
      {:ok, tty} ->
        try do
          IO.gets("") |> normalize()
        after
          stty(tty, "echo")
          IO.write("\n")
        end

      :error ->
        # Not an interactive tty (piped input, unsupported platform, etc.) —
        # fall back to a visible read rather than failing outright.
        IO.gets("") |> normalize()
    end
  end

  # Turns off echo on the terminal this VM reads from. A child process
  # can't just use stdin or /dev/tty: Erlang spawns it in a new session with
  # a pipe for stdin, so stty is pointed at the VM's own fd 0 device instead.
  defp terminal do
    with {:ok, "/dev/" <> _ = tty} <- File.read_link("/proc/#{System.pid()}/fd/0"),
         {_, 0} <- stty(tty, "-echo") do
      {:ok, tty}
    else
      _ -> :error
    end
  end

  defp stty(tty, mode), do: System.cmd("stty", ["-F", tty, mode], stderr_to_stdout: true)

  # EOF (e.g. stdin is /dev/null) must not silently become an empty password.
  defp normalize(:eof), do: {:error, "no password given (stdin closed)"}
  defp normalize(line) when is_binary(line), do: {:ok, String.trim_trailing(line, "\n")}
end
