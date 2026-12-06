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
archive size. Define the working paths once and create the directories before the
free-space check, so the check names a path that exists:

```sh
MIGRATION="${HOME}/migration"
WORK="${MIGRATION}/work"            # private scratch: listings, shape D unwrap
TREE="${MIGRATION}/staged-tree"

mkdir -m 0700 -- "$MIGRATION" 2>/dev/null || true   # parent may already exist
mkdir -m 0700 -- "$WORK" || { echo "refusing: ${WORK} already exists" >&2; exit 1; }
mkdir -m 0700 -- "$TREE" || { echo "refusing: ${TREE} already exists" >&2; exit 1; }

# Free space on the filesystem that will hold the staging tree.
df -h "$(dirname "$TREE")"
```

Read the expanded size with the tool that matches the shape:

- **Shape C, `backup.tar.zst`** — `zstd -l "$ARCHIVE"`.
- **Shape D, `archive.zip.zst`** — `zstd -l "$ARCHIVE"` for the wrapper; assume 2.5x for
  the inner ZIP.
- **Shapes A and B, AES ZIP** — `7z l -p "$ARCHIVE"` (prompts) reports the unpacked size.
  Info-ZIP `unzip -l "$ARCHIVE"` also works on a non-encrypted ZIP but not on AES.

`zstd -l` prints the decompressed size in the content-size column. If it reports
`(unknown)`, or the payload is a ZIP, assume 2.5x.

Extract on the same filesystem that will hold the result. Extracting to a small `/tmp`
and moving afterwards fails halfway and wastes the whole unlock.

### Step 4 — Check the tools each shape needs

The reader you need depends on the shape. Nothing here is universal:

| Shape | Payload                             | Required tools      | Optional           |
| ----- | ----------------------------------- | ------------------- | ------------------ |
| A     | AES ZIP containing `backup.tar.zst` | `7z`, `zstd`, `tar` | `bsdtar`           |
| B     | AES ZIP containing the files        | `7z`                | —                  |
| C     | plain `backup.tar.zst`              | `zstd`, `tar`       | `bsdtar`           |
| D     | `archive.zip.zst` (no AES)          | `zstd`, `unzip`     | `bsdtar`           |

Confirm the tools and the exact flags the commands below use:

```sh
7z i            # full 7-Zip: lists the zip format and AES codecs (shapes A, B)
zstd --version  # 1.4+; -d, -dc, -t, -l (shapes A, C, D)
tar --version   # GNU tar; -tf - and -xf - -C DIR read and write a pipe
unzip -v        # Info-ZIP 6.0; -t, -q, -o, -d, -Z, -Z1 (shape D)
```

What each capability means:

- **Info-ZIP `unzip` cannot read AES ZIPs.** It bails on encrypted entries with
  `unsupported compression method 99` (or `need PK compat. v5.1`). That message is the
  "encrypted payload" failure, not a corrupt archive, so shapes A and B require `7z`.
- **`7z` and `7zz` are not installed by default** on a fresh machine from this repo.
  `7z x -so` streams a member to stdout, `7z x -oDIR` extracts, `7z t` tests CRCs,
  `7z l` lists, and `-p` with no value prompts. See the fallback section.
- **`bsdtar` can read AES ZIPs**, but only via `--passphrase <value>`, which puts the
  password into process arguments. Do not use it for this archive. It can read shapes C
  and D from stdin (`bsdtar -xf -`), which is an optional substitute for `tar`/`unzip`.

Verify the container itself is intact before spending an unlock on it:

```sh
zstd -t "$ARCHIVE"     # shapes C and D: zstd stream checksum
7z t -p "$ARCHIVE"     # shapes A and B: AES ZIP CRCs (prompts once)
```

### Step 5 — Keep the password out of argv, history, and logs

The archive password is a secret with the same handling rules as an SSH key. It must
never appear in:

- **Process arguments** — `-p"$PW"`, `--passphrase "$PW"`, and `7z -p"$PW"` are all
  visible in `ps` to every user on the machine, and in any crash dump or audit log.
- **Shell history** — a command line containing the literal or expanded password is
  written to `~/.zsh_history` / `~/.bash_history`.
- **Logs** — `set -x`, `trap DEBUG`, and CI echo-back all render expanded variables.

Use `7z`'s prompt. For a ZIP payload write `-p` with **no value**; 7-Zip then reads the
password from the terminal without echoing it:

```sh
7z x -so -p "$ARCHIVE" ...     # shape A: prompts; password never in argv
7z x -p -o"$TREE" "$ARCHIVE"   # shape B: prompts; password never in argv
```

`7z x -p"$ARCHIVE_PW" ...` and `--passphrase "$PW"` are the unsafe forms and are
forbidden: the value appears in `ps` and in shell history even when it was read
silently. There is no need to hold the password in a shell variable at all; if a tool
ever requires one, read it with `IFS= read -rs` and pass it on stdin, never as an
argument.

### Step 6 — Unwrap or unlock into fresh directories

Every write goes into a directory created for this run (`$MIGRATION`, `$WORK`, and
`$TREE` in step 3). `mkdir -m 0700` fails on an existing path, so a second run cannot
silently truncate the first tree.

Create the inventory under a new name before listing anything. `mktemp` never
truncates an existing file:

```sh
INVENTORY="$(mktemp "${WORK}/inventory.XXXXXX")" || { echo "cannot create an inventory" >&2; exit 1; }
```

Pick the one shape that matches the archive. Run these in bash or zsh. Each step is
checked and stops on failure, and no step uses `tee` or process substitution: the
payload is streamed once for the listing and once for the extraction, so the two never
race on a single stream. Shapes A and C set `pipefail` so a failed decompressor is not
masked by `tar`'s exit status. This manual `$TREE` is separate from the `<dest>/tree`
that `dotfiles-migrate stage` writes; use one path or the other, not both into the same
directory.

#### Shape A — AES ZIP containing `backup.tar.zst`

Required: `7z` (AES), `zstd`, `tar`.

```sh
set -o pipefail

7z x -so -p "$ARCHIVE" backup.tar.zst \
  | zstd -dc \
  | tar -tf - > "$INVENTORY" \
  || { echo "inventory failed; stopping" >&2; exit 1; }

7z x -so -p "$ARCHIVE" backup.tar.zst \
  | zstd -dc \
  | tar -xf - -C "$TREE" \
  || { echo "extract failed; stopping" >&2; exit 1; }
```

`7z x -so` writes the decrypted inner file to stdout; `-p` with no value prompts. If the
ZIP holds more than one member, name the one to stream
(`7z x -so -p "$ARCHIVE" backup.tar.zst`). `zstd -dc` decompresses the inner stream
before `tar` reads it, so `tar` always receives tar bytes. Exit statuses are checked
after each pipeline.

#### Shape B — AES ZIP containing the files

Required: `7z` only. There is no inner tar, so 7-Zip writes the decrypted tree directly:

```sh
7z l -p "$ARCHIVE" > "$INVENTORY" \
  || { echo "inventory failed; stopping" >&2; exit 1; }
7z x -p -o"$TREE" "$ARCHIVE" \
  || { echo "extract failed; stopping" >&2; exit 1; }
```

`-o` takes the directory with no space (`-o"$TREE"`). Both commands use 7-Zip's prompt;
the password is never in argv.

#### Shape C — plain `backup.tar.zst`

Required: `zstd`, `tar`.

```sh
set -o pipefail

zstd -dc "$ARCHIVE" | tar -tf - > "$INVENTORY" \
  || { echo "inventory failed; stopping" >&2; exit 1; }
zstd -dc "$ARCHIVE" | tar -xf - -C "$TREE" \
  || { echo "extract failed; stopping" >&2; exit 1; }
```

#### Shape D — `archive.zip.zst` (zstd-wrapped ZIP, no AES)

Required: `zstd`, Info-ZIP `unzip`. `unzip` needs a seekable file, so unwrap into a new
file inside the private work directory first. The fresh directory plus a new file name
is the no-truncation guarantee:

```sh
zstd -dc "$ARCHIVE" > "$WORK/archive.zip" \
  || { echo "unwrap failed; stopping" >&2; exit 1; }
unzip -tqq "$WORK/archive.zip" \
  || { echo "integrity test failed; stopping" >&2; exit 1; }
unzip -Z1 "$WORK/archive.zip" > "$INVENTORY" \
  || { echo "inventory failed; stopping" >&2; exit 1; }
unzip -q -o "$WORK/archive.zip" -d "$TREE" \
  || { echo "extract failed; stopping" >&2; exit 1; }
```

### Step 7 — Validate, then remove

A completed extract is not a correct extract. Compare the tree against the inventory and
re-test the container before deleting anything:

```sh
du -sh "$TREE"                     # plausible size, not near zero
find "$TREE" -type f | wc -l       # files actually on disk
wc -l "$INVENTORY"                 # entries recorded during the unlock (A, C, D)
test -d "$TREE/.config" && echo "config present"
test -d "$TREE/.local/share" && echo "data present"
```

The counts should agree, allowing for directory entries in the listing. Integrity-test
the ZIP **before** any step deletes it, and only remove the downloaded archive after
extraction **and** validation both succeed:

```sh
# Shapes A and B: AES ZIP CRCs (prompts once).
7z t -p "$ARCHIVE"

# Shape D: re-test the unwrapped ZIP, then remove only the unwrapped copy.
# Chain removal to the successful test so a failed test leaves the file for
# inspection.
unzip -tqq "$WORK/archive.zip" && rm -f "$WORK/archive.zip"

# Shapes C and D: zstd stream checksum.
zstd -t "$ARCHIVE"
```

Do not `rm "$ARCHIVE"` itself until the staged tree and `dotfiles-migrate inventory`
are both clean. The wrapped original is the only copy that can be re-unlocked if a
later step fails.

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
installing to confirm the format list, then continue at step 6. Only shapes A and B need
the extra 7-Zip package; shapes C and D use `zstd` plus `tar`/`unzip` and need no
elevated install.

### Checklist

- [ ] Downloaded from a signed-in browser, not through the connector
- [ ] `file` reports a Zip or Zstandard archive, not HTML
- [ ] `stat -c '%s'` equals `<archive-bytes>`
- [ ] `sha256sum` equals `<archive-sha256>`
- [ ] Free space on the staging filesystem covers the expanded size
- [ ] Required tools for the chosen shape confirmed (`7z`, `zstd`, `tar`, `unzip`)
- [ ] Password entered by prompt, never in argv, history, or logs
- [ ] Tree and work directories were created new with mode `0700`
- [ ] The inventory file has a new name, not a truncated old one
- [ ] Each listing and extraction was decompressed fully and its exit status checked
- [ ] Staged file count matches the inventory
- [ ] Container integrity-tested before any copy was removed
- [ ] Downloaded archive kept until extraction and validation both succeeded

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

Any existing `<dest>/tree` entry — a directory, a regular file, a symlink, or a
dangling symlink — is foreign unless `.dotfiles-migrate/tree-owned` records the
same archive digest and the tree carries the identity token recorded in
`.dotfiles-migrate/tree-id`. The token is written into both the state directory
and `<dest>/tree/.dotfiles-migrate-tree-id` when the tree is created, so a
different directory placed at the same path (an earlier partial tree moved aside,
for example) can never be resumed, validated, or have its permissions tightened.
A tree without the marker or the matching token is refused (exit 2) and left
exactly as it was, and the refusal creates no state. `--force` preserves such an
entry by renaming it to `<dest>/tree.replaced-<UTC-time>` (a sibling of `tree`,
outside `.dotfiles-migrate`), prints the new path, and only then writes state and
extracts. The backup keeps its original modes; the tool never chmods it. A corrupt
or unsafe archive fails before any existing tree is moved or deleted.

Status and failure reports are written only through a real `.dotfiles-migrate`
directory. A symlink at that path is refused (exit 2) before anything is read or
written, so a redirect cannot move status or diagnostics outside `<dest>`.
Individual state entries (`status`, `error.txt`, `archive.sha256`, `tree-id`,
`tree-owned`) are replaced through a private temporary file and a rename, never
opened for writing in place, so a symlink planted at one of those names cannot
truncate its target.

Everything a stage writes is private: the script sets `umask 077`, creates the
state and tree directories `0700`, and keeps staged files at `0600`. These are
staging modes, not restore modes — the modes a file receives in the live home
are decided when the tree is merged, not copied from the stage.

### Layout

| Path                                      | Purpose                                                    |
| ----------------------------------------- | ---------------------------------------------------------- |
| `<dest>/tree/`                            | The extracted files. Nothing outside this tree is written. |
| `<dest>/.dotfiles-migrate/status`         | `started`, `extracted`, `validated`, or `failed`.          |
| `<dest>/.dotfiles-migrate/archive.sha256` | Digest of the archive this tree came from.                 |
| `<dest>/.dotfiles-migrate/tree-owned`     | Ownership marker; only this archive may resume the tree.   |
| `<dest>/.dotfiles-migrate/tree-id`        | Random identity of this tree, mirrored inside the tree.    |
| `<dest>/tree/.dotfiles-migrate-tree-id`   | In-tree copy of the identity token; must match `tree-id`.  |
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
4. Rejects unsafe entries: absolute paths, any `..` segment, a name whose
   normalized path begins with `-` (it could be read as a tar option through
   `-T`), and device, FIFO, or socket entries. The unsafe path is printed and
   nothing is extracted.
5. Rejects a symlink member that is a parent of another member, because extracting
   the descendant would write through the link, outside the tree. Both entries are
   named and nothing is extracted.
6. Compares free space on the destination filesystem with the reported
   uncompressed size (`zstd -l`, `gzip -l`, `unzip -l`, or the tar size). When
   the size cannot be determined, it warns and continues.

After extraction, before the tree is validated, a lexical check resolves each
member's parent components without following links and fails (exit 1) if any resolves
outside the tree. A legitimate symlink leaf that points outside is allowed; only a
symlink used as an ancestor is a failure.

### Resume and interruption recovery

An interrupted run leaves `status` at `started` (or `failed` when the script
recorded the reason). Either is safe to resume:

```sh
dotfiles-migrate stage "$ARCHIVE" "$HOME/migration/staging" --resume
```

Resume rules:

- **Same archive, status `started`, `extracted`, or `failed`, with a matching
  tree identity** — extraction continues. Entries already present in `tree/` are
  skipped. Entries completed before an interruption are recovered from the work
  area; a partially written batch is discarded and re-extracted rather than
  promoted into the tree.
- **Tree identity missing or different** — refused with exit 2. The state may
  describe this archive while the directory at `tree/` is another one (a partial
  tree moved aside, or foreign content placed there). Nothing is validated or
  chmod'ed; use `--force` to move it aside and stage again.
- **Different archive digest** — refused with exit 2. `--force` replaces the
  tree: the existing tree (owned or foreign) is renamed to
  `<dest>/tree.replaced-<UTC-time>` and preserved, never deleted.
- **Status `validated`** — refused with exit 2 unless `--force` is given.
- **No ownership marker** — the tree is always foreign, whatever the status says;
  fix or move it, or pass `--force`.
- **No state directory** — treated as a fresh stage. A matching digest with no
  marker and no tree also starts fresh, including after an interruption between
  moving the old tree aside and writing state.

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
- `1` — integrity, extraction, manifest verification, or the post-extraction
  escape check failed; `error.txt` has the detail.
- `2` — refused before extraction: unsafe destination, encrypted archive,
  unsafe entry, a symlink that is an ancestor of another entry, insufficient
  disk space, a non-empty tree this tool did not create or whose identity token
  does not match, a symlinked `.dotfiles-migrate` state directory, or a resume
  against a different or already validated archive.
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

### Two stages: restore-time proof, then install-time activation

Signing is enabled by two separate mechanisms that run at different times. Keep them
apart:

1. **Restore-time verification (this runbook).** `dotfiles-migrate gpg-restore --apply`
   imports the keys and makes one signed commit in a disposable repository. It does not
   write any Git config. A good signature proves the key works; it is not activation.
2. **Install-time activation (chezmoi hook).** On `chezmoi apply`, the hook
   `.chezmoiscripts/run_onchange_after_02-enable-gpg-preset.sh.tmpl` writes
   `~/.config/git/portable-signing.conf` containing `[commit] gpgsign = true` and
   enables `gpg-sign-preset.service`. It only does this when a signing key is
   configured and the secret key exists locally. `~/.gitconfig` includes that managed
   file when `.gpg_signing_key` is set, so the hook — not this runbook — is what turns
   `commit.gpgsign` on.

On a fresh machine the **install hook wins**: after `chezmoi apply` with a configured,
locally present key, `commit.gpgsign=true` is active even if you never ran the manual
`git config` below. If the key is configured but missing locally, the hook prints that
signing stays disabled and removes its managed file; restore the key, then re-apply. If
no key is configured, no include is written and signing stays off.

To activate by hand — for example when the key is restored but the hook has not run
yet — set the key and enable signing exactly as the hook would:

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
| `staged credential`    | Only with `--staging-dir`: no credential file sits inside it.     |
| `gh api reachability`  | `api.github.com` answers, using a short-timeout rate-limit probe. |
| `gh credential`        | The saved token is accepted, rejected, missing, or unknown.       |
| `git user.name`        | A Git identity is configured.                                     |
| `git user.email`       | A Git email is configured.                                        |
| `git signing`          | A signed commit works in a disposable repository.                 |

The `git signing` row is a classified result: `OK` for a good signature, `WARN` when a
commit was made without one, `FAIL` when the probe failed. The raw probe log is never
printed.

Exit codes:

- `0` — every check ran and passed.
- `2` — the saved GitHub token is definitively invalid, a credential file was found
  inside the staging directory, or an installed AgentMemory service does not answer.
- `3` — partial: some checks were skipped or warned (for example `gh` is not
  installed, the network was down, the credential file is group-readable, or the
  AgentMemory unit is active but disabled).
- `1` — usage error.

A credential found inside `--staging-dir` is a `FAIL` row and exits 2: the file would be
copied into a shared backup. A network failure reports `api.github.com unreachable`
with `WARN` and exits 3 — never a rejected token and never a reauthentication step:
offline is not a credential problem, and `gh auth login` cannot fix it. `gh` missing
entirely is `SKIP`, not a failure.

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
skipped (including an active but disabled unit), `2` a service that is installed and
enabled but not answering, `1` usage.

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

| Detail in the table                        | Cause                                                       | Next command                                              |
| ------------------------------------------ | ----------------------------------------------------------- | --------------------------------------------------------- |
| `unit not installed`                       | The user unit was never restored.                           | restore the unit, then `daemon-reload`, `enable`, `start` |
| `not active (state: inactive, enabled)`    | Installed and enabled, but not running.                     | `systemctl --user start agentmemory.service`              |
| `active but not enabled`                   | Running now, but it will not start at boot.                 | `systemctl --user enable agentmemory.service`             |
| `active (enabled)` + `connection refused`  | The unit is up, the daemon inside is not.                   | `journalctl --user -u agentmemory.service -n 40`          |
| `active (enabled)` + `timeout`             | Wrong port, or a firewall.                                  | `ss -ltnp`                                                |
| `no agentmemory MCP entry ... host config` | The host has no MCP registration.                           | `mise which agentmemory-mcp`                              |
| `no recall response ... may predate`       | Registered, but the session is older than the registration. | Start a new session.                                      |
| `systemd user bus unavailable`             | A container or WSL without user systemd.                    | Check the service on the host.                            |

### Installing, enabling, and starting the unit in order

Never enable or start a unit before it exists. The order is install, reload, enable,
start:

```sh
# 1. Install: restore the unit (chezmoi apply) or copy it to
#    ~/.config/systemd/user/agentmemory.service.
chezmoi apply

# 2. Reload the user manager so it reads the new unit file.
systemctl --user daemon-reload

# 3. Enable at boot, then start now.
systemctl --user enable agentmemory.service
systemctl --user start agentmemory.service
```

`enable --now` is only safe at step 3, after steps 1 and 2. The check reports `unit not
installed` when the unit file is absent, and `active but not enabled` (exit 3) when the
daemon runs but would not start at boot.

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
the old name, so a failure cannot leave a half-written link. Where `mv` has no
`-T` (it would follow a link to a directory instead of replacing the entry), it
uses `ln -n` (GNU) or `ln -h` (BSD) to replace the link itself and restores the
original target if that fails; a host with neither option is refused before
anything is changed. Nothing outside the staged tree is touched, and the command
refuses (exit 2) when the tree is `$HOME` or a parent of it.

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
it is. It must also be new or empty, and no component of its path may be a symlink: a
reused directory that already holds files is refused (exit 2) rather than mixed with this
run's copies, and a symlink anywhere in the path is refused instead of followed. The
directory is created with mode `0700`. A refused run creates nothing, so a wrong path
leaves no trace. When the live root is `$HOME`, the default lands inside it, so name a
directory outside the home, as above. Because the directory is not reused, choose a fresh
name for each run instead of pointing at an earlier report.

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
compared by target text and are never followed. A live path that sits *below* a symlink
component (for example a staged `config/sample` where `live/config` is a symlink to an
external directory) is not read through that link: it is classified from the link's target
text and reported as a conflict, and its live copy is written as a symlink holding that
target text. The external file's contents are never copied. Live-only paths are out of
scope; the summary reports how many exist so the coverage is not overstated.

`RULE` is the merge rule that matched the path, or `-`. `ACTION` is what the report
decided: `none`, `would be added`, `protect`, `preserve live` for an unresolved conflict, or
`keep staged` / `keep live` / `treat as identical` for one a rule resolved. `DETAIL`
explains the classification with sizes, and never prints file contents.

### Where both versions live

For every conflict the report copies the staged version to
`<conflicts-dir>/<relpath>.staged` and the live version to
`<conflicts-dir>/<relpath>.live`, and prints both paths. Both copies are written mode
`0600`: a conflict copy is private evidence, not a restore, so it never inherits the
source's group or other bits. Symlinks are reproduced as symlinks, never followed.
Compare them directly:

```sh
diff -u "$CONFLICTS/.config/nvim/init.lua.live" "$CONFLICTS/.config/nvim/init.lua.staged"
```

Both copies are written even when a rule resolves the conflict, so a decision recorded in
a rules file can still be re-checked later. If either copy cannot be written, the path is
reported as `copy failed`, is never treated as resolved (even when a rule matches), is
listed in the manual follow-up, and the command exits 3. An output directory that cannot
be used at all is refused with exit 2 before any copies are attempted.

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
- `2` — refused: the conflicts directory would be inside the live root, is not new or
  empty, or its path contains a symlink; or the staged tree and the live root are the
  same path.
- `3` — partial: at least one conflict is unresolved, or a conflict copy could not be
  written.

A conflict is not a failure. It is the point of the report: the live file was preserved,
both versions are available under the conflicts directory, and the decision is either a
rules-file line or a deliberate manual copy.
