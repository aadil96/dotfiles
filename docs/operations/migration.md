# Migration runbook

Move a workstation's dotfiles, secrets, and tool configuration to a new machine with a
single recoverable backup and a verifiable restore.

Migration backups are large (multi-GB) and encrypted. Two failures dominate the
transfer and the restore, and both are avoidable:

- **Transfer.** The Google Drive connector cannot pull the archive once it crosses the
  large-file threshold. The download must come from a signed-in browser session.
- **Unlock.** The default archive tooling on a stock machine cannot read the encrypted
  payload, so the archive appears corrupt when it is only unreadable.

This runbook starts at the point the backup archive already exists and has been shared
with the target machine. Later sections cover staging, link rebase, credential restore,
and service health checks; each is appended as its own top-level section.

Rules that apply to every section:

- Never put a password on a command line. Prompts and stdin only.
- Never hardcode a personal path. Use `$HOME` and `<placeholders>`.
- Verify before extracting. A wrong checksum costs minutes; a half-extracted tree can
  cost the old machine.

## Runbook sections

- [Large encrypted backup: download and unlock](#large-encrypted-backup-download-and-unlock)
- [Staging the archive safely](#staging-the-archive-safely)
- [Dependency and retired-service inventory](#dependency-and-retired-service-inventory)
- [Symlink and path rebase](#symlink-and-path-rebase)
- [Conflict report and merge rules](#conflict-report-and-merge-rules)
- [GPG keyring restore and Git signing](#gpg-keyring-restore-and-git-signing)
- [Credential health after restore](#credential-health-after-restore)
- [AgentMemory health after restore](#agentmemory-health-after-restore)

## Large encrypted backup: download and unlock

The archive is a WinZip AES-256 encrypted ZIP, optionally wrapped in a zstd stream.
The wrapper is not the encryption layer; it only shrinks the transfer. Typical names:

- `<archive>.zip` — AES-256 encrypted ZIP
- `<archive>.zip.zst` — the same ZIP inside a zstd stream

Substitute both with the real filename from the Drive share. Record the published size
and checksum as `<archive-bytes>` and `<archive-sha256>`; the exporter provides them
alongside the file.

### Why the Drive connector fails

Google Drive does not serve large binaries byte-for-byte to an unauthenticated or
connector-driven request. Above the large-file threshold the file is gated behind a
sign-in and virus-scan confirmation page, so a connector download receives that HTML
document — or a redirect to a sign-in URL — instead of the archive, and truncates.

Symptoms in order of how they usually appear:

- The download "succeeds" but is a few kilobytes of HTML.
- The direct URL opens a Google sign-in page in a normal browser.
- The connector reports a size or content-type mismatch instead of a file.

Do not retry the connector in a loop. Retrying cannot pass an interactive gate.

### Step 1 — Download in a signed-in browser

1. Open the Drive share in the browser where the account is already signed in.
2. Use **Download** on the file. Do not use *Open in Drive* or the preview pane; those
   stream a reduced preview, not the archive.
3. Save into `$HOME/Downloads` and let the transfer finish. If Drive warns that the
   file cannot be virus-scanned, choose **Download anyway**.
4. Do not select "Keep" on a partial file, and do not resume a different download into
   the same name.

Confirm the result is a real archive and not an HTML page:

```sh
ARCHIVE_DIR="${HOME}/Downloads"
ARCHIVE="${ARCHIVE_DIR}/<archive>.zip"

ls -l "$ARCHIVE"
file "$ARCHIVE"
```

`file` must report `Zip archive data` (or `Zstandard compressed data` for the wrapped
variant). `HTML document` means the gate was hit again; go back to step 1.

### Step 2 — Verify size and SHA-256

Both checks are mandatory. Size catches a truncated transfer, SHA-256 catches a
complete but corrupt or substituted one.

```sh
# Bytes on disk; must equal <archive-bytes> exactly.
stat -c '%s %n' "$ARCHIVE"

# Digest; must equal <archive-sha256> exactly.
sha256sum "$ARCHIVE"
```

On macOS the same data comes from `stat -f '%z %N' "$ARCHIVE"` and
`shasum -a 256 "$ARCHIVE"`.

Stop here if either value differs. Re-download instead of repairing.

### Step 3 — Confirm free disk space before extracting

Staging needs the extracted tree, not just the archive. Compression ratios for dotfiles
and caches vary widely, so either read the real expanded size or assume 2.5x the
archive size.

```sh
STAGE="${HOME}/migration/staging"

# Free space on the filesystem that will hold the staging tree.
df -h "$(dirname "$STAGE")"

# Real decompressed size, when the payload is a zstd stream.
zstd -l "$ARCHIVE"
```

`zstd -l` prints the decompressed size in the content-size column. If it reports
`(unknown)` or the payload is a bare ZIP, assume 2.5x.

Extract on the same filesystem that will hold the result. Extracting to a small `/tmp`
and moving afterwards fails halfway and wastes the whole unlock.

### Step 4 — Check which tool can read the payload

Two capabilities are separate here, and only one of them is installed:

- **Inner payload decompression** — zstd plus tar. This is the supported path and it is
  always available.
- **AES ZIP decryption** — needs a 7-Zip build (`7z` or `7zz`). This is the fallback, and
  it is not installed by default.

```sh
unzip -v | head -1     # Info-ZIP, present, no AES support
zstd --version         # present, supports -d, -t, -l
7z i                   # full 7-Zip build, usually absent
7zz version            # standalone 7-Zip binary, usually absent
```

What to expect:

- **Info-ZIP `unzip` cannot read AES ZIPs.** It bails on encrypted entries with
  `unsupported compression method 99` (or `need PK compat. v5.1`). That message is the
  "encrypted payload" failure, not a corrupt archive.
- **`7z` and `7zz` are not installed by default** on a fresh machine from this repo.
  They are the only readers here that can prompt for an AES password safely; see the
  fallback section.
- **`bsdtar` can read AES ZIPs**, but only via `--passphrase <value>`, which puts the
  password into process arguments. Do not use it for this archive.

Verify the container itself is intact before spending an unlock on it:

```sh
zstd -t "$ARCHIVE"     # zstd stream checksum, when wrapped
```

`zstd -t` prints `<file> : Decoding OK` and exits non-zero on a bad checksum.

### Step 5 — Keep the password out of argv, history, and logs

The archive password is a secret with the same handling rules as an SSH key. It must
never appear in:

- **Process arguments** — `-p"$PW"`, `--passphrase "$PW"`, and `7z -p"$PW"` are all
  visible in `ps` to every user on the machine, and in any crash dump or audit log.
- **Shell history** — a command line containing the literal or expanded password is
  written to `~/.zsh_history` / `~/.bash_history`.
- **Logs** — `set -x`, `trap DEBUG`, and CI echo-back all render expanded variables.

Read it into a variable once, without echo:

```sh
# -s suppresses echo, so the value is not rendered on the terminal or in the
# scrollback buffer. -r stops backslashes from being eaten. IFS= keeps
# leading/trailing whitespace intact.
IFS= read -rs -p 'Archive password: ' ARCHIVE_PW
printf '\n' >&2
```

Then feed it to the decryptor **over stdin**, and pipe the plaintext on. `zstd` is not
the encryption layer: it only decompresses what the decryptor already produced, so the
password enters the pipe on the left and never becomes an argument:

```sh
# Password travels on stdin only (-pass stdin); nothing lands in argv.
printf '%s' "$ARCHIVE_PW" \
  | openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -pass stdin \
      -in "<archive>.tar.zst.enc" \
  | zstd -d \
  | tar -xf - -C "$STAGE"
```

Clear the variable as soon as the unlock finishes:

```sh
unset ARCHIVE_PW
```

When the payload is a ZIP rather than a raw AES stream, the equivalent safe form is
`7z`'s prompt: `7z x -p "$ARCHIVE"`, with **no value after `-p`**. 7-Zip then reads the
password from the terminal without echoing it. `7z x -p"$ARCHIVE_PW" "$ARCHIVE"` is the
unsafe form and is forbidden.

### Step 6 — Unlock, inventory, and stage in one pass

Every unlock is an interactive prompt. Inventory and extraction are two reads of the
same authenticated stream, so doing them as two commands costs two prompts — and the
second prompt arrives after a long extract, when a typo is most expensive and most
likely to be mistaken for a bad archive.

Do both from one unlock. `tee` with a process substitution duplicates the stream: one
branch writes the listing, the other extracts.

```sh
ARCHIVE="${HOME}/Downloads/<archive>.zip.zst"
STAGE="${HOME}/migration/staging"
INVENTORY="${HOME}/migration/inventory.txt"

mkdir -p "$STAGE" "$(dirname "$INVENTORY")"

# Wrapped variant: unwrap the transfer container first. No password is involved
# here, and 7-Zip cannot read a zstd stream, so this has to happen before the unlock.
zstd -dc "$ARCHIVE" > "${ARCHIVE%.zst}"

# One 7z unlock (prompts once) feeds both consumers: the listing and the staged tree.
7z x -so -p "${ARCHIVE%.zst}" \
  | tee >(tar -tvf - > "$INVENTORY") \
  | tar -xf - -C "$STAGE"
```

`7z x -so` writes the decrypted stream to stdout, so the plaintext never lands on disk
and the inner `tar.zst` needs no second temporary copy. `-p` with no value prompts. The
inner `tar.zst` is decompressed on the fly by `tar` reading the pipe, which is why this
stays a single pass.

The unwrap step does need free space equal to the ZIP itself. Remove it once the staged
tree is verified, since the wrapped original is still the source of truth:

```sh
rm -f "${ARCHIVE%.zst}"
```

For a bare AES ZIP (no zstd wrapper), the unlock is the only authenticated step:

```sh
7z x -so -p "$ARCHIVE" \
  | tee >(tar -tvf - > "$INVENTORY") \
  | tar -xf - -C "$STAGE"
```

For a payload that is already a plain zstd stream (no AES layer), the same one-pass
shape drops the unlock step:

```sh
zstd -dc "$ARCHIVE" \
  | tee >(tar -tvf - > "$INVENTORY") \
  | tar -xf - -C "$STAGE"
```

If you want to see the contents before extracting, take the listing as its own
authenticated read. That costs a second unlock, so prefer the combined command above
for anything large:

```sh
# Wrapped variant: list the unwrapped ZIP, not the zstd container.
7z l -p "${ARCHIVE%.zst}"
```

Run the extraction inside an interactive shell. `tee >(...)` needs bash or zsh process
substitution; `sh` and `dash` will fail on the syntax before the password is even read.

### Step 7 — Verify the staged tree

A completed extract is not a correct extract. Compare the tree against the inventory
taken during the same unlock:

```sh
du -sh "$STAGE"                    # plausible size, not near zero
wc -l "$INVENTORY"                 # entries recorded during the unlock
find "$STAGE" -type f | wc -l      # files actually on disk
```

The two counts should agree, allowing for directory entries in the listing. Spot-check
that the paths you expect exist before the old machine is retired:

```sh
ls -l "$STAGE"
test -d "$STAGE/.config" && echo "config present"
test -d "$STAGE/.local/share" && echo "data present"
```

Run the container integrity check once more against the source file to prove the
archive was not damaged during the unlock:

```sh
zstd -t "$ARCHIVE"                 # zstd stream checksum, wrapped payload
7z t -p "${ARCHIVE%.zst}"          # AES ZIP CRCs; prompts once for the password
```

### Fallback: 7z and 7zz

AES ZIP support is the only reason to install a second archive tool, and it is only
needed for the `.zip` shape. Check for it before installing anything:

```sh
7z i                     # full 7-Zip: lists formats and codecs
7z i 2>/dev/null | grep -i zip
7zz version              # standalone 7-Zip binary
```

`7z i` is the capability report. If it exits with "command not found" or the version
line prints nothing, no 7-Zip build is present and the fallback path is unavailable.
Confirm ZIP and AES support rather than assuming it: `7z i | grep -i zip` should list
the `zip` format.

Install only if the AES ZIP path is actually required:

```sh
# Arch / Omarchy
sudo pacman -S 7zip

# Debian / Ubuntu (7zip on trixie and newer; p7zip-full on older releases)
sudo apt install 7zip
```

Both packages install a `7z` (and usually `7zz`) binary. Re-run `7z i` after
installing to confirm the format list, then continue at step 6. Prefer the zstd plus
tar path when both are available: it needs no extra package and no elevated install.

### Checklist

- [ ] Downloaded from a signed-in browser, not through the connector
- [ ] `file` reports a Zip or Zstandard archive, not HTML
- [ ] `stat -c '%s'` equals `<archive-bytes>`
- [ ] `sha256sum` equals `<archive-sha256>`
- [ ] Free space on the staging filesystem covers the expanded size
- [ ] Payload reader confirmed before unlocking (`unzip -v`, `7z i`, `zstd --version`)
- [ ] Password entered by prompt or stdin, never in argv, history, or logs
- [ ] One unlock produced both the inventory and the staged tree
- [ ] Staged file count matches the inventory
- [ ] `ARCHIVE_PW` unset after the unlock

## Staging the archive safely

`dotfiles-migrate stage` validates an archive and extracts it without writing
outside the destination. Staging is inherently a write operation, so there is
no `--apply` flag: the destination argument is the opt-in, and every write stays
under it.

```sh
dotfiles-migrate stage "$ARCHIVE" "$HOME/migration/staging"
```

The command refuses (exit 2) when `<dest>` is `$HOME` itself or a parent of
`$HOME`, so a mistyped destination cannot scatter a restore over the live home
directory. Choose a subdirectory such as `$HOME/migration/staging`.

### Layout

| Path                                      | Purpose                                                    |
| ----------------------------------------- | ---------------------------------------------------------- |
| `<dest>/tree/`                            | The extracted files. Nothing outside this tree is written. |
| `<dest>/.dotfiles-migrate/status`         | `started`, `extracted`, `validated`, or `failed`.          |
| `<dest>/.dotfiles-migrate/archive.sha256` | Digest of the archive this tree came from.                 |
| `<dest>/.dotfiles-migrate/manifest.txt`   | Normalized archive listing, sorted.                        |
| `<dest>/.dotfiles-migrate/progress.tsv`   | Per-entry progress for the current extraction attempt.     |
| `<dest>/.dotfiles-migrate/error.txt`      | Failure detail, written whenever the status is `failed`.   |

Treat the whole `.dotfiles-migrate` directory as internal state. Carry it with
the tree: without it, an interrupted destination looks like an ordinary
directory and cannot be resumed safely.

### Statuses

| Status      | Meaning                                                                 | Re-run                 |
| ----------- | ----------------------------------------------------------------------- | ---------------------- |
| `started`   | The run began but did not finish extracting. The tree is incomplete.    | `--resume`             |
| `extracted` | Extraction finished; the manifest check has not run.                    | `--resume`             |
| `validated` | The tree matched the manifest. This is the only complete state.         | `--force` to re-stage  |
| `failed`    | The run stopped with a reason in `error.txt`. The tree is incomplete.   | fix, then `--resume`   |

`validated` is written only after every manifest entry exists and no unexpected
file is present. A tree that merely finished extracting is not called complete.

### Preflight

Before the first file lands in `tree/`, the command:

1. Records the archive SHA-256 in `archive.sha256`. Resume compares this digest.
2. Tests the container: `gzip -t`, `zstd -t`, `tar -tf`, or `unzip -t`.
   A corrupt archive fails here and produces no tree.
3. Detects ZIP encryption (traditional or AES) and refuses with exit 2, pointing
   back at [Large encrypted backup: download and unlock](#large-encrypted-backup-download-and-unlock).
4. Rejects unsafe entries: absolute paths, any `..` segment, and device, FIFO,
   or socket entries. The unsafe path is printed and nothing is extracted.
5. Compares free space on the destination filesystem with the reported
   uncompressed size (`zstd -l`, `gzip -l`, `unzip -l`, or the tar size). When
   the size cannot be determined, it warns and continues.

### Resume and interruption recovery

An interrupted run leaves `status` at `started` (or `failed` when the script
recorded the reason). Either is safe to resume:

```sh
dotfiles-migrate stage "$ARCHIVE" "$HOME/migration/staging" --resume
```

Resume rules:

- **Same archive, status `started`, `extracted`, or `failed`** — extraction
  continues. Entries already present in `tree/` are skipped. Entries completed
  before an interruption are recovered from the work area; a partially written
  batch is discarded and re-extracted rather than promoted into the tree.
- **Different archive digest** — refused with exit 2. `--force` clears `tree/`
  and the state directory first, then starts over.
- **Status `validated`** — refused with exit 2 unless `--force` is given.
- **No state directory** — treated as a fresh stage.

Progress is written per entry (or per ZIP chunk) to stderr, with a final
summary. `progress.tsv` and `error.txt` keep the detail after the terminal has
scrolled. To recover from a failure:

1. Read `.dotfiles-migrate/status` and `.dotfiles-migrate/error.txt`.
2. Fix the reported cause (free space, a corrupt download, an encrypted
   archive, an unsafe entry).
3. Re-run with `--resume` and the same archive. Do not delete `tree/` to "start
   clean"; that is what `--force` is for, and it discards evidence of what was
   extracted.

### Exit codes

- `0` — the tree is validated and matches the manifest.
- `1` — integrity, extraction, or manifest verification failed; `error.txt` has
  the detail.
- `2` — refused before extraction: unsafe destination, encrypted archive,
  unsafe entry, insufficient disk space, or a resume against a different or
  already validated archive.
- `3` — reserved for partial results; staging does not currently return it.

The script contains test-only interruption seams used by
`tests/migration/run.sh`. They are inert unless their environment variable is
set, and they are not part of this runbook.

## GPG keyring restore and Git signing

Backed-up secret keys are inert until they are imported into the live keyring. A
restore that copies key files without importing them, or imports them with the
wrong permissions, leaves `gpg --list-secret-keys` empty and Git signing fails.
Import the keys first, prove a signed commit works, and only then turn on
`commit.gpgsign`.

### Where the keys come from

The backup carries the exported secret keys as ASCII-armored or binary key files,
usually inside the staged tree (for example `<staging>/gpg/` or
`<backup-dir>/gnupg/`). `dotfiles-migrate gpg-restore` reads the directory
non-recursively and imports every `.asc`, `.gpg`, and `.key` file it finds there.
Keep the file names when copying them out of the staged tree; the script sorts
them so the import order is stable.

Keys never belong in the repository. Keep the backup directory outside the
dotfiles source tree, and delete the exported copies once the new keyring
verifies.

### Restore with the script

The tool is dry-run by default. It lists the key files and the target keyring
(`$GNUPGHOME`, else `$HOME/.gnupg`) without writing anything:

```sh
dotfiles-migrate gpg-restore "$HOME/migration/staging/gpg"
```

Apply only after the listing is correct. `--apply` imports the keys, sets the
keyring directory to `0700` and the key files it creates to `0600`, then proves
signing in a throwaway repository:

```sh
dotfiles-migrate gpg-restore "$HOME/migration/staging/gpg" --apply
```

Use `--gnupg-home DIR` to restore into a keyring other than `$GNUPGHOME` — for
example a test copy before touching the real one:

```sh
dotfiles-migrate gpg-restore "$HOME/migration/staging/gpg" --apply --gnupg-home "$HOME/migration/gnupg-test"
```

### Handling an existing keyring

If the live keyring already contains secret keys, the script refuses to import
and exits 2 without changing anything. It prints the fingerprints it found so
you can decide whether they are the same identity:

```text
warning: target keyring already contains secret keys (/home/<user>/.gnupg):
  0123456789ABCDEF0123456789ABCDEF01234567
warning: refusing to import without --force; no changes made
```

Import into that keyring only when the existing key really is the same identity,
or when you intend to merge both keys. `--force` keeps both sets and prints the
fingerprints whose key material the import may replace:

```sh
dotfiles-migrate gpg-restore "$HOME/migration/staging/gpg" --apply --force
```

Never delete the live keyring to get past the warning. Back it up first instead.

### Verify signing in a disposable repository

The script already makes a normal `git commit -S` in a temporary repository and
checks `git log --show-signature` for `Good signature`. To repeat the check by
hand, point Git at the restored keyring and use a scratch directory:

```sh
verify_repo="$(mktemp -d)"
GNUPGHOME="${GNUPGHOME:-$HOME/.gnupg}" git -C "$verify_repo" init -q
GNUPGHOME="${GNUPGHOME:-$HOME/.gnupg}" git -C "$verify_repo" config user.name "signing check"
GNUPGHOME="${GNUPGHOME:-$HOME/.gnupg}" git -C "$verify_repo" config user.email "signing-check@localhost"
GNUPGHOME="${GNUPGHOME:-$HOME/.gnupg}" git -C "$verify_repo" config user.signingkey "<fingerprint>"
printf 'verify\n' > "$verify_repo/marker"
GNUPGHOME="${GNUPGHOME:-$HOME/.gnupg}" git -C "$verify_repo" add marker
GNUPGHOME="${GNUPGHOME:-$HOME/.gnupg}" git -C "$verify_repo" commit -S -m "signing check"
GNUPGHOME="${GNUPGHOME:-$HOME/.gnupg}" git -C "$verify_repo" log --show-signature -1
rm -rf "$verify_repo"
```

The log must print `Good signature from "<uid>"`. A passphrase prompt during the
commit is normal; the key material and the passphrase never go on a command line
and never reach the terminal echo.

### Enable signing only after verification

Nothing in this repo enables signing by itself. Once the disposable commit shows
a good signature, set the key and turn signing on:

```sh
git config --global user.signingkey "<fingerprint>"
git config --global commit.gpgsign true
```

Keep `~/.gnupg` at `0700` and the secret key files at `0600`; the restore script
enforces both. If signing later stops working, the keyring lost its keys or its
permissions changed — re-run the restore instead of disabling signing.

## Credential health after restore

A credential can survive a restore and still be useless: the file is there, the
token is readable, and GitHub rejects it. A shell shows the same result for a
rejected token, a missing token, and a dead network, so check the three states
separately before trusting any of them.

```sh
dotfiles-migrate verify --credentials
```

Add `--staging-dir` to also check whether the saved credential file would be
copied into a backup tree meant for sharing:

```sh
dotfiles-migrate verify --credentials --staging-dir "$HOME/migration/staging"
```

Without a group flag, `verify` runs every group it can. The command never
prints a token, a key, or an auth header, and it never writes to your
repositories or global Git config.

### Reading the table

Every row is `CHECK | STATUS | DETAIL`. Statuses:

| Status | Meaning                                                        |
| ------ | -------------------------------------------------------------- |
| `OK`   | The check ran and passed.                                      |
| `WARN` | Needs attention; nothing is broken yet (permissions, staging). |
| `FAIL` | The check ran and failed.                                      |
| `SKIP` | The check could not run; the detail says why.                  |

The rows, in order:

| Row                    | What it proves                                                    |
| ---------------------- | ----------------------------------------------------------------- |
| `gh hosts.yml perms`   | The saved credential file is owner-only (`0600`) or absent.       |
| `gh hosts.yml staging` | Only with `--staging-dir`: the file is outside that tree.         |
| `gh api reachability`  | `api.github.com` answers, using a short-timeout rate-limit probe. |
| `gh credential`        | The saved token is accepted, rejected, missing, or unknown.       |
| `git user.name`        | A Git identity is configured.                                     |
| `git user.email`       | A Git email is configured.                                        |
| `git signing`          | A signed commit works in a disposable repository.                 |

Exit codes:

- `0` — every check ran and passed.
- `2` — the saved GitHub token is definitively invalid, or an installed
  AgentMemory service does not answer.
- `3` — partial: some checks were skipped or warned (for example `gh` is not
  installed, the network was down, the credential file is group-readable).
- `1` — usage error.

A network failure reports `api.github.com unreachable` with `WARN`, never a
rejected token: offline is not a credential problem, and reauthenticating
cannot fix it. `gh` missing entirely is `SKIP`, not a failure.

### Reauthenticate a rejected token

```sh
gh auth login -h github.com
gh auth status
```

`gh auth login` needs an interactive, browser-capable session: it opens a
browser or prints a one-time device code. Run it on the restored machine's
desktop session, not inside an unattended job. Never paste a token into a
command line, a chat, or a log; if you must use a token, `gh auth login
--with-token` reads it from stdin.

### A working integration is not proof

During a migration the GitHub integration can still reach the repository while
the CLI token is rejected. Those are different credentials: the integration
holds its own authorization, and the CLI reads `hosts.yml`. Reauthenticate the
CLI and re-run `verify --credentials` even when the integration works.

### Token hygiene for shared backups

- `~/.config/gh/hosts.yml` holds a live token. Keep it at `0600`; the check
  warns when it is group- or world-readable and prints the fix.
- Exclude it from any archive you share, and never stage a backup directory
  that contains it. `--staging-dir` reports the overlap when it does.
- Never print or copy `hosts.yml` into a ticket, a chat, or a repository.
- After rotating a token, revoke the old authorization in GitHub under
  **Settings → Applications → Authorized OAuth Apps** (GitHub CLI), so a
  restored copy of the old file is useless.

## AgentMemory health after restore

AgentMemory can be installed, enabled, and still unavailable to the session that
needs it. Three layers have to line up: the local user service, the HTTP
endpoint it serves, and the MCP registration that the agent host reads when it
starts a session.

```sh
dotfiles-migrate verify --agentmemory
```

The check is read-only. It never sends an auth header or a key, and the recall
probe sends only a fixed health query.

### Reading the AgentMemory table

| Row                    | What it proves                                                                       |
| ---------------------- | ------------------------------------------------------------------------------------ |
| `agentmemory service`  | The user unit is active and enabled, or the reason it cannot be read.                |
| `agentmemory endpoint` | The local endpoint answers; HTTP 401 still counts as reachable.                      |
| `agentmemory mcp`      | A recall probe runs when a client is registered; otherwise a manual step is printed. |

Statuses and exit codes match the credential check: `0` working, `3` partial or
skipped, `2` a service that is installed and enabled but not answering, `1`
usage.

### What the endpoint status means

The probe is `http://localhost:3111/agentmemory/livez` with a short timeout.

- **HTTP 200** — the service is up and the endpoint is ready.
- **HTTP 401 or 403** — the service is up and protected. `livez` is reachable;
  the running server simply expects its secret, so a plain localhost probe
  without one is refused. This is a pass, not a failure. The check never sends
  the key.
- **Connection refused** — nothing is listening on the port. The service is
  down, or it has not finished starting.
- **Timeout** — something is filtering or the port is wrong. Check `ss -ltnp`
  for the port the service actually bound.
- **Host resolution failure** — a broken hosts file or proxy setting, not a
  service problem.

### Matching a failure to its cause

| Detail in the table                        | Cause                                                       | Next command                                        |
| ------------------------------------------ | ----------------------------------------------------------- | --------------------------------------------------- |
| `unit not installed`                       | The user unit was never restored.                           | `systemctl --user enable --now agentmemory.service` |
| `not active (state: inactive, enabled)`    | Installed and enabled, but not running.                     | `systemctl --user start agentmemory.service`        |
| `active (enabled)` + `connection refused`  | The unit is up, the daemon inside is not.                   | `journalctl --user -u agentmemory.service -n 40`    |
| `active (enabled)` + `timeout`             | Wrong port, or a firewall.                                  | `ss -ltnp`                                          |
| `no agentmemory MCP entry ... host config` | The host has no MCP registration.                           | `mise which agentmemory-mcp`                        |
| `no recall response ... may predate`       | Registered, but the session is older than the registration. | Start a new session.                                |
| `systemd user bus unavailable`             | A container or WSL without user systemd.                    | Check the service on the host.                      |

The AgentMemory service is `Type=forking` with a 180-second start timeout: the
CLI exits after its worker daemon is ready, so a service that looks `inactive`
immediately after a start may still be coming up. Re-check with
`systemctl --user status agentmemory.service` before restarting in a loop.

### Why a new session may be required

An agent host reads its MCP configuration when a session starts. Registering or
repairing the AgentMemory server does not reach a session that is already
running, so a restored machine can show a working service, a healthy endpoint,
and no AgentMemory tools at all. The `agentmemory mcp` row reports that state
instead of faking a recall: start a new session and the tools appear.

### Recovery path

1. Confirm the service: `systemctl --user is-active agentmemory.service`.
2. Confirm the endpoint: `curl -sS -o /dev/null -w '%{http_code}' http://localhost:3111/agentmemory/livez`.
3. Confirm the registration: `mise which agentmemory-mcp`, then check the
   agentmemory server entry in the opencode or codex config.
4. Start a new session, then re-run `dotfiles-migrate verify --agentmemory`.

An explicit probe is available when the client command is known:

```sh
dotfiles-migrate verify --agentmemory --mcp-cmd "$(mise which agentmemory-mcp)"
```

## Dependency and retired-service inventory

A restore copies links and unit files that were valid on the old machine and are
not necessarily valid on this one: optional runtime support that was never
backed up, a driver that was installed separately, or a service the target host
retired. `dotfiles-migrate inventory` resolves every required target before
anything is applied, so a missing dependency is a reported row rather than a
broken link discovered weeks later.

Run it after [staging](#staging-the-archive-safely) and before
[rebase-links](#symlink-and-path-rebase) or copying the tree into the live home.
It is read-only: it never writes, enables, starts, or downloads anything.

```sh
dotfiles-migrate inventory "$HOME/migration/staging/tree" \
  --old-home "/home/<old-user>"
```

`--old-home` lets a target recorded under the old home be matched against the
staged tree. `--new-home` defaults to `$HOME`.

### Reading the inventory table

Every target is grouped by component, then printed as
`REQUIRED TARGET | STATUS | NOTE`:

```text
gstack
  REQUIRED TARGET                                | STATUS    | NOTE
  -----------------------------------------------+-----------+------------------------------
  /home/old-me/.gstack/bin/gstack                | missing   | not in the staged tree, ...

openclaw
  REQUIRED TARGET                                | STATUS    | NOTE
  -----------------------------------------------+-----------+------------------------------
  /home/old-me/.local/share/openclaw/bin/openclaw | mapped to /home/me/.local/share/mise/installs/openclaw/1.2.3/bin/openclaw | supported replacement layout
```

The components are `gstack`, `cua-driver`, `snap`, `openclaw`, `agentmemory`,
and `other` for everything else. A component with no targets is omitted.

| Status             | Meaning                                                               |
| ------------------ | --------------------------------------------------------------------- |
| `present in tree`  | The target exists in the staged tree; the restore is self-contained.  |
| `present live`     | The target exists on this host; nothing has to be recovered.          |
| `mapped to <path>` | A replacement layout or an explicit `--map` satisfies the old target. |
| `missing`          | Nothing in the tree, on this host, or in a known layout provides it.  |
| `retired`          | The target would re-enable a retired service. See below.              |

A link is resolved in this order: retired check, explicit `--map`, the staged
tree, this host, the rebased old-home path, then the supported replacement
layouts. Target contents are never read or executed.

### Supported replacement layouts

Some components changed where they install. Instead of reporting those missing,
the command recognises the current layout and prints the mapping:

- **OpenClaw** — a mise install such as
  `~/.local/share/mise/installs/openclaw/<version>/bin/openclaw`, or
  `~/.local/share/openclaw/bin/`.
- **AgentMemory** — a mise install, or the current `~/.agentmemory/` layout
  (`bin/`, `packages/mcp/`).

The rules live in `INVENTORY_REPLACEMENT_RULES` in
`dot_local/bin/executable_dotfiles-migrate`; add a row there when a component
moves again.

### Adding a mapping

When a target moved somewhere the script does not know, pass a prefix mapping.
It applies to every target under the old prefix and is not stored anywhere:

```sh
dotfiles-migrate inventory "$HOME/migration/staging/tree" \
  --old-home "/home/<old-user>" \
  --map "/opt/legacy-tool=$HOME/.local/share/legacy-tool"
```

The mapping is reported as `mapped to <path>` with `explicit --map` in the note,
so a report always shows why a target was considered satisfied.

### Retired services: DO NOT ENABLE

`snap` is retired on this host. A link into `/snap/`, `/var/snap/`, or a unit
file such as `snapd.service` is reported as `retired` and marked
`DO NOT ENABLE` with the reason. Nothing is stopped, started, enabled, or
rewritten; the row exists so the service is not silently re-enabled during a
restore. Remove or relink those entries deliberately, then re-run the inventory.

### Manual follow-up

After the table, `Manual follow-up` repeats every `missing` and `retired` row as
one line per decision. A target is missing for one of three reasons, and each
needs a different action:

1. **Never backed up** — copy it from the old machine, or install the package.
2. **Installed elsewhere on this host** — add a `--map` or a replacement rule.
3. **Retired intentionally** — delete the link or the unit; do not re-enable it.

### Inventory exit codes

- `0` — every required target resolves (present in tree, present live, or
  mapped).
- `1` — usage error, or the tree does not exist.
- `3` — partial: at least one target is missing, or a retired service is
  referenced.

## Symlink and path rebase

A backup made under another account, or under a home path that differs on the
target machine, stores absolute symlinks that point at the old home. Extraction
keeps them; they are not broken files, they are absolute paths that only made
sense on the old machine. `dotfiles-migrate rebase-links` classifies every link
in a staged tree and rewrites the ones whose target provably exists.

Run it after [staging](#staging-the-archive-safely) and before
[the dependency inventory](#dependency-and-retired-service-inventory) or copying
anything into the live home.

```sh
dotfiles-migrate rebase-links "$HOME/migration/staging/tree" \
  --old-home "/home/<old-user>" \
  --new-home "$HOME"
```

`--new-home` defaults to `$HOME`. `--old-home` is the home path recorded in the
archive: the account name, or the whole path when only the parent directory
changed. It is required whenever absolute links outside the new home are
present; without it those links are reported as undecided and the command exits
3 instead of guessing.

### Dry run first

The command is dry-run by default and writes nothing. Read the table before
repeating it with `--apply`:

```text
LINK                 | OLD TARGET                          | ACTION   | REASON
---------------------+-------------------------------------+----------+-------------------
.config/tool/config  | /home/old-me/.config/tool/config    | rewrite  | rebased from the old home
.local/bin/editor    | ../../../usr/local/bin/editor       | preserve | relative link inside the staged tree
.config/gone         | /home/old-me/.config/gone           | skip     | dangling after rebase: ...
```

Each row is one symlink. `LINK` is its path inside the tree, `OLD TARGET` is the
target as stored, `ACTION` is what the run would do, and `REASON` explains it.

### What is rewritten, and what is only reported

| Situation                                                         | Action     | Why                                             |
| ----------------------------------------------------------------- | ---------- | ----------------------------------------------- |
| Relative target that resolves inside the tree                     | `preserve` | Already correct after the copy.                 |
| Absolute target under the new home that exists                    | `preserve` | Already points at the right place.              |
| Absolute target outside both homes that exists on this host       | `preserve` | A live system path; nothing to change.          |
| Absolute target under the old home whose rewritten path exists    | `rewrite`  | The only case `--apply` changes.                |
| Absolute target under the old home that does not exist afterwards | `skip`     | `dangling after rebase`; never guessed.         |
| Target escaping the tree through `..`, or a symlink cycle         | `skip`     | Unsafe or unresolvable; the reason names which. |
| Absolute target outside the new home with no `--old-home`         | `skip`     | Needs a decision; re-run with `--old-home`.     |

Existence is checked in two places: the staged tree (the tree root holds the new
home's contents, so `<new-home>/.config/x` maps to `tree/.config/x`) and the live
filesystem. Every target is resolved textually. A link is never followed to read
what it points at, and target contents are never read or executed.

### How a rewrite is applied

`--apply` replaces only the links classified `rewrite`. For each one it creates
the new link under a temporary name in the same directory and renames that over
the old name, so a failure cannot leave a half-written link. Nothing outside the
staged tree is touched, and the command refuses (exit 2) when the tree is
`$HOME` or a parent of it.

### Chains

A link that points at another link in the tree is resolved up to eight hops and
the chain is printed with the final target. When the chain's final target needs
rebasing, the **first** link is rewritten and the intermediate links are
reported as `chain member of <link>`. Re-run the command once more to rebase any
intermediate link that is still pointed at the old home on its own; the second
run converges.

### Account rename example

A backup from `/home/alex` restored as `/home/alexandra`:

```sh
# 1. See what would change. Nothing is written.
dotfiles-migrate rebase-links "$HOME/migration/staging/tree" \
  --old-home "/home/alex" --new-home "$HOME"

# 2. Apply only when every row is preserve or rewrite.
dotfiles-migrate rebase-links "$HOME/migration/staging/tree" \
  --old-home "/home/alex" --new-home "$HOME" --apply

# 3. Confirm nothing is left pointing at the old home.
dotfiles-migrate rebase-links "$HOME/migration/staging/tree" \
  --old-home "/home/alex" --new-home "$HOME"
```

A skipped link is not a failure of the tool: it is a target the backup did not
carry, or one that would leave the tree if rewritten. Decide on each one
explicitly (restore the missing file, or delete the link) before copying the
tree into the live home.

### Rebase exit codes

- `0` — every symlink is classified; rewrites were applied when `--apply` was
  given.
- `1` — usage error, or the tree does not exist.
- `2` — refused: the tree is `$HOME` or a parent of it.
- `3` — partial: at least one link was skipped or left undecided.

## Conflict report and merge rules

A restore overlaps the live home, and not every overlap is a conflict. Some paths are
byte-identical, some differ only because an application rewrote its own state, and some
are real conflicts that need a decision. `dotfiles-migrate merge-report` classifies every
overlap before anything is written, keeps both versions of each real conflict, and never
creates, modifies, or deletes anything under the live root.

Run it after [staging](#staging-the-archive-safely) and
[rebase-links](#symlink-and-path-rebase), before copying anything into the live home:

```sh
dotfiles-migrate merge-report "$HOME/migration/staging/tree" "$HOME" \
  --conflicts-dir "${TMPDIR:-/tmp}/dotfiles-conflicts"
```

The second argument is the root you compare against. That is normally `$HOME`, but it can
also be a snapshot of the live home taken before the restore. Either way the command only
reads it.

### Choose a conflicts directory outside the live root

The only writes go to `--conflicts-dir`, which defaults to `<staged-tree>/../conflicts`.
That directory must not be inside `<live-root>`, and the command refuses with exit 2 when
it is. This matters when the live root is `$HOME`: the default lands inside it, so name a
directory outside the home, as above. A refused run creates nothing, so a wrong path leaves
no trace.

### Reading the merge table

Every overlapping path is one row of `PATH | CLASS | RULE | ACTION | DETAIL`:

```text
PATH                                           | CLASS       | RULE          | ACTION                | DETAIL
-----------------------------------------------+-------------+---------------+-----------------------+-------
.cache/app/state                               | LOCAL-STATE | -             | protect               | never proposed: tool caches and build output
.config/mise/mise.toml                         | IDENTICAL   | -             | none                  | same content (1284 bytes)
.config/nvim/init.lua                          | CONFLICT    | -             | preserve live         | different content (812 vs 899 bytes)
.local/bin/editor                              | NEW         | -             | would be added        | absent live (staged symlink)
```

| CLASS         | Meaning                                                             | Written? |
| ------------- | ------------------------------------------------------------------- | -------- |
| `NEW`         | The path is absent live; the restore would add it. Not a conflict.  | No       |
| `IDENTICAL`   | Same bytes, or the same symlink target. Nothing to decide.          | No       |
| `CONFLICT`    | Type mismatch, or differing bytes or link target. Needs a decision. | No       |
| `LOCAL-STATE` | Machine-local state that must never be proposed for overwrite.      | No       |

Files are compared with `cmp`, so identical content is proven, not assumed. Symlinks are
compared by target text and are never followed. Live-only paths are out of scope; the
summary reports how many exist so the coverage is not overstated.

`RULE` is the merge rule that matched the path, or `-`. `ACTION` is what the report
decided: `none`, `would be added`, `protect`, `preserve live` for an unresolved conflict, or
`keep staged` / `keep live` / `treat as identical` for one a rule resolved. `DETAIL`
explains the classification with sizes, and never prints file contents.

### Where both versions live

For every conflict the report copies the staged version to
`<conflicts-dir>/<relpath>.staged` and the live version to
`<conflicts-dir>/<relpath>.live`, and prints both paths. Files keep their permission bits;
symlinks are reproduced as symlinks, never followed. Compare them directly:

```sh
diff -u "$CONFLICTS/.config/nvim/init.lua.live" "$CONFLICTS/.config/nvim/init.lua.staged"
```

Both copies are written even when a rule resolves the conflict, so a decision recorded in
a rules file can still be re-checked later.

### Deciding with a rules file

A rules file records a deliberate decision per path. Each line is a path or glob, one tab
character, and one rule. Write it with `printf` so the separator is unambiguous:

```sh
RULES="$HOME/migration/merge-rules.tsv"
printf '%s\t%s\n' '.config/nvim/init.lua' prefer-staged >> "$RULES"
printf '%s\t%s\n' '.config/app/settings.json' prefer-live >> "$RULES"
printf '%s\t%s\n' '.config/app/cache/*' skip >> "$RULES"
```

That file then holds `<path-or-glob>`, a tab, and the rule, one per line. A line without a
tab is rejected rather than guessed.

| Rule            | Effect on a conflict                                        |
| --------------- | ----------------------------------------------------------- |
| `identical`     | Treat it as identical; it is resolved and not followed up.  |
| `prefer-staged` | Keep the staged version; resolved. Nothing is written live. |
| `prefer-live`   | Keep the live version; resolved. Nothing is written live.   |
| `skip`          | Leave it unresolved and keep it in the follow-up list.      |

An exact path always wins over a glob, and otherwise the first matching line wins. A rule
only changes the report and the exit code; it never writes to the live tree, so applying
the decision is still a separate, deliberate step:

```sh
dotfiles-migrate merge-report "$HOME/migration/staging/tree" "$HOME" \
  --conflicts-dir "${TMPDIR:-/tmp}/dotfiles-conflicts" \
  --rules "$HOME/migration/merge-rules.tsv"
```

Blank lines and lines starting with `#` are ignored. An unknown rule name or a line
without a tab is a usage error (exit 1) with the line number, rather than a silent no-op.

### Bookmark-style path-rebased merges

Some files live at a path that only exists on one machine. A browser profile directory
carries a random suffix, so the same bookmarks file sits under a different directory on
each machine; an application may do the same with its own profile directory. Comparing
those paths by name is meaningless, and copying the old directory wholesale would carry
old state over.

Handle them in two steps:

1. **Keep them out of the automatic path.** Browser profile directories are
   machine-local state by default (see below), so a bookmarks database is reported
   `LOCAL-STATE` and never proposed for overwrite. Import bookmarks in the browser from an
   exported HTML file instead of copying a database across versions.
2. **Record the decision for anything else.** For a non-protected profile-style path, use a
   glob that matches the shape and not the old directory name:

   ```sh
   printf '%s\t%s\n' '.config/app/profiles/*/state.db' skip >> "$RULES"
   ```

   `skip` keeps it visible in the follow-up list; `prefer-live` or `prefer-staged` records
   the direction once you have compared the two files from the conflicts directory.

Absolute symlinks whose home moved are handled before this step by
[rebase-links](#symlink-and-path-rebase). When the staged tree was extracted for a
different home than the live root, pass `--new-home PATH` so a staged absolute link under
that home is compared with the live link at the same relative place instead of by its
old text.

### What LOCAL-STATE protects

Machine-local state is never proposed for overwrite, never copied, and never listed as a
follow-up. By default that covers:

- `.cache/` — tool caches and build output.
- `.local/share/` and `.local/state/` — application data, installed tools, runtime state.
- `.config/opencode/` — OpenCode runtime state.
- `.agentmemory/` — the AgentMemory store and engine.
- `.gnupg/` — the GnuPG keyring (restore it with
  [gpg-restore](#gpg-keyring-restore-and-git-signing) instead).
- `.ssh/` — SSH private keys and `known_hosts`.
- Browser profile directories: `.mozilla/firefox`, `.mozilla/thunderbird`,
  `.config/google-chrome`, `.config/chromium`, `.config/microsoft-edge`,
  `.config/BraveSoftware`, `.config/brave`, `.config/vivaldi`, `.config/opera`.

Managed configuration files are deliberately not protected: `~/.config/mise/mise.toml`,
`~/.gitconfig`, shell rc files, and similar paths stay reportable, so a real change is
reported instead of hidden. Protection wins over a rules file: a rule cannot make a
machine-local path writable through this command.

Add your own protected directory with `--protect DIR`, which is repeatable. An absolute
path is mapped under the live root or `--new-home`; a relative path is used as written:

```sh
dotfiles-migrate merge-report "$HOME/migration/staging/tree" "$HOME" \
  --conflicts-dir "${TMPDIR:-/tmp}/dotfiles-conflicts" \
  --protect "$HOME/.config/some-app/runtime" \
  --protect ".config/other-app/cache"
```

A path outside both roots is ignored with a warning, since it can never be reached by the
comparison.

### Manual follow-up and exit codes

After the summary, `Manual follow-up` lists each unresolved conflict with the two files to
compare. Resolved conflicts are absent from it, which makes the list the remaining work:

- `0` — every conflict is resolved; nothing is unresolved. Nothing was written live.
- `1` — usage error: missing arguments, an unreadable rules file, a malformed rule line.
- `2` — refused: the conflicts directory would be inside the live root, or the staged tree
  and the live root are the same path.
- `3` — partial: at least one conflict is unresolved.

A conflict is not a failure. It is the point of the report: the live file was preserved,
both versions are available under the conflicts directory, and the decision is either a
rules-file line or a deliberate manual copy.
