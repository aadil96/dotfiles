#!/usr/bin/env bash
# Offline tests for the rendered hooks.
#
# Every case renders a .chezmoiscripts/*.sh.tmpl file with `chezmoi
# execute-template` exactly as chezmoi would, then runs the rendered script
# against a mktemp fixture HOME. Nothing outside the workspace is read or
# written: the real HOME, the real chezmoi state, and the network are never
# touched.
#
# Stubs on PATH:
#   git     - records every argv and emulates `git clone` (or fails on demand)
#   chezmoi - records every argv
#   timeout - records every argv and execs the command (so the recorded bound
#             is asserted without sleeping). The hung-clone case uses the real
#             GNU timeout instead, so a surviving transport helper is visible.
#   mise    - records every argv, serves a `ls --missing` fixture, can fail that
#             listing, fails the whole install (always or once) or named tools
#             on demand, and can sleep so the portable bound terminates it
#   npm     - records every argv, reports its global prefix, and can create the
#             fallback executable under that prefix
# The chezmoi stub exists to assert the externals hook never invokes chezmoi. A
# nested `chezmoi state` call from a run_before hook cannot work: the outer
# apply holds the persistent-state lock, so the nested call dies with "timeout
# obtaining persistent state lock" (reproduced against chezmoi v2.72.1). The
# recovery therefore works through the checkout and needs no chezmoi call at
# all; any chezmoi argv recorded by a case is a regression.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOOK_TMPL="$REPO/.chezmoiscripts/run_before_01-externals.sh.tmpl"
HOOK_TMPL_PKGS="$REPO/.chezmoiscripts/run_onchange_after_01-install-packages.sh.tmpl"
HOOK_TMPL_CLEANUP="$REPO/.chezmoiscripts/run_after_99-externals-cleanup.sh.tmpl"
HOOK_TMPL_LOGIN="$REPO/.chezmoiscripts/run_once_after_04-login-shell.sh.tmpl"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-hooks.XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

PASS=0
FAIL=0
CASE_ERR=""

pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$*"; }

expect_contains() { # expect_contains <text> <needle> <description>
  case "$1" in
    *"$2"*) return 0 ;;
    *) CASE_ERR+="; $3 (missing '$2')"; return 1 ;;
  esac
}

# --- one-time render --------------------------------------------------------
if ! command -v chezmoi >/dev/null 2>&1; then
  printf 'FATAL: chezmoi not on PATH (needed to render %s)\n' "${HOOK_TMPL#"$REPO"/}"
  exit 1
fi

RENDER_HOME="$WORK/render-home"
mkdir -p "$RENDER_HOME"
RENDERED="$WORK/rendered/01-externals.sh"
mkdir -p "$(dirname "$RENDERED")"
if ! (
  cd "$REPO" &&
    HOME="$RENDER_HOME" \
      XDG_CONFIG_HOME="$RENDER_HOME/.config" \
      XDG_DATA_HOME="$RENDER_HOME/.local/share" \
      XDG_STATE_HOME="$RENDER_HOME/.local/state" \
      XDG_CACHE_HOME="$RENDER_HOME/.cache" \
      chezmoi execute-template --source "$REPO" <"$HOOK_TMPL" >"$RENDERED"
); then
  printf 'FATAL: cannot render %s\n' "${HOOK_TMPL#"$REPO"/}"
  exit 1
fi
chmod +x "$RENDERED"

if bash -n "$RENDERED" 2>"$WORK/render.syntax"; then
  pass 'rendered externals hook passes bash -n'
else
  fail "rendered externals hook fails bash -n: $(tail -1 "$WORK/render.syntax" 2>/dev/null)"
fi

RENDERED_PKGS="$WORK/rendered/01-install-packages.sh"
if ! (
  cd "$REPO" &&
    HOME="$RENDER_HOME" \
      XDG_CONFIG_HOME="$RENDER_HOME/.config" \
      XDG_DATA_HOME="$RENDER_HOME/.local/share" \
      XDG_STATE_HOME="$RENDER_HOME/.local/state" \
      XDG_CACHE_HOME="$RENDER_HOME/.cache" \
      chezmoi execute-template --source "$REPO" <"$HOOK_TMPL_PKGS" >"$RENDERED_PKGS"
); then
  printf 'FATAL: cannot render %s\n' "${HOOK_TMPL_PKGS#"$REPO"/}"
  exit 1
fi
chmod +x "$RENDERED_PKGS"

if bash -n "$RENDERED_PKGS" 2>"$WORK/render-pkgs.syntax"; then
  pass 'rendered packages hook passes bash -n'
else
  fail "rendered packages hook fails bash -n: $(tail -1 "$WORK/render-pkgs.syntax" 2>/dev/null)"
fi

RENDERED_CLEANUP="$WORK/rendered/99-externals-cleanup.sh"
if ! (
  cd "$REPO" &&
    HOME="$RENDER_HOME" \
      XDG_CONFIG_HOME="$RENDER_HOME/.config" \
      XDG_DATA_HOME="$RENDER_HOME/.local/share" \
      XDG_STATE_HOME="$RENDER_HOME/.local/state" \
      XDG_CACHE_HOME="$RENDER_HOME/.cache" \
      chezmoi execute-template --source "$REPO" <"$HOOK_TMPL_CLEANUP" >"$RENDERED_CLEANUP"
); then
  printf 'FATAL: cannot render %s\n' "${HOOK_TMPL_CLEANUP#"$REPO"/}"
  exit 1
fi
chmod +x "$RENDERED_CLEANUP"

if bash -n "$RENDERED_CLEANUP" 2>"$WORK/render-cleanup.syntax"; then
  pass 'rendered externals cleanup hook passes bash -n'
else
  fail "rendered externals cleanup hook fails bash -n: $(tail -1 "$WORK/render-cleanup.syntax" 2>/dev/null)"
fi

RENDERED_LOGIN="$WORK/rendered/04-login-shell.sh"
if ! (
  cd "$REPO" &&
    HOME="$RENDER_HOME" \
      XDG_CONFIG_HOME="$RENDER_HOME/.config" \
      XDG_DATA_HOME="$RENDER_HOME/.local/share" \
      XDG_STATE_HOME="$RENDER_HOME/.local/state" \
      XDG_CACHE_HOME="$RENDER_HOME/.cache" \
      chezmoi execute-template --source "$REPO" <"$HOOK_TMPL_LOGIN" >"$RENDERED_LOGIN"
); then
  printf 'FATAL: cannot render %s\n' "${HOOK_TMPL_LOGIN#"$REPO"/}"
  exit 1
fi
chmod +x "$RENDERED_LOGIN"

if bash -n "$RENDERED_LOGIN" 2>"$WORK/render-login.syntax"; then
  pass 'rendered login-shell hook passes bash -n'
else
  fail "rendered login-shell hook fails bash -n: $(tail -1 "$WORK/render-login.syntax" 2>/dev/null)"
fi

# --- stubs ------------------------------------------------------------------
STUB_BIN="$WORK/bin"
mkdir -p "$STUB_BIN"

cat >"$STUB_BIN/git" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"${GIT_STUB_LOG:?GIT_STUB_LOG unset}"
if [ "${GIT_STUB_MODE:-ok}" = "fail" ]; then
  printf 'fatal: stub clone failure\n' >&2
  exit 1
fi
# noop models an external that is not due for a refresh: chezmoi never clones.
if [ "${GIT_STUB_MODE:-ok}" = "noop" ]; then
  exit 0
fi

# Destination is the last positional operand. Option values such as the number
# after --depth are not positionals, so `clone --depth 1 URL dir` lands on dir.
clone_dest() {
  local prev="" arg dest="" n=0
  for arg in "$@"; do
    if [ "$prev" = "value" ]; then
      prev=""
      continue
    fi
    case "$arg" in
      --depth|--branch|--origin|--reference|--separate-git-dir|--template|--config|-b|-o|-c)
        prev=value
        ;;
      --)
        prev=""
        ;;
      --*=*) ;;
      -*) ;;
      *)
        n=$((n + 1))
        dest="$arg"
        ;;
    esac
  done
  [ "$n" -ge 2 ] || return 0
  printf '%s\n' "$dest"
}

if [ "${1:-}" = "clone" ]; then
  dest="$(clone_dest "$@")"
  case "${GIT_STUB_MODE:-ok}" in
    partial|hang|helper-hang)
      if [ -n "$dest" ]; then
        mkdir -p "$dest/.git"
        printf 'partial\n' >"$dest/.git/HEAD"
        printf 'partial\n' >"$dest/partial.txt"
      fi
      if [ "${GIT_STUB_MODE}" = "hang" ]; then
        sleep 30
      fi
      # A transport helper that ignores TERM and holds the inherited stdout.
      # GNU timeout --foreground does not signal this process; the hook has to.
      if [ "${GIT_STUB_MODE}" = "helper-hang" ]; then
        (
          trap '' TERM
          printf '%s\n' "$$" >"${GIT_STUB_HELPER_PID:?GIT_STUB_HELPER_PID unset}"
          sleep 45
        ) &
        wait
      fi
      printf 'fatal: stub clone failure\n' >&2
      exit 1
      ;;
  esac
  if [ -n "$dest" ]; then
    mkdir -p "$dest/.git"
    printf 'ref: refs/heads/main\n' >"$dest/.git/HEAD"
    printf 'stub clone\n' >"$dest/stub-content"
  fi
fi
exit 0
STUB

cat >"$STUB_BIN/chezmoi" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"${CHEZMOI_STUB_LOG:?CHEZMOI_STUB_LOG unset}"
exit 0
STUB

cat >"$STUB_BIN/timeout" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"${TIMEOUT_STUB_LOG:?TIMEOUT_STUB_LOG unset}"
while :; do
  case "${1:-}" in
    --foreground|--kill-after=10s|--signal=TERM) shift ;;
    *) break ;;
  esac
done
shift || true
exec "$@"
STUB

cat >"$STUB_BIN/mise" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"${MISE_STUB_LOG:?MISE_STUB_LOG unset}"
case "${1:-}" in
  trust) exit 0 ;;
  ls)
    if [ "${MISE_STUB_LS_MODE:-ok}" = "fail" ]; then
      cat "${MISE_STUB_LS_STDERR:-/dev/null}" >&2 2>/dev/null || true
      exit "${MISE_STUB_LS_RC:-2}"
    fi
    cat "${MISE_STUB_MISSING:-/dev/null}" 2>/dev/null || true
    exit 0
    ;;
  install)
    if [ "$#" -le 1 ]; then
      case "${MISE_STUB_WHOLE:-ok}" in
        ok) exit 0 ;;
        fail) exit 1 ;;
        hang) exec sleep 30 ;;
        spawn-hang)
          mark="${MISE_STUB_MARKER:?MISE_STUB_MARKER unset}"
          printf '%s\n' "$$" >"$mark.pid"
          ( bash -c 'exec -a "$0" sleep 30' "$mark" ) &
          wait
          ;;
        ignore-term)
          mark="${MISE_STUB_MARKER:?MISE_STUB_MARKER unset}"
          trap '' TERM
          ( bash -c 'trap "" TERM; exec -a "$0" sleep 30' "$mark" ) &
          while :; do sleep 1; done
          ;;
        leader-exits-child-ignores-term)
          mark="${MISE_STUB_MARKER:?MISE_STUB_MARKER unset}"
          ( bash -c 'trap "" TERM; exec -a "$0" sleep 30' "$mark" ) &
          wait
          ;;
        fail-then-ok)
          counter="${MISE_STUB_WHOLE_COUNTER:?MISE_STUB_WHOLE_COUNTER unset}"
          n="$(cat "$counter" 2>/dev/null || echo 0)"
          n=$((n + 1))
          printf '%s\n' "$n" >"$counter"
          [ "$n" -ge 2 ] && exit 0
          exit 1
          ;;
        *) exit 1 ;;
      esac
    fi
    case ":${MISE_STUB_FAIL_TOOLS:-}:" in
      *":$2:"*) exit 1 ;;
    esac
    exit 0
    ;;
esac
exit 0
STUB

cat >"$STUB_BIN/npm" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"${NPM_STUB_LOG:?NPM_STUB_LOG unset}"
if [ "${1:-}" = "prefix" ]; then
  printf '%s\n' "${NPM_STUB_PREFIX:?NPM_STUB_PREFIX unset}"
  exit 0
fi
if [ "${NPM_STUB_MODE:-ok}" = "fail" ]; then
  exit 1
fi
if [ -n "${NPM_STUB_BIN_NAME:-}" ] && [ -n "${NPM_STUB_PREFIX:-}" ]; then
  mkdir -p "$NPM_STUB_PREFIX/bin"
  printf '#!/bin/sh\nexit 0\n' >"$NPM_STUB_PREFIX/bin/$NPM_STUB_BIN_NAME"
  chmod +x "$NPM_STUB_PREFIX/bin/$NPM_STUB_BIN_NAME"
fi
exit 0
STUB

chmod +x "$STUB_BIN/git" "$STUB_BIN/chezmoi" "$STUB_BIN/timeout" "$STUB_BIN/mise" "$STUB_BIN/npm"

# --- fixture helpers --------------------------------------------------------
new_case() { # new_case <name>; sets CASE_DIR CASE_HOME CASE_SRC CASE_LOG
  CASE_DIR="$WORK/cases/$1"
  rm -rf "$CASE_DIR"
  CASE_HOME="$CASE_DIR/home"
  CASE_SRC="$CASE_DIR/src"
  CASE_LOG="$CASE_DIR/log"
  mkdir -p "$CASE_HOME" "$CASE_SRC" "$CASE_LOG"
  : >"$CASE_LOG/git.log"
  : >"$CASE_LOG/chezmoi.log"
  : >"$CASE_LOG/timeout.log"
  CASE_GIT_MODE=ok
  CASE_CLONE_TIMEOUT=""
  CASE_HELPER_PID=""
  CASE_PATH=""
  CASE_HOOK_RC=0
  CASE_OUT=""
}

# write_external <target> <url> [file]; git-repo external with the same
# sub-tables the real .chezmoiexternal.toml uses.
write_external() {
  local target="$1" url="$2" file="${3:-$CASE_SRC/.chezmoiexternal.toml}"
  mkdir -p "$(dirname "$file")"
  {
    printf '["%s"]\n' "$target"
    printf '    type = "git-repo"\n'
    printf '    url = "%s"\n' "$url"
    printf '    refreshPeriod = "168h"\n'
    printf '    ["%s".clone]\n' "$target"
    printf '        args = ["--depth", "1"]\n'
    printf '    ["%s".pull]\n' "$target"
    printf '        args = ["--ff-only"]\n'
  } >"$file"
}

run_hook() {
  local path="${CASE_PATH:-$STUB_BIN:$PATH}"
  CASE_OUT="$(
    env -i \
      HOME="$CASE_HOME" \
      PATH="$path" \
      CHEZMOI_DEST_DIR="$CASE_HOME" \
      CHEZMOI_SOURCE_DIR="$CASE_SRC" \
      CHEZMOI_EXECUTABLE="$STUB_BIN/chezmoi" \
      GIT_STUB_LOG="$CASE_LOG/git.log" \
      GIT_STUB_MODE="$CASE_GIT_MODE" \
      CHEZMOI_STUB_LOG="$CASE_LOG/chezmoi.log" \
      TIMEOUT_STUB_LOG="$CASE_LOG/timeout.log" \
      GIT_STUB_HELPER_PID="${CASE_HELPER_PID:-}" \
      DOTFILES_EXTERNAL_CLONE_TIMEOUT="${CASE_CLONE_TIMEOUT:-}" \
      bash "$RENDERED" 2>&1
  )"
  CASE_HOOK_RC=$?
}

# Temporary clone directories the hook creates under a tree.
stage_dirs() { # stage_dirs <root>
  find "$1" -name '.dotfiles-external-clone.*' -print 2>/dev/null || true
}

count_calls() { # count_calls <logfile>
  if [ -s "$1" ]; then
    grep -c . "$1"
  else
    printf '0\n'
  fi
}

git_calls() { count_calls "$CASE_LOG/git.log"; }
chezmoi_calls() { count_calls "$CASE_LOG/chezmoi.log"; }
target_path() { printf '%s/%s\n' "$CASE_HOME" "$1"; }

# --- case: missing checkout with recorded state (issue #80) -----------------
# chezmoi records the target in its persistent state while the checkout is
# absent, so apply prompts "<target> has changed since chezmoi last wrote it?"
# and dies without a TTY. The hook must prepare the target so chezmoi's own
# clone lands without a prompt, and must not call chezmoi (deadlocked) or git
# (chezmoi already decided to clone).
case_absent_target() {
  new_case absent_target
  write_external '.config/opencode' 'https://example.invalid/opencode-config.git'
  run_hook
  local target
  target="$(target_path '.config/opencode')"

  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$CASE_OUT" 'RECOVER:' 'RECOVER message missing'
  expect_contains "$CASE_OUT" "$target" 'message does not name the target path'
  if [ -d "$target" ] && [ -z "$(ls -A "$target")" ]; then
    :
  else
    CASE_ERR+="; target is not an empty directory"
  fi
  [ "$(git_calls)" -eq 0 ] || CASE_ERR+="; git was invoked $(git_calls) time(s)"
  [ "$(chezmoi_calls)" -eq 0 ] || CASE_ERR+="; chezmoi was invoked $(chezmoi_calls) time(s)"
}

# --- case: usable checkout with local changes is never touched --------------
case_preserve_checkout() {
  new_case preserve_checkout
  write_external '.config/opencode' 'https://example.invalid/opencode-config.git'
  local target
  target="$(target_path '.config/opencode')"
  mkdir -p "$target/.git"
  printf 'ref: refs/heads/main\n' >"$target/.git/HEAD"
  printf 'v1\nLOCAL EDIT\n' >"$target/local.txt"
  local before
  before="$(cksum <"$target/local.txt")"

  run_hook

  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$CASE_OUT" "preserve external: $target" 'preserve message missing'
  expect_contains "$(cksum <"$target/local.txt")" "$before" 'local change was modified'
  [ "$(git_calls)" -eq 0 ] || CASE_ERR+="; git was invoked $(git_calls) time(s)"
  [ "$(chezmoi_calls)" -eq 0 ] || CASE_ERR+="; chezmoi was invoked $(chezmoi_calls) time(s)"
}

# --- case: leftover content that is not a checkout stops apply --------------
case_non_git_content() {
  new_case non_git_content
  write_external '.config/opencode' 'https://example.invalid/opencode-config.git'
  local target
  target="$(target_path '.config/opencode')"
  mkdir -p "$target"
  printf 'keep me\n' >"$target/notes.txt"
  local before
  before="$(cksum <"$target/notes.txt")"

  run_hook

  [ "$CASE_HOOK_RC" -eq 1 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 1)"
  expect_contains "$CASE_OUT" "$target" 'message does not name the path'
  expect_contains "$CASE_OUT" 'Nothing was deleted or moved' 'preservation statement missing'
  expect_contains "$CASE_OUT" 'mv ' 'move-aside recovery option missing'
  expect_contains "$CASE_OUT" 'keep a copy elsewhere' 'second recovery option missing'
  expect_contains "$(cksum <"$target/notes.txt")" "$before" 'content was modified'
  [ "$(git_calls)" -eq 0 ] || CASE_ERR+="; git was invoked $(git_calls) time(s)"
  [ "$(chezmoi_calls)" -eq 0 ] || CASE_ERR+="; chezmoi was invoked $(chezmoi_calls) time(s)"
}

# --- case: empty leftover directory is cloned, not pulled ------------------
case_empty_dir() {
  new_case empty_dir
  write_external '.config/opencode' 'https://example.invalid/opencode-config.git'
  local target
  target="$(target_path '.config/opencode')"
  mkdir -p "$target"

  run_hook

  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$CASE_OUT" 'RECOVER:' 'RECOVER message missing'
  [ "$(git_calls)" -eq 1 ] || CASE_ERR+="; git calls $(git_calls) (want 1)"
  expect_contains "$(cat "$CASE_LOG/git.log" 2>/dev/null)" \
    "clone --depth 1 https://example.invalid/opencode-config.git " 'git clone was not shallow'
  case "$(cat "$CASE_LOG/git.log")" in
    *"--ff-only"*) CASE_ERR+="; pull args were replayed as clone args" ;;
  esac
  # Configured clone args are replayed once, not appended to a second --depth.
  [ "$(grep -o -- '--depth' "$CASE_LOG/git.log" | wc -l | tr -d ' ')" -eq 1 ] ||
    CASE_ERR+="; --depth was not replayed exactly once"
  [ -d "$target/.git" ] || CASE_ERR+="; clone did not produce a checkout"
  [ -f "$target/stub-content" ] || CASE_ERR+="; clone contents were not placed in the existing directory"
  [ -z "$(stage_dirs "$CASE_HOME")" ] || CASE_ERR+="; temporary clone directory was left behind"
  expect_log "$CASE_LOG/timeout.log" \
    '^--foreground --kill-after=10s --signal=TERM 300 bash -c .* git clone --depth 1 ' \
    'recovery clone was not bounded with timeout --foreground'
  [ "$(chezmoi_calls)" -eq 0 ] || CASE_ERR+="; chezmoi was invoked $(chezmoi_calls) time(s)"
}

# --- case: clone failure is reported and apply stops -----------------------
case_clone_failure() {
  new_case clone_failure
  write_external '.config/opencode' 'https://example.invalid/opencode-config.git'
  local target
  target="$(target_path '.config/opencode')"
  mkdir -p "$target"
  CASE_GIT_MODE=fail

  run_hook

  [ "$CASE_HOOK_RC" -eq 1 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 1)"
  expect_contains "$CASE_OUT" 'git clone failed' 'clone failure message missing'
  expect_contains "$CASE_OUT" "$target" 'message does not name the path'
  expect_contains "$CASE_OUT" 'https://example.invalid/opencode-config.git' 'url not named'
  expect_contains "$CASE_OUT" 'left in place' 'pre-existing directory was not reported as kept'
  [ -d "$target" ] || CASE_ERR+="; pre-existing directory was removed"
  [ -z "$(ls -A "$target")" ] || CASE_ERR+="; pre-existing directory was filled"
  [ -z "$(stage_dirs "$CASE_HOME")" ] || CASE_ERR+="; partial clone directory was left behind"
  [ "$(chezmoi_calls)" -eq 0 ] || CASE_ERR+="; chezmoi was invoked $(chezmoi_calls) time(s)"
}

# PATH with the git stub and the tools the hook needs, and no timeout binary,
# so the recovery clone takes the unbounded fallback (stock macOS).
externals_bin_without_timeout() {
  local dir="$CASE_DIR/min-bin" b p
  mkdir -p "$dir"
  for b in bash awk sed grep mktemp sleep rm cat ls mv dirname basename mkdir; do
    p="$(command -v "$b" 2>/dev/null || true)"
    if [ -n "$p" ]; then
      ln -sf "$p" "$dir/$b"
    fi
  done
  ln -sf "$STUB_BIN/git" "$dir/git"
  printf '%s\n' "$dir"
}

# Same tools plus the real GNU timeout, so the hung-clone case cannot be
# masked by a stub that kills a process group on its own.
externals_bin_with_real_timeout() {
  local dir timeout_bin setsid_bin tr_bin
  dir="$(externals_bin_without_timeout)"
  timeout_bin="$(command -v timeout)"
  setsid_bin="$(command -v setsid 2>/dev/null || true)"
  tr_bin="$(command -v tr)"
  ln -sf "$timeout_bin" "$dir/timeout"
  ln -sf "$tr_bin" "$dir/tr"
  if [ -n "$setsid_bin" ]; then
    ln -sf "$setsid_bin" "$dir/setsid"
  fi
  printf '%s\n' "$dir"
}

# --- case: configured clone args are replayed, pull args are not -----------
case_clone_configured_args() {
  new_case clone_configured_args
  {
    printf '[".config/opencode"]\n'
    printf '    type = "git-repo"\n'
    printf '    url = "https://example.invalid/opencode-config.git"\n'
    printf '    [".config/opencode".clone]\n'
    printf '        args = ["--depth", "1", "--single-branch"]\n'
    printf '    [".config/opencode".pull]\n'
    printf '        args = ["--ff-only"]\n'
  } >"$CASE_SRC/.chezmoiexternal.toml"
  local target
  target="$(target_path '.config/opencode')"
  mkdir -p "$target"

  run_hook

  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$(cat "$CASE_LOG/git.log")" \
    "clone --depth 1 --single-branch https://example.invalid/opencode-config.git " \
    'configured clone args were not replayed'
  case "$(cat "$CASE_LOG/git.log")" in
    *"--ff-only"*) CASE_ERR+="; pull args were replayed" ;;
  esac
  [ -d "$target/.git" ] || CASE_ERR+="; clone did not produce a checkout"
  [ -f "$target/stub-content" ] || CASE_ERR+="; clone contents were not placed in the existing directory"
  [ -z "$(stage_dirs "$CASE_HOME")" ] || CASE_ERR+="; temporary clone directory was left behind"
}

# --- case: no .clone args still produces a shallow clone --------------------
case_clone_default_depth() {
  new_case clone_default_depth
  {
    printf '[".zsh/zsh-autosuggestions"]\n'
    printf '    type = "git-repo"\n'
    printf '    url = "https://example.invalid/zsh-autosuggestions.git"\n'
    printf '    refreshPeriod = "168h"\n'
  } >"$CASE_SRC/.chezmoiexternal.toml"
  local target
  target="$(target_path '.zsh/zsh-autosuggestions')"
  mkdir -p "$target"

  run_hook

  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$(cat "$CASE_LOG/git.log")" \
    "clone --depth 1 https://example.invalid/zsh-autosuggestions.git " \
    'unconfigured external was not cloned with --depth 1'
  [ -d "$target/.git" ] || CASE_ERR+="; clone did not produce a checkout"
  [ -z "$(stage_dirs "$CASE_HOME")" ] || CASE_ERR+="; temporary clone directory was left behind"
}

# --- case: a non-numeric bound falls back to 300s --------------------------
case_clone_timeout_invalid() {
  new_case clone_timeout_invalid
  write_external '.config/opencode' 'https://example.invalid/opencode-config.git'
  local target
  target="$(target_path '.config/opencode')"
  mkdir -p "$target"
  CASE_CLONE_TIMEOUT=abc

  run_hook

  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_log "$CASE_LOG/timeout.log" \
    '^--foreground --kill-after=10s --signal=TERM 300 bash -c .* git clone --depth 1 ' \
    'a non-numeric bound did not fall back to 300s'
  [ -d "$target/.git" ] || CASE_ERR+="; clone did not produce a checkout"
}

# --- case: clone failure removes only the hook-created partial directory ----
case_clone_partial_cleanup() {
  new_case clone_partial_cleanup
  write_external '.config/opencode' 'https://example.invalid/opencode-config.git'
  local target parent canary
  target="$(target_path '.config/opencode')"
  parent="$(dirname "$target")"
  mkdir -p "$target"
  canary="$parent/.dotfiles-external-clone.preexisting"
  mkdir -p "$canary"
  printf 'keep\n' >"$canary/keep.txt"
  CASE_GIT_MODE=partial

  run_hook

  [ "$CASE_HOOK_RC" -eq 1 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 1)"
  expect_contains "$CASE_OUT" 'git clone failed' 'clone failure message missing'
  expect_contains "$CASE_OUT" 'partial clone directory' 'partial-dir cleanup was not reported'
  expect_contains "$CASE_OUT" 'left in place' 'pre-existing directory was not reported as kept'
  [ -d "$target" ] || CASE_ERR+="; pre-existing directory was removed"
  [ -z "$(ls -A "$target")" ] || CASE_ERR+="; partial clone contents landed in the pre-existing directory"
  [ -f "$canary/keep.txt" ] || CASE_ERR+="; a pre-existing directory matching the partial-clone name was removed"
  [ "$(stage_dirs "$CASE_HOME")" = "$canary" ] ||
    CASE_ERR+="; hook-created partial directory was not removed (left: $(stage_dirs "$CASE_HOME"))"
  [ "$(chezmoi_calls)" -eq 0 ] || CASE_ERR+="; chezmoi was invoked $(chezmoi_calls) time(s)"
}

# --- case: real timeout stops a helper that ignores TERM and holds stdout ---
# GNU timeout --foreground signals only its direct child. A transport helper
# that ignores TERM and keeps the output pipe open used to stall the caller
# for the helper's whole sleep. This case uses the real timeout binary.
case_clone_timeout() {
  new_case clone_timeout
  write_external '.config/opencode' 'https://example.invalid/opencode-config.git'
  local target started elapsed helper
  target="$(target_path '.config/opencode')"
  mkdir -p "$target"
  CASE_GIT_MODE="helper-hang"
  CASE_HELPER_PID="$CASE_LOG/helper.pid"
  CASE_CLONE_TIMEOUT=1
  CASE_PATH="$(externals_bin_with_real_timeout)"
  started=$SECONDS

  run_hook
  elapsed=$((SECONDS - started))

  [ "$CASE_HOOK_RC" -eq 1 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 1)"
  [ "$elapsed" -lt 20 ] || CASE_ERR+="; hung clone was not bounded (${elapsed}s)"
  expect_contains "$CASE_OUT" 'timed out after 1s' 'timeout message missing'
  expect_contains "$CASE_OUT" "$target" 'message does not name the path'
  expect_contains "$CASE_OUT" 'https://example.invalid/opencode-config.git' 'url not named'
  expect_contains "$CASE_OUT" 'DOTFILES_EXTERNAL_CLONE_TIMEOUT' 'override was not named'
  expect_contains "$CASE_OUT" 'left in place' 'pre-existing directory was not reported as kept'
  [ -d "$target" ] || CASE_ERR+="; pre-existing directory was removed"
  [ -z "$(ls -A "$target")" ] || CASE_ERR+="; partial clone contents landed in the pre-existing directory"
  [ -z "$(stage_dirs "$CASE_HOME")" ] || CASE_ERR+="; partial clone directory survived the timeout"
  [ -s "$CASE_LOG/helper.pid" ] || CASE_ERR+="; transport helper pid was not recorded"
  helper="$(tr -d '[:space:]' <"$CASE_LOG/helper.pid")"
  if [ -n "$helper" ] && kill -0 "$helper" 2>/dev/null; then
    CASE_ERR+="; transport helper $helper was still running"
    kill -KILL "$helper" 2>/dev/null || true
  fi
  [ "$(chezmoi_calls)" -eq 0 ] || CASE_ERR+="; chezmoi was invoked $(chezmoi_calls) time(s)"
}

# --- case: no GNU timeout -> recovery clone still runs, unbounded ----------
case_clone_no_timeout() {
  new_case clone_no_timeout
  write_external '.config/opencode' 'https://example.invalid/opencode-config.git'
  local target
  target="$(target_path '.config/opencode')"
  mkdir -p "$target"
  CASE_PATH="$(externals_bin_without_timeout)"

  run_hook

  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  [ -d "$target/.git" ] || CASE_ERR+="; unbounded clone did not produce a checkout"
  expect_contains "$(cat "$CASE_LOG/git.log")" \
    "clone --depth 1 https://example.invalid/opencode-config.git " \
    'unbounded fallback dropped the shallow clone'
  [ ! -s "$CASE_LOG/timeout.log" ] || CASE_ERR+="; timeout was used although it is absent"
  [ -z "$(stage_dirs "$CASE_HOME")" ] || CASE_ERR+="; temporary clone directory was left behind"
}

# --- case: a regular file where the checkout should be ---------------------
case_target_is_file() {
  new_case target_is_file
  write_external '.config/opencode' 'https://example.invalid/opencode-config.git'
  local target
  target="$(target_path '.config/opencode')"
  mkdir -p "$(dirname "$target")"
  printf 'not a checkout\n' >"$target"

  run_hook

  [ "$CASE_HOOK_RC" -eq 1 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 1)"
  expect_contains "$CASE_OUT" 'is not a directory' 'message missing'
  expect_contains "$CASE_OUT" "$target" 'message does not name the path'
  [ -f "$target" ] || CASE_ERR+="; the file was removed"
  [ "$(git_calls)" -eq 0 ] || CASE_ERR+="; git was invoked $(git_calls) time(s)"
}

# --- case: non git-repo externals are ignored entirely ---------------------
case_only_non_git_repo() {
  new_case only_non_git_repo
  {
    printf '[".fonts"]\n'
    printf 'type = "archive"\n'
    printf 'url = "https://example.invalid/fonts.zip"\n'
    printf '\n'
    printf '[".local/bin/tool"]\n'
    printf 'type = "file"\n'
    printf 'url = "https://example.invalid/tool"\n'
    printf 'refreshPeriod = "0s"\n'
  } >"$CASE_SRC/.chezmoiexternal.toml"
  mkdir -p "$CASE_SRC/.chezmoiexternals"
  {
    printf '{{ if true }}\n'
    printf '[".config/dir"]\n'
    printf 'type = "archive"\n'
    printf 'url = "https://example.invalid/dir.tgz"\n'
    printf '{{ end }}\n'
  } >"$CASE_SRC/.chezmoiexternals/other.toml"

  run_hook

  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  [ -z "$CASE_OUT" ] || CASE_ERR+="; unexpected output '${CASE_OUT}'"
  [ -z "$(ls -A "$CASE_HOME")" ] || CASE_ERR+="; hook created content under the destination"
  [ "$(git_calls)" -eq 0 ] || CASE_ERR+="; git was invoked $(git_calls) time(s)"
  [ "$(chezmoi_calls)" -eq 0 ] || CASE_ERR+="; chezmoi was invoked $(chezmoi_calls) time(s)"
}

# --- case: several externals across both external files --------------------
case_multiple_externals() {
  new_case multiple_externals
  write_external '.config/opencode' 'https://example.invalid/opencode-config.git'
  write_external '.zsh/zsh-autosuggestions' 'https://example.invalid/zsh-autosuggestions.git' \
    "$CASE_SRC/.chezmoiexternals/zsh-autosuggestions.toml"
  local checkout
  checkout="$(target_path '.zsh/zsh-autosuggestions')"
  mkdir -p "$checkout/.git"
  printf 'keep\n' >"$checkout/local.txt"
  local before
  before="$(cksum <"$checkout/local.txt")"

  run_hook

  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$CASE_OUT" "preserve external: $checkout" 'preserve message missing'
  expect_contains "$CASE_OUT" "$(target_path '.config/opencode')" 'missing target not reported'
  expect_contains "$(cksum <"$checkout/local.txt")" "$before" 'local change was modified'
  [ "$(git_calls)" -eq 0 ] || CASE_ERR+="; git was invoked $(git_calls) time(s)"
}

# --- case: templated url refuses recovery, changes nothing -----------------
case_templated_url() {
  new_case templated_url
  local target open
  target="$(target_path '.config/opencode')"
  open="$(printf '%s%s' '{' '{')"
  mkdir -p "$CASE_SRC/.chezmoiexternals"
  {
    printf '["%s"]\n' '.config/opencode'
    printf '    type = "git-repo"\n'
    printf '    url = "%s .external_url %s"\n' "$open" "$open"
  } >"$CASE_SRC/.chezmoiexternals/templated.toml"

  run_hook

  [ "$CASE_HOOK_RC" -eq 1 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 1)"
  expect_contains "$CASE_OUT" 'no usable url' 'missing unusable-url message'
  expect_contains "$CASE_OUT" 'templated.toml' 'message does not name the source file'
  [ ! -e "$target" ] || CASE_ERR+="; the target was created despite the validation failure"
  [ "$(git_calls)" -eq 0 ] || CASE_ERR+="; git was invoked $(git_calls) time(s)"
}

# --- case: an existing checkout stays identical across runs ----------------
case_stable_checkout() {
  new_case stable_checkout
  write_external '.config/opencode' 'https://example.invalid/opencode-config.git'
  local target first second
  target="$(target_path '.config/opencode')"
  mkdir -p "$target/.git"
  printf 'ref: refs/heads/main\n' >"$target/.git/HEAD"
  printf 'v1\nLOCAL EDIT\n' >"$target/local.txt"
  local before
  before="$(cksum <"$target/local.txt")"

  run_hook
  first="$CASE_HOOK_RC"
  run_hook
  second="$CASE_HOOK_RC"

  [ "$first" -eq 0 ] || CASE_ERR+="; first run exit $first (want 0)"
  [ "$second" -eq 0 ] || CASE_ERR+="; second run exit $second (want 0)"
  expect_contains "$CASE_OUT" "preserve external: $target" 'second run did not preserve the checkout'
  expect_contains "$(cksum <"$target/local.txt")" "$before" 'local change was modified'
  [ "$(git_calls)" -eq 0 ] || CASE_ERR+="; git was invoked $(git_calls) time(s)"
}

# --- case: a target that escapes the destination is refused ---------------
case_unsafe_target_path() {
  new_case unsafe_target_path
  write_external '../escape' 'https://example.invalid/escape.git'
  local outside="$CASE_DIR/escape"

  run_hook

  [ "$CASE_HOOK_RC" -eq 1 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 1)"
  expect_contains "$CASE_OUT" 'not a plain relative target path' 'message missing'
  [ ! -e "$outside" ] || CASE_ERR+="; hook created a directory outside the destination"
}

# --- case: no source directory means nothing to do ------------------------
case_missing_source_dir() {
  new_case missing_source_dir
  local out rc
  out="$(
    env -i \
      HOME="$CASE_HOME" \
      PATH="$STUB_BIN:$PATH" \
      CHEZMOI_DEST_DIR="$CASE_HOME" \
      CHEZMOI_SOURCE_DIR="$CASE_DIR/does-not-exist" \
      CHEZMOI_EXECUTABLE="$STUB_BIN/chezmoi" \
      GIT_STUB_LOG="$CASE_LOG/git.log" \
      CHEZMOI_STUB_LOG="$CASE_LOG/chezmoi.log" \
      bash "$RENDERED" 2>&1
  )"
  rc=$?

  [ "$rc" -eq 0 ] || CASE_ERR+="; exit $rc (want 0)"
  expect_contains "$out" 'SKIP:' 'skip message missing'
  [ -z "$(ls -A "$CASE_HOME")" ] || CASE_ERR+="; hook created content under the destination"
}

# --- package-install hook fixtures (issue #81) ------------------------------
new_pkg_case() { # new_pkg_case <name>; sets CASE_DIR CASE_HOME CASE_BIN CASE_LOG
  CASE_DIR="$WORK/cases/$1"
  rm -rf "$CASE_DIR"
  CASE_HOME="$CASE_DIR/home"
  CASE_BIN="$CASE_DIR/bin"
  CASE_LOG="$CASE_DIR/log"
  mkdir -p "$CASE_HOME/.local/bin" "$CASE_HOME/.config/mise" "$CASE_BIN" "$CASE_LOG"
  : >"$CASE_HOME/.config/mise/mise.toml"
  : >"$CASE_LOG/mise.log"
  : >"$CASE_LOG/npm.log"
  : >"$CASE_LOG/timeout.log"
  : >"$CASE_LOG/missing.txt"
  ln -s "$STUB_BIN/mise" "$CASE_HOME/.local/bin/mise"
  CASE_WHOLE=ok
  CASE_FAIL_TOOLS=""
  CASE_NPM_MODE=ok
  CASE_BIN_NAME=""
  CASE_NPM_PREFIX="$CASE_DIR/npm-prefix"
  CASE_LS_MODE=ok
  CASE_LS_RC=2
  CASE_INSTALL_TIMEOUT=1800
  CASE_TOOL_TIMEOUT=900
  CASE_PATH="$CASE_BIN:$STUB_BIN:/usr/bin:/bin"
  CASE_SKIP=""
  CASE_KILL_GRACE=""
  CASE_MARKER=""
  CASE_HOOK_RC=0
  CASE_OUT=""
}

# A PATH directory holding the core tools but no `timeout`, so the hook takes
# its portable bounded path exactly as it would on macOS.
minimal_bin_path() {
  local dir="$CASE_DIR/min-bin" b p
  mkdir -p "$dir"
  for b in bash awk sed grep mktemp sleep rm cat; do
    p="$(command -v "$b" 2>/dev/null || true)"
    if [ -n "$p" ]; then ln -sf "$p" "$dir/$b"; fi
  done
  printf '%s\n' "$dir"
}

write_pkg_config() { # write_pkg_config <toml line>...
  printf '%s\n' "$@" >"$CASE_HOME/.config/mise/mise.toml"
}

set_pkg_missing() { # set_pkg_missing <mise ls --missing line>...
  printf '%s\n' "$@" >"$CASE_LOG/missing.txt"
}

run_pkg_hook() {
  CASE_OUT="$(
    env -i \
      HOME="$CASE_HOME" \
      PATH="$CASE_PATH" \
      DOTFILES_TEST_SKIP_PACKAGES="$CASE_SKIP" \
      DOTFILES_MISE_INSTALL_TIMEOUT="$CASE_INSTALL_TIMEOUT" \
      DOTFILES_MISE_TOOL_TIMEOUT="$CASE_TOOL_TIMEOUT" \
      DOTFILES_MISE_KILL_GRACE="$CASE_KILL_GRACE" \
      MISE_STUB_MARKER="$CASE_MARKER" \
      MISE_STUB_LOG="$CASE_LOG/mise.log" \
      MISE_STUB_MISSING="$CASE_LOG/missing.txt" \
      MISE_STUB_WHOLE="$CASE_WHOLE" \
      MISE_STUB_WHOLE_COUNTER="$CASE_LOG/whole-count.txt" \
      MISE_STUB_FAIL_TOOLS="$CASE_FAIL_TOOLS" \
      MISE_STUB_LS_MODE="$CASE_LS_MODE" \
      MISE_STUB_LS_RC="$CASE_LS_RC" \
      MISE_STUB_LS_STDERR="$CASE_LOG/mise-stderr.txt" \
      NPM_STUB_LOG="$CASE_LOG/npm.log" \
      NPM_STUB_MODE="$CASE_NPM_MODE" \
      NPM_STUB_PREFIX="$CASE_NPM_PREFIX" \
      NPM_STUB_BIN_NAME="$CASE_BIN_NAME" \
      TIMEOUT_STUB_LOG="$CASE_LOG/timeout.log" \
      bash "$RENDERED_PKGS" 2>&1
  )"
  CASE_HOOK_RC=$?
}

expect_log() { # expect_log <file> <extended-regex> <description>
  if grep -Eq -- "$2" "$1"; then return 0; fi
  CASE_ERR+="; $3 (missing /$2/ in $(basename "$1"))"
  return 1
}

count_matching() { # count_matching <file> <extended-regex>
  local n
  n="$(grep -Ec -- "$2" "$1" 2>/dev/null || true)"
  printf '%s\n' "${n:-0}"
}

# --- case: a clean first pass runs the whole install once -------------------
case_pkg_clean_first_pass() {
  new_pkg_case pkg_clean
  write_pkg_config 'bat = "0.26.1"'
  run_pkg_hook

  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$CASE_OUT" 'mise install complete' 'completion line missing'
  case "$CASE_OUT" in
    *STALL/FAILED* | *MISSING:* | *FALLBACK:*)
      CASE_ERR+="; clean install produced recovery output"
      ;;
  esac
  expect_log "$CASE_LOG/timeout.log" '^--kill-after=10s --signal=TERM 1800 .* install$' 'whole install was not timeout-bounded'
  [ "$(count_matching "$CASE_LOG/mise.log" '^ls --missing$')" -eq 0 ] ||
    CASE_ERR+="; clean install queried missing tools"
  [ "$(count_calls "$CASE_LOG/npm.log")" -eq 0 ] || CASE_ERR+="; npm was invoked during a clean install"
}

# --- case: a non-npm tool that stalls twice is named and retried ------------
case_pkg_non_npm_stall() {
  new_pkg_case pkg_non_npm_stall
  write_pkg_config 'bat = "0.26.1"'
  set_pkg_missing 'bat  0.26.1 (missing)  /h/.config/mise/mise.toml  0.26.1'
  CASE_WHOLE=fail
  CASE_FAIL_TOOLS=bat
  run_pkg_hook

  [ "$CASE_HOOK_RC" -eq 1 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 1)"
  expect_contains "$CASE_OUT" 'MISSING: bat' 'stuck tool not named'
  expect_contains "$CASE_OUT" 'STALL/FAILED: bat (attempt 1)' 'first attempt not reported'
  expect_contains "$CASE_OUT" 'STALL/FAILED: bat (attempt 2)' 'retry attempt not reported'
  expect_contains "$CASE_OUT" 'install bat' 'manual install command missing'
  [ "$(count_matching "$CASE_LOG/timeout.log" '^--kill-after=10s --signal=TERM 900 .* install bat$')" -eq 2 ] ||
    CASE_ERR+="; per-tool attempts were not both timeout-bounded"
  [ "$(count_calls "$CASE_LOG/npm.log")" -eq 0 ] || CASE_ERR+="; npm fallback was used for a non-npm tool"
}

# --- case: an npm tool stalls, the npm fallback recovers it -----------------
case_pkg_npm_fallback() {
  new_pkg_case pkg_npm_fallback
  write_pkg_config '"npm:openclaw" = "1.2.3"'
  set_pkg_missing 'npm:openclaw  1.2.3 (missing)  /h/.config/mise/mise.toml  1.2.3'
  # The whole install fails once, then the final authority re-run succeeds.
  CASE_WHOLE=fail-then-ok
  CASE_FAIL_TOOLS='npm:openclaw'
  CASE_BIN_NAME=openclaw
  run_pkg_hook

  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$CASE_OUT" 'FALLBACK: npm install -g openclaw' 'npm fallback not logged'
  expect_contains "$CASE_OUT" 'may differ from the mise pin' 'npm pin caveat missing'
  expect_contains "$CASE_OUT" "VERIFIED: $CASE_NPM_PREFIX/bin/openclaw" \
    'executable was not verified at the npm prefix'
  expect_contains "$CASE_OUT" 'SATISFIED: npm:openclaw' 'fallback recovery not reconciled with mise'
  expect_contains "$CASE_OUT" 'FINAL: re-running mise install' 'final authority was not run'
  expect_contains "$CASE_OUT" 'final run succeeded' 'final run success not reported'
  expect_log "$CASE_LOG/npm.log" '^install -g openclaw@1\.2\.3$' 'npm fallback used the wrong package/version'
  expect_log "$CASE_LOG/timeout.log" '^--kill-after=10s --signal=TERM 900 npm install -g openclaw@1\.2\.3$' 'npm fallback was not timeout-bounded'
  [ -x "$CASE_NPM_PREFIX/bin/openclaw" ] || CASE_ERR+="; fallback executable was not created"
}

# --- case: npm fallback installs but the executable is missing --------------
case_pkg_npm_missing_binary() {
  new_pkg_case pkg_npm_missing_binary
  write_pkg_config '"npm:openclaw" = "1.2.3"'
  set_pkg_missing 'npm:openclaw  1.2.3 (missing)  /h/.config/mise/mise.toml  1.2.3'
  CASE_WHOLE=fail
  CASE_FAIL_TOOLS='npm:openclaw'
  CASE_BIN_NAME=""
  run_pkg_hook

  [ "$CASE_HOOK_RC" -eq 1 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 1)"
  expect_contains "$CASE_OUT" "$CASE_NPM_PREFIX/bin/openclaw is missing or not executable" \
    'missing executable not named at the npm prefix'
  expect_contains "$CASE_OUT" 'An executable earlier on PATH does not count' \
    'PATH-decoy caveat missing'
  [ "$(count_matching "$CASE_LOG/npm.log" '^install -g openclaw@1\.2\.3$')" -eq 1 ] ||
    CASE_ERR+="; npm fallback did not run"
}

# --- case: the test escape hatch skips everything ---------------------------
case_pkg_skip() {
  new_pkg_case pkg_skip
  write_pkg_config 'bat = "0.26.1"'
  CASE_SKIP=1
  run_pkg_hook

  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$CASE_OUT" 'SKIP: mise install skipped' 'skip line missing'
  [ "$(count_calls "$CASE_LOG/mise.log")" -eq 0 ] || CASE_ERR+="; mise was invoked despite the escape hatch"
  [ "$(count_calls "$CASE_LOG/npm.log")" -eq 0 ] || CASE_ERR+="; npm was invoked despite the escape hatch"
  [ "$(count_calls "$CASE_LOG/timeout.log")" -eq 0 ] || CASE_ERR+="; timeout was invoked despite the escape hatch"
}

# --- case: tools still missing after the loop are listed --------------------
case_pkg_leftover_missing() {
  new_pkg_case pkg_leftover_missing
  write_pkg_config 'bat = "0.26.1"' 'fd = "10.5.2"'
  set_pkg_missing \
    'bat  0.26.1 (missing)  /h/.config/mise/mise.toml  0.26.1' \
    'fd   10.5.2 (missing)  /h/.config/mise/mise.toml  10.5.2'
  CASE_WHOLE=fail
  CASE_FAIL_TOOLS='bat:fd'
  run_pkg_hook

  [ "$CASE_HOOK_RC" -eq 1 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 1)"
  expect_contains "$CASE_OUT" 'MISSING: bat' 'bat not named'
  expect_contains "$CASE_OUT" 'MISSING: fd' 'fd not named'
  expect_contains "$CASE_OUT" 'install bat' 'bat manual command missing'
  expect_contains "$CASE_OUT" 'install fd' 'fd manual command missing'
  [ "$(count_matching "$CASE_LOG/timeout.log" '^--kill-after=10s --signal=TERM 900 .* install bat$')" -eq 2 ] ||
    CASE_ERR+="; bat was not retried twice"
  [ "$(count_matching "$CASE_LOG/timeout.log" '^--kill-after=10s --signal=TERM 900 .* install fd$')" -eq 2 ] ||
    CASE_ERR+="; fd was not retried twice"
}

# --- case: a failed listing must never look like success (reproduced) ------
# Reproduced failure: mise cannot resolve its config, so `mise ls --missing`
# exits non-zero with empty stdout. That used to be read as "nothing missing"
# and the hook exited 0 without a single tool row.
case_pkg_ls_failure() {
  new_pkg_case pkg_ls_failure
  write_pkg_config 'bat = "0.26.1"'
  set_pkg_missing
  CASE_WHOLE=fail
  CASE_LS_MODE=fail
  CASE_LS_RC=2
  printf 'mise: failed to resolve config file\n' >"$CASE_LOG/mise-stderr.txt"
  run_pkg_hook

  [ "$CASE_HOOK_RC" -eq 1 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 1)"
  expect_contains "$CASE_OUT" 'cannot list missing tools' 'listing failure not reported'
  expect_contains "$CASE_OUT" 'ls --missing exited 2' 'listing exit status not reported'
  expect_contains "$CASE_OUT" 'failed to resolve config file' 'listing stderr not shown'
  case "$CASE_OUT" in
    *'mise install complete'*) CASE_ERR+="; a failed install printed a success line" ;;
  esac
  # One whole attempt only: the hook must stop instead of confirming or exiting 0.
  [ "$(count_matching "$CASE_LOG/mise.log" '^install$')" -eq 1 ] ||
    CASE_ERR+="; the hook continued past the failed listing"
}

# --- case: an empty missing list is not proof the install worked -----------
case_pkg_empty_missing_final_fails() {
  new_pkg_case pkg_empty_missing_final_fails
  write_pkg_config 'bat = "0.26.1"'
  set_pkg_missing
  CASE_WHOLE=fail
  run_pkg_hook

  [ "$CASE_HOOK_RC" -eq 1 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 1)"
  expect_contains "$CASE_OUT" 'no tool is reported missing' 'empty list was not called out'
  expect_contains "$CASE_OUT" 'FINAL: re-running mise install' 'final authority was not run'
  expect_contains "$CASE_OUT" 'failed on the final run' 'final failure not reported'
  expect_contains "$CASE_OUT" 'install command still exited non-zero' \
    'final error without a named tool missing'
  case "$CASE_OUT" in
    *'mise install complete'*) CASE_ERR+="; a failed install printed a success line" ;;
  esac
  [ "$(count_matching "$CASE_LOG/mise.log" '^install$')" -eq 2 ] ||
    CASE_ERR+="; the final install was not the second whole run"
}

# --- case: a decoy binary earlier on PATH is not proof of an npm install ----
case_pkg_npm_decoy_binary() {
  new_pkg_case pkg_npm_decoy_binary
  write_pkg_config '"npm:openclaw" = "1.2.3"'
  set_pkg_missing 'npm:openclaw  1.2.3 (missing)  /h/.config/mise/mise.toml  1.2.3'
  CASE_WHOLE=fail
  CASE_FAIL_TOOLS='npm:openclaw'
  CASE_BIN_NAME=""
  printf '#!/bin/sh\nexit 0\n' >"$CASE_BIN/openclaw"
  chmod +x "$CASE_BIN/openclaw"
  run_pkg_hook

  [ "$CASE_HOOK_RC" -eq 1 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 1)"
  expect_contains "$CASE_OUT" "$CASE_NPM_PREFIX/bin/openclaw is missing or not executable" \
    'decoy on PATH was treated as proof'
  case "$CASE_OUT" in
    *'VERIFIED:'*) CASE_ERR+="; the decoy binary was verified" ;;
  esac
  # The decoy is really on the hook's PATH, so only the prefix check can fail.
  [ -x "$CASE_BIN/openclaw" ] || CASE_ERR+="; decoy binary missing from the fixture"
}

# --- case: the binary under the npm prefix is proof, even beside a decoy ----
case_pkg_npm_prefix_binary() {
  new_pkg_case pkg_npm_prefix_binary
  write_pkg_config '"npm:openclaw" = "latest"'
  set_pkg_missing 'npm:openclaw  latest (missing)  /h/.config/mise/mise.toml  latest'
  CASE_WHOLE=fail-then-ok
  CASE_FAIL_TOOLS='npm:openclaw'
  CASE_BIN_NAME=openclaw
  printf '#!/bin/sh\nexit 0\n' >"$CASE_BIN/openclaw"
  chmod +x "$CASE_BIN/openclaw"
  run_pkg_hook

  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$CASE_OUT" "VERIFIED: $CASE_NPM_PREFIX/bin/openclaw" \
    'prefix binary was not verified'
  expect_contains "$CASE_OUT" 'SATISFIED: npm:openclaw' 'npm recovery not reconciled'
  expect_log "$CASE_LOG/npm.log" '^install -g openclaw$' 'unpinned npm fallback did not run'
  [ -x "$CASE_NPM_PREFIX/bin/openclaw" ] || CASE_ERR+="; prefix binary was not created"
}

# --- case: npm satisfied the tool but the final install still fails --------
case_pkg_npm_final_failure() {
  new_pkg_case pkg_npm_final_failure
  write_pkg_config '"npm:openclaw" = "1.2.3"'
  set_pkg_missing 'npm:openclaw  1.2.3 (missing)  /h/.config/mise/mise.toml  1.2.3'
  CASE_WHOLE=fail
  CASE_FAIL_TOOLS='npm:openclaw'
  CASE_BIN_NAME=openclaw
  run_pkg_hook

  [ "$CASE_HOOK_RC" -eq 1 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 1)"
  expect_contains "$CASE_OUT" 'SATISFIED: npm:openclaw' 'npm recovery not reported'
  expect_contains "$CASE_OUT" 'provided by the global npm fallback; mise still reports it missing' \
    'npm remainder was not explained'
  expect_contains "$CASE_OUT" 'failed on the final run' 'final failure not reported'
  case "$CASE_OUT" in
    *'mise install complete'*) CASE_ERR+="; a satisfied npm tool hid a failed install" ;;
  esac
}

# --- case: no GNU timeout -> portable bound still stops a sleeping install --
case_pkg_portable_bound() {
  new_pkg_case pkg_portable_bound
  write_pkg_config 'bat = "0.26.1"'
  set_pkg_missing
  CASE_WHOLE=hang
  CASE_INSTALL_TIMEOUT=1
  CASE_PATH="$CASE_BIN:$(minimal_bin_path)"
  local started=$SECONDS
  run_pkg_hook
  local elapsed=$((SECONDS - started))

  [ "$CASE_HOOK_RC" -eq 1 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 1)"
  expect_contains "$CASE_OUT" 'BOUND: mise install exceeded 1s; sending TERM' \
    'portable bound did not log the deadline'
  expect_contains "$CASE_OUT" 'failed on the final run' 'portable bound did not stop the install'
  [ "$elapsed" -lt 25 ] || CASE_ERR+="; the sleeping install was not terminated (${elapsed}s)"
  [ ! -s "$CASE_LOG/timeout.log" ] || CASE_ERR+="; GNU timeout was used although it is absent"
}

# --- case: GNU timeout gets kill-after so an ignored TERM still stops -------
case_pkg_gnu_timeout_kill_after() {
  new_pkg_case pkg_gnu_kill_after
  write_pkg_config 'bat = "0.26.1"'
  run_pkg_hook

  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_log "$CASE_LOG/timeout.log" '^--kill-after=10s --signal=TERM 1800 .* install$' \
    'GNU timeout was not given kill-after/signal'
}

# --- case: portable bound kills the whole attempt's process group ----------
case_pkg_portable_kills_group() {
  new_pkg_case pkg_portable_group
  write_pkg_config 'bat = "0.26.1"'
  set_pkg_missing
  CASE_WHOLE=spawn-hang
  CASE_INSTALL_TIMEOUT=1
  CASE_MARKER="$CASE_LOG/attempt-marker"
  CASE_PATH="$CASE_BIN:$(minimal_bin_path)"
  local started=$SECONDS
  run_pkg_hook
  local elapsed=$((SECONDS - started))

  [ "$CASE_HOOK_RC" -eq 1 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 1)"
  expect_contains "$CASE_OUT" 'sending TERM' 'bound did not fire'
  [ "$elapsed" -lt 25 ] || CASE_ERR+="; the hung attempt was not terminated (${elapsed}s)"
  if pgrep -f -- "$CASE_MARKER" >/dev/null 2>&1; then
    CASE_ERR+="; a process from the bounded attempt is still running"
    pkill -KILL -f -- "$CASE_MARKER" 2>/dev/null || true
  fi
}

# --- case: an attempt that ignores TERM is KILLed after the grace period ---
case_pkg_portable_kill_after_ignored_term() {
  new_pkg_case pkg_portable_ignore_term
  write_pkg_config 'bat = "0.26.1"'
  set_pkg_missing
  CASE_WHOLE=ignore-term
  CASE_INSTALL_TIMEOUT=1
  CASE_KILL_GRACE=1
  CASE_MARKER="$CASE_LOG/attempt-marker"
  CASE_PATH="$CASE_BIN:$(minimal_bin_path)"
  local started=$SECONDS
  run_pkg_hook
  local elapsed=$((SECONDS - started))

  [ "$CASE_HOOK_RC" -eq 1 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 1)"
  expect_contains "$CASE_OUT" 'ignored TERM; sending KILL' 'ignored TERM was not escalated'
  [ "$elapsed" -lt 25 ] || CASE_ERR+="; the TERM-ignoring attempt was not killed (${elapsed}s)"
  if pgrep -f -- "$CASE_MARKER" >/dev/null 2>&1; then
    CASE_ERR+="; a process from the TERM-ignoring attempt is still running"
    pkill -KILL -f -- "$CASE_MARKER" 2>/dev/null || true
  fi
}

# --- case: leader exits on TERM but its child ignores it ---------------------
# The old grace loop watched only the leader, so a leader that exited on TERM
# skipped the KILL and left the TERM-ignoring child running for a retry to
# overlap. The bound must follow the process group and KILL it.
case_pkg_portable_leader_exits_child_survives() {
  new_pkg_case pkg_portable_leader_exit
  write_pkg_config 'bat = "0.26.1"'
  set_pkg_missing
  CASE_WHOLE=leader-exits-child-ignores-term
  CASE_INSTALL_TIMEOUT=1
  CASE_KILL_GRACE=1
  CASE_MARKER="$CASE_LOG/attempt-marker"
  CASE_PATH="$CASE_BIN:$(minimal_bin_path)"
  local started=$SECONDS
  run_pkg_hook
  local elapsed=$((SECONDS - started))

  [ "$CASE_HOOK_RC" -eq 1 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 1)"
  expect_contains "$CASE_OUT" 'ignored TERM; sending KILL' \
    'a child that outlived the leader was not escalated to KILL'
  [ "$elapsed" -lt 25 ] || CASE_ERR+="; the attempt was not terminated (${elapsed}s)"
  if pgrep -f -- "$CASE_MARKER" >/dev/null 2>&1; then
    CASE_ERR+="; the leader's TERM-ignoring child is still running"
    pkill -KILL -f -- "$CASE_MARKER" 2>/dev/null || true
  fi
}

# --- case: setsid present -> the pid poll still enforces the bound ----------
# The old runner checked the process group before setsid had created it, left
# the loop at once, and waited forever. This drives the extracted function
# directly with setsid on PATH.
case_pkg_portable_setsid_pid_poll() {
  new_pkg_case pkg_portable_setsid
  local bin script out rc started elapsed b p
  bin="$CASE_DIR/setsid-bin"
  mkdir -p "$bin"
  for b in bash sleep kill sed awk grep; do
    p="$(command -v "$b" 2>/dev/null || true)"
    [ -n "$p" ] && ln -sf "$p" "$bin/$b"
  done
  p="$(command -v setsid 2>/dev/null || true)"
  if [ -z "$p" ]; then
    CASE_ERR+="; setsid is not available, cannot exercise the regression"
    return
  fi
  ln -sf "$p" "$bin/setsid"

  script="$CASE_DIR/bound.sh"
  {
    sed -n '/^log() /,/^}/p' "$RENDERED_PKGS"
    sed -n '/^kill_group() /,/^}/p' "$RENDERED_PKGS"
    sed -n '/^run_bounded_portable() /,/^}/p' "$RENDERED_PKGS"
    printf 'KILL_GRACE=1\n'
    printf 'run_bounded_portable 1 budget bash -c %q\n' 'exec -a dotfiles-bound-child sleep 3'
    printf 'printf "BOUND_RC=%%s\\n" "$?"\n'
  } >"$script"
  if ! bash -n "$script" 2>/dev/null; then
    CASE_ERR+="; the extracted bound harness does not parse"
    return
  fi

  started=$SECONDS
  out="$(env -i HOME="$CASE_HOME" PATH="$bin" bash "$script" 2>&1)"
  rc=$?
  elapsed=$((SECONDS - started))

  [ "$rc" -eq 0 ] || CASE_ERR+="; harness exit $rc"
  expect_contains "$out" 'BOUND_RC=124' 'the bound did not return 124'
  expect_contains "$out" 'sending TERM' 'the deadline was never reached'
  [ "$elapsed" -lt 10 ] || CASE_ERR+="; the bound took ${elapsed}s (want about 1s)"
  sleep 1
  if pgrep -f -- 'dotfiles-bound-child' >/dev/null 2>&1; then
    CASE_ERR+="; a child from the bounded command is still running"
    pkill -KILL -f -- 'dotfiles-bound-child' 2>/dev/null || true
  fi
}

# --- case: a symlinked parent is named as the cause, not the checkout ------
case_symlink_parent_missing_target() {
  new_case symlink_parent
  write_external 'linked/opencode' 'https://example.invalid/opencode.git'
  local real link target
  real="$CASE_DIR/real"
  link="$CASE_HOME/linked"
  target="$link/opencode"
  mkdir -p "$real"
  ln -s "$real" "$link"

  run_hook

  [ "$CASE_HOOK_RC" -eq 1 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 1)"
  expect_contains "$CASE_OUT" 'PARENT is the problem' 'symlinked parent not named'
  expect_contains "$CASE_OUT" 'moving the checkout aside cannot fix it' 'recovery limitation not stated'
  expect_contains "$CASE_OUT" "$link" 'symlink component not named'
  [ -z "$(ls -A "$real")" ] || CASE_ERR+="; the hook wrote through the symlink"
  [ "$(git_calls)" -eq 0 ] || CASE_ERR+="; git was invoked $(git_calls) time(s)"
}
case_symlink_ancestor() {
  new_case symlink_ancestor
  write_external 'linked/opencode' 'https://example.invalid/opencode.git'
  local real link
  real="$CASE_DIR/real"
  link="$CASE_HOME/linked"
  mkdir -p "$real"
  ln -s "$real" "$link"

  run_hook

  [ "$CASE_HOOK_RC" -eq 1 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 1)"
  expect_contains "$CASE_OUT" 'reached through a symlink' 'symlink ancestor not reported'
  expect_contains "$CASE_OUT" "$link" 'symlink component not named'
  expect_contains "$CASE_OUT" 'refusing to write through it' 'refusal message missing'
  [ -z "$(ls -A "$real")" ] || CASE_ERR+="; the hook wrote through the symlink"
  [ "$(git_calls)" -eq 0 ] || CASE_ERR+="; git was invoked $(git_calls) time(s)"
}

# --- externals cleanup hook fixtures ---------------------------------------
run_cleanup_hook() {
  CASE_OUT="$(
    env -i \
      HOME="$CASE_HOME" \
      PATH="$STUB_BIN:$PATH" \
      CHEZMOI_DEST_DIR="$CASE_HOME" \
      CHEZMOI_SOURCE_DIR="$CASE_SRC" \
      GIT_STUB_LOG="$CASE_LOG/git.log" \
      GIT_STUB_MODE=noop \
      bash "$RENDERED_CLEANUP" 2>&1
  )"
  CASE_HOOK_RC=$?
}

# --- case: cleanup removes the empty directory the pre-hook left -----------
case_cleanup_empty_dir() {
  new_case cleanup_empty_dir
  write_external '.config/opencode' 'https://example.invalid/opencode-config.git'
  local target
  target="$(target_path '.config/opencode')"
  mkdir -p "$target"

  run_cleanup_hook

  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$CASE_OUT" "CLEANUP: removed empty external directory $target" \
    'removal not logged'
  [ ! -e "$target" ] || CASE_ERR+="; the empty directory was not removed"
  [ "$(git_calls)" -eq 0 ] || CASE_ERR+="; cleanup invoked git"
}

# --- case: cleanup preserves content and real checkouts --------------------
case_cleanup_preserves() {
  new_case cleanup_preserves
  write_external '.config/opencode' 'https://example.invalid/opencode-config.git'
  write_external '.zsh/zsh-autosuggestions' 'https://example.invalid/zsh-autosuggestions.git' \
    "$CASE_SRC/.chezmoiexternals/zsh-autosuggestions.toml"
  local with_content checkout before
  with_content="$(target_path '.config/opencode')"
  checkout="$(target_path '.zsh/zsh-autosuggestions')"
  mkdir -p "$with_content"
  printf 'keep me\n' >"$with_content/notes.txt"
  before="$(cksum <"$with_content/notes.txt")"
  mkdir -p "$checkout/.git"
  printf 'ref: refs/heads/main\n' >"$checkout/.git/HEAD"
  printf 'keep\n' >"$checkout/local.txt"
  local before_checkout
  before_checkout="$(cksum <"$checkout/local.txt")"

  run_cleanup_hook

  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  case "$CASE_OUT" in
    *CLEANUP:*) CASE_ERR+="; cleanup removed a directory it must keep" ;;
  esac
  [ -f "$with_content/notes.txt" ] || CASE_ERR+="; non-empty external directory was removed"
  expect_contains "$(cksum <"$with_content/notes.txt")" "$before" 'content was modified'
  [ -f "$checkout/local.txt" ] || CASE_ERR+="; checkout directory was removed"
  expect_contains "$(cksum <"$checkout/local.txt")" "$before_checkout" 'checkout was modified'
}

# --- case: cleanup is idempotent ------------------------------------------
case_cleanup_idempotent() {
  new_case cleanup_idempotent
  write_external '.config/opencode' 'https://example.invalid/opencode-config.git'
  local target first second
  target="$(target_path '.config/opencode')"
  mkdir -p "$target"

  run_cleanup_hook
  first="$CASE_HOOK_RC"
  local first_out="$CASE_OUT"
  run_cleanup_hook
  second="$CASE_HOOK_RC"

  [ "$first" -eq 0 ] || CASE_ERR+="; first run exit $first (want 0)"
  [ "$second" -eq 0 ] || CASE_ERR+="; second run exit $second (want 0)"
  expect_contains "$first_out" "CLEANUP: removed empty external directory $target" \
    'the removal was not reported'
  case "$CASE_OUT" in
    *'removed empty external directory'*)
      CASE_ERR+="; the second run reported removing a directory that was already gone"
      ;;
  esac
  [ ! -e "$target" ] || CASE_ERR+="; the empty directory reappeared"
}

# --- case: refresh not due -> pre-hook dir removed by post-apply cleanup ----
# Two-hook sequence: the pre-apply hook creates an empty directory for a missing
# external, apply skips the clone because the refresh is not due (stub git never
# clones), and the cleanup hook removes the leftover.
case_cleanup_refresh_not_due() {
  new_case cleanup_refresh_not_due
  write_external '.config/opencode' 'https://example.invalid/opencode-config.git'
  local target
  target="$(target_path '.config/opencode')"
  CASE_GIT_MODE=noop

  run_hook
  local pre_rc="$CASE_HOOK_RC"
  local pre_empty=1
  if [ -d "$target" ] && [ -z "$(ls -A "$target")" ]; then pre_empty=0; fi

  run_cleanup_hook
  local post_rc="$CASE_HOOK_RC"

  [ "$pre_rc" -eq 0 ] || CASE_ERR+="; pre-apply hook exit $pre_rc (want 0)"
  [ "$pre_empty" -eq 0 ] || CASE_ERR+="; pre-apply hook left no empty directory"
  [ "$post_rc" -eq 0 ] || CASE_ERR+="; cleanup exit $post_rc (want 0)"
  expect_contains "$CASE_OUT" "CLEANUP: removed empty external directory $target" \
    'cleanup did not remove the refresh-not-due leftover'
  [ ! -e "$target" ] || CASE_ERR+="; the empty directory survived cleanup"
  [ "$(git_calls)" -eq 0 ] || CASE_ERR+="; git was invoked $(git_calls) time(s)"
}

# --- case: cleanup refuses to rmdir through a symlinked ancestor -----------
case_cleanup_symlink_ancestor() {
  new_case cleanup_symlink
  write_external 'linked/opencode' 'https://example.invalid/opencode-config.git'
  local real link target
  real="$CASE_DIR/real"
  link="$CASE_HOME/linked"
  target="$link/opencode"
  mkdir -p "$real/opencode"
  ln -s "$real" "$link"

  run_cleanup_hook

  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$CASE_OUT" 'is a symlink' 'symlinked ancestor not reported'
  case "$CASE_OUT" in
    *'CLEANUP: removed'*) CASE_ERR+="; cleanup removed a directory through a symlink" ;;
  esac
  [ -d "$real/opencode" ] || CASE_ERR+="; cleanup deleted the real directory through the symlink"
}

# --- login-shell hook -------------------------------------------------------
# Closed PATH: stubs for chsh, getent, uname, and zsh, plus bash/timeout/grep.
# The real chsh is not on PATH, so a case cannot change this machine's shell.
new_login_case() { # new_login_case <name>
  CASE_DIR="$WORK/cases/$1"
  rm -rf "$CASE_DIR"
  CASE_HOME="$CASE_DIR/home"
  CASE_BIN="$CASE_DIR/bin"
  CASE_LOG="$CASE_DIR/log"
  mkdir -p "$CASE_HOME" "$CASE_BIN" "$CASE_LOG"
  : >"$CASE_LOG/chsh.log"
  : >"$CASE_LOG/getent.log"
  CASE_SHELLS="$CASE_DIR/shells"
  CASE_LOGIN_SHELL=/bin/bash
  CASE_OS=Linux
  CASE_LOGIN_ENV=
  CASE_NONINTERACTIVE=
  CASE_CHSH_RC=0
  CASE_WITH_ZSH=1
  CASE_WITH_GETENT=1
  CASE_WITH_CHSH=1
  CASE_LIST_ZSH=1
  CASE_HOOK_RC=0
  CASE_OUT=
}

login_tool_path() {
  local dir="$CASE_DIR/tools" b p
  mkdir -p "$dir"
  for b in bash timeout grep python3; do
    p="$(command -v "$b" 2>/dev/null || true)"
    if [ -z "$p" ]; then
      CASE_ERR+="; required tool $b is missing"
      printf '%s\n' "$dir"
      return
    fi
    ln -sf "$p" "$dir/$b"
  done
  printf '%s\n' "$dir"
}

prepare_login_stubs() {
  cat >"$CASE_BIN/uname" <<'STUB'
#!/bin/bash
printf '%s\n' "${UNAME_STUB_OS:?UNAME_STUB_OS unset}"
STUB
  chmod +x "$CASE_BIN/uname"
  if [ "$CASE_WITH_GETENT" -eq 1 ]; then
    cat >"$CASE_BIN/getent" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"${GETENT_STUB_LOG:?GETENT_STUB_LOG unset}"
if [ "${1:-}" = "passwd" ] && [ "${2:-}" = "tester" ]; then
  printf '%s\n' "${GETENT_PASSWD_LINE:?GETENT_PASSWD_LINE unset}"
  exit 0
fi
exit 2
STUB
    chmod +x "$CASE_BIN/getent"
  fi
  if [ "$CASE_WITH_CHSH" -eq 1 ]; then
    cat >"$CASE_BIN/chsh" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"${CHSH_STUB_LOG:?CHSH_STUB_LOG unset}"
exit "${CHSH_STUB_RC:-0}"
STUB
    chmod +x "$CASE_BIN/chsh"
  fi
  if [ "$CASE_WITH_ZSH" -eq 1 ]; then
    printf '#!/bin/sh\nexit 0\n' >"$CASE_BIN/zsh"
    chmod +x "$CASE_BIN/zsh"
  fi
  if [ "$CASE_WITH_ZSH" -eq 1 ] && [ "$CASE_LIST_ZSH" -eq 1 ]; then
    printf '%s\n' "$CASE_BIN/zsh" >"$CASE_SHELLS"
  else
    printf '%s\n' '/usr/bin/bash' >"$CASE_SHELLS"
  fi
}

# mode is "pipe" (stdin is the line y, stdout is not a tty) or "pty".
# pty_answer "-" sends nothing; "EMPTY" sends a bare newline; anything else
# is written after the question appears.
run_login_hook() {
  local mode="${1:-pipe}" pty_answer="${2:-}" tools path
  prepare_login_stubs
  tools="$(login_tool_path)"
  path="$CASE_BIN:$tools"
  if [ "$mode" = "pty" ]; then
    CASE_OUT="$(
      env -i \
        HOME="$CASE_HOME" \
        USER=tester \
        PATH="$path" \
        DOTFILES_TEST_SHELLS_FILE="$CASE_SHELLS" \
        DOTFILES_LOGIN_SHELL="$CASE_LOGIN_ENV" \
        DOTFILES_NONINTERACTIVE="$CASE_NONINTERACTIVE" \
        CHSH_STUB_LOG="$CASE_LOG/chsh.log" \
        CHSH_STUB_RC="$CASE_CHSH_RC" \
        GETENT_STUB_LOG="$CASE_LOG/getent.log" \
        GETENT_PASSWD_LINE="tester:x:1000:1000:Test:/home/tester:${CASE_LOGIN_SHELL}" \
        UNAME_STUB_OS="$CASE_OS" \
        LOGIN_PTY_ANSWER="$pty_answer" \
        LOGIN_PTY_SCRIPT="$RENDERED_LOGIN" \
        timeout 10 python3 - <<'PY'
import os, pty, select, sys, time

script = os.environ["LOGIN_PTY_SCRIPT"]
answer = os.environ.get("LOGIN_PTY_ANSWER", "-")
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", script])

buf = b""
sent = False
deadline = time.time() + 8
status = None

def drain():
    global buf
    while True:
        ready, _, _ = select.select([fd], [], [], 0.1)
        if not ready:
            return
        try:
            data = os.read(fd, 4096)
        except OSError:
            return
        if not data:
            return
        buf += data

while time.time() < deadline:
    ready, _, _ = select.select([fd], [], [], 0.2)
    if ready:
        try:
            data = os.read(fd, 4096)
        except OSError:
            data = b""
        if data:
            buf += data
            if (not sent) and answer != "-" and b"Switch your login shell to zsh?" in buf:
                payload = b"\n" if answer == "EMPTY" else answer.encode() + b"\n"
                try:
                    os.write(fd, payload)
                except OSError:
                    pass
                sent = True
    try:
        wpid, st = os.waitpid(pid, os.WNOHANG)
    except ChildProcessError:
        status = 0
        break
    if wpid == pid:
        status = st
        drain()
        break
else:
    try:
        os.kill(pid, 9)
    except OSError:
        pass
    try:
        os.waitpid(pid, 0)
    except ChildProcessError:
        pass
    sys.stdout.buffer.write(buf)
    sys.exit(124)

sys.stdout.buffer.write(buf)
if status is None:
    sys.exit(124)
if os.WIFEXITED(status):
    sys.exit(os.WEXITSTATUS(status))
sys.exit(1)
PY
    )"
  else
    CASE_OUT="$(
      printf 'y\n' | env -i \
        HOME="$CASE_HOME" \
        USER=tester \
        PATH="$path" \
        DOTFILES_TEST_SHELLS_FILE="$CASE_SHELLS" \
        DOTFILES_LOGIN_SHELL="$CASE_LOGIN_ENV" \
        DOTFILES_NONINTERACTIVE="$CASE_NONINTERACTIVE" \
        CHSH_STUB_LOG="$CASE_LOG/chsh.log" \
        CHSH_STUB_RC="$CASE_CHSH_RC" \
        GETENT_STUB_LOG="$CASE_LOG/getent.log" \
        GETENT_PASSWD_LINE="tester:x:1000:1000:Test:/home/tester:${CASE_LOGIN_SHELL}" \
        UNAME_STUB_OS="$CASE_OS" \
        timeout 5 bash "$RENDERED_LOGIN" 2>&1
    )"
  fi
  CASE_HOOK_RC=$?
}

login_chsh_log() { cat "$CASE_LOG/chsh.log" 2>/dev/null || true; }

assert_no_chsh() {
  if [ -s "$CASE_LOG/chsh.log" ]; then
    CASE_ERR+="; chsh was invoked ($(login_chsh_log))"
  fi
}

# --- case: non-interactive never prompts or runs chsh ----------------------
# stdin is a pipe holding "y". A hook that ignored the TTY check would treat
# that as consent and call chsh. timeout turns a blocked read into exit 124.
case_login_noninteractive() {
  new_login_case login_noninteractive
  run_login_hook pipe
  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$CASE_OUT" "chsh -s \"\$(command -v zsh)\"" 'non-interactive hint missing'
  case "$CASE_OUT" in
    *'Switch your login shell'*) CASE_ERR+="; non-interactive run prompted" ;;
  esac
  assert_no_chsh
  expect_contains "$(cat "$CASE_LOG/getent.log")" 'passwd tester' \
    'login shell was not read with getent'
}

# --- case: login shell is already zsh --------------------------------------
case_login_already_zsh() {
  new_login_case login_already_zsh
  CASE_LOGIN_SHELL=/usr/bin/zsh
  CASE_LOGIN_ENV=zsh
  run_login_hook pipe
  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$CASE_OUT" 'SKIP: login shell is already zsh (/usr/bin/zsh)' \
    'already-zsh skip missing'
  case "$CASE_OUT" in
    *'chsh -s'*) CASE_ERR+="; already-zsh run offered chsh" ;;
  esac
  assert_no_chsh
}

# --- case: DOTFILES_LOGIN_SHELL=skip does nothing --------------------------
case_login_skip() {
  new_login_case login_skip
  CASE_LOGIN_ENV=skip
  run_login_hook pipe
  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$CASE_OUT" 'SKIP: login shell (DOTFILES_LOGIN_SHELL=skip)' \
    'skip override missing'
  [ ! -s "$CASE_LOG/getent.log" ] || CASE_ERR+="; skip override still read the passwd entry"
  assert_no_chsh
  case "$CASE_OUT" in
    *'Switch your login shell'*) CASE_ERR+="; skip override prompted" ;;
  esac
}

# --- case: zsh path missing from the shells file ---------------------------
case_login_not_in_shells() {
  new_login_case login_not_in_shells
  CASE_LIST_ZSH=0
  run_login_hook pipe
  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$CASE_OUT" 'is not listed in /etc/shells' 'shells hint missing'
  expect_contains "$CASE_OUT" "chsh -s \"\$(command -v zsh)\"" 'manual command missing'
  assert_no_chsh
}

# --- case: zsh is not installed --------------------------------------------
case_login_no_zsh() {
  new_login_case login_no_zsh
  CASE_WITH_ZSH=0
  run_login_hook pipe
  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$CASE_OUT" 'SKIP: login shell (zsh is not installed)' \
    'missing-zsh skip missing'
  assert_no_chsh
}

# --- case: macOS is skipped even when the override asks to switch ---------
case_login_darwin() {
  new_login_case login_darwin
  CASE_OS=Darwin
  CASE_LOGIN_ENV=zsh
  run_login_hook pipe
  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$CASE_OUT" 'SKIP: login shell (macOS already defaults to zsh)' \
    'macOS skip missing'
  [ ! -s "$CASE_LOG/getent.log" ] || CASE_ERR+="; macOS skip still read the passwd entry"
  assert_no_chsh
}

# --- case: an unrecognized OS does not switch ------------------------------
case_login_unknown_os() {
  new_login_case login_unknown_os
  CASE_OS=FreeBSD
  run_login_hook pipe
  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$CASE_OUT" 'SKIP: login shell (OS FreeBSD is not Linux)' \
    'unknown-OS skip missing'
  assert_no_chsh
}

# --- case: DOTFILES_LOGIN_SHELL=zsh runs chsh without asking ---------------
case_login_override_zsh() {
  new_login_case login_override_zsh
  CASE_LOGIN_ENV=zsh
  run_login_hook pipe
  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$(login_chsh_log)" "-s $CASE_BIN/zsh" 'chsh was not given the zsh path'
  expect_contains "$CASE_OUT" "login shell set to $CASE_BIN/zsh" 'success was not logged'
  case "$CASE_OUT" in
    *'Switch your login shell'*) CASE_ERR+="; override prompted" ;;
  esac
}

# --- case: a failed chsh is a warning and exit 0 ---------------------------
case_login_chsh_fails() {
  new_login_case login_chsh_fails
  CASE_LOGIN_ENV=zsh
  CASE_CHSH_RC=1
  run_login_hook pipe
  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$CASE_OUT" "WARN: chsh -s $CASE_BIN/zsh failed (exit 1)" \
    'chsh failure was not a warning'
  expect_contains "$(login_chsh_log)" "-s $CASE_BIN/zsh" 'failing chsh was not invoked'
}

# --- case: missing chsh does not fail apply --------------------------------
case_login_no_chsh() {
  new_login_case login_no_chsh
  CASE_LOGIN_ENV=zsh
  CASE_WITH_CHSH=0
  run_login_hook pipe
  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$CASE_OUT" 'WARN: chsh is not available' 'missing chsh was not a warning'
  assert_no_chsh
}

# --- case: an unknown override value does not switch -----------------------
case_login_bad_override() {
  new_login_case login_bad_override
  CASE_LOGIN_ENV=bash
  run_login_hook pipe
  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$CASE_OUT" 'DOTFILES_LOGIN_SHELL must be zsh or skip' \
    'unknown override was not rejected'
  assert_no_chsh
}

# --- case: a TTY defaults to no --------------------------------------------
case_login_tty_default_no() {
  new_login_case login_tty_default_no
  run_login_hook pty EMPTY
  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$CASE_OUT" 'Switch your login shell to zsh?' 'TTY prompt missing'
  assert_no_chsh
  expect_contains "$CASE_OUT" 'login shell unchanged' 'decline was not logged'
}

# --- case: answering y on a TTY runs chsh ----------------------------------
case_login_tty_yes() {
  new_login_case login_tty_yes
  run_login_hook pty y
  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$CASE_OUT" 'Switch your login shell to zsh?' 'TTY prompt missing'
  expect_contains "$(login_chsh_log)" "-s $CASE_BIN/zsh" 'answering y did not run chsh'
}

# --- case: unattended on a TTY does not prompt -----------------------------
case_login_tty_noninteractive() {
  new_login_case login_tty_noninteractive
  CASE_NONINTERACTIVE=1
  run_login_hook pty -
  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$CASE_OUT" "chsh -s \"\$(command -v zsh)\"" 'unattended hint missing'
  case "$CASE_OUT" in
    *'Switch your login shell'*) CASE_ERR+="; unattended TTY prompted" ;;
  esac
  assert_no_chsh
}

# --- case: explicit zsh on a TTY does not wait for an answer ---------------
case_login_tty_override() {
  new_login_case login_tty_override
  CASE_LOGIN_ENV=zsh
  run_login_hook pty -
  [ "$CASE_HOOK_RC" -eq 0 ] || CASE_ERR+="; exit $CASE_HOOK_RC (want 0)"
  expect_contains "$(login_chsh_log)" "-s $CASE_BIN/zsh" 'TTY override did not run chsh'
  case "$CASE_OUT" in
    *'Switch your login shell'*) CASE_ERR+="; TTY override prompted" ;;
  esac
}

# --- runner -----------------------------------------------------------------
run_case() { # run_case <function> <label>
  CASE_ERR=""
  "$1"
  if [ -z "$CASE_ERR" ]; then
    pass "$2"
  else
    fail "$2${CASE_ERR}"
  fi
}

run_case case_absent_target 'missing checkout with recorded state is prepared for clone'
run_case case_preserve_checkout 'existing checkout with a local change is preserved'
run_case case_non_git_content 'non-checkout content stops apply and is preserved'
run_case case_empty_dir 'empty leftover directory is cloned'
run_case case_clone_failure 'clone failure stops apply with a readable message'
run_case case_clone_configured_args 'configured clone args are replayed and pull args are not'
run_case case_clone_default_depth 'an external with no clone args is still cloned shallow'
run_case case_clone_timeout_invalid 'a non-numeric clone timeout falls back to 300s'
run_case case_clone_partial_cleanup 'a failed clone removes only the directory the hook created'
run_case case_clone_timeout 'a hung recovery clone is bounded and its partial directory is removed'
run_case case_clone_no_timeout 'without GNU timeout the recovery clone still runs, unbounded'
run_case case_target_is_file 'regular file at the target path is preserved'
run_case case_only_non_git_repo 'non git-repo externals are ignored'
run_case case_multiple_externals 'externals are read from both external files'
run_case case_templated_url 'templated url refuses recovery before changing anything'
run_case case_unsafe_target_path 'a target that escapes the destination is refused'
run_case case_stable_checkout 'an existing checkout stays identical across runs'
run_case case_missing_source_dir 'unknown source directory skips quietly'
run_case case_pkg_clean_first_pass 'a clean install runs once, bounded, with no recovery loop'
run_case case_pkg_non_npm_stall 'a stalled non-npm tool is named, retried, and fails with a manual command'
run_case case_pkg_npm_fallback 'a stalled npm tool recovers via npm fallback and executable verification'
run_case case_pkg_npm_missing_binary 'npm fallback without the executable fails and names it'
run_case case_pkg_skip 'DOTFILES_TEST_SKIP_PACKAGES skips mise and npm entirely'
run_case case_pkg_leftover_missing 'tools still missing after the loop are listed with manual commands'
run_case case_pkg_ls_failure 'a failed missing-tool listing exits 1 instead of a false success'
run_case case_pkg_empty_missing_final_fails 'an empty missing list cannot hide a failed final install'
run_case case_pkg_npm_decoy_binary 'a decoy binary earlier on PATH does not satisfy the npm fallback'
run_case case_pkg_npm_prefix_binary 'the binary under the npm prefix satisfies the fallback'
run_case case_pkg_npm_final_failure 'an npm-satisfied tool still fails when the final install fails'
run_case case_pkg_portable_bound 'without GNU timeout the portable bound stops a sleeping install'
run_case case_pkg_gnu_timeout_kill_after 'GNU timeout is given kill-after and an explicit TERM signal'
run_case case_pkg_portable_kills_group 'the portable bound kills a sleeping child with the attempt group'
run_case case_pkg_portable_kill_after_ignored_term 'an attempt that ignores TERM is KILLed after the grace period'
run_case case_pkg_portable_leader_exits_child_survives 'a TERM-ignoring child is KILLed after its leader exits'
run_case case_pkg_portable_setsid_pid_poll 'with setsid present the pid poll still enforces the bound'
run_case case_symlink_ancestor 'a target reached through a symlink is refused'
run_case case_symlink_parent_missing_target 'a missing target under a symlinked parent names the parent as the cause'
run_case case_cleanup_empty_dir 'post-apply cleanup removes an empty external directory'
run_case case_cleanup_preserves 'post-apply cleanup preserves content and checkouts'
run_case case_cleanup_idempotent 'post-apply cleanup is idempotent'
run_case case_cleanup_refresh_not_due 'pre-hook directory is removed when the refresh is not due'
run_case case_cleanup_symlink_ancestor 'post-apply cleanup refuses to remove through a symlinked ancestor'
run_case case_login_noninteractive 'non-interactive login-shell hook prints chsh and does not run it'
run_case case_login_already_zsh 'an existing zsh login shell is left unchanged'
run_case case_login_skip 'DOTFILES_LOGIN_SHELL=skip does not read the shell or run chsh'
run_case case_login_not_in_shells 'a zsh path missing from /etc/shells is skipped'
run_case case_login_no_zsh 'a missing zsh binary is skipped'
run_case case_login_darwin 'macOS is skipped even when DOTFILES_LOGIN_SHELL=zsh'
run_case case_login_unknown_os 'an unrecognized OS is skipped'
run_case case_login_override_zsh 'DOTFILES_LOGIN_SHELL=zsh runs chsh without asking'
run_case case_login_chsh_fails 'a failed chsh warns and exits 0'
run_case case_login_no_chsh 'a missing chsh warns and exits 0'
run_case case_login_bad_override 'an unknown DOTFILES_LOGIN_SHELL value does not switch'
run_case case_login_tty_default_no 'a TTY prompt defaults to no'
run_case case_login_tty_yes 'answering y on a TTY runs chsh'
run_case case_login_tty_noninteractive 'DOTFILES_NONINTERACTIVE=1 on a TTY does not prompt'
run_case case_login_tty_override 'DOTFILES_LOGIN_SHELL=zsh on a TTY does not wait for an answer'

printf '\nSummary: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
