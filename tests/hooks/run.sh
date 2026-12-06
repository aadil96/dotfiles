#!/usr/bin/env bash
# Offline tests for the rendered pre-apply hooks.
#
# Every case renders .chezmoiscripts/run_before_01-externals.sh.tmpl with
# `chezmoi execute-template` exactly as chezmoi would, then runs the rendered
# script against a mktemp fixture HOME and a fixture source directory. Nothing
# outside the workspace is read or written: the real HOME, the real chezmoi
# state, and the network are never touched.
#
# Two stubs go on PATH for every case:
#   git     - records every argv and emulates `git clone` (or fails on demand)
#   chezmoi - records every argv
# The chezmoi stub exists to assert the hook never invokes chezmoi. A nested
# `chezmoi state` call from a run_before hook cannot work: the outer apply
# holds the persistent-state lock, so the nested call dies with "timeout
# obtaining persistent state lock" (reproduced against chezmoi v2.72.1). The
# recovery therefore works through the checkout and needs no chezmoi call at
# all; any chezmoi argv recorded by a case is a regression.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOOK_TMPL="$REPO/.chezmoiscripts/run_before_01-externals.sh.tmpl"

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
  pass 'rendered hook passes bash -n'
else
  fail "rendered hook fails bash -n: $(tail -1 "$WORK/render.syntax" 2>/dev/null)"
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
if [ "${1:-}" = "clone" ] && [ -n "${3:-}" ]; then
  mkdir -p "$3/.git"
  printf 'ref: refs/heads/main\n' >"$3/.git/HEAD"
  printf 'stub clone\n' >"$3/stub-content"
fi
exit 0
STUB

cat >"$STUB_BIN/chezmoi" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"${CHEZMOI_STUB_LOG:?CHEZMOI_STUB_LOG unset}"
exit 0
STUB

chmod +x "$STUB_BIN/git" "$STUB_BIN/chezmoi"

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
  CASE_GIT_MODE=ok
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
  CASE_OUT="$(
    env -i \
      HOME="$CASE_HOME" \
      PATH="$STUB_BIN:$PATH" \
      CHEZMOI_DEST_DIR="$CASE_HOME" \
      CHEZMOI_SOURCE_DIR="$CASE_SRC" \
      CHEZMOI_EXECUTABLE="$STUB_BIN/chezmoi" \
      GIT_STUB_LOG="$CASE_LOG/git.log" \
      GIT_STUB_MODE="$CASE_GIT_MODE" \
      CHEZMOI_STUB_LOG="$CASE_LOG/chezmoi.log" \
      bash "$RENDERED" 2>&1
  )"
  CASE_HOOK_RC=$?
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
    "clone https://example.invalid/opencode-config.git $target" 'git clone argv wrong'
  [ -d "$target/.git" ] || CASE_ERR+="; clone did not produce a checkout"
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
  [ "$(chezmoi_calls)" -eq 0 ] || CASE_ERR+="; chezmoi was invoked $(chezmoi_calls) time(s)"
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
run_case case_target_is_file 'regular file at the target path is preserved'
run_case case_only_non_git_repo 'non git-repo externals are ignored'
run_case case_multiple_externals 'externals are read from both external files'
run_case case_templated_url 'templated url refuses recovery before changing anything'
run_case case_unsafe_target_path 'a target that escapes the destination is refused'
run_case case_stable_checkout 'an existing checkout stays identical across runs'
run_case case_missing_source_dir 'unknown source directory skips quietly'

printf '\nSummary: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
