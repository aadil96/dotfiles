# dotfiles

This repository contains my personal dotfiles, managed with [chezmoi](https://www.chezmoi.io/), and designed for seamless use across local, containerized, and cloud development environments. It is structured to work out-of-the-box with:

- **chezmoi**: For dotfile management and templating
- **DevPod**: For reproducible development environments
- **VS Code Dev Containers**: For local and remote container-based development
- **GitHub Codespaces**: For cloud-based development

---

## Repository Structure

```text
├── .chezmoi.toml.tmpl         # chezmoi configuration (templated)
├── .chezmoiexternals/         # chezmoi-managed external resources (tools, fonts, configs)
├── .chezmoiscripts/           # chezmoi hook scripts (conflict guard, prereqs, brew, mise, services)
├── .devcontainer/             # VS Code Dev Container config (Dockerfile, devcontainer.json)
├── dot_*                      # Dotfiles (bashrc, gitconfig, tmux, wezterm, zshrc, etc.)
├── dot_config/                # XDG config files (alacritty, git, k9s, mise, nvim, starship, systemd, zellij, zsh)
├── private_dot_gnupg/         # GPG config (gpg-agent.conf, gpg.conf); private_ sets ~/.gnupg to 0700
├── setup                      # Legacy bootstrap script (local clone-based)
```

---

## Usage

### 1. Install

The documented entrypoint is chezmoi's one-command bootstrap:

```sh
sh -c "$(curl -fsLS https://get.chezmoi.io)" -- init --apply aadil96/dotfiles
```

This installs chezmoi, clones `aadil96/dotfiles`, and applies everything:

- System prerequisites via the native package manager (apt/dnf/pacman on Linux, Homebrew on macOS)
- Managed configuration and external resources
- Homebrew packages (macOS) or mise packages
- Optional service activation (GPG preset, Tailscale opt-in)

Interactive runs prompt for your Git `user.name` and `user.email`, plus an optional GPG key fingerprint (skipped when already provided via env or saved config). Hooks run in order: existing-file conflict guard (`run_before_00-conflicts`) → prerequisite checks/install (`run_once_before_00-prereqs`) → managed config + externals (apply) → Homebrew (`run_onchange_after_00`) → mise packages (`run_onchange_after_01`) → service activation (GPG preset `run_onchange_after_02`, Tailscale `run_onchange_after_03`) → Linux login shell (`run_once_after_04-login-shell`) → leftover external cleanup (`run_after_99-externals-cleanup`). Binaries are detected at execution time, so freshly installed tools are found.

Chezmoi installs the mise binary to `~/.local/bin/mise` from `.chezmoiexternals/mise.toml.tmpl` when that file is missing, or when `mise --version` reports a release older than the pin. A binary that reports the pinned version or a newer one is left in place, so a self-update is not downgraded. The template downloads one pinned GitHub release — the same version CI sets as `MISE_VERSION` — and verifies `checksum.sha256` against that release's `SHASUMS256.txt` for Linux and macOS, on x86-64 and ARM64. Versions compare numerically (`2026.1.0` is older than `2026.12.20`). The asset URL is immutable, so `refreshPeriod` is `0s`; a pin bump changes the URL, and that release is downloaded once.

Prerequisites:

- Network access
- A supported OS: Ubuntu/Debian, Fedora, Arch, macOS, or WSL, on x86-64 or ARM64
- A shell, `curl`, and Git
- Privileges to install packages (sudo/root; macOS needs Command Line Tools)

Unattended/CI install:

```sh
DOTFILES_NONINTERACTIVE=1 GIT_USER_NAME="Ada Lovelace" GIT_USER_EMAIL="ada@example.com" \
  sh -c "$(curl -fsLS https://get.chezmoi.io)" -- init --apply aadil96/dotfiles
```

Unattended runs never prompt: missing `GIT_USER_NAME`/`GIT_USER_EMAIL` aborts with a clear error, and existing home-file conflicts stop the install instead of force-overwriting (the installer never passes `--force`). The conflict guard (`run_before_00-conflicts`) scans every apply: if a managed target already exists with different content, an unattended run aborts with `[portable-install] CONFLICT: refusing to overwrite N existing file(s)` and lists them; an interactive run prompts per file (`Overwrite <path>? [y/N]`) and only proceeds with your consent. Your files are never deleted or backed up automatically — move or back up the listed files, then re-run the install.

`setup` remains available for local clone-based bootstrap and is unchanged, but the curl one-liner above is the documented entrypoint for new machines. Note that `./setup` installs Homebrew on Linux, which is no longer part of the supported toolset. Legacy `./setup` also writes any `TAILSCALE_AUTHKEY` into `$XDG_CONFIG_HOME/chezmoi/chezmoi.toml` (persisted), unlike the portable one-liner which keeps it env-only — prefer the one-liner; the next `chezmoi apply` re-render omits the key from the config; rotate the key if `./setup` was ever used with one.

### Environment variables

| Variable | Purpose |
| --- | --- |
| `GIT_USER_NAME`, `GIT_USER_EMAIL` | Git identity; required. Env overrides saved config and interactive prompts. |
| `GPG_KEY` | GPG key fingerprint. Empty/absent means Git signing is not configured. |
| `GEMINI_API_KEY` | Gemini key for `~/.aicommits`. Empty/absent skips that file. The rendered file sets `subscription-detection=off` and does not set `provider`, so setup and first run do not write a detected Claude or Codex provider. Env overrides a saved answer. Never commit the key. |
| `DOTFILES_NONINTERACTIVE=1` | No prompts; missing required values abort clearly. |
| `DOTFILES_LOGIN_SHELL` | `zsh` runs `chsh -s` for the installed zsh without asking (`chsh` may still prompt for your password). `skip` leaves the login shell unchanged. Unset: ask on a TTY; otherwise print `chsh -s "$(command -v zsh)"` and do not run it. |
| `TAILSCALE_AUTHKEY` | Tailscale enrollment, explicit opt-in. Set at install time to enroll. Runtime env only — never persisted or written to generated files. |
| `TAILSCALE_SSH=1` | Opt into remote SSH access on `tailscale up` (off by default). |
| `TAILSCALE_ACCEPT_ROUTES=1` | Opt into advertised routes on `tailscale up` (off by default). |
| `DOTFILES_TEST_SKIP_PACKAGES=1` | Test-only escape hatch: skip mise package installation (not for users). |

### Platform support & exclusions

- Supported: Ubuntu/Debian, Fedora, Arch, macOS, and WSL on x86-64 or ARM64. Native Windows is out of scope.
- System prerequisites come from the distro package manager; Homebrew is macOS-only (Brewfile formulas/casks are guarded by `if: OS.mac?`).
- On Linux, `run_once_after_04-login-shell` can switch the login shell to zsh with `chsh`. A TTY asks `Switch your login shell to zsh? [y/N]` (default no). Unattended installs do not ask and do not run `chsh`; they print the command. macOS is skipped (zsh is already the default). The zsh path must already be listed in `/etc/shells`.
- `vagrant` is installed from native packages where available (Arch); elsewhere it is excluded without adding third-party repos (Debian/Ubuntu/Fedora).
- Every compatibility exclusion is logged as `[portable-install] EXCLUDED: <tool>: <reason>`.
- systemd units under `dot_config/systemd/**` are installed only on Linux with a working systemd service manager (PID 1). Containers and WSL without systemd skip units and service activation but complete installation.

For failure modes and recovery, see [docs/troubleshooting.md](docs/troubleshooting.md).

### 2. chezmoi

chezmoi manages all dotfiles, templates, and external resources. It detects if you are running in a remote/container/Codespaces environment and adapts accordingly (see `.chezmoi.toml.tmpl`).

- **chezmoi apply**: Apply dotfiles to your home directory
- **chezmoi update**: Pull and apply latest changes

### 3. DevPod

DevPod is supported via `.chezmoiexternals/devpod.toml`, which ensures the DevPod binary is installed and available in your environment.

### 4. VS Code Dev Containers

- The `.devcontainer/` folder contains a `devcontainer.json` and a `Dockerfile` based on `mcr.microsoft.com/devcontainers/base:debian-13`.
- Open the repo in VS Code and "Reopen in Container" to get a fully provisioned environment with all tools and dotfiles.

### 5. GitHub Codespaces

- This repo is Codespaces-ready. Just "Open in Codespaces" on GitHub and all dotfiles, tools, and configs will be provisioned automatically.

---

## Highlights

- **Shells**: zsh (Linux login shell can be switched with `chsh`), bash
- **Prompt**: [starship](https://starship.rs/) with custom theme
- **Editor**: [Neovim](https://neovim.io/) (LazyVim-based), with plugins and extras
- **Terminal**: [WezTerm](https://wezfurlong.org/wezterm/), [alacritty](https://alacritty.org/)
- **Multiplexers**: tmux, zellij
- **Tools**: Managed with [mise](https://mise.jdx.dev/) (see `dot_config/mise/mise.toml`). The mise binary is the pinned external described above.
- **Kubernetes**: k9s with custom skin
- **Fonts**: DepartureMono (auto-installed)

---

## Customization

- All dotfiles are templated for local/remote/container/cloud detection
- Add or modify tools in `dot_config/mise/mise.toml`
- Add external resources in `.chezmoiexternals/`
- Add post-install scripts in `.chezmoiscripts/`

---

## Dependency updates

[Renovate](https://docs.renovatebot.com/) (`renovate.json`) opens weekly pull requests for mise tool pins in `dot_config/mise/mise.toml` and for GitHub Actions. `dot_config/mise/mise.lock` sits next to that config, so a pin bump includes the lock update. Neovim's `dot_config/nvim/lazy-lock.json`, font URLs under `.chezmoiexternals/` (Departure Mono), and the mise binary pin in `.chezmoiexternals/mise.toml.tmpl` stay manual. Bump that pin by copying the raw-binary checksums from the release `SHASUMS256.txt` and setting the same version as `MISE_VERSION` in `.github/workflows/ci.yml`. `tests/template-checks/check.sh` fails if those two versions differ.

---

## License

These dotfiles are provided as-is for personal use and inspiration. Use at your own risk.

## Opencode config

The global opencode config lives in a separate public repo:
[aadil96/opencode-config](https://github.com/aadil96/opencode-config).
Chezmoi pulls it into `~/.config/opencode/` via `.chezmoiexternal.toml`.
To force a refresh: `chezmoi apply --refresh-externals`.
