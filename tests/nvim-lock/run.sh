#!/usr/bin/env bash
# Offline tests for dotfiles-nvim-lock (issue #88).
#
# Every case runs the helper against a mktemp fixture HOME with a stub
# chezmoi/nvim/git/timeout on PATH, so the real $HOME, the real chezmoi source,
# and the network are never touched. The managed lockfile and the live lockfile
# are fixture files; no Neovim plugin content is generated.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="${REPO}/dot_local/bin/executable_dotfiles-nvim-lock"
LAZY_LUA="${REPO}/dot_config/nvim/lua/config/lazy.lua"
BASE_PATH="/usr/bin:/bin"

SHA_A=1111111111111111111111111111111111111111
SHA_B=2222222222222222222222222222222222222222
SHA_C=3333333333333333333333333333333333333333
SHA_D=4444444444444444444444444444444444444444

# Isolate the harness from the caller's real HOME and XDG directories.
TEST_HOME="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-nvim-lock-home.XXXXXX")"
export HOME="${TEST_HOME}/home"
export XDG_CONFIG_HOME="${HOME}/.config"
export XDG_DATA_HOME="${HOME}/.local/share"
export XDG_STATE_HOME="${HOME}/.local/state"
export XDG_CACHE_HOME="${HOME}/.cache"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
  GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR GIT_NAMESPACE
mkdir -p "${HOME}/.config/nvim" "${XDG_DATA_HOME}" "${XDG_STATE_HOME}" "${XDG_CACHE_HOME}" "${XDG_CONFIG_HOME}"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-nvim-lock-tests.XXXXXX")"
cleanup() { rm -rf "${WORK}" "${TEST_HOME}"; }
trap cleanup EXIT

PASS=0
FAIL=0
CASE_ERR=""

pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$*"; }

expect_contains() { # expect_contains <text> <needle> <description>
  case "$1" in
    *"$2"*) return 0 ;;
    *) CASE_ERR+="; $3 (missing '$2')" ;;
  esac
}

# --- stubs ------------------------------------------------------------------
STUB_BIN="${WORK}/bin"
mkdir -p "${STUB_BIN}"

cat >"${STUB_BIN}/chezmoi" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"${CHEZMOI_STUB_LOG:?CHEZMOI_STUB_LOG unset}"
if [ "${1:-}" = "source-path" ]; then
  [ -n "${CHEZMOI_STUB_SOURCE:-}" ] || exit 1
  printf '%s\n' "${CHEZMOI_STUB_SOURCE}"
  exit 0
fi
exit 0
STUB

cat >"${STUB_BIN}/git" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"${GIT_STUB_LOG:?GIT_STUB_LOG unset}"
for arg in "$@"; do
  if [ "${arg}" = "status" ]; then
    [ -z "${GIT_STUB_STATUS:-}" ] || printf '%s\n' "${GIT_STUB_STATUS}"
    [ -z "${GIT_STUB_STATUS_RC:-}" ] || exit "${GIT_STUB_STATUS_RC}"
    exit 0
  fi
  if [ "${arg}" = "--show-toplevel" ]; then
    [ "${GIT_STUB_MODE:-repo}" = "repo" ] || exit 128
    printf '%s\n' "${GIT_STUB_ROOT:?GIT_STUB_ROOT unset}"
    exit 0
  fi
  if [ "${arg}" = "ls-files" ]; then
    [ "${GIT_STUB_LS_FILES:-tracked}" != "untracked" ] || exit 1
    exit 0
  fi
done
exit 0
STUB

cat >"${STUB_BIN}/nvim" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"${NVIM_STUB_LOG:?NVIM_STUB_LOG unset}"
if [ -n "${NVIM_ENV_STUB_LOG:-}" ]; then
  printf 'XDG_CONFIG_HOME=%s NVIM_APPNAME=%s\n' \
    "${XDG_CONFIG_HOME:-}" "${NVIM_APPNAME:-}" >>"${NVIM_ENV_STUB_LOG}"
fi
if [ -n "${NVIM_STUB_FAIL_PASS:-}" ]; then
  pass_file="${NVIM_STUB_LOG}.passes"
  pass_count=0
  [ ! -f "${pass_file}" ] || pass_count="$(cat "${pass_file}")"
  pass_count=$((pass_count + 1))
  printf '%s\n' "${pass_count}" >"${pass_file}"
  [ "${pass_count}" != "${NVIM_STUB_FAIL_PASS}" ] || exit 1
fi
[ "${NVIM_STUB_MODE:-noop}" != "fail" ] || exit 1
if [ "${NVIM_STUB_MODE:-noop}" = "copy" ]; then
  cp -- "${NVIM_STUB_SOURCE:?NVIM_STUB_SOURCE unset}" "${NVIM_STUB_LIVE:?NVIM_STUB_LIVE unset}"
fi
if [ "${NVIM_STUB_MODE:-noop}" = "drift" ]; then
  cp -- "${NVIM_STUB_DRIFT:?NVIM_STUB_DRIFT unset}" "${NVIM_STUB_LIVE:?NVIM_STUB_LIVE unset}"
fi
# Arm the pinned cp failure only on the named pass, so the earlier snapshot and
# source-copy calls still behave normally.
if [ -n "${NVIM_STUB_ARM_CP:-}" ]; then
  arm_pass="${NVIM_STUB_ARM_PASS:-1}"
  arm_file="${NVIM_STUB_LOG}.arms"
  arm_count=0
  [ ! -f "${arm_file}" ] || arm_count="$(cat "${arm_file}")"
  arm_count=$((arm_count + 1))
  printf '%s\n' "${arm_count}" >"${arm_file}"
  [ "${arm_count}" != "${arm_pass}" ] || : >"${NVIM_STUB_ARM_CP}"
fi
exit 0
STUB

cat >"${STUB_BIN}/cp" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"${CP_STUB_LOG:-/dev/null}"
if [ -n "${CP_STUB_FAIL_DEST:-}" ] && [ -e "${CP_STUB_ARM:-/nonexistent}" ]; then
  for last in "$@"; do :; done
  if [ "$last" = "${CP_STUB_FAIL_DEST}" ]; then
    # Model a copy that fails after writing part of the destination.
    [ -z "${CP_STUB_PARTIAL:-}" ] || printf 'partial\n' >"${last}"
    [ -z "${CP_STUB_FAIL_ONCE:-}" ] || rm -f -- "${CP_STUB_ARM}"
    exit 1
  fi
fi
exec "${REAL_CP:?REAL_CP unset}" "$@"
STUB

cat >"${STUB_BIN}/timeout" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"${TIMEOUT_STUB_LOG:?TIMEOUT_STUB_LOG unset}"
shift
exec "$@"
STUB

chmod +x "${STUB_BIN}/chezmoi" "${STUB_BIN}/git" "${STUB_BIN}/nvim" "${STUB_BIN}/timeout" "${STUB_BIN}/cp"

# Real cp, so the wrapper only intercepts the destination it is told to fail.
REAL_CP="$(command -v cp)"

# stage_bin <dir> <cmd>...; symlink only the named stubs so a case can omit one.
stage_bin() {
  local dir="$1" cmd
  shift
  mkdir -p "${dir}"
  for cmd in "$@"; do
    ln -sf "${STUB_BIN}/${cmd}" "${dir}/${cmd}"
  done
}

ALL_BIN="${WORK}/bin-all"
stage_bin "${ALL_BIN}" chezmoi git nvim timeout cp

# make_restricted_bin <dir> <stub>...; only core utilities plus the named
# stubs, so a refusal case proves the tool is absent instead of relying on the
# host not having it installed.
make_restricted_bin() {
  local dir="$1" util stub
  shift
  mkdir -p "${dir}"
  for util in bash cat cp dirname grep mktemp rm sed sort awk; do
    ln -sf "$(command -v "${util}")" "${dir}/${util}"
  done
  for stub in "$@"; do
    ln -sf "${STUB_BIN}/${stub}" "${dir}/${stub}"
  done
}

# --- fixture helpers --------------------------------------------------------

new_case() { # new_case <name>
  CASE_DIR="${WORK}/cases/$1"
  rm -rf "${CASE_DIR}"
  CASE_HOME="${CASE_DIR}/home"
  CASE_SRC="${CASE_DIR}/src"
  CASE_LOG="${CASE_DIR}/log"
  LIVE="${CASE_HOME}/.config/nvim/lazy-lock.json"
  SRC_LOCK="${CASE_SRC}/dot_config/nvim/lazy-lock.json"
  mkdir -p "${CASE_HOME}/.config/nvim" "$(dirname "${SRC_LOCK}")" "${CASE_LOG}"
  : >"${CASE_LOG}/chezmoi.log"
  : >"${CASE_LOG}/git.log"
  : >"${CASE_LOG}/nvim.log"
  : >"${CASE_LOG}/nvim-env.log"
  : >"${CASE_LOG}/timeout.log"
  CASE_PATH="${ALL_BIN}:${BASE_PATH}"
  CASE_GIT_MODE=repo
  CASE_GIT_ROOT="${CASE_SRC}"
  CASE_GIT_STATUS=""
  CASE_GIT_STATUS_RC=""
  CASE_GIT_LS_FILES=tracked
  CASE_NVIM_MODE=noop
  CASE_NVIM_FAIL_PASS=""
  CASE_NVIM_DRIFT=""
  CASE_NVIM_ARM_CP=""
  CASE_NVIM_ARM_PASS=""
  CASE_CP_ARM=""
  CASE_CP_FAIL_DEST=""
  CASE_CP_FAIL_ONCE=""
  CASE_CP_PARTIAL=""
  CASE_XDG="${CASE_HOME}/.config"
  CASE_NVIM_APPNAME=""
  CASE_OUT=""
  CASE_RC=0
}

# write_lock <path> <name:sha[:branch]>...; branch defaults to main.
write_lock() {
  local path="$1" entry name rest sha branch first=1
  shift
  {
    printf '{\n'
    for entry in "$@"; do
      name="${entry%%:*}"
      rest="${entry#*:}"
      sha="${rest%%:*}"
      if [[ "${rest}" == *:* ]]; then
        branch="${rest#*:}"
      else
        branch="main"
      fi
      if ((first)); then
        first=0
      else
        printf ',\n'
      fi
      printf '  "%s": { "branch": "%s", "commit": "%s" }' "${name}" "${branch}" "${sha}"
    done
    printf '\n}\n'
  } >"${path}"
}

run_lock() {
  CASE_OUT="$(
    env -i \
      HOME="${CASE_HOME}" \
      XDG_DATA_HOME="${CASE_HOME}/.local/share" \
      XDG_CONFIG_HOME="${CASE_XDG}" \
      NVIM_APPNAME="${CASE_NVIM_APPNAME}" \
      PATH="${CASE_PATH}" \
      CHEZMOI_STUB_SOURCE="${SRC_LOCK}" \
      CHEZMOI_STUB_LOG="${CASE_LOG}/chezmoi.log" \
      GIT_STUB_MODE="${CASE_GIT_MODE}" \
      GIT_STUB_ROOT="${CASE_GIT_ROOT}" \
      GIT_STUB_STATUS="${CASE_GIT_STATUS}" \
      GIT_STUB_STATUS_RC="${CASE_GIT_STATUS_RC}" \
      GIT_STUB_LS_FILES="${CASE_GIT_LS_FILES}" \
      GIT_STUB_LOG="${CASE_LOG}/git.log" \
      NVIM_STUB_MODE="${CASE_NVIM_MODE}" \
      NVIM_STUB_FAIL_PASS="${CASE_NVIM_FAIL_PASS}" \
      NVIM_STUB_DRIFT="${CASE_NVIM_DRIFT}" \
      NVIM_STUB_ARM_CP="${CASE_NVIM_ARM_CP}" \
      NVIM_STUB_ARM_PASS="${CASE_NVIM_ARM_PASS:-2}" \
      NVIM_STUB_SOURCE="${SRC_LOCK}" \
      NVIM_STUB_LIVE="${LIVE}" \
      NVIM_STUB_LOG="${CASE_LOG}/nvim.log" \
      NVIM_ENV_STUB_LOG="${CASE_LOG}/nvim-env.log" \
      TIMEOUT_STUB_LOG="${CASE_LOG}/timeout.log" \
      CP_STUB_LOG="${CASE_LOG}/cp.log" \
      CP_STUB_ARM="${CASE_CP_ARM}" \
      CP_STUB_FAIL_DEST="${CASE_CP_FAIL_DEST}" \
      CP_STUB_FAIL_ONCE="${CASE_CP_FAIL_ONCE}" \
      CP_STUB_PARTIAL="${CASE_CP_PARTIAL}" \
      REAL_CP="${REAL_CP}" \
      bash "${SCRIPT}" "$@" 2>&1
  )"
  CASE_RC=$?
}

# --- cases ------------------------------------------------------------------

case_lazy_sets_missing_false() {
  if ! grep -Eq '^[[:space:]]*missing = false,' "${LAZY_LUA}"; then
    CASE_ERR+="; lazy.lua no longer sets install.missing = false"
  fi
  if ! grep -Fq 'dotfiles-nvim-lock' "${LAZY_LUA}"; then
    CASE_ERR+="; lazy.lua does not name the update path"
  fi
}

case_help() {
  new_case help
  run_lock --help
  [ "${CASE_RC}" -eq 0 ] || CASE_ERR+="; exit ${CASE_RC} (want 0)"
  expect_contains "${CASE_OUT}" 'Usage:' 'usage text missing'
  expect_contains "${CASE_OUT}" 'restore' 'restore not documented'
}

case_unknown_command() {
  new_case unknown
  run_lock frobnicate
  [ "${CASE_RC}" -eq 1 ] || CASE_ERR+="; exit ${CASE_RC} (want 1)"
  expect_contains "${CASE_OUT}" 'unknown command: frobnicate' 'unknown command not named'
}

case_status_identical() {
  new_case status_identical
  write_lock "${SRC_LOCK}" "alpha.nvim:${SHA_A}" "beta.nvim:${SHA_B}"
  write_lock "${LIVE}" "alpha.nvim:${SHA_A}" "beta.nvim:${SHA_B}"
  run_lock status
  [ "${CASE_RC}" -eq 0 ] || CASE_ERR+="; exit ${CASE_RC} (want 0)"
  expect_contains "${CASE_OUT}" 'MATCH' 'match message missing'
  case "${CASE_OUT}" in
    *'"branch"'*) CASE_ERR+="; output looks like it printed the whole lockfile" ;;
  esac
}

case_status_live_ahead() {
  new_case status_live_ahead
  write_lock "${SRC_LOCK}" "alpha.nvim:${SHA_A}" "beta.nvim:${SHA_B}"
  write_lock "${LIVE}" "alpha.nvim:${SHA_A}" "beta.nvim:${SHA_B}" "gamma.nvim:${SHA_C}"
  run_lock status
  [ "${CASE_RC}" -eq 3 ] || CASE_ERR+="; exit ${CASE_RC} (want 3)"
  expect_contains "${CASE_OUT}" 'live-ahead' 'ahead not classified'
  expect_contains "${CASE_OUT}" 'gamma.nvim' 'changed plugin not named'
  expect_contains "${CASE_OUT}" 'sync' 'sync next step missing'
}

case_status_live_behind() {
  new_case status_live_behind
  write_lock "${SRC_LOCK}" "alpha.nvim:${SHA_A}" "beta.nvim:${SHA_B}" "gamma.nvim:${SHA_C}"
  write_lock "${LIVE}" "alpha.nvim:${SHA_A}" "beta.nvim:${SHA_B}"
  run_lock status
  [ "${CASE_RC}" -eq 3 ] || CASE_ERR+="; exit ${CASE_RC} (want 3)"
  expect_contains "${CASE_OUT}" 'live-behind' 'behind not classified'
  expect_contains "${CASE_OUT}" 'gamma.nvim' 'missing plugin not named'
  expect_contains "${CASE_OUT}" 'restore' 'restore next step missing'
}

case_status_commit_differs() {
  new_case status_commit_differs
  write_lock "${SRC_LOCK}" "alpha.nvim:${SHA_A}"
  write_lock "${LIVE}" "alpha.nvim:${SHA_B}"
  run_lock status
  [ "${CASE_RC}" -eq 3 ] || CASE_ERR+="; exit ${CASE_RC} (want 3)"
  expect_contains "${CASE_OUT}" 'commit differs: alpha.nvim' 'commit difference not named'
}

case_status_branch_differs() {
  new_case status_branch_differs
  write_lock "${SRC_LOCK}" "alpha.nvim:${SHA_A}:main"
  write_lock "${LIVE}" "alpha.nvim:${SHA_A}:dev"
  run_lock status
  [ "${CASE_RC}" -eq 3 ] || CASE_ERR+="; exit ${CASE_RC} (want 3)"
  expect_contains "${CASE_OUT}" 'branch differs: alpha.nvim' 'branch difference not named'
  expect_contains "${CASE_OUT}" 'live=dev' 'live branch not shown'
  expect_contains "${CASE_OUT}" 'source=main' 'source branch not shown'
  case "${CASE_OUT}" in
    *'commit differs'*) CASE_ERR+="; a branch-only difference was reported as a commit difference" ;;
  esac
}

case_status_without_chezmoi() {
  new_case without_chezmoi
  write_lock "${SRC_LOCK}" "alpha.nvim:${SHA_A}"
  write_lock "${LIVE}" "alpha.nvim:${SHA_A}"
  make_restricted_bin "${WORK}/bin-no-chezmoi" git nvim timeout
  CASE_PATH="${WORK}/bin-no-chezmoi"
  run_lock status
  [ "${CASE_RC}" -eq 2 ] || CASE_ERR+="; exit ${CASE_RC} (want 2)"
  expect_contains "${CASE_OUT}" 'chezmoi is not on PATH' 'missing chezmoi not reported'
}

case_sync_copies_without_committing() {
  new_case sync_copy
  write_lock "${SRC_LOCK}" "alpha.nvim:${SHA_A}" "beta.nvim:${SHA_B}"
  write_lock "${LIVE}" "alpha.nvim:${SHA_A}" "beta.nvim:${SHA_D}"
  local live_before src_before
  live_before="$(cksum <"${LIVE}")"
  src_before="$(cksum <"${SRC_LOCK}")"

  run_lock sync

  [ "${CASE_RC}" -eq 0 ] || CASE_ERR+="; exit ${CASE_RC} (want 0)"
  if cmp -s "${LIVE}" "${SRC_LOCK}"; then
    :
  else
    CASE_ERR+="; source lockfile does not match the live lockfile after sync"
  fi
  [ "$(cksum <"${LIVE}")" = "${live_before}" ] || CASE_ERR+='; sync modified the live lockfile'
  [ "$(cksum <"${SRC_LOCK}")" != "${src_before}" ] || CASE_ERR+='; sync did not change the source lockfile'
  expect_contains "${CASE_OUT}" 'review: git -C' 'review command missing'
  expect_contains "${CASE_OUT}" 'commit: git -C' 'commit command missing'
  [ "$(grep -c 'rev-parse --show-toplevel$' "${CASE_LOG}/git.log" || true)" -eq 1 ] ||
    CASE_ERR+='; git work-tree check did not run exactly once'
  if ! grep -Fq -- 'status --porcelain -- dot_config/nvim/lazy-lock.json' "${CASE_LOG}/git.log"; then
    CASE_ERR+='; sync did not check the source lockfile for uncommitted changes'
  fi
  if ! grep -Fq -- 'ls-files --error-unmatch -- dot_config/nvim/lazy-lock.json' "${CASE_LOG}/git.log"; then
    CASE_ERR+='; sync did not require the source lockfile to be tracked'
  fi
  if grep -Eq '(^| )commit( |$)|(^| )add( |$)' "${CASE_LOG}/git.log"; then
    CASE_ERR+='; sync ran a git write command'
  fi
}

case_sync_refuses_dirty_source() {
  new_case sync_dirty_source
  write_lock "${SRC_LOCK}" "alpha.nvim:${SHA_A}"
  write_lock "${LIVE}" "alpha.nvim:${SHA_D}"
  CASE_GIT_STATUS=" M dot_config/nvim/lazy-lock.json"
  local src_before
  src_before="$(cksum <"${SRC_LOCK}")"

  run_lock sync

  [ "${CASE_RC}" -eq 2 ] || CASE_ERR+="; exit ${CASE_RC} (want 2)"
  expect_contains "${CASE_OUT}" 'uncommitted changes' 'refusal reason missing'
  expect_contains "${CASE_OUT}" 'review: git -C' 'review command missing'
  [ "$(cksum <"${SRC_LOCK}")" = "${src_before}" ] ||
    CASE_ERR+='; refused sync still overwrote the source lockfile'
  if grep -Eq '(^| )commit( |$)|(^| )add( |$)' "${CASE_LOG}/git.log"; then
    CASE_ERR+='; refused sync ran a git write command'
  fi
}

case_sync_refuses_status_failure() {
  new_case sync_status_failure
  write_lock "${SRC_LOCK}" "alpha.nvim:${SHA_A}"
  write_lock "${LIVE}" "alpha.nvim:${SHA_D}"
  # git status fails with no output: that must never read as "clean".
  CASE_GIT_STATUS=""
  CASE_GIT_STATUS_RC=128
  local src_before
  src_before="$(cksum <"${SRC_LOCK}")"

  run_lock sync

  [ "${CASE_RC}" -eq 2 ] || CASE_ERR+="; exit ${CASE_RC} (want 2)"
  expect_contains "${CASE_OUT}" 'could not verify the source lockfile state with git' \
    'fixed refusal message missing'
  [ "$(cksum <"${SRC_LOCK}")" = "${src_before}" ] ||
    CASE_ERR+='; a failed git status still overwrote the source lockfile'
  if grep -Eq '(^| )commit( |$)|(^| )add( |$)' "${CASE_LOG}/git.log"; then
    CASE_ERR+='; refused sync ran a git write command'
  fi
}

case_sync_refuses_symlinked_source() {
  new_case sync_symlink_source
  local fixture before
  fixture="${CASE_SRC}/dot_config/nvim/lazy-lock.fixture.json"
  write_lock "${fixture}" "alpha.nvim:${SHA_A}" "beta.nvim:${SHA_B}"
  rm -f -- "${SRC_LOCK}"
  ln -s "${fixture}" "${SRC_LOCK}"
  write_lock "${LIVE}" "alpha.nvim:${SHA_D}"
  before="$(cksum <"${fixture}")"

  run_lock sync

  [ "${CASE_RC}" -eq 2 ] || CASE_ERR+="; exit ${CASE_RC} (want 2)"
  expect_contains "${CASE_OUT}" 'is not a regular file' 'refusal reason missing'
  [ "$(cksum <"${fixture}")" = "${before}" ] ||
    CASE_ERR+='; a symlinked source lockfile still overwrote its target'
  [ ! -s "${CASE_LOG}/cp.log" ] || CASE_ERR+='; refused sync still copied a file'
}

case_sync_refuses_untracked_source() {
  new_case sync_untracked_source
  write_lock "${SRC_LOCK}" "alpha.nvim:${SHA_A}"
  write_lock "${LIVE}" "alpha.nvim:${SHA_D}"
  CASE_GIT_LS_FILES=untracked
  local src_before
  src_before="$(cksum <"${SRC_LOCK}")"

  run_lock sync

  [ "${CASE_RC}" -eq 2 ] || CASE_ERR+="; exit ${CASE_RC} (want 2)"
  expect_contains "${CASE_OUT}" 'is not tracked by git' 'refusal reason missing'
  [ "$(cksum <"${SRC_LOCK}")" = "${src_before}" ] ||
    CASE_ERR+='; an untracked source lockfile was overwritten'
}

case_sync_refuses_symlinked_parent() {
  new_case sync_symlink_parent
  local outside before
  outside="${CASE_DIR}/outside/dot_config/nvim"
  mkdir -p "${outside}"
  write_lock "${outside}/lazy-lock.json" "alpha.nvim:${SHA_A}"
  rm -rf -- "${CASE_SRC}/dot_config/nvim"
  ln -s "${outside}" "${CASE_SRC}/dot_config/nvim"
  write_lock "${LIVE}" "alpha.nvim:${SHA_D}"
  before="$(cksum <"${outside}/lazy-lock.json")"

  run_lock sync

  [ "${CASE_RC}" -eq 2 ] || CASE_ERR+="; exit ${CASE_RC} (want 2)"
  expect_contains "${CASE_OUT}" 'resolves to' 'refusal reason missing'
  [ "$(cksum <"${outside}/lazy-lock.json")" = "${before}" ] ||
    CASE_ERR+='; sync wrote through a symlinked parent directory'
}

case_sync_refuses_outside_work_tree() {
  new_case sync_no_repo
  write_lock "${SRC_LOCK}" "alpha.nvim:${SHA_A}"
  write_lock "${LIVE}" "alpha.nvim:${SHA_B}" "gamma.nvim:${SHA_C}"
  CASE_GIT_MODE=none
  local src_before
  src_before="$(cksum <"${SRC_LOCK}")"

  run_lock sync

  [ "${CASE_RC}" -eq 2 ] || CASE_ERR+="; exit ${CASE_RC} (want 2)"
  expect_contains "${CASE_OUT}" 'not inside a git work tree' 'refusal reason missing'
  [ "$(cksum <"${SRC_LOCK}")" = "${src_before}" ] || CASE_ERR+='; refused sync still copied the lockfile'
}

case_restore_converges() {
  new_case restore_converges
  write_lock "${SRC_LOCK}" "alpha.nvim:${SHA_A}" "beta.nvim:${SHA_B}"
  write_lock "${LIVE}" "alpha.nvim:${SHA_D}" "beta.nvim:${SHA_B}"
  CASE_NVIM_MODE=copy

  run_lock restore

  [ "${CASE_RC}" -eq 0 ] || CASE_ERR+="; exit ${CASE_RC} (want 0)"
  if cmp -s "${LIVE}" "${SRC_LOCK}"; then
    :
  else
    CASE_ERR+='; live lockfile did not converge to the managed source'
  fi
  expect_contains "${CASE_OUT}" 'MATCH' 'match not reported after restore'
  if ! grep -Fqx -- '--headless +Lazy! install +qa' "${CASE_LOG}/nvim.log"; then
    CASE_ERR+='; restore did not install plugins before restoring'
  fi
  if ! grep -Fqx -- '--headless +Lazy! restore +qa' "${CASE_LOG}/nvim.log"; then
    CASE_ERR+='; restore did not run nvim headless with Lazy! restore'
  fi
  if ! grep -Fq -- '1800 env XDG_CONFIG_HOME=' "${CASE_LOG}/timeout.log" ||
    ! grep -Fq -- 'nvim --headless +Lazy! restore +qa' "${CASE_LOG}/timeout.log"; then
    CASE_ERR+='; restore was not timeout-bounded with the managed environment'
  fi
  [ "$(grep -c . "${CASE_LOG}/nvim.log" || true)" -eq 2 ] ||
    CASE_ERR+='; restore did not run exactly two headless nvim passes'
  [ "$(ls -A "$(dirname "${LIVE}")")" = "lazy-lock.json" ] ||
    CASE_ERR+='; a successful restore left a snapshot or recovery file behind'
}

case_restore_uses_managed_config() {
  new_case restore_managed_config
  write_lock "${SRC_LOCK}" "alpha.nvim:${SHA_A}"
  write_lock "${LIVE}" "alpha.nvim:${SHA_D}"
  printf '%s\n' '-- fixture init' >"${CASE_HOME}/.config/nvim/init.lua"
  CASE_XDG="${CASE_DIR}/hostile-config"
  CASE_NVIM_APPNAME="hostile-app"
  CASE_NVIM_MODE=copy

  run_lock restore

  [ "${CASE_RC}" -eq 0 ] || CASE_ERR+="; exit ${CASE_RC} (want 0)"
  local expected_env="${CASE_HOME}/.config"
  local env_lines
  env_lines="$(grep -c . "${CASE_LOG}/nvim-env.log" || true)"
  [ "${env_lines}" -eq 2 ] || CASE_ERR+="; nvim did not run two environment-logged passes (${env_lines})"
  while IFS= read -r line; do
    [ "${line}" = "XDG_CONFIG_HOME=${expected_env} NVIM_APPNAME=nvim" ] ||
      CASE_ERR+="; nvim saw a hostile or missing environment: ${line}"
  done <"${CASE_LOG}/nvim-env.log"
  if ! grep -Fq -- "-u ${expected_env}/nvim/init.lua --headless +Lazy! install +qa" \
    "${CASE_LOG}/nvim.log"; then
    CASE_ERR+='; restore did not pin the managed init.lua with -u'
  fi
  if ! grep -Fq -- "-u ${expected_env}/nvim/init.lua --headless +Lazy! restore +qa" \
    "${CASE_LOG}/nvim.log"; then
    CASE_ERR+='; restore did not pin the managed init.lua on the restore pass'
  fi
}

case_restore_keeps_live_lock_on_failure() {
  new_case restore_snapshot
  write_lock "${SRC_LOCK}" "alpha.nvim:${SHA_A}"
  write_lock "${LIVE}" "gamma.nvim:${SHA_D}"
  local live_before
  live_before="$(cksum <"${LIVE}")"
  CASE_NVIM_MODE=copy
  CASE_NVIM_FAIL_PASS=2

  run_lock restore

  [ "${CASE_RC}" -eq 1 ] || CASE_ERR+="; exit ${CASE_RC} (want 1)"
  expect_contains "${CASE_OUT}" 'live lockfile was restored unchanged' \
    'fixed failure message missing'
  [ "$(cksum <"${LIVE}")" = "${live_before}" ] ||
    CASE_ERR+='; a failed restore discarded the live lockfile'
}

case_sync_rejects_malformed_live() {
  new_case sync_malformed_live
  write_lock "${SRC_LOCK}" "alpha.nvim:${SHA_A}"
  # A short, unparseable live file: it is not drift, and copying it would
  # replace a valid managed lock with garbage.
  printf 'xxxxxxxxxxxxxxxx' >"${LIVE}"
  local src_before
  src_before="$(cksum <"${SRC_LOCK}")"

  run_lock sync

  [ "${CASE_RC}" -eq 1 ] || CASE_ERR+="; exit ${CASE_RC} (want 1)"
  expect_contains "${CASE_OUT}" 'cannot parse' 'parse error missing'
  [ "$(cksum <"${SRC_LOCK}")" = "${src_before}" ] ||
    CASE_ERR+='; sync overwrote the managed lockfile with a malformed live file'
}

case_restore_copy_failure_rolls_back() {
  new_case restore_copy_failure
  write_lock "${SRC_LOCK}" "alpha.nvim:${SHA_A}" "beta.nvim:${SHA_B}"
  write_lock "${LIVE}" "gamma.nvim:${SHA_D}"
  local live_before
  live_before="$(cksum <"${LIVE}")"
  # nvim's install pass arms the cp stub; the managed-to-live copy that follows
  # fails once after partly writing the destination. The rollback must restore
  # the pre-run snapshot, and it must still be there to do so.
  CASE_NVIM_ARM_PASS=1
  CASE_NVIM_ARM_CP="${CASE_DIR}/arm-cp"
  CASE_CP_ARM="${CASE_DIR}/arm-cp"
  CASE_CP_FAIL_DEST="${LIVE}"
  CASE_CP_FAIL_ONCE=1
  CASE_CP_PARTIAL=1

  run_lock restore

  [ "${CASE_RC}" -eq 1 ] || CASE_ERR+="; exit ${CASE_RC} (want 1)"
  expect_contains "${CASE_OUT}" 'could not install the managed lockfile' \
    'fixed copy-failure message missing'
  [ "$(cksum <"${LIVE}")" = "${live_before}" ] ||
    CASE_ERR+='; a failed managed-lock copy did not restore the pre-run snapshot'
  if grep -Fq 'Lazy! restore' "${CASE_LOG}/nvim.log"; then
    CASE_ERR+='; restore ran its second nvim pass after the copy failed'
  fi
  [ "$(ls -A "$(dirname "${LIVE}")")" = "lazy-lock.json" ] ||
    CASE_ERR+='; a recovery file was left in the live config directory'
}


case_restore_final_drift_restores_snapshot() {
  new_case restore_final_drift
  write_lock "${SRC_LOCK}" "alpha.nvim:${SHA_A}"
  write_lock "${LIVE}" "alpha.nvim:${SHA_D}"
  local live_before drift="${CASE_DIR}/drift-lock.json"
  live_before="$(cksum <"${LIVE}")"
  write_lock "${drift}" "alpha.nvim:${SHA_C}"
  CASE_NVIM_MODE=drift
  CASE_NVIM_DRIFT="${drift}"

  run_lock restore

  [ "${CASE_RC}" -eq 3 ] || CASE_ERR+="; exit ${CASE_RC} (want 3)"
  expect_contains "${CASE_OUT}" 'did not converge' 'convergence failure not reported'
  [ "$(cksum <"${LIVE}")" = "${live_before}" ] ||
    CASE_ERR+='; a drifted post-restore lockfile was not restored to the snapshot'
}

case_status_rejects_malformed_json() {
  new_case malformed_json
  printf 'this is not a lockfile\n' >"${SRC_LOCK}"
  write_lock "${LIVE}" "alpha.nvim:${SHA_A}"

  run_lock status

  [ "${CASE_RC}" -eq 1 ] || CASE_ERR+="; exit ${CASE_RC} (want 1)"
  expect_contains "${CASE_OUT}" 'not a JSON object' 'malformed object not rejected'
}

case_status_rejects_zero_commits() {
  new_case zero_commits
  printf '{\n}\n' >"${SRC_LOCK}"
  write_lock "${LIVE}" "alpha.nvim:${SHA_A}"

  run_lock status

  [ "${CASE_RC}" -eq 1 ] || CASE_ERR+="; exit ${CASE_RC} (want 1)"
  expect_contains "${CASE_OUT}" 'no plugin entries with a commit' 'empty lockfile not rejected'
}

case_restore_handles_missing_plugin() {
  new_case restore_missing_plugin
  write_lock "${SRC_LOCK}" "alpha.nvim:${SHA_A}" "beta.nvim:${SHA_B}" "gamma.nvim:${SHA_C}"
  write_lock "${LIVE}" "alpha.nvim:${SHA_A}"
  CASE_NVIM_MODE=copy

  run_lock restore

  [ "${CASE_RC}" -eq 0 ] || CASE_ERR+="; exit ${CASE_RC} (want 0)"
  if ! cmp -s "${LIVE}" "${SRC_LOCK}"; then
    CASE_ERR+='; live lockfile did not converge to the managed source'
  fi
}

case_restore_reports_nvim_failure() {
  new_case restore_nvim_failure
  write_lock "${SRC_LOCK}" "alpha.nvim:${SHA_A}"
  write_lock "${LIVE}" "alpha.nvim:${SHA_A}"
  CASE_NVIM_MODE=fail

  run_lock restore

  [ "${CASE_RC}" -eq 1 ] || CASE_ERR+="; exit ${CASE_RC} (want 1)"
  expect_contains "${CASE_OUT}" 'nvim failed while installing plugins' 'nvim failure not reported'
}

case_restore_without_nvim() {
  new_case restore_no_nvim
  write_lock "${SRC_LOCK}" "alpha.nvim:${SHA_A}"
  write_lock "${LIVE}" "alpha.nvim:${SHA_A}"
  make_restricted_bin "${WORK}/bin-no-nvim" chezmoi git timeout
  CASE_PATH="${WORK}/bin-no-nvim"

  run_lock restore

  [ "${CASE_RC}" -eq 2 ] || CASE_ERR+="; exit ${CASE_RC} (want 2)"
  expect_contains "${CASE_OUT}" 'nvim is not on PATH' 'missing nvim not reported'
  [ ! -s "${CASE_LOG}/nvim.log" ] || CASE_ERR+='; nvim was invoked without being on PATH'
}

# Malformed grammar is rejected before comparing, and a live file whose rollback
# fails is never lost: the snapshot is kept and its path printed.
case_parser_and_rollback_safety() {
  # A trailing comma is not a valid lockfile. restore must reject it before
  # touching the live file, and status must reject it too.
  new_case trailing_comma
  printf '{\n  "alpha.nvim": { "branch": "main", "commit": "%s" },\n}\n' "${SHA_A}" >"${SRC_LOCK}"
  write_lock "${LIVE}" "alpha.nvim:${SHA_A}"
  local live_before
  live_before="$(cksum <"${LIVE}")"

  run_lock restore
  [ "${CASE_RC}" -eq 1 ] || CASE_ERR+="; trailing comma: exit ${CASE_RC} (want 1)"
  expect_contains "${CASE_OUT}" 'trailing comma before }' 'trailing comma not named (restore)'
  [ "$(cksum <"${LIVE}")" = "${live_before}" ] ||
    CASE_ERR+='; a malformed source lockfile changed the live lockfile'

  run_lock status
  [ "${CASE_RC}" -eq 1 ] || CASE_ERR+="; trailing comma: status exit ${CASE_RC} (want 1)"
  expect_contains "${CASE_OUT}" 'trailing comma before }' 'trailing comma not named (status)'

  # Normal drift: the post-restore comparison fails, the snapshot is put back,
  # and no recovery file is left in the live config directory.
  new_case normal_drift
  write_lock "${SRC_LOCK}" "alpha.nvim:${SHA_A}"
  write_lock "${LIVE}" "alpha.nvim:${SHA_D}"
  live_before="$(cksum <"${LIVE}")"
  write_lock "${CASE_DIR}/drift.json" "alpha.nvim:${SHA_C}"
  CASE_NVIM_MODE=drift
  CASE_NVIM_DRIFT="${CASE_DIR}/drift.json"

  run_lock restore
  [ "${CASE_RC}" -eq 3 ] || CASE_ERR+="; drift: exit ${CASE_RC} (want 3)"
  [ "$(cksum <"${LIVE}")" = "${live_before}" ] ||
    CASE_ERR+='; drift: the live lockfile was not restored'
  [ "$(ls -A "$(dirname "${LIVE}")")" = "lazy-lock.json" ] ||
    CASE_ERR+="; drift: a recovery file was left in the live config directory"

  # The rollback itself fails: the snapshot must survive and its path be printed.
  new_case rollback_failure
  write_lock "${SRC_LOCK}" "alpha.nvim:${SHA_A}"
  write_lock "${LIVE}" "alpha.nvim:${SHA_D}"
  live_before="$(cksum <"${LIVE}")"
  write_lock "${CASE_DIR}/drift.json" "alpha.nvim:${SHA_C}"
  CASE_NVIM_MODE=drift
  CASE_NVIM_DRIFT="${CASE_DIR}/drift.json"
  CASE_CP_ARM="${CASE_DIR}/arm-cp"
  CASE_NVIM_ARM_CP="${CASE_CP_ARM}"
  CASE_CP_FAIL_DEST="${LIVE}"

  run_lock restore
  [ "${CASE_RC}" -ne 0 ] || CASE_ERR+='; rollback failure exited 0'
  expect_contains "${CASE_OUT}" 'could not be restored' 'failed rollback not reported'
  local kept
  kept="$(printf '%s\n' "${CASE_OUT}" | sed -n 's/.*kept at //p' | tail -n 1)"
  if [ -z "${kept}" ] || [ ! -f "${kept}" ]; then
    CASE_ERR+="; the kept snapshot path was not printed or does not exist (${kept:-none})"
  else
    [ "$(cksum <"${kept}")" = "${live_before}" ] ||
      CASE_ERR+='; the kept snapshot is not the pre-run live lockfile'
    rm -rf "$(dirname "${kept}")"
  fi
}

case_sync_rejects_comma_after_final_brace() {
  new_case sync_trailing_comma_after_brace
  write_lock "${SRC_LOCK}" "alpha.nvim:${SHA_A}" "beta.nvim:${SHA_B}"
  # Valid JSON up to the final brace, then a stray comma. The line parser strips
  # a comma before checking the closing brace, so this used to parse and sync
  # overwrote the managed lock with it.
  printf '{\n  "alpha.nvim": { "branch": "main", "commit": "%s" },\n  "beta.nvim": { "branch": "main", "commit": "%s" }\n},\n' \
    "${SHA_A}" "${SHA_D}" >"${LIVE}"
  local src_before
  src_before="$(cksum <"${SRC_LOCK}")"

  run_lock sync

  [ "${CASE_RC}" -eq 1 ] || CASE_ERR+="; exit ${CASE_RC} (want 1)"
  expect_contains "${CASE_OUT}" 'cannot parse' 'parse error missing'
  [ "$(cksum <"${SRC_LOCK}")" = "${src_before}" ] ||
    CASE_ERR+='; sync overwrote the managed lockfile despite the trailing comma'
}

# --- runner -----------------------------------------------------------------
run_case() { # run_case <function> <label>
  CASE_ERR=""
  "$1"
  if [ -z "${CASE_ERR}" ]; then
    pass "$2"
  else
    fail "$2${CASE_ERR}"
  fi
}

run_case case_lazy_sets_missing_false 'lazy.lua disables startup installs of missing plugins'
run_case case_help '--help documents the commands and exits 0'
run_case case_unknown_command 'an unknown command is a usage error'
run_case case_status_identical 'identical lockfiles exit 0 and print only a match'
run_case case_status_live_ahead 'live-ahead drift exits 3 and names the plugin'
run_case case_status_live_behind 'live-behind drift exits 3 and names the plugin'
run_case case_status_commit_differs 'a commit difference is reported as drift'
run_case case_status_branch_differs 'a branch-only difference exits 3 and names the field'
run_case case_status_without_chezmoi 'a missing chezmoi is refused'
run_case case_sync_copies_without_committing 'sync copies live to source and never commits'
run_case case_sync_refuses_dirty_source 'sync refuses over uncommitted source changes'
run_case case_sync_refuses_status_failure 'sync refuses when git status fails even with empty output'
run_case case_sync_refuses_outside_work_tree 'sync outside a git work tree is refused'
run_case case_sync_refuses_symlinked_source 'sync refuses a symlinked source lockfile and leaves its target alone'
run_case case_sync_refuses_untracked_source 'sync refuses an untracked source lockfile'
run_case case_sync_refuses_symlinked_parent 'sync refuses a source path that resolves outside the repository'
run_case case_restore_converges 'restore converges the live lockfile to the managed one'
run_case case_restore_final_drift_restores_snapshot 'a post-restore drift exits 3 and restores the pre-run snapshot'
run_case case_status_rejects_malformed_json 'a malformed lockfile is rejected, not treated as empty'
run_case case_status_rejects_zero_commits 'a lockfile with zero commit fields is rejected'
run_case case_restore_uses_managed_config 'restore pins the managed config despite a hostile environment'
run_case case_restore_keeps_live_lock_on_failure 'a failed restore keeps the pre-run live lockfile'
run_case case_sync_rejects_malformed_live 'sync refuses a malformed live lockfile and copies nothing'
run_case case_sync_rejects_comma_after_final_brace 'sync rejects a comma after the final brace and copies nothing'
run_case case_restore_copy_failure_rolls_back 'a failed managed-lock copy restores the pre-run snapshot'
run_case case_restore_handles_missing_plugin 'restore converges when the live file lacks plugins'
run_case case_restore_reports_nvim_failure 'a failing nvim run is reported as an error'
run_case case_restore_without_nvim 'restore without nvim is refused'
run_case case_parser_and_rollback_safety 'a malformed lockfile is rejected and a failed rollback keeps the snapshot'

printf '\nSummary: %d passed, %d failed\n' "${PASS}" "${FAIL}"
[ "${FAIL}" -eq 0 ]
