defmodule EncryptDecryptTool.MixProject do
  use Mix.Project

  def project do
    [
      app: :encrypt_decrypt_tool,
      version: "0.1.0",
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      escript: escript()
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger, :crypto],
      mod: {EncryptDecryptTool.Application, []}
    ]
  end

  defp escript do
    [
      main_module: EncryptDecryptTool.CLI,
      name: "edt"
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:swoosh, "~> 1.16"},
      {:gen_smtp, "~> 1.2"},
      # Official generated Drive API client. Not on hex under a version we
      # want to pin to yet, so sourced straight from the (untagged) upstream
      # monorepo and pinned to a specific commit for reproducibility.
      {:google_api_drive,
       git: "https://github.com/googleapis/elixir-google-api",
       ref: "4794a5dc80eba6b572949cc0d4d27f02db9097a2",
       sparse: "clients/drive"},
      # Only for the OAuth2 token-endpoint calls in GoogleDrive (code
      # exchange + refresh) and the Drive file-upload request itself — see
      # the moduledoc in GoogleDrive for why the upload bypasses the
      # generated client's own multipart builder.
      {:req, "~> 0.5"},
      # Used directly (not just transitively via req/swoosh) to build the
      # Drive multipart-upload request body in GoogleDrive.
      {:jason, "~> 1.4"}
    ]
  end
end
