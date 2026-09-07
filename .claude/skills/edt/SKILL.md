---
name: edt
description: Use when building, using, testing, or extending the encrypt-decrypt-tool (`edt`) Elixir CLI in this repo — packing/encrypting folders, pushing/pulling them to Google Drive, or adding a new command.
---

# edt (encrypt-decrypt-tool)

Elixir escript: pack a folder, encrypt it (AES-256-GCM/PBKDF2), push it to
Google Drive; pull reverses that. See `README.md` for full user docs.

## Build & test

```bash
mix deps.get
mix escript.build        # -> ./edt (needs Erlang/`escript` on the machine that runs it)
mix test
mix format                # run before committing

# Self-contained deploy (no Erlang needed on the target — see README.md):
mix edt.standalone        # -> ./edt-standalone, single self-extracting file (bundles ERTS)
```

`mix.exs` defines the `edt` release with a custom `:steps` hook
(`wrap_cli_entrypoint/1`) that renames the generated `bin/edt` control
script to `bin/edt.runner` and replaces it with a thin wrapper that starts
the app (`Application.ensure_all_started/1` — `eval`-booted releases don't
auto-start applications or their deps, so without this `:req`'s Finch pool
never comes up and any HTTP call dies with "unknown registry: Req.Finch")
and forwards argv into `EncryptDecryptTool.CLI.main/1` via
`bin/edt.runner eval "..." $@` — releases don't support CLI-style argv
passthrough out of the box either. Don't remove that step without another
way to keep `bin/edt <command> <args>` working.

`lib/mix/tasks/edt.standalone.ex` (the `mix edt.standalone` task) builds
that release and concatenates a small POSIX-sh stub in front of a tarball
of it, producing one executable file that self-extracts to
`~/.cache/edt/<content-hash>/` on first run and execs from there after —
so `scp`-ing one file is enough to deploy, no manual tar/untar. Keyed by
content hash so a rebuild doesn't collide with a stale cached extraction.

## Layout (thin CLI, use cases separate from I/O)

- `cli.ex` — **interface adapter only**. Parses args, resolves the password
  via `Prompt`, calls into the modules below, prints the result. No
  orchestration logic belongs here.
- `sync.ex` — **use cases**: `push/2` and `pull/2`, the pack→encrypt→upload
  and download→decrypt→unpack pipelines. Takes plain opts, returns
  `{:ok, message} | {:error, reason}` — no `System.halt`, no console I/O.
- `archive.ex`, `crypto.ex` — **domain logic**, pure-ish: zip/unzip and
  AEAD encrypt/decrypt. No knowledge of Drive, SMTP, or the CLI.
- `google_drive.ex`, `mailer.ex`, `delivery.ex`, `config.ex`, `prompt.ex` —
  **infrastructure**: Drive API calls, SMTP, config-file/env resolution,
  terminal password prompt.

When adding a command: add a `case` branch + arg-parsing in `cli.ex`, put
any multi-step orchestration in `sync.ex` (or a new use-case module) rather
than inline in `cli.ex`, and have it return `{:ok, _} | {:error, _}` for
`cli.ex` to print — keep `System.halt`/`IO.puts` out of `sync.ex`.

## Config precedence (same for every setting)

CLI flag > env var (`EDT_*`) > project file (`.edt.exs` at `--dir` root) >
user file (`~/.config/encrypt_decrypt_tool/config.exs`, or `EDT_CONFIG_FILE`)
> built-in default. All resolution lives in `config.ex` — don't read env
vars or config files anywhere else.

## Known gotchas

- The generated `GoogleApi.Drive` client's own upload call is broken on
  Tesla >= 1.18.2 — `google_drive.ex` hand-builds the multipart request
  instead. Don't "fix" this by switching back to the generated call.
- `.edt.exs` / `.edt-drive.exs` / `local.config.exs` can hold secrets or
  local state — never print their contents, and check `.gitignore` covers
  any new one before it's tracked.
- Live Drive/SMTP calls need real credentials in
  `~/.config/encrypt_decrypt_tool/config.exs` — don't invent test creds;
  ask the user before running a command that pushes to their real Drive
  account or sends real email.
