# Troubleshooting

## Common issues with this dotfiles repo

### Install failed partway

- Just re-run the install one-liner; apply is idempotent and hooks skip completed work:

  ```sh
  sh -c "$(curl -fsLS https://get.chezmoi.io)" -- init --apply aadil96/dotfiles
  ```

- A first install can take several minutes while it downloads chezmoi, externals, and configured tools. The bootstrap may show little output while a download is in progress; allow it to finish and check network access if it stops progressing.
- If a prerequisite check failed, fix the underlying issue (missing package, unavailable sudo, no network) and re-run. The `run_once_before_00-prereqs` hook re-checks prerequisites and skips what is already satisfied.

### Existing home files stop the install (conflict guard)

- Before anything is written, the `run_before_00-conflicts` hook compares every managed target that already exists on disk with what the install would write. A differing file is a conflict: the install stops instead of silently overwriting your config.
- **Unattended** (`DOTFILES_NONINTERACTIVE=1` or non-interactive shell): the install aborts with `[portable-install] CONFLICT: refusing to overwrite N existing file(s)` followed by one line per path. Nothing was modified.
- **Interactive**: you are asked per file: `Overwrite <path>? [y/N]`. Answering `y`/`yes` proceeds (the file is then overwritten with your consent); anything else aborts.
- **Recovery**: move or back up the conflicting file(s) listed in the message (or merge your changes into the managed version), then re-run the install one-liner. Nothing is ever deleted or moved automatically; the guard only reports.
- Externals (mise, devpod, fonts, opencode config, zsh-autosuggestions) are excluded from the conflict scan — they are expected to refresh.

### chezmoi apply stops at the OpenCode checkout

- **Symptom:** `chezmoi apply` (or the install one-liner) prints `.config/opencode has changed since chezmoi last wrote it?` and then `chezmoi: .config/opencode: could not open a new TTY: open /dev/tty: no such device or address`, so an unattended run stops. On a terminal it waits for an answer instead.
- **Cause:** the OpenCode checkout (`~/.config/opencode`) is gone, but chezmoi still records that it wrote that target. A missing directory whose last-written state says it was a directory counts as a dirty target, so apply asks for confirmation instead of cloning it again.
- **Fix:** re-run the install one-liner (or `chezmoi apply`). The `run_before_01-externals` hook prepares the missing checkout before apply runs, so no prompt appears:
  - a missing target is created as an empty directory, and chezmoi's own `git clone` lands in it;
  - a leftover empty directory (an interrupted clone) is cloned by the hook (shallow, and bounded when `timeout` is available), and apply's `git pull --ff-only` then succeeds;
  - a real checkout is left completely alone, so **local changes inside a real checkout are never touched**, and apply's own pull decides what to do with them.
- If the path holds content that is not a git checkout, the hook stops before apply, names the path, keeps the content, and prints two recovery options: move it aside (`mv <path> <path>.backup-<timestamp>`) or keep a copy elsewhere and remove it, then re-run. Nothing is ever deleted or moved automatically.
- The hook cannot clear chezmoi's recorded state from inside apply: the outer apply holds the persistent-state lock, so a nested `chezmoi state delete` fails with `timeout obtaining persistent state lock`. That is why recovery works through the checkout. The targeted reset is still available when no apply is running, and is equivalent:

  ```sh
  chezmoi state delete --bucket=entryState --key="$HOME/.config/opencode"
  chezmoi state delete --bucket=gitRepoExternalState --key="$HOME/.config/opencode"
  ```

- The same recovery applies to the other git-repo external, `~/.zsh/zsh-autosuggestions`; the hook reads every git-repo external from `.chezmoiexternal.toml` and `.chezmoiexternals/*`. File and archive externals (mise, devpod, fonts) are not touched.
- Recovery never writes through a symlink: if the target path passes through an existing symlink component (the target itself included), the hook refuses before creating or cloning anything, names the symlink, and exits 1. A real checkout is still preserved without a write.

### Empty external directory left after apply

- **Symptom:** `~/.config/opencode` or `~/.zsh/zsh-autosuggestions` exists, has no entries and no `.git`, and re-running the install recreates it instead of populating it.
- **Cause:** the pre-apply recovery hook creates an empty directory so chezmoi's own `git clone` can land without the dirty-target prompt. When the external is not due for a refresh yet (`refreshPeriod`), chezmoi skips the clone and the directory stays empty until the next due run.
- **Fix:** the `run_after_99-externals-cleanup` hook runs after every apply and removes a git-repo external directory that is still empty (no `.git`, no entries). The removal is logged as `CLEANUP: removed empty external directory <path>`. The next apply that is due creates the directory again and clones into it, so the state heals itself.
- Non-empty directories, real checkouts and symlinks are never removed; the hook is idempotent and exits 0 even when there is nothing to clean. To populate the external now, run `chezmoi apply --refresh-externals`.

### External recovery clone times out or fails

- **Symptom:** `chezmoi apply` stops with `[portable-install] ERROR: git clone timed out after 300s for external <path>` or `ERROR: git clone failed for external <path>`.
- **Cause:** a git-repo external directory exists and is empty (an interrupted clone). The pre-apply hook clones it so apply can pull. The clone is shallow: it replays that external's `.clone` args when they are set (OpenCode is `--depth 1`) and uses `--depth 1` when they are not (`zsh-autosuggestions`). It is bounded with `timeout --foreground` for 300 seconds so a stalled network cannot hang apply. The clone runs in its own session, and that session is killed when the bound fires, including a transport helper that would otherwise keep apply waiting on the hook's output. Set `DOTFILES_EXTERNAL_CLONE_TIMEOUT` to a number of seconds to change the bound. A machine without GNU `timeout` (stock macOS) runs this clone without a bound.
- **Fix:** check network access and re-run the install one-liner. On timeout or failure the hook removes the partial clone directory it created and leaves the pre-existing empty directory in place, so the next run retries the clone. To place it by hand, run `git clone` with that external's clone args into the empty directory, then `chezmoi apply`.

### Re-running a one-shot hook (run_once)

- One-shot hooks (`run_once_*`) run exactly once and skip on later applies. To force a hook to run again, reset chezmoi's script state:

  ```sh
  chezmoi state delete-bucket --bucket=scriptState
  ```

- **Warning:** this resets all script state, so it also re-triggers Tailscale enrollment (`run_onchange_after_03`). If you do not want to enroll, ensure `TAILSCALE_AUTHKEY` is unset before re-applying.

### dotdash service cannot find server.js

- Use the same `XDG_DATA_HOME` for the dashboard installer and `chezmoi apply`; the unit captures this path at apply time, defaulting to `$HOME/.local/share`.
- After moving the installation, reapply the unit, run `systemctl --user daemon-reload`, then `systemctl --user restart dotdash`.

### chezmoi apply does nothing

- Make sure you're in the correct source directory (`~/.local/share/chezmoi`)
- Run `chezmoi status` to see what would change before applying

### chezmoi warns: config file template has changed

- **Symptom:** every `chezmoi` invocation prints `chezmoi: warning: config file template has changed, run chezmoi init to regenerate config file` before its normal output.
- **Cause:** chezmoi re-renders `.chezmoi.toml.tmpl` on every run and compares it with the config template state saved at the last `chezmoi init`. The warning means the template changed since the config was last written, so `~/.config/chezmoi/chezmoi.toml` is stale and every run re-renders to something different. A common trigger: the template dropped a setting the old config still contains (for example the old `tailscale_authkey`), or `TAILSCALE_AUTHKEY` was persisted into the config by the legacy `setup` path.
- **Fix:** regenerate the config: `chezmoi init`. This re-renders `~/.config/chezmoi/chezmoi.toml` from the current template and refreshes chezmoi's saved config state. It touches no other home files and preserves saved prompt answers (`[data] name`/`email`/`gpg_signing_key`).
- **Note:** `chezmoi apply` does **not** regenerate the config file — the config is chezmoi's own, not a managed apply target. Only `chezmoi init` (or the install one-liner, which runs `init --apply`) rewrites it, so a stale config keeps warning until you run `chezmoi init`.

### Template variables missing

- Check `.chezmoi.toml.tmpl` for available variables
- Use `{{ if ... }}{{ end }}` guards to handle missing values gracefully

### Private files not appearing

- The `private_` prefix controls target file permissions (installed as 0600); it does **not** exclude files from Git.
- Whether a `private_*` file is tracked by Git is decided by `.gitignore` / `.chezmoiignore` patterns, not by the prefix. This repo's `.gitignore` lists `private_*`, so such files are kept out of Git.
- If a secret file is missing locally, the `.gitignore` pattern or the file itself changed — check `git status` (tracked status) and `chezmoi status` (installed status) before assuming the file was skipped.
- Long-term: do not rely on the `private_` prefix for secret management; keep secrets out of the repo entirely.

### Shell scripts failing on new machine

- Run the install one-liner first — it bootstraps chezmoi and applies all dotfiles:

  ```sh
  sh -c "$(curl -fsLS https://get.chezmoi.io)" -- init --apply aadil96/dotfiles
  ```

- If bootstrapping from a local clone, `./setup` still works but is the legacy path. Note that `./setup` writes any `TAILSCALE_AUTHKEY` into `$XDG_CONFIG_HOME/chezmoi/chezmoi.toml` (persisted), unlike the portable one-liner which keeps it env-only — prefer the one-liner; the next `chezmoi apply` re-render omits the key from the config; rotate the key if `./setup` was ever used with one.
- Verify `set -euo pipefail` is set in any new shell scripts you add
- If `chezmoi apply` asks `sudo` to reinstall `gpg-agent`, verify `gpgconf --list-dirs libexecdir`; `gpg-preset-passphrase` may already be installed there without being on `PATH`.

### zsh autosuggestions missing on Omarchy/Arch: login shell is bash

- **Symptom:** suggestions never appear while typing. `~/.zsh/zsh-autosuggestions` is present and `~/.zshrc` sources it, but new terminals are still bash.
- **Cause:** autosuggestions are wired only in `dot_zshrc.tmpl`. Omarchy and other Arch installs keep bash as the login shell. `run_once_before_00-prereqs` installs zsh and does not change that shell, so `~/.zshrc` never runs.
- **Fix:** `run_once_after_04-login-shell` runs once on Linux. On a terminal it asks `Switch your login shell to zsh? [y/N]` (default no) and runs `chsh` only if you answer `y`. Unattended installs (no TTY, or `DOTFILES_NONINTERACTIVE=1`) do not ask and do not run `chsh`. They print this command instead:

  ```sh
  chsh -s "$(command -v zsh)"
  ```

  `DOTFILES_LOGIN_SHELL=zsh` switches without the question (still through `chsh`). `DOTFILES_LOGIN_SHELL=skip` leaves the shell unchanged. The zsh path must already be a line in `/etc/shells`; the hook does not edit that file. If `chsh` fails, the hook prints a warning and apply still succeeds. Open a new login after the shell changes. The hook runs once; to offer the switch again, run `chezmoi state delete-bucket --bucket=scriptState` and then `chezmoi apply`. That reset also re-runs other one-shot hooks, so leave `TAILSCALE_AUTHKEY` unset if you do not want to enroll.

### chezmoi init fails with "not a directory"

- Ensure the source directory exists: `~/.local/share/chezmoi`
- If cloning fresh: `chezmoi init --apply https://github.com/aadil96/dotfiles.git`

### Dependency updates

Renovate (`renovate.json`) opens the weekly pull requests for mise pins in `dot_config/mise/mise.toml` and for GitHub Actions. The lock file is `dot_config/mise/mise.lock`, beside that config, so a pin bump updates the lock with the pin. Neovim `dot_config/nvim/lazy-lock.json`, font URLs under `.chezmoiexternals/` (Departure Mono), and the mise binary pin in `.chezmoiexternals/mise.toml.tmpl` stay manual. Refresh that pin from the release `SHASUMS256.txt`, and keep it equal to `MISE_VERSION` in `.github/workflows/ci.yml`.

### Starship 1.27.0 runs affected prompt code

- **2026-12-08:**
  - **Symptom:** every shell prompt runs starship 1.27.0. That release is affected by GHSA-r2hw-7cvg-2mf3 (High: the rust module executes a path built from an unvalidated `rust-toolchain` channel), GHSA-pm3v-fg6w-qmc6 (moderate), and GHSA-xx2g-fvcw-25r5 (low: terminal escape injection from repo content).
  - **Cause:** `dot_config/mise/mise.toml` pinned `starship = "1.27.0"`. [Starship v1.28.0](https://github.com/starship/starship/releases/tag/v1.28.0) (2026-12-06) fixes those three advisories.
  - **Fix:** the pin is 1.28.0, and `dot_config/mise/mise.lock` records that release. Run `mise install` or `chezmoi apply` to install it.

### Node.js 26.13.1 is affected by the December 2026 security release

- **2026-12-10:**
  - **Symptom:** the mise pin installs Node.js 26.13.1. That release is affected by the [December 9, 2026 Node.js security release](https://nodejs.org/en/blog/vulnerability/december-2026-security-releases): CVE-2026-143941, CVE-2026-143942, CVE-2026-143943, and CVE-2026-143948 (high), plus several medium severity issues.
  - **Cause:** `dot_config/mise/mise.toml` pinned `node = "26.13.1"`. [Node.js v26.15.0](https://github.com/nodejs/node/releases/tag/v26.15.0) (2026-12-09) fixes those issues.
  - **Fix:** the pin is 26.15.0, and `dot_config/mise/mise.lock` records that release. Run `mise install` or `chezmoi apply` to install it.

### mise install fails

- Check `dot_config/mise/mise.toml` for pinned versions
- Run `mise trust` on the config file first
- Retry a failed installation per tool with `mise install <tool>` (or run `mise install` again); the mise binary lives at `~/.local/bin/mise`
- If apply stops while downloading `~/.local/bin/mise` with a checksum error, the pin in `.chezmoiexternals/mise.toml.tmpl` and the release `SHASUMS256.txt` disagree. Copy the raw-binary checksums for `linux-x64`, `linux-arm64`, `macos-x64`, and `macos-arm64` from that file, and keep `$version` equal to `MISE_VERSION` in `.github/workflows/ci.yml`.
- If the install is skipped entirely, check whether `DOTFILES_TEST_SKIP_PACKAGES=1` is set (test-only escape hatch, not for normal installs).
- If apply appears hung on one package, see [mise install stalls on a package](#mise-install-stalls-on-a-package).

### mise install stalls on a package

- **Symptom:** `chezmoi apply` (or the install one-liner) appears hung after most tools installed, usually while fetching one npm package. The install log stops growing, and retrying later with npm or a plain `mise install` completes it.
- **Cause:** a single package download had no per-tool time bound, so one stalled connection held the whole `mise install`. Other release downloads slowing down are ordinary network variance; only the stall blocks progress.
- **What the hook does now:** `run_onchange_after_01-install-packages` bounds the whole install (1,800 seconds) and, on failure, lists the tools `mise ls --missing` still reports. Each missing tool is retried individually twice under a 900-second bound, logging `STALL/FAILED: <tool> (attempt N)`. npm-backed tools then fall back to `npm install -g`. GNU `timeout` provides the bounds when installed; every other host, including macOS without it, uses a portable runner that polls the attempt, sends TERM to its process group, watches both the leader and the group through the grace period, then KILLs the group so no command or helper survives unbounded. Override the limits with `DOTFILES_MISE_INSTALL_TIMEOUT` and `DOTFILES_MISE_TOOL_TIMEOUT`.
- **Recovery:** re-run the install one-liner. Completed tools are skipped, so only the missing tool is retried; use `mise install <tool>` to retry one tool directly.
- **npm fallback caveat:** the fallback is only used for `npm:` tools, runs `npm install -g <package>`, and then verifies the executable at `$(npm prefix -g)/bin/<binary>` (`openclaw`, `agentmemory-mcp`, `agentmemory`, `gemini`, `wrangler`, `aicommits`, `caveman-code`). An executable earlier on `PATH` does not count. A missing executable still fails the tool, and the global npm copy may differ from the mise pin and is not tracked by mise. Re-running `mise install` remains the source of truth. OpenCode is the registry tool `opencode` and installs from GitHub releases, so a failed download is retried with `mise install`.
- **Still failing:** follow [mise install fails](#mise-install-fails), check [Tool excluded during install](#tool-excluded-during-install), and for CI or sandbox lanes see [Full sandbox lane fails after mise install](#full-sandbox-lane-fails-after-mise-install). A downgrade after re-running apply is covered by [chezmoi apply downgrades agentmemory, cloudflared, or OpenClaw](#chezmoi-apply-downgrades-agentmemory-cloudflared-or-openclaw).

### mise install result is always reported honestly

- The install hook never exits 0 after a failed install. When `mise install` fails it keeps the exit status and stderr of `mise ls --missing`; if that listing itself fails, the hook stops immediately with `ERROR: cannot list missing tools: … exited N` instead of reading empty output as success.
- After the per-tool retries and npm fallbacks, the hook runs `mise install` once more as the final authority. Only a successful final run exits 0. A failed final run exits 1 and names what is still missing, or prints the final install error when no tool is reported missing — an empty missing list never implies success.
- A tool the npm fallback satisfied but mise still reports is listed as `provided by the global npm fallback; mise still reports it missing` and the install still fails, because mise itself did not complete. Fix that tool's download or install it with `mise install <tool>`, then re-run.

### Stale ~/.zprofile shadows node

- **2026-11-23:** An installer leftover `~/.zprofile` prepended a hardcoded Node 26.6.0 path and shadowed mise. That file is not managed. Mise shims own `node`. If `node` is not the mise binary, remove the stale `~/.zprofile` and check `mise which node`.

### Neovim rewrote lazy-lock.json after apply

- **Symptom:** right after an install or `chezmoi apply`, `~/.config/nvim/lazy-lock.json` no longer matches the repository copy — `chezmoi diff` shows plugin commits that the repo does not record, or plugins appear that the repo never added. On another run, apply restores the repository version and the change disappears.
- **Cause:** the lockfile has two writers. lazy.nvim installs missing plugins at startup and rewrites `lazy-lock.json` with whatever commits it checked out, while chezmoi installs the repository copy. A machine still running an older `lazy.lua` (without `install.missing = false`), or a session where plugins were updated or installed manually, produces that drift.
- **Fix:** apply the repository version and let the helper converge:

  ```sh
  chezmoi apply ~/.config/nvim/lazy-lock.json
  dotfiles-nvim-lock status     # 0 identical, 3 lists the differing plugin names
  dotfiles-nvim-lock restore    # check installed plugins out at the managed commits
  ```

- If the divergence was a deliberate `:Lazy update`, do not restore it: run `dotfiles-nvim-lock sync`, review, and commit the source lockfile instead.
- Current configuration sets `install.missing = false`, so ordinary startup no longer writes the file. See [Neovim plugins and the managed lockfile](operations/nvim-plugins.md) for ownership, the update workflow, and the manual `:Lazy restore` / `:Lazy update` fallbacks.

### OpenCode automatic updates

- OpenCode uses `version = "latest"` and `auto_update = "24h"` in the global mise configuration. Mise checks at tool launches through shims/`mise exec`, or in the background at prompts in an activated shell. This is usage-triggered, not a daily scheduled job.
- `[settings] auto_update = true` controls mise itself; it does not update installed tools.
- Updates respect mise's release-age policy. Offline or failed updates keep the installed version; inspect failures with `mise doctor`. Project pins, CI, and locked mode suppress automatic tool updates.
- To check immediately: `mise upgrade --no-prune opencode`. Open a new terminal or wait for the next prompt afterward. Existing OpenCode sessions keep their running version.
- Automatic updates move the live global lock entry. A later chezmoi apply can restore the repository's older lock entry; review and sync the OpenCode entry when maintaining dotfiles.
- Reference: [mise automatic tool updates](https://mise.jdx.dev/dev-tools/#automatic-tool-updates).

### Full sandbox lane fails after mise install

- The full Ubuntu lane installs every pinned tool once in `install-test.sh`; the negative and mock suites skip package installation because they test unrelated guard and hook behavior. Fast-lane success alone does not verify package installation.
- Each bootstrap has a 1,200-second timeout. The GitHub Actions job has a separate 75-minute limit. A completed install followed by rerun conflicts or API errors is a test failure, not an install timeout; inspect the first `FAIL:` line and the install log.
- `mise install` may add checksums and URLs for common platforms to `mise.lock`. Refresh the source lock with `mise -C dot_config/mise lock` and commit the generated metadata; this resolves lock entries without installing tools. Run the refresh with the same mise release CI uses. mise 2026.11.3 fills in per-platform checksums that older releases left blank, so a lock written by an older mise fails the rerun check. The same release also stopped recording checksums for `ubi` tools and drops old `ubi` checksum entries. Supabase therefore uses `github:supabase/cli`, which still pins all 11 platforms on v3.4.0. Musl and baseline targets share the matching Linux, macOS, or Windows archive; none of those archives disappeared. The release checksum file is `checksums.txt` (it was `supabase_<version>_checksums.txt` on v2), and the locked hashes match it. v3 no longer ships a separate `supabase-go` binary. Prefer `github:` over `ubi:` for new tools. See the [Mise lock command](https://mise.jdx.dev/cli/lock).
- If the full-lane lock assertion fails, compare `/home/tester/.config/mise/mise.lock` with `dot_config/mise/mise.lock`; the second install will stop at the conflict guard until the generated lock is committed.
- **2026-11-23:** `mise install` re-resolves `version = "latest"` and rewrites the deployed `mise.lock` (observed: chezmoi 2.72.1 in the lock became 2.74.1). The next `chezmoi apply` then stops with `.config/mise/mise.lock has changed since chezmoi last wrote it?` and, without a TTY, `could not open a new TTY`. `[settings] locked = true` makes install use the committed lock and not write it. `mise lock` and `mise upgrade` still update the lock on purpose; commit that result. Do not drop the lock or force the apply.
- Sandbox suite scripts run as root, but installer commands run as `tester`. For lock checks, use `/home/tester` paths; `$HOME` in the suite script points to `/root`.
- CI runs the sandbox lanes. A local run is opt-in diagnosis only: `SANDBOX_SOURCE=worktree tests/sandbox/run.sh --distro ubuntu --full`. Check the last `mise ... fetching` line and registry/network access when the bootstrap itself times out.
- GitHub API rate limits can block release lookups even after `mise install` has begun. Set `MISE_GITHUB_TOKEN` in the host environment before running the full sandbox; the runner passes it into Docker only when set. Never paste the token into command arguments or logs.

### Tool excluded during install

- Compatibility exclusions are reported, not hidden: install logs `[portable-install] EXCLUDED: <tool>: <reason>` for any tool skipped because the platform does not support it.
- Example: `vagrant` is excluded when absent from configured official repositories; third-party repos are not added automatically.
- Re-run the installer and inspect the log output if you expect a tool and do not see it.

### Omarchy: `.bashrc`, alacritty or starship config not applied

- **Cause**: On Omarchy (`~/.local/share/omarchy` exists), `.chezmoiignore.tmpl` skips `~/.bashrc`, `~/.config/alacritty/` and `~/.config/starship.toml`. Omarchy owns these files: its `~/.bashrc` sources `~/.local/share/omarchy/default/bash/rc`, and its theme switcher rewrites the terminal and prompt config. Replacing them breaks Omarchy's shell and theming.
- **Fix**: This is expected. zsh (`~/.zshrc`) is still managed. To manage those three files from this repo anyway, run the apply with `DOTFILES_OMARCHY_MODE=dotfiles`. The conflict guard still stops on each file that differs, so nothing is overwritten without consent.

### Arch/Omarchy: prerequisite install fails with "target not found" or a 404

- **Cause**: The prereqs hook installs with `pacman -S --needed` and does not refresh the sync databases first. Refreshing without upgrading (`pacman -Sy` then `-S`) is a partial upgrade, which Arch does not support, and Omarchy routes upgrades through `omarchy update`.
- **Fix**: Run a full upgrade (`omarchy update` on Omarchy, `sudo pacman -Syu` on plain Arch), then re-run the install.

### Untracked files in the source checkout appear in `$HOME`

- **Cause**: chezmoi deploys every non-dot entry in the source directory unless `.chezmoiignore.tmpl` excludes it. `.gitignore` does not apply. A local `npm install` in the checkout created `~/node_modules/` this way.
- **Fix**: `node_modules` and `SESSION_STATE.md` are now ignored. Add any other repo-only working file to `.chezmoiignore.tmpl`. chezmoi does not delete previously deployed copies such as `~/node_modules`; remove them by hand after checking they are not used.

### systemd units not installed (container/WSL)

- User systemd units under `dot_config/systemd/user/**` are only installed when Linux has a working systemd service manager (`.chezmoiignore.tmpl` checks that PID 1 is systemd).
- `dot_config/systemd/system/**` (the Ollama system unit and its README) is never installed into the home directory. Copy the rendered unit from the chezmoi source into `/etc/systemd/system` as that README describes.
- Containers and WSL without systemd skip user systemd units and service activation but still complete installation.
- Check with `ps -p 1 -o comm=`; if it is not `systemd`, units are intentionally skipped.

### Git signing not enabled

- Git signing is only enabled when a key is explicitly configured (`GPG_KEY` or saved config) and locally present.
- The gpg-preset systemd service only enables when `gpg --list-secret-keys` finds the configured key; otherwise the service is skipped.
- Two stages matter. `dotfiles-migrate gpg-restore --apply` proves the key with a signed commit in a throwaway repository but writes no Git config. The `run_onchange_after_02-enable-gpg-preset` hook writes `commit.gpgsign = true` into the managed `~/.config/git/portable-signing.conf` and enables `gpg-sign-preset.service`; that hook is what activates signing.
- On a fresh machine the **install hook wins**: after `chezmoi apply` with a configured, locally present key, signing is on even if you never ran `git config`. If the key is configured but absent locally, the hook leaves signing off; restore the key and re-apply.
- Set `GPG_KEY` at install time (or in saved config) and ensure the secret key exists locally, then re-apply.

### OpenCode still installs from npm

- **Symptom:** `mise.lock` still records `npm:@opencode/cli` (2.0.32), `mise install` runs that package's postinstall, or install stops until `@opencode/cli` is allowed to build. A musl host then gets the glibc npm binary.
- **Cause:** the tool id `npm:@opencode/cli` always installs from npm. Since mise 2026.12.4 ([jdx/mise#16527](https://github.com/jdx/mise/pull/16527)), registry `opencode` at 2.2.0 and newer installs from GitHub releases of [anomalyco/opencode](https://github.com/anomalyco/opencode), with checksums, attestations, and musl builds. 2.0.x and 2.1.x stay on npm.
- **Fix:** the config is `opencode = { version = "latest", auto_update = "24h" }`. The lock resolves that to [v2.5.1](https://github.com/anomalyco/opencode/releases/tag/v2.5.1) on `github:anomalyco/opencode`. Refresh with mise 2026.12.6 (`mise -C dot_config/mise lock --bump opencode`) and delete any leftover `npm:@opencode/cli` entry. linux-x64, linux-arm64, macos-x64, and macos-arm64 checksums match that release's `SHA256SUMS`.

### `opencode` still launches OpenCode v1

- OpenCode 2.2.0 and newer is the registry tool `opencode`. Mise installs it from GitHub releases; the lock resolves `latest` to [v2.5.1](https://github.com/anomalyco/opencode/releases/tag/v2.5.1) (`github:anomalyco/opencode`).
- Remove a legacy `github:anomalyco/opencode` entry and any `npm:@opencode/cli` entry so an older build cannot take precedence on `PATH`. Versions 2.0.x and 2.1.x are still npm-only.
- Apply the mise config and lockfile, run `mise install opencode`, then open a new terminal. Verify with `mise which opencode` and `opencode --version`.
- The GitHub release is a prebuilt archive, so the config has no `allow_builds` entry. That exception belonged to the npm package's postinstall.
- V2 zsh completion uses `opencode --completions zsh`; remove the old v1 yargs completion block when migrating.

### agentmemory appears to lose memories

- Do not delete `$HOME/data/state_store.db` or `$HOME/data/stream_store`. On this installation, both are directories containing persistent records. Package versions live elsewhere under mise.
- The background server is the existing **systemd user service** `agentmemory.service`, with `WorkingDirectory=$HOME` and `ExecStart` pointing to the mise shim. Inspect it with `systemctl --user cat agentmemory.service` and `systemctl --user status agentmemory.service`; do not start a second server to repair it.
- Before upgrading, stop the service and back up both data directories, `$HOME/.agentmemory` settings and private engine, `$HOME/.config/agentmemory`, and the mise and connector configurations. Confirm the service has stopped before copying. Preserve the previous package versions for rollback.
- Compare record IDs and contents against the backup, not only dashboard totals. The dashboard's **Memories** number counts latest versions; its **including older versions** number includes history. Semantic records are a separate collection. These counts are not interchangeable.
- **Verified 2026-10-06:** the pre-upgrade backup contained 5,624 memory versions (633 latest) and 4,617 semantic records. After upgrading, all old memory, semantic, lesson, and session IDs survived; all 5,624 old memory records were unchanged. The live store then showed 5,625 memory versions (634 latest) and 4,624 semantic records. An earlier reported 9,000+ counter remains unreconciled; do not claim its meaning is established or that records were deleted from the new display alone.
- The repair backup is `$HOME/.agentmemory/backups/repair-20261006-210439`. Before the first restart, all 15,106 original data files matched the backup by SHA-256.
- Confirm reachability with `curl -fsS http://localhost:3111/agentmemory/livez`. Protected health, flags, and memory endpoints require the existing server secret; an unauthenticated 401 does not mean the service is broken. Do not print secrets in logs or paste them into commands.

### agentmemory tools disappear or the service repeatedly restarts

- Verify both selected packages with `mise ls --installed`, `mise which agentmemory`, and `mise which agentmemory-mcp`. The 2026-10-06 repair upgraded both `npm:@agentmemory/agentmemory` and `npm:@agentmemory/mcp` from 0.9.28 to **0.9.30**. Its pinned private iii engine is **0.22.1**; the older 0.9.28 release used 0.11.2. Recheck the selected release before applying version-specific advice.
- The Codex connector previously launched `npx -y @agentmemory/mcp` and timed out after 30 seconds. It now launches the installed mise shim, `$HOME/.local/share/mise/shims/agentmemory-mcp`, without package downloads. In TOML, use the expanded absolute home path: a quoted `$HOME` is not shell-expanded. Fresh verification initialized version 0.9.30 in 0.12 seconds and listed 54 tools. Reconnect the connector or restart its host after changing this configuration.
- **Separate service startup bug:** the 0.9.30 launcher requires viewer readiness within 15 seconds. The server could already return `status: ok` while the viewer was still loading; observed full readiness took about 32 seconds. The launcher exited early, causing the systemd service to restart.
- The local repair extended the installed `dist/cli.mjs` calls to `waitForAgentmemoryReady(120e3)` and updated the timeout messages. It retained the readiness check. A deterministic check reproduced a 32-second startup failing with the old 15-second limit and passing with 120 seconds; the service then became fully ready with zero restarts.
- This is a **local installed-package patch**, not an upstream fix or a dotfiles-managed patch. Reinstalling or replacing the package can remove it. Inspect `journalctl --user -u agentmemory.service` for the exact readiness error before repeating the repair. Review a newer release before carrying the patch forward.
- Agentmemory uses its private `$HOME/.agentmemory/bin/iii`. If doctor finds a separate binary on `PATH`, choose **Skip** when the running process already uses the private copy. That warning alone does not justify reinstalling the engine.
- Mise rejected 0.9.30 because the release lacked provenance present on earlier releases. The repair checked publisher identity, upstream `v0.9.30`, npm tarball checksums, package versions, and the MCP entrypoint against source before adding exact-version `trust_policy_excludes` for the reviewed packages. Do not disable trust checks globally or copy exceptions blindly to another release.
- `@agentmemory/mcp@0.9.30` depends on `@agentmemory/agentmemory` with the range `~0.9.30`. A fresh install therefore resolves the newest 0.9.x core, not 0.9.30. Existing machines are unaffected because their machine-local aube lock keeps the version they already installed. On 2026-11-07 a fresh install failed with `trust downgrade for @agentmemory/agentmemory@0.9.32`. Before `@agentmemory/agentmemory@0.9.32` was added to the MCP tool's excludes, these checks matched:
  - upstream tag `v0.9.32` points to the npm `gitHead` (`0da38f1`);
  - the GitHub release by `rohitg00` predates the npm publish by the same `rohitghumare` account that published 0.9.30;
  - the packed tarball integrity matches the registry.

  The resulting MCP (core 0.9.32) worked against a 0.9.30 server. That exact-version exclude did not cover the next core release.
- **2026-11-22:** mise 2026.11.12 fails a fresh install of `npm:@agentmemory/mcp@0.9.30` with `trust downgrade for @agentmemory/agentmemory@0.9.33 (trustPolicy=no-downgrade): earlier published version 0.7.0 had provenance attestation but this version has no trust evidence`. The `~0.9.30` range resolves the newest 0.9.x core. 0.9.30 and 0.9.33 both lack `dist.attestations` (the attestations URL is 404). 0.9.33 was not pinned: `gitHead` is null, the npm publish is only seconds from the GitHub release (too soon for `.github/workflows/publish.yml` to build and test), and there is no provenance. The publisher is still `rohitghumare`, the GitHub release is still `rohitg00`, the tarball integrity matches the registry, there are no install scripts, and `packages/mcp` `bin.mjs` is byte-identical to 0.9.30. The newest pair that still has SLSA provenance is **0.9.31**. Both attestations name `.github/workflows/publish.yml` on `refs/tags/v0.9.31` at commit `c5b8ebfb32eb6a08fe301d3bb75840f3597b66c8`, the same commit as the GitHub release. `mcp@0.9.31` depends on `@agentmemory/agentmemory@0.9.31` exactly, and its `iii-sdk` is 0.25.0. Both mise entries were pinned to 0.9.31 with no `trust_policy_excludes`. A fresh `mise install` of those two tools with mise 2026.11.12 succeeded.
- **2026-11-23:** Laptops already running 0.9.32 stay there. Pinning the source back to 0.9.31 would downgrade them and can break stored data, so both `npm:@agentmemory/agentmemory` and `npm:@agentmemory/mcp` are exact `0.9.32`. That release has no npm provenance, and mise `trustPolicy=no-downgrade` rejects it. The exception is `trust_policy_excludes` for `@agentmemory/agentmemory@0.9.32` and `@agentmemory/mcp@0.9.32` only, not the package name. `mcp@0.9.32` depends on `@agentmemory/agentmemory@0.9.32` exactly. Remove those excludes after a release newer than 0.9.32 publishes SLSA provenance, then pin both tools to that release and run `mise lock`. The user service is `Type=forking` with `TimeoutStartSec=180` and `ExecStop=agentmemory stop`, because the 0.9.32 CLI exits after its Worker Compose daemon is ready and `Type=simple` treats that exit as a failure. `AGENTMEMORY_LLM_PROVIDER=gemini` and `EMBEDDING_PROVIDER=gemini` are set on the unit; 0.9.32 no longer infers providers from API keys, and the embedding provider must stay gemini so it matches the existing 768-dim index. Keys stay in the EnvironmentFile.

### agentmemory doctor reports missing Gemini embeddings

- Check the live configuration before changing keys. In the verified 0.9.30 service, `/agentmemory/config/flags` returned `provider: "llm"` and `embeddingProvider: "gemini (768 dims)"`; Gemini embeddings were active.
- The 0.9.30 doctor and status commands incorrectly compared the provider description with the literal string `"embeddings"`. A valid Gemini description therefore appeared as missing or BM25-only.
- The local CLI repair accepts a nonempty provider description except `"none"` and `"bm25-only"`, and status prints the actual description. Checks covered Gemini, local, legacy, and absent-provider cases. Verified output: `Embeddings: ✓ gemini (768 dims)`. No API keys changed.
- This display repair also lives in the installed `dist/cli.mjs` and can be overwritten by reinstall. Keep the existing `GEMINI_API_KEY` configuration; do not add unrelated provider keys based on the false diagnostic.
- Failed endpoint reads can also produce misleading labels. Before the upgrade, doctor's health, flags, and graph requests returned 404, which it converted into unknown health, no provider, and an empty graph. Treat these as failed diagnostics until the response and live service logs establish the cause.

### chezmoi apply downgrades agentmemory, cloudflared, or OpenClaw

- **Symptom:** after `chezmoi apply`, agentmemory falls back to an older release, or `openclaw` reports `uses newer schema version 22; this build supports 16` and refuses to open `~/.openclaw/state/openclaw.sqlite`.
- **Cause:** the live `~/.config/mise/mise.toml` and `mise.lock` were upgraded in place, while the chezmoi source still pinned the older versions. For `version = "latest"` tools such as OpenClaw, the lockfile entry decides the installed version, so an old lock entry reinstalls an old build.
- **Check:** `chezmoi diff ~/.config/mise/mise.toml ~/.config/mise/mise.lock`. Lines that would lower a version mean the source is behind.
- **Fix:** copy the live versions, trust excludes, and platform checksums into the source. Leave out machine-local `aube = { path = "locks/..." }` lines. Then run `tests/template-checks/check.sh`.
- A long-running shell can keep an uninstalled tool's install directory on `PATH`. Open a new shell, or run `hash -r`, so lookup falls through to `~/.local/share/mise/shims`.

### Brewfile not applying

- Homebrew is macOS-only in the portable install; the entire Brewfile is wrapped in `if OS.mac?` so Homebrew does not resolve its taps or casks on Linux.
- Run `brew bundle --file ~/.config/brew/Brewfile`
- The brew hook (`run_onchange_after_00`) triggers on Brewfile changes

### brew bundle fails on Linux (untrusted tap)

- **Symptom:** the `run_onchange_after_00-install-brew` hook exits non-zero on Linux with `Error: Refusing to load cask hashicorp/tap/hashicorp-vagrant from untrusted tap hashicorp/tap.`, which aborts the `run_onchange_after` chain so later hooks (`01-install-packages`, `02-enable-gpg-preset`, `03-tailscale`) never run.
- **Cause:** `brew bundle` resolves taps and casks *before* applying the per-line `if: OS.mac?` guards in the Brewfile, and Homebrew does not honor a per-line `trusted: true` in this case. Every Brewfile entry is macOS-only, so there is nothing for Linux to install.
- **Fix:** the hook exits early on non-macOS (`uname -s != Darwin`), and the entire Brewfile is wrapped in `if OS.mac?` so manual `brew bundle` also skips these entries before resolution. Apply the updated Brewfile with `chezmoi apply ~/.config/brew/Brewfile`, then retry. On macOS, if Vagrant requires trust, use the narrower `brew trust --cask hashicorp/tap/hashicorp-vagrant` before retrying.

### Tailscale not connecting

- Tailscale enrollment is explicit opt-in: set `TAILSCALE_AUTHKEY` at install time to enroll. It is a runtime env var only — never persisted or written to generated files.
- Without `TAILSCALE_AUTHKEY`, the Tailscale binary is not installed and no enrollment happens.
- `TAILSCALE_SSH=1` and `TAILSCALE_ACCEPT_ROUTES=1` opt into remote SSH access / advertised routes on `tailscale up`; both are off by default.
- Enrollment runs via the `run_onchange_after_03` hook, gated on systemd as PID 1. After fixing the auth key, re-trigger it: `chezmoi state delete-bucket --bucket=scriptState` (this also re-triggers other hooks) or change the hook file, then re-apply with `TAILSCALE_AUTHKEY` set (the key is read at runtime, never written to disk).
- Nightly enrollments are intentionally not automatic — do not set remote SSH or accepted-routes flags unless you want them.

### CI failures (ShellCheck)

- ShellCheck runs on all `*.sh` files in PRs
- Fix shellcheck warnings before merging

### markdownlint failures

- Config in `.markdownlint.yaml`
- Run locally: `markdownlint '**/*.md' --ignore .opencode/node_modules`

### chezmoi external resources not refreshing

- Run `chezmoi apply --refresh-externals` to force refresh
- External resources defined in `.chezmoiexternal.toml`
- The mise binary at `~/.local/bin/mise` is the GitHub release pinned in `.chezmoiexternals/mise.toml.tmpl` (the same version as `MISE_VERSION` in CI). chezmoi verifies `checksum.sha256` against that release's `SHASUMS256.txt` before writing the file. `refreshPeriod` is `0s`, so a cached URL is not downloaded again. A pin bump changes the URL, which is downloaded once.
- Apply installs that pin when the file is missing, or when `mise --version` prints a leading `YYYY.M.P` older than the pin. Comparison is numeric, so `2026.1.0` is older than `2026.12.8`. A binary that reports the same version or a newer one is left alone. A stale external once overwrote a newer mise and broke mise's minimum-version check; equal or newer binaries are not replaced.
- If `~/.local/bin/mise --version` fails, or it prints no leading `YYYY.M.P`, apply still succeeds and leaves the file in place. Delete `~/.local/bin/mise` and run `chezmoi apply` to install the pin. Do the same to replace a newer self-updated binary with the pin.
- If apply stops with `.local/bin/mise has changed since chezmoi last wrote it`, chezmoi installed this file and it was later replaced with an older binary. An unattended run cannot answer the prompt. Remove the file and apply again to install the pin. A newer binary is not an external target, so that prompt does not apply to it.
- **2026-11-23:** Departure Mono is downloaded from the GitHub release, not `departuremono.com`. CI runs were failing with `Get "https://departuremono.com/assets/DepartureMono-1.422.zip": dial tcp 67.205.0.172:443: i/o timeout`. The pin is [v1.500](https://github.com/rektdeckard/departure-mono/releases/tag/v1.500) (`DepartureMono-1.500.zip`). That zip nests files under `DepartureMono-1.500/`, so the external sets `stripComponents = 1` and excludes `**/LICENSE` and `**/README.md`. `~/.fonts` still receives `DepartureMono-Regular.otf`, `.woff`, and `.woff2`.

### Dev Container not building

- Dockerfile uses `mcr.microsoft.com/devcontainers/base:debian-13`
- Ensure Docker is running and has network access

### Agent commits hang on GPG passphrase prompt

- **Cause**: `commit.gpgsign=true` and `gpg-agent` cache expires → `pinentry-curses` seizes the TTY agent (opencode/codex) uses. Visible as a frozen commit.
- **Fix**: Ensure the preset script ran: `~/.local/bin/gpg-sign-preset`. Run it manually to verify.
- **If keyring locked** (e.g., headless/SSH before graphical login): `secret-tool lookup service gpg-signing keygrip <grip>` will fail. Log in graphically, or unlock gnome-keyring with `gnome-keyring-daemon --unlock`.
- **Verify signing works**: after preset, run `echo test | gpg --batch --sign -u C8B994F19E7D34D9` — should succeed with no prompt. Check `git log --show-signature` for "Good signature".

### Migration archive will not download or unlock

- **Symptom**: the Google Drive connector stops or returns a tiny HTML file above the large-file threshold, the direct URL opens a Google sign-in page, and `unzip` fails on the downloaded archive with `unsupported compression method 99`.
- **Cause**: Drive serves large binaries behind a sign-in and virus-scan confirmation page, so the connector receives HTML instead of file bytes. Separately, Info-ZIP `unzip` cannot read WinZip AES entries, and `7z` is not installed by default.
- **Fix**: download from a signed-in browser session, verify `stat -c '%s'` and `sha256sum` against the published size and digest, then unlock and stage in one pass. Full steps in [docs/operations/migration.md](operations/migration.md).
- **Never** pass the archive password as an argument (`7z -p"$PW"`, `--passphrase "$PW"`): it appears in `ps`, in shell history, and in logs. Use a prompt or stdin, and `unset` the variable afterwards.

### Migration staging restarted from the beginning

- **Symptom**: an interrupted `dotfiles-migrate stage` starts extracting the first entry again, or the partial `<dest>/tree` looks complete but a later copy fails or misses files.
- **Cause**: staging left no run status, so it could not distinguish a partial tree from a finished one and had to start over.
- **Fix**: re-run the same archive with `--resume`:

  ```sh
  dotfiles-migrate stage "$ARCHIVE" "$HOME/migration/staging" --resume
  ```

  Read `<dest>/.dotfiles-migrate/status` and `error.txt` first. `started`, `extracted`, and `failed` are all safe to resume; `failed` means the tree is incomplete, so fix the reported cause before resuming. A different archive digest, or an already `validated` destination, is refused until you pass `--force`, which clears the staged tree and state. See [Staging the archive safely](operations/migration.md#staging-the-archive-safely).

### Staging resume refuses a tree identity token

- **Symptom**: `dotfiles-migrate stage <archive> <dest> --resume` exits 2 with
  `refusing to replace ...: it already exists and is not a tree this tool owns`,
  even though `.dotfiles-migrate/status` says `failed` and the archive digest matches.
- **Cause**: the ownership marker records the archive, but the directory at
  `<dest>/tree` is not the one this run created. A partial tree moved aside and a
  different directory put in its place (or a copied state directory next to a fresh
  tree) no longer carries the matching in-tree token
  `<dest>/tree/.dotfiles-migrate-tree-id`, whose value must equal
  `.dotfiles-migrate/tree-id`. The tool never validates or chmods such a tree.
- **Fix**: keep the directory as it is and start again with `--force`, which moves
  it to `<dest>/tree.replaced-<UTC-time>` without deleting it, or restore the tree
  that belongs to this state. Nothing is repaired in place.

### Staging resume refuses a recovery path or recovery directory

- **Symptom**: `dotfiles-migrate stage <archive> <dest> --resume` exits 2 with
  `refusing recovery path ...` or `refusing recovery directory ...: it is a symlink`.
- **Cause**: a per-entry resume replays paths recorded in
  `.dotfiles-migrate/progress.tsv`, and copies from the
  `.dotfiles-migrate/extract.tmp` workspace. A path that is absolute, contains
  `..`, begins with `-`, is not normalized, or is absent from the freshly rebuilt
  member list could direct a create or copy outside `<dest>/tree`; a symlinked
  workspace could redirect the same copy. Both are tampering, not ordinary
  interruption.
- **Fix**: inspect `.dotfiles-migrate/progress.tsv` and `extract.tmp`, then restart
  with `--force` (which moves any existing tree aside without deleting it). The
  tool validates every recorded path before copying anything, so a refused run
  writes nothing outside the staging destination and leaves the tree unchanged.

### Staging refuses a symlinked or malformed archive digest

- **Symptom**: staging exits 2 with
  `refusing staging state entry 'archive.sha256': it is not a regular file` or
  `... it does not hold exactly one SHA-256 digest`.
- **Cause**: `.dotfiles-migrate/archive.sha256` must be a regular file holding one
  64-hex SHA-256 with optional surrounding whitespace. The value is echoed in
  digest-mismatch diagnostics, so a symlink or malformed entry could leak
  unrelated file content. The tool refuses it without printing the entry.
- **Fix**: restore the recorded digest as a regular file, or reset the stage with
  `--force`. Diagnose with `stage_status`/`stage_files` in the test harness rather
  than reading the entry directly.

### Neovim lock sync or restore refuses a malformed lockfile

- **Symptom**: `dotfiles-nvim-lock sync` exits 1 with `cannot parse <path>: ...` and
  does not copy; or `dotfiles-nvim-lock restore` exits 1 with
  `could not install the managed lockfile before restoring plugins`.
- **Cause**: `sync` parses both the live and managed lockfiles before deciding,
  because an unparseable live file is not drift and would overwrite a valid
  managed lock. `restore` copies the managed lockfile between its two nvim passes;
  if that copy fails, it rolls the pre-run live lockfile back from the snapshot
  instead of leaving a partial file.
- **Fix**: repair the malformed lockfile (or run `dotfiles-nvim-lock status` to see
  which file is unparseable), then re-run. A failed restore reports whether the
  pre-run lockfile was restored; if it could not be, the kept snapshot path is
  printed and must be moved back manually.

### Merge-report conflict copies failed

- **Symptom**: `merge-report` prints `could not copy the staged/live version of
  <path>` and `copy failed`, and exits 3 even though every conflict has a rule.
- **Cause**: both versions of a conflict are evidence, so a rule is not allowed to
  resolve a path whose copy could not be written. A full or read-only conflicts
  directory, or an unwritable path inside it, fails the copy. An output directory
  that cannot be used at all is refused with exit 2 before any copy.
- **Fix**: name a fresh, writable `--conflicts-dir` and re-run; the failed paths
  stay in `Manual follow-up` until both copies exist. Re-check the copies with
  `diff` before recording a rule.

### Keyring empty after a restore

- **Symptom**: `git commit -S` fails with `gpg: signing failed: No secret key`, or `gpg --list-secret-keys` prints nothing after the dotfiles were restored.
- **Cause**: the backup included the key files but they were never imported into the live keyring. This is missing key material, not a signing-configuration problem; changing `commit.gpgsign` or `user.signingkey` does not create the key.
- **Fix**: dry-run the restore, apply it, then rely on the probe's classified result:

  ```sh
  dotfiles-migrate gpg-restore "$HOME/migration/staging/gpg"
  dotfiles-migrate gpg-restore "$HOME/migration/staging/gpg" --apply
  git config --global user.signingkey "<fingerprint>"
  ```

  `--apply` prints only a classified result (`good signature`, `WARN` unsigned, or `FAIL`) and never the raw probe log. On a fresh machine the chezmoi hook enables `commit.gpgsign` after apply when the key is configured and present, so the manual `git config` is optional there. Full steps, including the disposable-repository check and existing-keyring handling, are in [GPG keyring restore and Git signing](operations/migration.md#gpg-keyring-restore-and-git-signing).

### gh CLI returns HTTP 401 after a restore

- **Symptom**: `gh` commands fail with `HTTP 401: Bad credentials`, or `gh auth status` reports `The token in .../hosts.yml is invalid`, right after the dotfiles were restored. `git push` over SSH still works, and a connected GitHub integration can still read the repository.
- **Cause**: the saved CLI credential in `~/.config/gh/hosts.yml` is invalid, expired, or missing. It is not a repository permission problem, and it is not proof that the restore failed: the integration holds a separate authorization, so a working integration says nothing about the CLI token.
- **Fix**: run the credential check; it separates a rejected token (exit 2) from an unreachable network (exit 3), and a credential copied into the staging directory is also exit 2:

  ```sh
  dotfiles-migrate verify --credentials
  gh auth login -h github.com
  gh auth status
  ```

  `gh auth login` needs a browser-capable session, and only a `FAIL saved token rejected by GitHub` calls for it. A `WARN api.github.com unreachable` row (exit 3) is a network problem, not a credential problem: logging in again cannot fix it. A `FAIL staged credential` row (exit 2) means a token, key, or `hosts.yml` sits inside the staging directory; remove it before sharing the backup. Full steps are in [Credential health after restore](operations/migration.md#credential-health-after-restore).

### AgentMemory tools missing after a restore

- **Symptom**: after restoring a machine, an agent session has no AgentMemory tools at all, and `systemctl --user is-active agentmemory.service` reports `inactive`. Memory works again in a later session.
- **Cause**: three separate layers must line up, and a restore can leave any of them behind. The user service may be installed but not started; a started service may not have bound `localhost:3111` yet; and an agent host reads its MCP configuration only when a session starts, so a session that predates the registration never sees the tools.
- **Fix**: check all three, then start a new session:

  ```sh
  dotfiles-migrate verify --agentmemory
  systemctl --user status agentmemory.service
  ```

  The table separates the causes: `not active` is the service, `connection refused` with an active unit is the daemon or its startup, and `no agentmemory MCP entry` or `no recall response ... may predate` means the host registration or the session, not the service. `HTTP 401` on `/agentmemory/livez` is a healthy, protected service, not a failure.
- **Order the unit operations**: install (restore the unit, for example with `chezmoi apply`), then `systemctl --user daemon-reload`, then `systemctl --user enable agentmemory.service`, then `systemctl --user start agentmemory.service`. Do not run `enable --now` before the unit file exists. Exit codes: `0` working, `3` partial (including an active but disabled unit), `2` installed and enabled but not answering.
- **Note**: the unit is `Type=forking` with a 180-second start timeout, so re-check `status` before restarting it in a loop. Full steps are in [AgentMemory health after restore](operations/migration.md#agentmemory-health-after-restore).

### Extraction rejected absolute symlinks

- **Symptom**: staging stops on archive entries that are absolute symlinks, or the links land in the tree pointing at `/home/<old-user>/...` and break once the tree is copied to the new home.
- **Cause**: the archive was made under a different account or home path. The links are absolute, so they still name the old home; they are not corrupt files.
- **Fix**: rebase them in the staged tree, dry run first:

  ```sh
  dotfiles-migrate rebase-links "$HOME/migration/staging/tree" --old-home "/home/<old-user>"
  dotfiles-migrate rebase-links "$HOME/migration/staging/tree" --old-home "/home/<old-user>" --apply
  ```

  Only links whose old-home target exists after the rewrite are changed; escaping, dangling, and cyclic targets are listed with a reason and left alone. Full rules are in [Symlink and path rebase](operations/migration.md#symlink-and-path-rebase).

### Restored symlink points at a missing component

- **Symptom**: after a restore, a link resolves to nothing, or a restore would re-enable `snapd` or another service the host no longer runs. Typical targets are gstack runtime support, the CUA Driver, or a legacy Snap path.
- **Cause**: the archive did not carry that component, the component now installs somewhere else, or the service is retired on the target host. A link can be valid on the old machine and have no counterpart here.
- **Fix**: inventory the staged tree before applying it:

  ```sh
  dotfiles-migrate inventory "$HOME/migration/staging/tree" --old-home "/home/<old-user>"
  ```

  Read `Manual follow-up`: a missing target means copy it from the old machine, install the package, or add `--map OLD=NEW`. A `retired` row marked `DO NOT ENABLE` means the entry must be removed or relinked, never enabled. Current OpenClaw and AgentMemory install layouts are recognised automatically. Full rules are in [Dependency and retired-service inventory](operations/migration.md#dependency-and-retired-service-inventory).

### Restore found overlapping paths

- **Symptom**: after a restore the live home still holds the old version of paths the
  backup also carried, and you cannot tell which overlaps were identical, which were app
  state, and which were real disagreements.
- **Cause**: a restore never overwrites a live file blindly, so every overlap looks the
  same from the outside. Classifying them needs a byte comparison before anything is
  written, plus somewhere to keep both versions of a genuine difference.
- **Fix**: run the read-only report before copying anything live:

  ```sh
  dotfiles-migrate merge-report "$HOME/migration/staging/tree" "$HOME" \
    --conflicts-dir "${TMPDIR:-/tmp}/dotfiles-conflicts"
  ```

- Read `CLASS`: `IDENTICAL` overlaps need no decision, `NEW` paths are simply added,
  `LOCAL-STATE` paths are machine state that must never be overwritten, and `CONFLICT` is
  the only class that needs work. Each conflict keeps both versions as
  `<conflicts-dir>/<relpath>.staged` and `<conflicts-dir>/<relpath>.live`; diff those two
  files, then record the decision in a rules file (`identical`, `prefer-staged`,
  `prefer-live`, `skip`) instead of editing the live tree by hand.
- A conflicts directory inside the live root is refused with exit 2, and nothing is
  created. With the default staging layout that means `--conflicts-dir` is required
  whenever the live root is `$HOME`.
- Exit 3 means at least one conflict is still unresolved; the `Manual follow-up` list names
  each one and the two files to compare. Exit 0 means every conflict is resolved and
  nothing was written to the live root.
- Do not "fix" an unresolved conflict by deleting the live file or by copying the staged
  tree over the home directory. Both discard the version the report just preserved. See
  [Conflict report and merge rules](operations/migration.md#conflict-report-and-merge-rules).
