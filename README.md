# encrypt-decrypt-tool (`edt`)

[![CI](https://github.com/artemius-warp-dev/edt/actions/workflows/ci.yml/badge.svg)](https://github.com/artemius-warp-dev/edt/actions/workflows/ci.yml)

A console tool for a git-like workflow without a git host: `push` encrypts a
folder and uploads it to your own Google Drive; `pull` downloads, decrypts,
and unpacks it back. Just your Drive account and a password only you know.

Built on Erlang/Elixir built-ins (`:zlib`, `:zip`, `:crypto` — AES-256-GCM +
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
          [--to EMAIL] [--subject S] [--if-changed]
edt pull  --dir DIR [--name NAME | --file-id ID] [--password PASS]
edt push  --dir DIR --git REMOTE_URL [--branch B] [--password PASS] [--if-changed]
edt pull  --dir DIR --git REMOTE_URL [--branch B] [--password PASS]
edt schedule   --dir DIR [--every 1h | --on-calendar SPEC] [--bin PATH]
edt unschedule --dir DIR
edt schedules
```

`drive-auth` is one-time setup (below). Day-to-day loop:

```bash
cd ~/Documents/some-project
edt push --dir .    # first time: packs, encrypts, uploads
edt push --dir .    # later pushes update that same Drive file in place
edt pull --dir .    # downloads, decrypts, unpacks back over the folder
```

`push`/`pull` remember which Drive file belongs to a directory in an
auto-managed `.edt-drive.exs` inside it (like `.git/` remembering a remote).
A different/fresh directory has none yet, so bootstrap it with `--file-id`
(from a share link or what `push` printed) or `--name` (what `push` named
it, usually `<dir-basename>.tar.gz.enc`; a bare `--name proj` also finds
an older `proj.zip.enc`).

`push` and `pull` stream: the folder is packed (tar + gzip), encrypted and
uploaded in one pass, and `pull` decrypts and unpacks while downloading.
No archive is written to local disk, and memory stays around 20 MB
whatever the folder size. Details:

- `push` uses Drive's resumable upload. A dropped connection or a 5xx is
  retried from where Drive left off. If the push fails or is interrupted,
  the upload is never finalized, so the existing Drive file is unchanged.
- `pull` writes each file to `NAME.edt-partial` and renames it into place
  only once it's complete. A wrong password fails on the first chunk,
  before anything is written. A download cut off midway (or tampered
  with) fails too, but can leave the files before that point restored.
- Archives pushed before streaming existed (`.zip.enc`) still `pull`, but
  are spooled to a temp file first, because zip keeps its index at the end.
  The next `push` replaces the file with a `.tar.gz.enc` (same Drive file,
  renamed). The local `pack`/`unpack` commands still produce/read zip.

Pass `--to EMAIL` on `push` to also share the file and email that link —
useful for handing someone a copy past Gmail's ~25MB attachment cap.

## Pushing to a private GitHub repo (or any git remote)

Instead of Google Drive, `push`/`pull` can store the encrypted archive in a
git repository. They use your system `git` and the credentials it already
has (SSH key, `gh auth setup-git`, a credential helper). No Google setup
is needed.

```bash
# one-time: create an empty private repo, e.g. `gh repo create vault --private`
edt push ~/code/my-project --git git@github.com:me/vault.git
edt push ~/code/my-project                 # remote remembered in .edt-drive.exs
edt pull ~/elsewhere/my-project --git git@github.com:me/vault.git
```

- **What lands on GitHub:** files named `edt-part-00000`, `edt-part-00001`,
  ... holding the same AES-256-GCM ciphertext a Drive push uploads, split
  into 48 MiB parts (GitHub warns at 50 MB and rejects files over 100 MB).
  File names, contents and directory layout are inside the ciphertext.
  GitHub can see the repo/branch name, the total size, and when you push.
- **One snapshot, no history:** every push is a single parentless commit,
  force-pushed over the branch. Ciphertext doesn't delta-compress, so
  keeping old versions would grow the repo by the full archive size on
  every push. For versions, use separate branches or repos.
- **Several projects in one repo:** give each a branch, e.g.
  `--branch my-project`. The default is `main`. A remembered remote also
  remembers its branch.
- **Choosing the backend:** `--git URL` > `EDT_GIT_REMOTE` > `git_remote`
  in a config file > the remote remembered from the last git push/pull of
  that directory. If none is set, Drive is used. `--drive` forces Drive for
  a directory that has a remembered git remote. `--to`, `--folder` and
  `--file-id` are Drive-only.
- **Disk use:** the plaintext never touches disk. The ciphertext goes
  through a temporary bare repo under `~/.cache/edt` (or `$EDT_CACHE_DIR`),
  deleted after each push/pull. It needs free space about the size of the
  archive. Memory stays at about one part.
- **Background pushes** (`edt schedule`) to a git remote need only the
  password in a config file. They also need git auth that works without a
  prompt: an SSH key without a passphrase (a GitHub deploy key with write
  access is a good fit) or a stored credential helper. A key held only in
  your desktop's ssh-agent isn't visible to the systemd user service.

### Post-quantum note

The archive is encrypted with a symmetric key derived from your password
(AES-256-GCM, PBKDF2-HMAC-SHA256). There's no public-key step for a
quantum computer to break. Grover's algorithm only halves AES-256's
strength, to about 128 bits. Data stored on GitHub is long-lived and
copied into forks, caches and backups, so in practice its security comes
down to the **password**. Use a long random one and keep `kdf_iterations`
at 600,000 or higher.

## Background pushes (systemd)

`edt schedule` sets up a systemd **user** timer that pushes a folder
periodically. No root is needed.

```bash
edt schedule --dir ~/Documents/some-project                  # every hour (default)
edt schedule --dir ~/Documents/some-project --every 30min
edt schedule --dir ~/Documents/some-project --on-calendar "*-*-* 03:00"
edt schedules                                               # list them
edt unschedule --dir ~/Documents/some-project
```

It writes `edt-push-<dir>-<hash>.service` and `.timer` into
`~/.config/systemd/user/` and enables the timer. Re-running `schedule`
for the same folder replaces its schedule. The output shows the
`journalctl`/`systemctl` commands for logs, the next run time, and
running it immediately.

How it behaves:

- The service runs `edt push --dir DIR --if-changed`. If nothing in the
  folder changed since the last successful push (same paths, sizes, mtimes
  and modes), it exits at once without touching the network. A plain
  `edt push` always uploads.
- `--every` counts from the end of the previous run, so a slow push
  doesn't eat into the gap. systemd never starts a run while the previous
  one is still going. `--on-calendar` runs missed while the machine was off
  happen at the next boot.
- The service sets `EDT_NONINTERACTIVE=1`. With it, `edt` never prompts:
  a missing password or expired Google authorization fails into the
  journal, with a message to run `edt drive-auth` by hand.
  (You can set `EDT_NONINTERACTIVE=1` yourself for cron/CI too.)
- A service doesn't inherit your shell's environment. So `schedule`
  refuses unless `password` and the `google_*` settings are in a config
  **file** (the folder's `.edt.exs` or the user config; `chmod 600` it),
  not only in `EDT_*` env vars. Other per-folder settings (`exclude`, `to`,
  `subject`, `google_drive_folder_id`) are read from those files the same
  way.
- User timers only run while you're logged in. On a server, or to keep
  them running after logout/reboot, run `sudo loginctl enable-linger $USER`
  (`schedule` reminds you when it's off).
- The unit calls the same `edt` binary you ran `schedule` with: the
  escript, `edt-standalone`, or a release's `bin/edt` (pass `--bin` to
  override). If you move or rebuild it elsewhere, run `schedule` again.
  For an escript, your current `PATH` is saved into the unit so
  `escript` is found.
- No systemd? `schedule` prints an equivalent crontab line instead.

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
   before packing, so the upload doesn't die after a long pack+encrypt. To redo it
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

Files are sealed in 4 MiB chunks (`EDT2` format, see `crypto.ex`), produced
and consumed incrementally, so there's no size limit and memory use stays
flat. Older
single-shot `EDT1` files still decrypt. An older `edt` binary can't
decrypt `EDT2` or unpack a streamed `.tar.gz.enc` push, so upgrade every
machine you `pull` on.

## Config

Every setting (`smtp_*`, `kdf_iterations`, `exclude`, `to`, `subject`,
`google_*`, `git_remote`, `git_branch`) resolves as: **env var > project config file > user config file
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
  google_drive_folder_id: "...",
  git_remote: "git@github.com:me/vault.git",   # push/pull to git instead of Drive
  git_branch: "my-project"                     # default "main"
}
```

Every key is optional. **Both files can hold secrets** — `chmod 600` them,
and if they live inside a git repo, gitignore them.

## Excluding files from pack/push

No default exclude list — set one before running `push` on a real project,
or it packs everything under `--dir`, `deps`/`_build`/`.git` included.
Patterns are globs relative to `--dir`:

- No `/` (e.g. `"deps"`) — matches that basename at any depth.
- Contains `/`, no `**/` prefix (e.g. `"priv/checkpoints"`) — anchored to
  `--dir` exactly; use `"**/priv/checkpoints"` to match at any depth instead.
- `*`, `**`, `?`, `[...]` wildcards supported. Matching a directory excludes
  everything under it.

## Notes and limits

- Only regular files are packed (symlinked files are followed and stored
  as files); empty directories aren't kept. File modes and mtimes are.
- `push --to` shares the file as "anyone with the link" — deliberate, since
  the file is opaque ciphertext and the password is the real access control.
- Scope requested is `drive.file` (files this app creates only), not the
  whole Drive.
