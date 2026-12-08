defmodule Mix.Tasks.Edt.Standalone do
  @shortdoc "Builds a single self-extracting ./edt-standalone executable (bundles ERTS)"

  @moduledoc """
  Builds the `edt` release (see `mix release`) and wraps it into a single
  self-extracting shell script, `./edt-standalone`, so deploying to a
  server with no Erlang installed is just:

      scp edt-standalone user@server:~/edt
      ssh user@server '~/edt push --dir .'

  No tar/untar, no hunting for `bin/edt` inside a release directory. On
  first run the script unpacks the bundled release into
  `~/.cache/edt/<content-hash>/` (override with `$EDT_CACHE_DIR`) and execs
  it from there; later runs reuse that cache and skip straight to exec, so
  only the very first invocation pays the extraction cost.

  Runs under `MIX_ENV=prod` automatically (see `preferred_cli_env` in
  mix.exs) — no need to set it yourself.
  """

  use Mix.Task

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("release", ["edt", "--overwrite" | args])

    release_dir = Path.join([Mix.Project.build_path(), "rel", "edt"])
    out_path = Path.join(File.cwd!(), "edt-standalone")

    build_self_extracting(release_dir, out_path)

    Mix.shell().info([:green, "Wrote #{out_path}"])
  end

  defp build_self_extracting(release_dir, out_path) do
    tar_path =
      Path.join(System.tmp_dir!(), "edt-release-#{System.unique_integer([:positive])}.tar.gz")

    {_, 0} =
      System.cmd("tar", [
        "-C",
        Path.dirname(release_dir),
        "-czf",
        tar_path,
        Path.basename(release_dir)
      ])

    payload = File.read!(tar_path)
    File.rm!(tar_path)

    # Cache dir is keyed by content hash so a rebuild (new code, new deps)
    # gets its own cache entry instead of clashing with a stale extraction.
    hash =
      :sha256
      |> :crypto.hash(payload)
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

    stub = """
    #!/bin/sh
    set -e
    CACHE_DIR="${EDT_CACHE_DIR:-$HOME/.cache/edt}/#{hash}"
    if [ ! -x "$CACHE_DIR/edt/bin/edt" ]; then
      mkdir -p "$CACHE_DIR"
      MARKER_LINE=$(grep -a -n '^__EDT_PAYLOAD_BELOW__$' "$0" | head -n 1 | cut -d: -f1)
      tail -n +"$((MARKER_LINE + 1))" "$0" | tar -xz -C "$CACHE_DIR"
    fi
    # The cached copy may be wiped; `edt schedule` should point services at
    # this file, not at the cache.
    EDT_SELF="${EDT_SELF:-$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)/$(basename -- "$0")}"
    export EDT_SELF
    exec "$CACHE_DIR/edt/bin/edt" "$@"
    __EDT_PAYLOAD_BELOW__
    """

    File.write!(out_path, stub <> payload)
    File.chmod!(out_path, 0o755)
  end
end
