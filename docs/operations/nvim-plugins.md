# Neovim plugins and the managed lockfile

Neovim uses [lazy.nvim](https://github.com/folke/lazy.nvim), which records the
checked-out commit of every plugin in `lazy-lock.json`. The dotfiles repository
owns that file; Neovim startup does not.

## Ownership rule

- The managed copy is `dot_config/nvim/lazy-lock.json`; `chezmoi apply` installs
  it as `~/.config/nvim/lazy-lock.json`.
- Ordinary startup never writes the lockfile. `dot_config/nvim/lua/config/lazy.lua`
  sets `install.missing = false`, so lazy.nvim no longer installs plugins (and
  records their commits) just because Neovim was launched.
- The periodic update checker is check-only: it fetches and reports, it never
  installs, updates, or writes the lockfile.
- Changes reach the repository through one path: update plugins in Neovim, then
  `dotfiles-nvim-lock sync`, review, and commit. Applying the repository version
  on another machine then installs exactly those commits.

This is why the lockfile no longer drifts after `chezmoi apply`: startup has
nothing to record, so the next apply has nothing to overwrite.

## First install or new machine

`chezmoi apply` writes the lockfile but no plugin data. Install the plugins at
the managed commits once:

```sh
dotfiles-nvim-lock restore   # installs every plugin and checks out the managed commits
dotfiles-nvim-lock status    # MATCH
```

`restore` installs any configured plugin that is not installed yet, copies the
managed lockfile back over the live one, and runs `:Lazy restore` headless with
a 30-minute bound so the installed plugins are checked out at the managed
commits. Both passes run with `XDG_CONFIG_HOME=$HOME/.config` and
`NVIM_APPNAME=nvim` fixed (and `-u ~/.config/nvim/init.lua` when it exists), so
an inherited environment cannot point Neovim at another config. If either nvim
pass fails, the live lockfile is restored to its pre-run content and the command
exits 1: a failed restore never discards a deliberate update. If that restore
itself fails, the pre-run copy is kept, its path is printed, and the command
reports that the live file was not restored instead of claiming success.
Nothing is committed anywhere.

Both commands validate the lockfile grammar before comparing anything: it must be
a JSON object whose entries are one per line, each `"name": { "branch": "...",
"commit": "<hex>" }`, separated by commas with no trailing comma before `}`. A
malformed file is rejected (exit 1, with the line number) rather than half-parsed
and mistaken for drift or a match.

`status` compares lockfiles only; it cannot see whether the plugin checkouts
themselves exist. A fresh machine reports `MATCH` immediately after apply even
though nothing is installed yet, which is why the first `restore` is manual.

## Add a plugin

Add it to the spec under `dot_config/nvim/lua/plugins/`, apply, then:

```sh
dotfiles-nvim-lock restore     # installs the new plugin; reports it as live-ahead
dotfiles-nvim-lock sync        # record the installed commit in the repo
```

Review and commit the source lockfile as below. Startup will not add it on its
own, because installing plugins at startup is what would write the lockfile.

## Deliberate plugin update

```sh
nvim                          # normal startup; nothing is installed or written
:Lazy update                  # updates plugins; lazy.nvim writes the live lockfile
:qa
dotfiles-nvim-lock status     # live-ahead, names the plugins that moved
dotfiles-nvim-lock sync       # copies live -> chezmoi source
```

`sync` prints the exact commands to review and commit the source file, for
example:

```sh
git -C ~/.local/share/chezmoi diff -- dot_config/nvim/lazy-lock.json
git -C ~/.local/share/chezmoi add dot_config/nvim/lazy-lock.json
git -C ~/.local/share/chezmoi commit -m 'chore: update Neovim plugin lockfile'
```

It never commits and refuses to copy unless the source file is inside a git work
tree. It also refuses (exit 2) when the source lockfile has staged or unstaged
changes, and prints the review command: commit or discard those edits before
adopting the live file, so sync cannot hide work that was never reviewed. The
source path must be a regular file tracked by git that resolves to the path git
reports; a symlinked lockfile, an untracked file, or a path reached through a
symlinked parent is refused instead of following the link outside the
repository. After the commit, `chezmoi apply` (or `chezmoi update`) moves the
same lockfile to every machine.

## Check for drift

```sh
dotfiles-nvim-lock status
```

The report prints only the header paths and the differing plugin names with the
field that differs (missing, extra, branch, or commit), never whole files. Exit
codes:

| Code | Meaning |
| --- | --- |
| 0 | live and managed lockfiles are identical |
| 1 | usage error or a runtime failure (nvim failed, unparsable lockfile) |
| 2 | refused: no `chezmoi`, no source lockfile, no `nvim`, source not in a git work tree, uncommitted source changes |
| 3 | drift: `live-behind`, `live-ahead`, or a differing branch or commit |

`live-behind` means the repository records plugins the live file lacks; use
`restore`. `live-ahead` means the live file holds state the repository does not;
use `sync` after confirming the update was intended. A branch-only difference
(the commits match) is still drift: `restore` takes the managed branch, and
`sync` adopts the live one.

## Manual fallback

Without the helper, or from inside Neovim:

- `:Lazy restore` checks installed plugins out at the commits in the lockfile.
  It does not install missing plugins.
- `:Lazy install` installs missing plugins. Run `:Lazy restore` afterwards so
  they land on the managed commits rather than branch HEAD.
- `:Lazy update` updates plugins and rewrites the live lockfile; treat the result
  as a deliberate change and sync it into the repository.
- To restore the managed file by hand:

  ```sh
  cp "$(chezmoi source-path ~/.config/nvim/lazy-lock.json)" \
    ~/.config/nvim/lazy-lock.json
  ```

Do not commit a lockfile produced by a plain startup on a machine that still has
an older configuration; check `dotfiles-nvim-lock status` first.

See [Neovim rewrote lazy-lock.json after apply](../troubleshooting.md#neovim-rewrote-lazy-lockjson-after-apply)
for the failure mode.
