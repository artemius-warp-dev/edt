# encrypt-decrypt-tool (`edt`)

[![CI](https://github.com/artemius-warp-dev/edt/actions/workflows/ci.yml/badge.svg)](https://github.com/artemius-warp-dev/edt/actions/workflows/ci.yml)

A console tool for a git-like workflow without a git host: `push` encrypts a
folder and uploads it to your own Google Drive; `pull` downloads, decrypts,
and unpacks it back. Just your Drive account and a password only you know.

Built on Erlang/Elixir built-ins (`:zip`, `:crypto` — AES-256-GCM +
PBKDF2-HMAC-SHA256), [Swoosh](https://hexdocs.pm/swoosh)/[gen_smtp](https://hexdocs.pm/gen_smtp)
for an optional "email me a download link" step, and the generated
[`GoogleApi.Drive`](https://github.com/googleapis/elixir-google-api) client.

## Build

```bash
mix deps.get
mix escript.build     # produces ./edt
```

The escript is a single file, but it still shells out to `escript` at
runtime (`#!/usr/bin/env escript`), which only exists if Erlang/OTP is
installed — fine for local dev, but a fresh server usually doesn't have it
and `./edt` fails with `escript: No such file or directory`.

### Deploying to a server with no Erlang installed

```bash
mix deps.get
mix edt.standalone     # produces ./edt-standalone (bundles ERTS)
```

That's a single self-extracting file — no tar/untar, no hunting for
`bin/edt` inside a release directory:

```bash
scp edt-standalone you@server:~/edt
ssh you@server '~/edt push --dir .'
```

The first run unpacks the bundled release into `~/.cache/edt/` (override
with `$EDT_CACHE_DIR`); later runs reuse that and skip straight to exec.

Under the hood this builds the same release as `MIX_ENV=prod mix release`
(output at `_build/prod/rel/edt/`, a directory with `bin/edt`, the app, and
a bundled ERTS) and wraps it into one file. Either way, it must be built
for the same OS/architecture as the target (e.g. build on a Linux x86_64
box to deploy to a Linux x86_64 server); it isn't a cross-compiler.

## Commands

```
edt pack     --dir DIR [--out FILE.zip]
edt unpack   --zip FILE.zip [--out DIR]
edt encrypt  FILE [--out FILE.enc] [--password PASS]
edt decrypt  FILE.enc [--out FILE] [--password PASS]
edt drive-auth [--client-id ID --client-secret SECRET] [--port PORT]
edt push  --dir DIR [--folder FOLDER_ID] [--file-id ID] [--password PASS]
          [--to EMAIL] [--subject S] [--keep]
edt pull  --dir DIR [--name NAME | --file-id ID] [--password PASS] [--keep]
```

`drive-auth` is one-time setup (below). Day-to-day loop:

```bash
cd ~/Documents/some-project
edt push --dir .    # first time: zips, encrypts, uploads
edt push --dir .    # later pushes update that same Drive file in place
edt pull --dir .    # downloads, decrypts, unpacks back over the folder
```

`push`/`pull` remember which Drive file belongs to a directory in an
auto-managed `.edt-drive.exs` inside it (like `.git/` remembering a remote).
A different/fresh directory has none yet, so bootstrap it with `--file-id`
(from a share link or what `push` printed) or `--name` (what `push` named
it, usually `<dir-basename>.zip.enc`).

Pass `--to EMAIL` on `push` to also share the file and email that link —
useful for handing someone a copy past Gmail's ~25MB attachment cap.

## Setting up Google Drive access

One-time, per person (not per project).

1. **Google Cloud Console** ([console.cloud.google.com](https://console.cloud.google.com/)):
   create a project, enable the **Google Drive API**, configure the **OAuth
   consent screen** (User type: External, fill required fields, add
   yourself as a test user, then **Publish app** so tokens don't expire
   weekly — see step 3), then
   **Credentials → Create Credentials → OAuth client ID**, type **Desktop
   app**. Copy the Client ID and Client Secret it shows you.

2. **Authorize `edt`**:

   ```bash
   ./edt drive-auth --client-id YOUR_CLIENT_ID --client-secret YOUR_CLIENT_SECRET
   ```

   Opens the consent page in your browser (or prints the URL to open by
   hand), waits for you to approve (scope is `drive.file` — only files this
   app creates), then saves `google_client_id`, `google_client_secret` and
   `google_refresh_token` into `~/.config/encrypt_decrypt_tool/config.exs`
   (created with mode 0600; other keys and comments are kept). Optionally
   add `google_drive_folder_id: "..."` there for a destination folder.

   Over SSH: tunnel the port (`--port PORT` + `ssh -L PORT:localhost:PORT`),
   or run `drive-auth` locally once and copy the config file over.

3. **Re-authorizing is automatic.** If Google rejects the saved token
   (`invalid_grant` — revoked, or expired), `push`/`pull` run the same
   browser flow, save the new token, and carry on; `push` checks this
   before packing, so you don't wait through zip+encrypt first. To redo it
   by hand, `edt drive-auth` with no flags reuses the saved client ID/secret.

   While the consent screen is in **Testing** status, Google expires the
   refresh token after 7 days. To stop that, go to
   [Google Auth Platform → Audience](https://console.cloud.google.com/auth/audience)
   and click **Publish app** (unverified is fine for personal use; you
   click through an "unverified app" warning once), then run `drive-auth`
   once more — tokens issued while in Testing keep their 7-day expiry.
   A published app's token lasts until revoked or unused for 6 months.

   Env vars (`EDT_GOOGLE_CLIENT_ID`/`EDT_GOOGLE_CLIENT_SECRET`/
   `EDT_GOOGLE_REFRESH_TOKEN`/`EDT_GOOGLE_DRIVE_FOLDER_ID`) still override
   the file, but then a re-auth can't take effect — `edt` tells you to
   remove the stale variable.

   Verify: `edt push --dir /some/small/dir --password test123`, then check
   `drive.google.com` for the new file.

## Password handling

Precedence: `--password` flag (warned, visible in shell history) >
`EDT_PASSWORD` env var > `password:` in a config file > hidden interactive
prompt.

AES-256-GCM with a PBKDF2-HMAC-SHA256 key (600,000 iterations, OWASP's 2023
floor). CPU-hard, not memory-hard — Argon2id would be the upgrade if that
ever matters, at the cost of a NIF dependency.

Files are sealed in 4 MiB chunks (`EDT2` format, see `crypto.ex`), streamed
from and to disk, so there's no size limit and memory use stays flat. Older
single-shot `EDT1` files still decrypt, but an older `edt` binary can't
decrypt `EDT2`, so upgrade every machine you `pull` on.

## Config

Every setting (`smtp_*`, `kdf_iterations`, `exclude`, `to`, `subject`,
`google_*`) resolves as: **env var > project config file > user config file
> built-in default**. CLI flags always win.

- **Project file** — `.edt.exs` at the root of `--dir` (only `pack`/
  `push`/`pull` read it; `encrypt`/`decrypt` take a plain file, not a dir).
- **User file** — `~/.config/encrypt_decrypt_tool/config.exs` (override
  path with `EDT_CONFIG_FILE`). The only file `encrypt`/`decrypt` consult.

Both are a plain Elixir file evaluating to a map:

```elixir
%{
  smtp_host: "smtp.gmail.com",
  smtp_port: 587,
  smtp_user: "me@gmail.com",
  smtp_pass: "app-specific-password",
  from_email: "me@gmail.com",
  kdf_iterations: 600_000,
  password: "a default encryption/decryption password",
  exclude: ["deps", "_build", ".git", ".edt-drive.exs"],
  to: "me@example.com",
  subject: "nightly backup",
  google_client_id: "...",
  google_client_secret: "...",
  google_refresh_token: "...",
  google_drive_folder_id: "..."
}
```

Every key is optional. **Both files can hold secrets** — `chmod 600` them,
and if they live inside a git repo, gitignore them.

## Excluding files from pack/push

No default exclude list — set one before running `push` on a real project,
or it zips everything under `--dir`, `deps`/`_build`/`.git` included.
Patterns are globs relative to `--dir`:

- No `/` (e.g. `"deps"`) — matches that basename at any depth.
- Contains `/`, no `**/` prefix (e.g. `"priv/checkpoints"`) — anchored to
  `--dir` exactly; use `"**/priv/checkpoints"` to match at any depth instead.
- `*`, `**`, `?`, `[...]` wildcards supported. Matching a directory excludes
  everything under it.

## Notes and limits

- Whole file loaded into memory for one multipart request — fine for
  multi-hundred-MB archives; no chunked/resumable upload for multi-GB ones.
- `push --to` shares the file as "anyone with the link" — deliberate, since
  the file is opaque ciphertext and the password is the real access control.
- Scope requested is `drive.file` (files this app creates only), not the
  whole Drive.
