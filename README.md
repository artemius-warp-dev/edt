# encrypt-decrypt-tool (`edt`)

A small Elixir console tool for a git-like workflow without a git host:
`push` encrypts a folder and uploads it straight to your own Google Drive;
`pull` downloads, decrypts, and unpacks it back. No GitHub/GitLab, no public
repo — just your own Drive account, and a password only you know.

Built entirely on Erlang/Elixir built-ins for the archive and crypto pieces
(`:zip`, `:crypto` — AES-256-GCM + PBKDF2-HMAC-SHA256, no external crypto
dependency), [Swoosh](https://hexdocs.pm/swoosh) + [gen_smtp](https://hexdocs.pm/gen_smtp)
for the optional "email me a download link" step, and the official generated
[`GoogleApi.Drive`](https://github.com/googleapis/elixir-google-api) client
(a `:git` dependency — see [Setting up Google Drive access](#setting-up-google-drive-access)
below for what that means) for talking to Google Drive directly.

## Build

```bash
mix deps.get
mix escript.build     # produces ./edt
```

## Commands

```
edt pack     --dir DIR [--out FILE.zip]
edt unpack   --zip FILE.zip [--out DIR]
edt encrypt  FILE [--out FILE.enc] [--password PASS]
edt decrypt  FILE.enc [--out FILE] [--password PASS]
edt drive-auth --client-id ID --client-secret SECRET [--port PORT]
edt push  --dir DIR [--folder FOLDER_ID] [--file-id ID] [--password PASS]
          [--to EMAIL] [--subject S] [--keep]
edt pull  --dir DIR [--file-id ID] [--password PASS] [--keep]
```

`drive-auth` is one-time setup — see
[Setting up Google Drive access](#setting-up-google-drive-access). Everything
else is the day-to-day loop:

```bash
cd ~/Documents/some-project
edt push --dir .    # first time: zips, encrypts, uploads — creates a Drive file
# ...edit files...
edt push --dir .    # updates that same Drive file's content in place
edt pull --dir .    # downloads, decrypts, unpacks it back over the folder
```

`push`/`pull` remember which Drive file belongs to a directory in an
auto-managed `.edt-drive.exs` written *inside* that directory (the same idea
as `.git/` remembering a remote) — see
[How push/pull remember which Drive file is "yours"](#how-pushpull-remember-which-drive-file-is-yours).
That's what lets `pull` find the right file with just `--dir`, no ID to type
or track by hand.

Pass `--to EMAIL` (or set `to:` in `.edt.exs`) on `push` to also make the
uploaded file link-shareable and email that link — useful for handing
someone else a copy without Gmail's ~25MB attachment cap getting in the way.
Omit it to just push silently.

`--to`/`--subject`/`--folder`/`--password` can all be omitted if set in a
config file — see [Config](#config) below. `--dir` is still always required,
since it's what determines which project's `.edt.exs` to look for.

`encrypt`/`decrypt` take the file as a plain argument (`--in FILE` still
works too) — with a `password:` in your config file (see
[Password handling](#password-handling)), the whole thing collapses to:

```bash
edt encrypt secret.txt        # -> secret.txt.enc
edt decrypt secret.txt.enc    # -> secret.txt
```

## Setting up Google Drive access

This is one-time setup, done once per person (not per project). It has two
parts: creating an OAuth client in Google's console (a few clicks, no code),
then running `edt drive-auth` once to turn that into credentials `edt` can
use on its own from then on.

### Part 1 — create an OAuth client in Google Cloud Console

1. Go to **[console.cloud.google.com](https://console.cloud.google.com/)**
   and sign in with the Google account whose Drive you want `edt` to use.

2. **Create a project** (top-left project dropdown → "New Project"). Any
   name works, e.g. "edt-personal". You can reuse an existing project if you
   already have one.

3. **Enable the Drive API**: in the left sidebar (or the search bar at the
   top), go to **APIs & Services → Library**, search for **"Google Drive
   API"**, open it, and click **Enable**.

4. **Configure the OAuth consent screen**: **APIs & Services → OAuth consent
   screen**.
   - User type: **External** (this is fine even for purely personal use —
     "External" just means "not restricted to a Google Workspace
     organization", it doesn't mean public).
   - Fill in the required fields: app name (e.g. "edt"), your email as the
     user support email, and again as the developer contact email. Nothing
     else here matters for personal use.
   - Save through the remaining steps (Scopes, Test users) with defaults —
     you'll add yourself as a test user next.
   - On the **Audience** (or **Test users**) section, click **Add users**
     and add your own Google account's email. This is the account you'll
     actually authorize `edt` with — it must be in this list.
   - Leave **Publishing status** as **Testing**. You do not need to publish
     this app or submit it for Google's review — that's only required for
     apps used by people outside this test-user list, or ones requesting
     sensitive scopes at scale. Personal use with yourself as a test user
     works indefinitely.

5. **Create the OAuth client ID**: **APIs & Services → Credentials → Create
   Credentials → OAuth client ID**.
   - Application type: **Desktop app**.
   - Name: anything, e.g. "edt CLI".
   - Click **Create**. Google shows you a **Client ID** (ends in
     `.apps.googleusercontent.com`) and a **Client Secret** — copy both
     somewhere safe for a moment (you'll hand them to `drive-auth` next).
     You can always come back to **Credentials** later to see the Client ID
     again, but the secret is only shown in full once at creation — if you
     lose it, you'd need to reset it from the credential's own page.

That's the entire console side — no billing account needed, no code, and
nothing here is visible to anyone but you and Google.

### Part 2 — authorize `edt` with those credentials

```bash
./edt drive-auth --client-id YOUR_CLIENT_ID --client-secret YOUR_CLIENT_SECRET
```

What happens, step by step:

1. `edt` starts a one-shot web server on `127.0.0.1` (a random free port,
   unless you pass `--port PORT` to pin one) and prints a long
   `accounts.google.com/...` URL.
2. **Open that URL in a browser on the same machine** `edt` is running on
   (see the SSH note below if that's not possible).
3. Sign in with the Google account you added as a test user in Part 1 above
   (if you're signed into several Google accounts in that browser, make
   sure you pick the right one — a mismatch here is what causes the
   `Error 403: access_denied ... currently being tested` message).
4. Google shows a consent screen ("edt wants to access your Google
   Drive... this app hasn't been verified") — this warning is expected and
   safe to click past for an app you created yourself: **Continue** (or
   "Advanced → Go to edt (unsafe)" depending on Chrome's wording), then
   **Continue**/**Allow** on the actual permission screen. The permission
   requested is `drive.file` — access only to files this app itself
   creates, not your whole Drive.
5. Your browser redirects to `http://127.0.0.1:PORT/...`, which `edt` itself
   is listening on — the terminal immediately prints a **refresh token**.
   The browser tab just shows a plain "Authorized, you can close this tab"
   message; there's nothing else to do there.

**Running over SSH on a headless box?** Step 2 needs a browser that can
reach that `127.0.0.1` port, so either:
- forward the port through your SSH connection: pick a fixed one with
  `--port`, tunnel it (`ssh -L 8721:localhost:8721 your-host`), then run
  `edt drive-auth --client-id ... --client-secret ... --port 8721` on the
  remote end and open the URL in your **local** browser; or
- just run `drive-auth` once from your own laptop (which does have a
  browser) and copy the resulting refresh token over to the server — it
  isn't tied to the machine it was generated on.

### Part 3 — save what it printed

`drive-auth` prints all three values you need going forward. Put them in
your user config file so you never have to pass them again:

```elixir
# ~/.config/encrypt_decrypt_tool/config.exs
%{
  google_client_id: "1234567890-abc.apps.googleusercontent.com",
  google_client_secret: "your-client-secret",
  google_refresh_token: "the-token-drive-auth-printed",
  google_drive_folder_id: "optional-destination-folder-id"   # omit to use Drive's root
}
```

(Environment variables work too — `EDT_GOOGLE_CLIENT_ID`,
`EDT_GOOGLE_CLIENT_SECRET`, `EDT_GOOGLE_REFRESH_TOKEN`,
`EDT_GOOGLE_DRIVE_FOLDER_ID` — but the config file means you don't need them
exported in every shell.)

The refresh token doesn't expire on its own — it's valid until you revoke it
(Google Account → Security → Third-party access) or leave it completely
unused for 6 months. You only need to run `drive-auth` again if that
happens, or if you ever want to change the requested scopes.

**Verify it worked** before trusting anything important to it:

```bash
mkdir -p /tmp/edt-smoke-test && echo "hello" > /tmp/edt-smoke-test/hi.txt
edt push --dir /tmp/edt-smoke-test --password test123
# should print: packed, encrypted and pushed ... -> Google Drive file <some ID>
```

Check `drive.google.com` — you should see a new file there. If it fails
instead, the most common causes are: the OAuth client type isn't "Desktop
app" (a "TVs and Limited Input devices" or "Web application" client will be
rejected), the Google account you authorized with isn't in the consent
screen's test-user list, or the Drive API isn't enabled on the project —
each of those failure modes prints a distinct error message rather than a
generic one.

## How push/pull remember which Drive file is "yours"

`push` writes an auto-managed `.edt-drive.exs` inside `--dir` the first time
it uploads from there, recording the Drive file ID it created. Every later
`push` for that same directory reads that file back and **updates that same
Drive file's content in place** instead of creating a new one each time —
confirmed by running it twice and checking the printed file ID doesn't
change. `pull` reads the same `.edt-drive.exs` to find the file without ever
needing to be told the ID again.

```bash
edt push --dir .   # first time: creates the Drive file, writes .edt-drive.exs
# ...edit files...
edt push --dir .   # updates that same Drive file in place — same file ID
edt pull --dir .   # finds it via .edt-drive.exs, decrypts, unpacks over the folder
```

A *different*, fresh directory (another machine, a first-time clone) has no
`.edt-drive.exs` yet, so it needs the file ID once to bootstrap — either
pass `--file-id` (the ID `push` printed, or the id segment in a Drive share
link: `drive.google.com/file/d/THIS_PART/view`), or copy `.edt-drive.exs`
itself over from a machine that already has it:

```bash
edt pull --dir ~/Documents/project-clone --file-id 1AbC...xyz
```

`--file-id` also works on `push` itself, as an override — point at a
specific existing file (e.g. one a teammate already created and shared with
you) instead of creating your own; it gets remembered in `.edt-drive.exs`
from then on, same as usual.

`.edt-drive.exs` only holds a Drive file ID — not a secret, but still local,
machine-specific state, not something to commit if the directory happens to
be a git repo (add it to `.gitignore`, same as `.edt.exs` below).

This is push/pull, not real version control: `pull` overwrites `--dir` with
whatever's on Drive, and `push` overwrites Drive with whatever's local —
there's no merge, no diff, no conflict detection if two machines both
changed things since the last sync (last push wins). Drive does keep its own
revision history on the file itself, so a bad overwrite is recoverable from
Drive's UI (right-click the file → **Manage versions**), just not from
`edt` itself.

## Password handling

Precedence: `--password` flag > `EDT_PASSWORD` env var > `password:` in a
config file > hidden interactive prompt. The flag is supported for
scripting but prints a warning — it's visible in shell history and to
anyone who can list processes on the box. Prefer the interactive prompt,
`EDT_PASSWORD` piped in from a secrets manager, or a config file.

Putting `password:` in your user config file
(`~/.config/encrypt_decrypt_tool/config.exs`) is what makes `edt encrypt
FILE`/`edt decrypt FILE`/`edt push`/`edt pull` work with no prompt at all —
the same trade-off as any other secret in a plaintext config file (see
[Config](#config)): fine for a personal machine's own backup password, not
something to do on a shared box. `chmod 600` the file, same as always. A
project-level `.edt.exs` can also set its own `password:` that overrides the
user file's, for `push`/`pull` (which have a `--dir` to look for one in) —
not for `encrypt`/`decrypt`, which only ever consult the user file, since
they have no `--dir`.

Encryption is AES-256-GCM with a key derived via PBKDF2-HMAC-SHA256
(600,000 iterations by default — OWASP's 2023 floor for that combination).
This is CPU-hard but not memory-hard; if this ever needs to resist
dedicated GPU/ASIC cracking attempts, swapping in Argon2id would be the
upgrade (would add a NIF dependency, e.g. `argon2_elixir`, which is why it's
not the default here).

## Config

Every setting (`smtp_*`, `kdf_iterations`, `exclude`, `to`, `subject`,
`google_*`) is resolved with the same precedence:

**environment variable > project config file > user config file > built-in default**

CLI flags always win over all of these; they're not listed above because
they're per-invocation, not persisted config.

### Environment variables

```bash
export EDT_SMTP_HOST=smtp.gmail.com
export EDT_SMTP_PORT=587          # optional, defaults to 587
export EDT_SMTP_USER=me@gmail.com
export EDT_SMTP_PASS=app-specific-password
export EDT_FROM_EMAIL=me@gmail.com
export EDT_EXCLUDE="deps,_build,**/priv/checkpoints"   # comma-separated
export EDT_TO=me@example.com
export EDT_SUBJECT="default subject"
export EDT_KDF_ITERATIONS=600000
export EDT_PASSWORD=your-default-encryption-password
export EDT_GOOGLE_CLIENT_ID=1234567890-abc.apps.googleusercontent.com
export EDT_GOOGLE_CLIENT_SECRET=your-client-secret
export EDT_GOOGLE_REFRESH_TOKEN=the-token-drive-auth-printed
export EDT_GOOGLE_DRIVE_FOLDER_ID=optional-destination-folder-id
```

### Project config file — `.edt.exs`

A plain Elixir file evaluating to a map, placed at the root of the
directory you pass as `--dir`. `pack`/`push`/`pull` look for it there
automatically — this is what lets you run `edt push --dir .` from inside a
project without retyping `--to`/`--exclude` every time. Only commands with a
`--dir` consult it; `encrypt`/`decrypt` (which take a plain FILE argument
instead) don't — those only ever read the **user** config file below.

```elixir
%{
  smtp_host: "smtp.gmail.com",
  smtp_port: 587,
  smtp_user: "me@gmail.com",
  smtp_pass: "app-specific-password",
  from_email: "me@gmail.com",
  kdf_iterations: 600_000,
  password: "a default encryption/decryption password for this project",
  exclude: ["deps", "_build", ".git", ".edt-drive.exs", "**/priv/checkpoints"],
  to: "me@example.com",
  subject: "nightly backup",
  google_client_id: "1234567890-abc.apps.googleusercontent.com",
  google_client_secret: "your-client-secret",
  google_refresh_token: "the-token-drive-auth-printed",
  google_drive_folder_id: "optional-destination-folder-id"
}
```

Every key is optional — set only what this project needs; anything unset
falls through to the user config file, then the built-in default.

**This file can hold secrets** (`smtp_pass`, `password`,
`google_client_secret`, `google_refresh_token` especially) just like the
user config file below — if `--dir` is a git repo, add `.edt.exs` (and
`.edt-drive.exs`) to its `.gitignore` before committing anything. `chmod
600` it too.

### User config file — `~/.config/encrypt_decrypt_tool/config.exs`

Same shape as the project file above, but global — applies to every
invocation regardless of `--dir`, and is the fallback when a project file
doesn't set a given key (or doesn't exist at all). Override the path with
`EDT_CONFIG_FILE`. `chmod 600` it — it holds credentials just like any
other secrets file. Most SMTP providers (Gmail included) require an
app-specific password rather than your real account password when
authenticating over SMTP like this. This is also the natural place to keep
`password`/`google_client_id`/`google_client_secret`/`google_refresh_token`,
since they're the same across every project — and it's the **only** config
file `encrypt`/`decrypt` ever consult, since those take a plain FILE
argument rather than a `--dir`.

## Excluding files from pack/push

`pack` and `push` zip everything under `--dir` unless it matches the
`exclude` list (config file, or `EDT_EXCLUDE` — comma-separated, overrides
the merged config entirely rather than merging with it). **There's no
default exclude list** — a `--dir` with no `.edt.exs` and no `EDT_EXCLUDE`
zips everything under it, `deps`/`_build`/`.git`/build artifacts included,
which can turn a small push into a multi-hundred-MB one. Set this before
running `push` inside any real project directory.

Patterns are plain glob strings evaluated relative to `--dir`:

- No `/` in the pattern (e.g. `"deps"`, `"*.log"`) — matches by basename at
  any depth, so `"deps"` skips `deps/` whether it's the top-level folder or
  nested under `sub/deps/`.
- Contains a `/` and doesn't start with `**/` (e.g. `"priv/checkpoints"`) —
  anchored to `--dir`, matches only that exact relative path. This is a
  common trap: if `--dir` is `~/code/myapp` and the real path is
  `~/code/myapp/sub/priv/checkpoints`, `"priv/checkpoints"` will **not**
  match it — use `"**/priv/checkpoints"` instead (see below) or anchor the
  full path (`"sub/priv/checkpoints"`).
- Starts with `**/` (e.g. `"**/priv/checkpoints"`) — matches that relative
  path at any depth, same idea as the no-slash case but for multi-segment
  paths.
- Supports the usual glob wildcards: `*`, `**`, `?`, `[...]`.
- Matching a directory excludes everything under it.

## Notes and limits

- The whole file is read into memory for a single multipart upload
  request — fine for the multi-hundred-MB archives this is meant to
  replace Gmail's attachment cap for. There's no chunked/resumable upload
  for multi-GB archives yet (Drive supports it; this tool doesn't
  implement it — see [Possible next steps](#possible-next-steps)).
- `push --to`'s uploaded file is shared as **"anyone with the link can
  view"**, not restricted to the recipient's Google account — this is
  deliberate, since the file itself is still opaque AES-256-GCM
  ciphertext; the encryption password is the real access control, not
  Drive's permissions. If that's not the trust model you want, use `push`
  without `--to` (no extra sharing) and share the file yourself from
  Drive's UI with tighter permissions.
- The OAuth scope requested is the narrowest one that works —
  `drive.file`, which only grants access to files this app itself creates,
  not your whole Drive.
- Nothing here touches GitHub, GitLab, or any other git *hosting* — the
  `:git` dependency is only how the Elixir source for Google's API client
  gets pulled into this project at build time (`mix deps.get`), the same
  way `swoosh`/`gen_smtp` get pulled from hex.pm. Uploaded files go to
  Google Drive itself, nowhere else.

## Status / what's tested

- `pack`/`unpack` and `encrypt`/`decrypt` are covered by `mix test` and were
  smoke-tested end-to-end via the built escript (pack → encrypt → decrypt →
  unpack round-trips byte-for-byte; wrong password fails closed with a clear
  error, doesn't write partial output).
- `pack`'s `exclude` matching (basename, anchored, and `**/`-prefixed
  patterns) and `Config`'s env/project/user precedence layering are covered
  by `mix test`.
- `drive-auth`, `push`, and `pull` have all been exercised live end-to-end
  against a real Google account and a real OAuth client: the loopback
  consent flow, a fresh push, a second push updating that same file in
  place (confirmed same file ID both times), and pulling the updated
  content back down into a different directory using only `--dir` (no
  `--file-id`), byte-for-byte correct after decrypt. One real bug this
  surfaced and fixed along the way: the generated Drive client's own
  multipart upload call crashes on any Tesla version from 1.18.2 on (an
  abandoned dependency, `google_gax`, passes an atom where Tesla now
  requires a string) — the upload/update requests here are hand-built
  instead, bypassing that call entirely (see the moduledoc in
  `lib/encrypt_decrypt_tool/google_drive.ex` for details). A second bug
  surfaced by an actual large, unfiltered push: no request timeout was set
  on the upload/download calls, so anything past a few MB on a slow
  connection failed with a bare `%Req.TransportError{reason: :timeout}` —
  fixed with an explicit 10-minute timeout on those requests.
- `push --to`'s extra step — making the file link-shareable and emailing
  that link — is implemented and unit-tested for validation paths, but
  **hasn't been exercised end-to-end** (no real send attempted yet). Try
  `push` without `--to` first (already verified above), then with `--to`
  on something small before trusting it with something important.

## Possible next steps

- Argon2id instead of PBKDF2 for the key derivation (see above).
- Support multiple recipients / CC on `push --to`.
- A `--dry-run` on `push` that packs+encrypts but prints the destination
  instead of uploading, useful for checking size before committing to a
  slow upload.
- Chunked/resumable Drive uploads for multi-GB archives, instead of the
  current single in-memory multipart request.
- A `drive-delete` (or `--delete`/cleanup flag somewhere) to remove a
  Drive file `edt` created — there's currently no way to do that from the
  CLI itself, only from Drive's own UI.
- Diagnose SMTP delivery further if `push --to` turns out to have the same
  kind of connectivity issues plain SMTP setups sometimes hit (firewalled
  outbound 587, `smtp_user`/`from_email` mismatches Gmail rejects, etc.).
