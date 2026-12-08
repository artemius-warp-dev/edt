defmodule EncryptDecryptTool.MixProject do
  use Mix.Project

  def project do
    [
      app: :encrypt_decrypt_tool,
      version: "0.1.0",
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      escript: escript(),
      releases: releases(),
      preferred_cli_env: [release: :prod, "edt.standalone": :prod]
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

  # `mix escript.build` needs `escript` (i.e. an Erlang/OTP install) on the
  # target machine, which a fresh server won't have. This release bundles
  # ERTS instead, so `MIX_ENV=prod mix release` produces a directory
  # (_build/prod/rel/edt) with everything needed to run `bin/edt` on a
  # target with no Erlang installed at all — copy the whole directory over.
  defp releases do
    [
      edt: [
        include_erts: true,
        include_src: false,
        steps: [:assemble, &wrap_cli_entrypoint/1]
      ]
    ]
  end

  # `mix release` generates bin/edt as a control script (start/stop/eval/
  # remote/...) with no built-in way to pass CLI-style args straight
  # through — it needs `eval "EXPR"` with the Elixir expression as a single
  # string. Rename the generated script and put a thin wrapper in its place
  # that forwards argv into EncryptDecryptTool.CLI.main/1 via `eval`, so
  # `bin/edt push --dir .` keeps working exactly like the escript did.
  #
  # `eval` boots a fresh VM WITHOUT starting any OTP application (not even
  # ours or its deps) — unlike the escript, which auto-starts :app before
  # calling main/1. Without this, :req's own Finch pool (registered under
  # its :req application) never starts and any HTTP call blows up with
  # "unknown registry: Req.Finch". So start the app (and transitively its
  # deps) ourselves before calling main/1.
  defp wrap_cli_entrypoint(release) do
    bin_dir = Path.join(release.path, "bin")
    name = Atom.to_string(release.name)
    generated = Path.join(bin_dir, name)
    runner = Path.join(bin_dir, "#{name}.runner")

    File.rename!(generated, runner)

    File.write!(generated, """
    #!/bin/sh
    set -e
    SELF_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
    # For `edt schedule`; the standalone stub sets it first to point at itself.
    EDT_SELF="${EDT_SELF:-$SELF_DIR/#{name}}"
    export EDT_SELF
    exec "$SELF_DIR/#{name}.runner" eval "Application.ensure_all_started(:encrypt_decrypt_tool); EncryptDecryptTool.CLI.main(System.argv())" "$@"
    """)

    File.chmod!(generated, 0o755)

    release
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
