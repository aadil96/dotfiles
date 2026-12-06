#!/usr/bin/env bash
# Offline tests for dotfiles-migrate.
#
# Fixtures live in a mktemp workspace and every GPG operation uses an isolated
# GNUPGHOME, so the real $HOME and keyring are never touched. Add new cases as
# later subcommands land; shared fixture helpers stay at the top.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="${REPO}/dot_local/bin/executable_dotfiles-migrate"

# Isolate the harness from the caller. Without this a real HOME, an exported
# XDG directory, a live GNUPGHOME, or a GIT_DIR from the invoking shell can leak
# into a case and let it read or write outside this workspace.
TEST_HOME="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-migration-home.XXXXXX")"
export HOME="${TEST_HOME}/home"
export XDG_CONFIG_HOME="${HOME}/.config"
export XDG_DATA_HOME="${HOME}/.local/share"
export XDG_STATE_HOME="${HOME}/.local/state"
export XDG_CACHE_HOME="${HOME}/.cache"
export GNUPGHOME="${HOME}/.gnupg"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
  GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR GIT_NAMESPACE
mkdir -p "${HOME}" "${XDG_CONFIG_HOME}" "${XDG_DATA_HOME}" "${XDG_STATE_HOME}" \
  "${XDG_CACHE_HOME}" "${GNUPGHOME}"
chmod 700 "${GNUPGHOME}"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-migration-tests.XXXXXX")"

HOMES=()
PASS=0
FAIL=0
SKIP=0
CASE_ERR=""
HAVE_GPG=0
command -v gpg >/dev/null 2>&1 && HAVE_GPG=1

# Skip a case (and only that case) when gpg is absent. Only cases that generate,
# import, or verify a real key may use this; credential, staging, and permission
# cases run without gpg.
need_gpg() {
  (( HAVE_GPG )) && return 0
  skip "$1 (gpg not available)"
  return 1
}

# A credential-only verify run exits 3 without gpg because the signing row is
# SKIP; with a working key the same rows exit 0.
expect_verify_ok() { # expect_verify_ok <rc> <label>
  local want=0
  (( HAVE_GPG )) || want=3
  expect_eq "$1" "${want}" "$2"
}

cleanup() {
  local home
  for home in "${HOMES[@]}"; do
    [[ -n "${home}" ]] && gpgconf --homedir "${home}" --kill all >/dev/null 2>&1
  done
  rm -rf "${WORK}" "${TEST_HOME}"
}
trap cleanup EXIT

pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$*"; }
skip() { SKIP=$((SKIP + 1)); printf 'SKIP  %s\n' "$*"; }

expect_eq() {
  [[ "$1" == "$2" ]] || CASE_ERR+="; $3 (got '$1', want '$2')"
}
expect_contains() {
  [[ "$1" == *"$2"* ]] || CASE_ERR+="; $3 (missing '$2')"
}
# Assert the report contains a row for $2 whose CLASS column is $3. Fields are
# split on '|' and trimmed, so no pattern depends on the table's padding.
expect_row() {
  local out="$1" path="$2" class="$3" line first rest seen=0
  while IFS= read -r line; do
    [[ "${line}" == *"|"* ]] || continue
    first="${line%%|*}"
    rest="${line#*|}"
    first="${first#"${first%%[![:space:]]*}"}"
    first="${first%"${first##*[![:space:]]}"}"
    rest="${rest%%|*}"
    rest="${rest#"${rest%%[![:space:]]*}"}"
    rest="${rest%"${rest##*[![:space:]]}"}"
    if [[ "${first}" == "${path}" && "${rest}" == "${class}" ]]; then
      seen=1
    fi
  done <<< "${out}"
  (( seen )) || CASE_ERR+="; $4 (no '${path}' row classified ${class})"
}
finish_case() {
  if [[ -z "${CASE_ERR}" ]]; then
    pass "$1"
  else
    fail "$1${CASE_ERR}"
  fi
  CASE_ERR=""
}

# --- fixture helpers ---------------------------------------------------------

# Create (and track) an isolated GNUPGHOME with 0700 permissions.
new_gnupg_home() {
  local dir="$1"
  mkdir -p "${dir}"
  chmod 700 "${dir}"
  HOMES+=("${dir}")
}

# Generate a throwaway signing key with an empty passphrase; prints the fpr.
generate_key() {
  local home="$1" uid="$2" fpr
  GNUPGHOME="${home}" gpg --batch --pinentry-mode loopback --passphrase '' \
    --quick-generate-key "${uid}" ed25519 sign never >/dev/null 2>&1 || return 1
  fpr="$(GNUPGHOME="${home}" gpg --batch --with-colons --list-secret-keys 2>/dev/null \
    | awk -F: '$1 == "fpr" { print $10; exit }')"
  [[ -n "${fpr}" ]] || return 1
  printf '%s\n' "${fpr}"
}

# Export a secret key into a backup fixture file (never the terminal).
export_secret() {
  local home="$1" fpr="$2" out="$3"
  GNUPGHOME="${home}" gpg --batch --armor --export-secret-keys "${fpr}" >"${out}" || return 1
  [[ -s "${out}" ]]
}

perm() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }

# SHA-256 of a fixture file, using whichever tool the host provides.
file_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{ print $1 }'
  else
    shasum -a 256 "$1" | awk '{ print $1 }'
  fi
}

# A gpg stub that fails only `--list-secret-keys`, delegating everything else to
# the real binary. A listing that fails must never read as an empty keyring.
write_broken_listing_gpg() {
  local bin="$1"
  mkdir -p "${bin}"
  cat >"${bin}/gpg" <<'STUB'
#!/usr/bin/env bash
printf 'gpg %s\n' "$*" >>"${FAKE_ARG_LOG:-/dev/null}"
case "$*" in
  *--list-secret-keys*)
    printf 'gpg: keyblock resource: No such file or directory\n' >&2
    exit 2
    ;;
esac
exec "${REAL_GPG:?real gpg path missing}" "$@"
STUB
  chmod +x "${bin}/gpg"
}

# --- verify fixtures ---------------------------------------------------------

# Curated PATH with only the commands the CLI legitimately uses, so "tool
# missing" is reproducible even on hosts that ship that tool.
make_tool_path() {
  local dir="$1" cmd path
  mkdir -p "${dir}"
  for cmd in bash sh env timeout git gpg gpgconf stat sed grep awk cut tr \
    mktemp rm mkdir chmod cat readlink dirname basename sort head find \
    touch date uname ps; do
    path="$(command -v "${cmd}" 2>/dev/null)" || continue
    [[ -n "${path}" ]] || continue
    ln -sf "${path}" "${dir}/${cmd}"
  done
}

# Same curated PATH, deliberately without `timeout`, to prove a network probe is
# skipped rather than run unbounded when no wall-clock bound exists.
make_no_timeout_path() {
  local dir="$1" cmd path
  mkdir -p "${dir}"
  for cmd in bash sh env git gpg gpgconf stat sed grep awk cut tr \
    mktemp rm mkdir chmod cat readlink dirname basename sort head find \
    touch date uname ps; do
    path="$(command -v "${cmd}" 2>/dev/null)" || continue
    [[ -n "${path}" ]] || continue
    ln -sf "${path}" "${dir}/${cmd}"
  done
}

# Stubs for gh, systemctl, curl, and the AgentMemory MCP server. Every stub
# logs its argv so a case can prove no token, key, or auth header is passed or
# printed.
write_stubs() {
  local bin="$1"
  mkdir -p "${bin}"

  cat >"${bin}/gh" <<'STUB'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >>"${FAKE_ARG_LOG:-/dev/null}"
scenario="${FAKE_GH_SCENARIO:-healthy}"
# Token presence is a separate question from validity: the token value is
# printed here so a caller that captures or prints it fails the leak check.
case "$*" in
  *"auth token"*)
    case "${scenario}" in
      no-token)
        printf 'no oauth token found for github.com\n' >&2
        exit 1
        ;;
      *)
        printf 'ghp_FAKEtokenNOTreal123456789\n'
        exit 0
        ;;
    esac
    ;;
esac
case "${scenario}" in
  healthy)
    case "$*" in
      *rate_limit*) printf '{"resources":{}}\n'; exit 0 ;;
      *"auth status"*) printf 'github.com\n  Logged in to github.com account tester (keyring)\n'; exit 0 ;;
    esac
    exit 0
    ;;
  invalid)
    case "$*" in
      *rate_limit*) printf 'gh: Bad credentials (HTTP 401)\n' >&2; exit 1 ;;
      *"auth status"*) printf '  X The token in /home/tester/.config/gh/hosts.yml is invalid.\n' >&2; exit 1 ;;
    esac
    exit 1
    ;;
  local-reject)
    # A refusal with no HTTP status: the server was never reached, so this is
    # not proof that the token was rejected.
    case "$*" in
      *rate_limit*) printf 'gh: Bad credentials\n' >&2; exit 1 ;;
      *"auth status"*) printf '  X The token is invalid.\n' >&2; exit 1 ;;
    esac
    exit 1
    ;;
  stale-status)
    # api answers, but old text in the credential store still says invalid.
    case "$*" in
      *rate_limit*) printf '{"resources":{}}\n'; exit 0 ;;
      *"auth status"*) printf '  X The token in hosts.yml is invalid.\n' >&2; exit 1 ;;
    esac
    exit 1
    ;;
  offline)
    printf 'dial tcp 140.82.121.6:443: i/o timeout\n' >&2
    exit 1
    ;;
  offline-stale)
    # Network down, but an old rejection is still in the credential file's text.
    # The offline result must win: the credential state is unknown, not invalid.
    case "$*" in
      *rate_limit*) printf 'dial tcp 140.82.121.6:443: i/o timeout\n' >&2; exit 1 ;;
      *"auth status"*) printf '  X The token in /home/tester/.config/gh/hosts.yml is invalid.\n' >&2; exit 1 ;;
    esac
    exit 1
    ;;
  secret)
    # A failing probe that writes a canary: captured output must never reach
    # stdout, stderr, or a leftover temp file.
    case "$*" in
      *rate_limit*) printf 'gh: FAKE_SECRETCANARY_TOKEN_9f3 rejected\n' >&2; exit 1 ;;
      *"auth status"*) printf 'FAKE_SECRETCANARY_TOKEN_9f3 in hosts.yml\n' >&2; exit 1 ;;
    esac
    exit 1
    ;;
esac
exit 1
STUB

  cat >"${bin}/systemctl" <<'STUB'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >>"${FAKE_ARG_LOG:-/dev/null}"
case "${FAKE_AM_SERVICE:-active}" in
  active)
    case "$*" in
      *is-active*) printf 'active\n'; exit 0 ;;
      *is-enabled*) printf 'enabled\n'; exit 0 ;;
    esac
    ;;
  inactive)
    case "$*" in
      *is-active*) printf 'inactive\n'; exit 3 ;;
      *is-enabled*) printf 'enabled\n'; exit 0 ;;
    esac
    ;;
  active-disabled)
    case "$*" in
      *is-active*) printf 'active\n'; exit 0 ;;
      *is-enabled*) printf 'disabled\n'; exit 1 ;;
    esac
    ;;
  active-runtime)
    case "$*" in
      *is-active*) printf 'active\n'; exit 0 ;;
      *is-enabled*) printf 'enabled-runtime\n'; exit 0 ;;
    esac
    ;;
  missing)
    case "$*" in
      *is-active*) printf 'inactive\n'; exit 3 ;;
      *is-enabled*) printf 'Failed to get unit file state for agentmemory.service: No such file or directory\n' >&2; exit 1 ;;
    esac
    ;;
esac
exit 1
STUB

  cat >"${bin}/curl" <<'STUB'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >>"${FAKE_ARG_LOG:-/dev/null}"
case "${FAKE_AM_HTTP:-200}" in
  200) printf '200'; exit 0 ;;
  401) printf '401'; exit 0 ;;
  refused)
    printf 'curl: (7) Failed to connect to localhost port 3111: Connection refused\n' >&2
    printf '000'
    exit 7
    ;;
  timeout)
    printf 'curl: (28) Connection timed out after 5001 milliseconds\n' >&2
    printf '000'
    exit 28
    ;;
esac
exit 7
STUB

  cat >"${bin}/agentmemory-mcp" <<'STUB'
#!/usr/bin/env bash
printf 'agentmemory-mcp %s\n' "$*" >>"${FAKE_ARG_LOG:-/dev/null}"
cat >/dev/null
case "${FAKE_MCP_SCENARIO:-healthy}" in
  healthy)
    printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"stub","version":"1"}}}'
    printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"probe ok"}]}}'
    exit 0
    ;;
  error)
    # initialize succeeds, the recall call fails: this must not read as success.
    printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"stub","version":"1"}}}'
    printf '%s\n' '{"jsonrpc":"2.0","id":2,"error":{"code":-32601,"message":"method not found"}}'
    exit 0
    ;;
  timeout)
    printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"stub","version":"1"}}}'
    exit 124
    ;;
  iserror)
    # A protocol-level success whose tool result is an error: isError true must
    # not read as a working recall.
    printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"stub","version":"1"}}}'
    printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"isError":true,"content":[{"type":"text","text":"recall unavailable"}]}}'
    exit 0
    ;;
  stderr-only)
    # Both responses on stderr only: the protocol stream (stdout) never answers.
    printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"stub","version":"1"}}}' >&2
    printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"probe ok"}]}}' >&2
    exit 0
    ;;
  secret)
    printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"stub","version":"1"}}}'
    printf '%s\n' '{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"FAKE_SECRETCANARY_TOKEN_9f3"}}'
    exit 0
    ;;
esac
exit 1
STUB

  chmod +x "${bin}/gh" "${bin}/systemctl" "${bin}/curl" "${bin}/agentmemory-mcp"
}

# Wrappers that write a canary to stderr before delegating, so a case can prove
# that probe diagnostics reach neither the output nor a leftover temp file. Each
# wrapper also records where its stderr pointed (a regular file would mean the
# diagnostic was captured on disk). The wrapped probes still succeed, so the
# canary is produced on the normal path.
write_canary_stubs() {
  local bin="$1" log="$2" real_gpg real_git
  mkdir -p "${bin}"
  real_gpg="$(command -v gpg)"
  real_git="$(command -v git)"
  cat >"${bin}/gpg" <<STUB
#!/usr/bin/env bash
printf 'gpg stderr=%s\n' "\$(readlink /proc/\$\$/fd/2 2>/dev/null || printf unknown)" >>"${log}"
printf 'gpg: FAKE_SECRETCANARY_TOKEN_9f3 in stderr\n' >&2
exec "${real_gpg}" "\$@"
STUB
  cat >"${bin}/git" <<STUB
#!/usr/bin/env bash
printf 'git stderr=%s\n' "\$(readlink /proc/\$\$/fd/2 2>/dev/null || printf unknown)" >>"${log}"
printf 'git: FAKE_SECRETCANARY_TOKEN_9f3 in stderr\n' >&2
exec "${real_git}" "\$@"
STUB
  cat >"${bin}/curl" <<STUB
#!/usr/bin/env bash
printf 'curl stderr=%s\n' "\$(readlink /proc/\$\$/fd/2 2>/dev/null || printf unknown)" >>"${log}"
printf 'curl: FAKE_SECRETCANARY_TOKEN_9f3 in stderr\n' >&2
printf '200'
exit 0
STUB
  chmod +x "${bin}/gpg" "${bin}/git" "${bin}/curl"
}

# Verify fixture HOME: Git identity, a signing key that works, and an
# owner-only GitHub credential file holding a fake token.
new_verify_home() {
  local dir="$1"
  mkdir -p "${dir}/.config/gh"
  {
    printf '[user]\n\tname = Dotfiles Test\n\temail = test@example.invalid\n\tsigningkey = %s\n' "${FPR}"
    printf '[commit]\n\tgpgsign = true\n'
  } >"${dir}/.gitconfig"
  printf 'github.com:\n    oauth_token: ghp_FAKEtokenNOTreal123456789\n    user: tester\n' \
    >"${dir}/.config/gh/hosts.yml"
  chmod 600 "${dir}/.config/gh/hosts.yml"
  printf '%s\n' "${dir}"
}

# AgentMemory fixture HOME; pass "with-mcp" to register the MCP server.
new_agentmemory_home() {
  local dir="$1" registration="${2:-with-mcp}"
  mkdir -p "${dir}/.config/opencode"
  if [[ "${registration}" == with-mcp ]]; then
    printf '{"mcp":{"agentmemory":{"type":"local","command":["agentmemory-mcp"]}}}\n' \
      >"${dir}/.config/opencode/opencode.json"
  fi
  printf '%s\n' "${dir}"
}

# --- stage fixtures ----------------------------------------------------------

# Shared small tree plus tar/gzip/zip/zstd fixtures used by the stage cases.
new_stage_archives() {
  local base="$1"
  mkdir -p "${base}/src/a/b"
  printf 'one\n' > "${base}/src/a/f1"
  printf 'two\n' > "${base}/src/a/b/f2"
  printf 'three\n' > "${base}/src/f3"
  tar -cf "${base}/archive.tar" -C "${base}/src" .
  tar -czf "${base}/archive.tar.gz" -C "${base}/src" .
  if command -v zip >/dev/null 2>&1; then
    ( cd "${base}/src" && zip -qr "${base}/archive.zip" . ) >/dev/null 2>&1
  fi
  if command -v zstd >/dev/null 2>&1; then
    zstd -q -f "${base}/archive.tar" -o "${base}/archive.tar.zst"
    if [[ -f "${base}/archive.zip" ]]; then
      zstd -q -f "${base}/archive.zip" -o "${base}/archive.zip.zst"
    fi
  fi
}

stage_status() {
  if [[ -f "$1/.dotfiles-migrate/status" ]]; then
    tr -d '[:space:]' < "$1/.dotfiles-migrate/status"
  else
    printf 'none'
  fi
}

stage_files() {
  ( cd "$1/tree" 2>/dev/null && find . -mindepth 1 ! -type d -print ) \
    | sed 's#^\./##' | grep -v -x -- '.dotfiles-migrate-tree-id' | LC_ALL=C sort || true
}

# --- rebase-links and inventory fixtures -------------------------------------
#
# <base>/tree is the staged tree (its root holds the new home's contents),
# <base>/new-home is the target home path, and <base>/old-home/me is the home
# path recorded in the archive. None of them is the real $HOME.

new_rebase_fixture() {
  local base="$1"
  mkdir -p "${base}/tree/.config" "${base}/new-home"
  printf 'x\n' > "${base}/tree/.config/x"
}

# --- merge-report fixtures ---------------------------------------------------
#
# <base>/staged is the staged tree (its root holds the new home's contents) and
# <base>/live is the live root. Both start with one identical file so every case
# proves the comparison runs before the files it adds. The default conflicts
# directory is <staged>/../conflicts, outside both roots.

new_merge_fixture() {
  local base="$1"
  mkdir -p "${base}/staged/.config" "${base}/live/.config"
  printf 'same\n' > "${base}/staged/.config/same"
  printf 'same\n' > "${base}/live/.config/same"
}

# Fingerprint a tree without following symlinks, so a case can prove the live
# root was not modified.
merge_snapshot() {
  (
    cd "$1" || exit 1
    find . -mindepth 1 -print | LC_ALL=C sort | while IFS= read -r path; do
      if [[ -f "${path}" && ! -L "${path}" ]]; then
        printf '%s <%s>\n' "${path}" "$(cat "${path}")"
      else
        printf '%s\n' "${path}"
      fi
    done
  )
}

# --- cases -------------------------------------------------------------------

case_dry_run() {
  local name="gpg-restore dry-run changes nothing and reports the key file"
  need_gpg "${name}" || return
  local home="${WORK}/dry/gnupg" out rc
  out="$("${SCRIPT}" gpg-restore "${BASE}/backup" --gnupg-home "${home}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "exit status"
  expect_contains "${out}" "${BASE}/backup/test-secret.asc" "reports the key file"
  expect_contains "${out}" "DRY-RUN" "labels the dry run"
  if [[ -e "${home}" ]]; then
    CASE_ERR+="; dry-run created the keyring directory"
  fi
  finish_case "${name}"
}

case_apply_perms() {
  local name="gpg-restore --apply imports the key with 0700/0600 and lists the fingerprint"
  need_gpg "${name}" || return
  local home="${WORK}/apply/gnupg" out rc file
  out="$("${SCRIPT}" gpg-restore "${BASE}/backup" --apply --gnupg-home "${home}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "exit status"
  expect_contains "${out}" "${FPR}" "lists the fingerprint"
  expect_eq "$(perm "${home}")" 700 "keyring directory mode"
  for file in "${home}/private-keys-v1.d/"*.key; do
    if [[ -f "${file}" ]]; then
      expect_eq "$(perm "${file}")" 600 "secret key file mode"
    fi
  done
  finish_case "${name}"
}

case_signing_verification() {
  local name="gpg-restore verifies a normal signed commit in a disposable repository"
  need_gpg "${name}" || return
  if ! command -v git >/dev/null 2>&1; then
    skip "${name} (git not available)"
    return
  fi
  local home="${WORK}/sign/gnupg" repo="${WORK}/sign/repo" out rc
  out="$("${SCRIPT}" gpg-restore "${BASE}/backup" --apply --gnupg-home "${home}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "exit status"
  expect_contains "${out}" "Signing verification: good signature" "tool reported a good signature"

  mkdir -p "${repo}"
  (
    set -e
    cd "${repo}" || exit 1
    GNUPGHOME="${home}" git init -q
    GNUPGHOME="${home}" git config user.name "Dotfiles Test"
    GNUPGHOME="${home}" git config user.email "test@example.invalid"
    GNUPGHOME="${home}" git config user.signingkey "${FPR}"
    printf 'verify\n' > marker.txt
    GNUPGHOME="${home}" git add marker.txt
    GNUPGHOME="${home}" git commit -S -q -m "verify signing"
    GNUPGHOME="${home}" LC_ALL=C git log --show-signature -1
  ) >"${WORK}/sign/verify.log" 2>&1
  rc=$?
  expect_eq "${rc}" 0 "independent signed commit"
  expect_contains "$(cat "${WORK}/sign/verify.log")" "Good signature" \
    "independent verification reports a good signature"
  finish_case "${name}"
}

case_signing_probe_isolated() {
  local name="verify signs in a disposable repository without touching an exported GIT_DIR repository or running its hooks"
  need_gpg "${name}" || return
  if ! command -v git >/dev/null 2>&1; then
    skip "${name} (git not available)"
    return
  fi
  local base="${WORK}/sign-isolate" home="${WORK}/sign-isolate/home" sentinel="${WORK}/sign-isolate/sentinel"
  local out rc head_before head_after cfg_before cfg_after idx_before idx_after
  new_verify_home "${home}" >/dev/null
  mkdir -p "${sentinel}"
  if ! git -C "${sentinel}" init -q >/dev/null 2>&1 \
    || ! git -C "${sentinel}" -c user.name="Dotfiles Test" \
      -c user.email="test@example.invalid" commit -q --allow-empty -m sentinel >/dev/null 2>&1; then
    fail "${name} (could not build the sentinel repository)"
    return
  fi
  # A hook that leaves evidence if the probe ever commits into this repository.
  mkdir -p "${sentinel}/.git/hooks"
  cat >"${sentinel}/.git/hooks/pre-commit" <<HOOK
#!/usr/bin/env bash
printf 'ran\n' > "${sentinel}/hook-marker"
HOOK
  chmod +x "${sentinel}/.git/hooks/pre-commit"

  head_before="$(git -C "${sentinel}" rev-parse HEAD)"
  cfg_before="$(git -C "${sentinel}" config --local --list | LC_ALL=C sort)"
  idx_before="$(git -C "${sentinel}" ls-files -s)"

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" GNUPGHOME="${BASE}/gen" \
    PATH="${VERIFY_BIN}:${PATH}" FAKE_GH_SCENARIO=healthy \
    GIT_DIR="${sentinel}/.git" GIT_WORK_TREE="${sentinel}" GIT_INDEX_FILE="${sentinel}/.git/index" \
    "${SCRIPT}" verify --credentials 2>&1)"
  rc=$?

  head_after="$(git -C "${sentinel}" rev-parse HEAD)"
  cfg_after="$(git -C "${sentinel}" config --local --list | LC_ALL=C sort)"
  idx_after="$(git -C "${sentinel}" ls-files -s)"

  expect_eq "${rc}" 0 "exit status"
  expect_contains "${out}" "good signature" "the probe still verified signing"
  expect_eq "${head_after}" "${head_before}" "sentinel HEAD is unchanged"
  expect_eq "${cfg_after}" "${cfg_before}" "sentinel config is unchanged"
  expect_eq "${idx_after}" "${idx_before}" "sentinel index is unchanged"
  if [[ -e "${sentinel}/hook-marker" ]]; then
    CASE_ERR+="; the sentinel repository's hook ran"
  fi
  finish_case "${name}"
}

case_signing_probe_hostile_env() {
  local name="verify isolates the signing probe from hostile GIT_CONFIG_* and GIT_TRACE in the caller's environment"
  need_gpg "${name}" || return
  if ! command -v git >/dev/null 2>&1; then
    skip "${name} (git not available)"
    return
  fi
  local base="${WORK}/sign-hostile"
  local home="${base}/home" sentinel="${base}/sentinel" trace="${base}/git-trace.log"
  local out rc head_before head_after cfg_before cfg_after
  new_verify_home "${home}" >/dev/null
  mkdir -p "${sentinel}"
  if ! git -C "${sentinel}" init -q >/dev/null 2>&1 \
    || ! git -C "${sentinel}" -c user.name="Dotfiles Test" \
      -c user.email="test@example.invalid" commit -q --allow-empty -m sentinel >/dev/null 2>&1; then
    fail "${name} (could not build the sentinel repository)"
    return
  fi
  mkdir -p "${sentinel}/.git/hooks"
  cat >"${sentinel}/.git/hooks/pre-commit" <<HOOK
#!/usr/bin/env bash
printf 'ran\n' > "${sentinel}/hook-marker"
HOOK
  chmod +x "${sentinel}/.git/hooks/pre-commit"
  head_before="$(git -C "${sentinel}" rev-parse HEAD)"
  cfg_before="$(git -C "${sentinel}" config --local --list | LC_ALL=C sort)"

  # Would-be injections: a repository pointer, a hook path that would run the
  # sentinel's hook, a signing setting that would make the probe commit unsigned,
  # and a trace file that git would create if the variable survived. gpg-restore
  # only runs git through the signing probe, so this isolates that probe.
  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" \
    GIT_DIR="${sentinel}/.git" GIT_WORK_TREE="${sentinel}" \
    GIT_CONFIG_COUNT=2 \
    GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0="${sentinel}/.git/hooks" \
    GIT_CONFIG_KEY_1=commit.gpgsign GIT_CONFIG_VALUE_1=false \
    GIT_TRACE="${trace}" \
    "${SCRIPT}" gpg-restore "${BASE}/backup" --apply --gnupg-home "${base}/gnupg" 2>&1)"
  rc=$?
  head_after="$(git -C "${sentinel}" rev-parse HEAD)"
  cfg_after="$(git -C "${sentinel}" config --local --list | LC_ALL=C sort)"

  expect_eq "${rc}" 0 "exit status"
  expect_contains "${out}" "Signing verification: good signature" "the injected commit.gpgsign=false did not reach the probe"
  expect_eq "${head_after}" "${head_before}" "sentinel HEAD is unchanged"
  expect_eq "${cfg_after}" "${cfg_before}" "sentinel config is unchanged"
  if [[ -e "${sentinel}/hook-marker" ]]; then
    CASE_ERR+="; an injected core.hooksPath ran the sentinel repository's hook"
  fi
  if [[ -e "${trace}" ]]; then
    CASE_ERR+="; an inherited GIT_TRACE created a trace file"
  fi
  finish_case "${name}"
}

case_existing_keyring() {
  local name="gpg-restore refuses a non-empty keyring without --force and accepts --force"
  need_gpg "${name}" || return
  local home="${WORK}/existing/gnupg" out rc before after
  new_gnupg_home "${home}"
  if ! GNUPGHOME="${home}" gpg --batch --import "${BASE}/backup/test-secret.asc" >/dev/null 2>&1; then
    fail "${name} (could not seed the keyring)"
    return
  fi
  before="$(GNUPGHOME="${home}" gpg --batch --with-colons --list-secret-keys 2>/dev/null)"

  out="$("${SCRIPT}" gpg-restore "${BASE}/backup" --apply --gnupg-home "${home}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 2 "refusal exit status"
  expect_contains "${out}" "refusing to import without --force" "refusal message"
  expect_contains "${out}" "${FPR}" "refusal lists the existing fingerprint"

  after="$(GNUPGHOME="${home}" gpg --batch --with-colons --list-secret-keys 2>/dev/null)"
  if [[ "${after}" != "${before}" ]]; then
    CASE_ERR+="; refusal changed the keyring"
  fi

  out="$("${SCRIPT}" gpg-restore "${BASE}/backup" --apply --force --gnupg-home "${home}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "forced exit status"
  expect_contains "${out}" "--force set" "reports the forced merge"
  expect_contains "${out}" "${FPR}" "forced run lists the fingerprint"
  finish_case "${name}"
}

case_keyring_guard_fails_closed() {
  local name="gpg-restore refuses when the keyring listing fails, before any import"
  need_gpg "${name}" || return
  local home="${WORK}/guard/gnupg" bin="${WORK}/guard/bin" log="${WORK}/guard/args.log"
  local out rc real_gpg
  new_gnupg_home "${home}"
  mkdir -p "${home}/private-keys-v1.d"
  : > "${home}/private-keys-v1.d/unknown.key"
  write_broken_listing_gpg "${bin}"
  real_gpg="$(command -v gpg)"
  : >"${log}"

  out="$(PATH="${bin}:${PATH}" REAL_GPG="${real_gpg}" FAKE_ARG_LOG="${log}" \
    "${SCRIPT}" gpg-restore "${BASE}/backup" --apply --gnupg-home "${home}" 2>&1)"
  rc=$?

  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "cannot inspect the target keyring" "refusal message"
  expect_contains "${out}" "refusing to import" "refusal states nothing is imported"
  if [[ "$(<"${log}")" == *"--import"* ]]; then
    CASE_ERR+="; an import was attempted after the listing failed"
  fi
  finish_case "${name}"
}

case_import_identity() {
  local name="gpg-restore --force verifies the imported secret key, not the first fingerprint in the keyring"
  need_gpg "${name}" || return
  local home="${WORK}/identity/gnupg" backup="${WORK}/identity/backup" out rc
  new_gnupg_home "${home}"
  mkdir -p "${backup}"
  # The target keyring already holds a different identity, so its listing starts
  # with a fingerprint that is not the one being restored.
  if ! GNUPGHOME="${home}" gpg --batch --import "${OTHER_SECRET}" >/dev/null 2>&1; then
    fail "${name} (could not seed the keyring)"
    return
  fi
  cp "${BASE}/backup/test-secret.asc" "${backup}/restore-secret.asc"
  if ! GNUPGHOME="${BASE}/other" gpg --batch --armor --export "${OTHER_FPR}" \
      >"${backup}/other-public.asc" 2>/dev/null; then
    fail "${name} (could not export the other public key)"
    return
  fi

  out="$(HOME="${WORK}/identity" "${SCRIPT}" gpg-restore "${backup}" --apply --force \
    --gnupg-home "${home}" 2>&1)"
  rc=$?

  expect_eq "${rc}" 0 "exit status"
  expect_contains "${out}" "Signing key: ${FPR}" "reports the imported key as the signing identity"
  if [[ "${out}" == *"Signing key: ${OTHER_FPR}"* ]]; then
    CASE_ERR+="; verified the first fingerprint in the keyring instead of the imported key"
  fi
  if [[ "${out}" == *"no secret key imported"* ]]; then
    CASE_ERR+="; a secret key import was reported as having no secret key"
  fi
  finish_case "${name}"
}

case_public_only_refused() {
  local name="gpg-restore refuses a public-only export instead of claiming success"
  need_gpg "${name}" || return
  local home="${WORK}/public-only/gnupg" backup="${WORK}/public-only/backup" out rc
  mkdir -p "${backup}"
  if ! GNUPGHOME="${BASE}/gen" gpg --batch --armor --export "${FPR}" \
      >"${backup}/public.asc" 2>/dev/null; then
    fail "${name} (could not export the public key)"
    return
  fi

  out="$("${SCRIPT}" gpg-restore "${backup}" --apply --gnupg-home "${home}" 2>&1)"
  rc=$?

  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "no secret key imported" "names the missing secret key"
  if [[ "${out}" == *"Signing verification: good signature"* ]]; then
    CASE_ERR+="; a public-only import claimed a working signing key"
  fi
  finish_case "${name}"
}

case_no_key_files() {
  local name="gpg-restore fails with a clear message when the backup has no key files"
  local dir="${WORK}/nokeys" out rc
  mkdir -p "${dir}"
  out="$("${SCRIPT}" gpg-restore "${dir}" --gnupg-home "${WORK}/nokeys-gnupg" 2>&1)"
  rc=$?
  expect_eq "${rc}" 1 "exit status"
  expect_contains "${out}" "no key files" "clear message"
  finish_case "${name}"
}

case_credentials_healthy() {
  local name="verify --credentials reports a working gh token, identity, and signing"
  local home="${WORK}/cred-healthy/home" args="${WORK}/cred-healthy/args.log" out rc
  new_verify_home "${home}" >/dev/null
  mkdir -p "${WORK}/cred-healthy"
  : >"${args}"

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" GNUPGHOME="${BASE}/gen" \
    PATH="${VERIFY_BIN}:${PATH}" FAKE_ARG_LOG="${args}" FAKE_GH_SCENARIO=healthy \
    "${SCRIPT}" verify --credentials 2>&1)"
  rc=$?

  expect_verify_ok "${rc}" "exit status"
  expect_contains "${out}" "CHECK" "prints the table header"
  expect_contains "${out}" "authenticated for github.com" "healthy credential row"
  if (( HAVE_GPG )); then
    expect_contains "${out}" "good signature" "signing row"
  fi
  expect_contains "$(<"${args}")" "rate_limit" "probes the API for reachability"
  if [[ "${out}" == *ghp_* || "$(<"${args}")" == *ghp_* ]]; then
    CASE_ERR+="; a token value reached the output or a command line"
  fi
  finish_case "${name}"
}

case_credentials_invalid() {
  local name="verify --credentials treats a rejected token as definitive (exit 2) and prints the reauth path"
  local home="${WORK}/cred-invalid/home" args="${WORK}/cred-invalid/args.log" out rc
  new_verify_home "${home}" >/dev/null
  mkdir -p "${WORK}/cred-invalid"
  : >"${args}"

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" GNUPGHOME="${BASE}/gen" \
    PATH="${VERIFY_BIN}:${PATH}" FAKE_ARG_LOG="${args}" FAKE_GH_SCENARIO=invalid \
    "${SCRIPT}" verify --credentials 2>&1)"
  rc=$?

  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "saved token rejected by GitHub" "names the invalid credential"
  expect_contains "${out}" "gh auth login -h github.com" "gives the reauth command"
  expect_contains "${out}" "browser-capable session" "explains the reauth requirement"
  if [[ "${out}" == *ghp_* || "$(<"${args}")" == *ghp_* ]]; then
    CASE_ERR+="; a token value reached the output or a command line"
  fi
  finish_case "${name}"
}

case_credentials_offline() {
  local name="verify --credentials reports a network failure as unreachable, not as an invalid token"
  local home="${WORK}/cred-offline/home" args="${WORK}/cred-offline/args.log" out rc
  new_verify_home "${home}" >/dev/null
  mkdir -p "${WORK}/cred-offline"
  : >"${args}"

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" GNUPGHOME="${BASE}/gen" \
    PATH="${VERIFY_BIN}:${PATH}" FAKE_ARG_LOG="${args}" FAKE_GH_SCENARIO=offline \
    "${SCRIPT}" verify --credentials 2>&1)"
  rc=$?

  expect_eq "${rc}" 3 "exit status"
  expect_contains "${out}" "unreachable" "names the connectivity failure"
  if [[ "${out}" == *"rejected by GitHub"* ]]; then
    CASE_ERR+="; a network failure was reported as an invalid credential"
  fi
  if [[ "${out}" == *"gh auth login"* ]]; then
    CASE_ERR+="; an unreachable network with a stored token produced a reauth instruction"
  fi
  finish_case "${name}"
}

case_credentials_offline_stale() {
  local name="verify --credentials classifies an offline network before stale invalid-token text (exit 3, no reauth)"
  local home="${WORK}/cred-offline-stale/home" args="${WORK}/cred-offline-stale/args.log" out rc
  new_verify_home "${home}" >/dev/null
  mkdir -p "${WORK}/cred-offline-stale"
  : >"${args}"

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" GNUPGHOME="${BASE}/gen" \
    PATH="${VERIFY_BIN}:${PATH}" FAKE_ARG_LOG="${args}" FAKE_GH_SCENARIO=offline-stale \
    "${SCRIPT}" verify --credentials 2>&1)"
  rc=$?

  expect_eq "${rc}" 3 "exit status"
  expect_contains "${out}" "unreachable" "classifies the network as unreachable"
  expect_contains "${out}" "credential state unknown" "credential state is unknown, not invalid"
  if [[ "${out}" == *"rejected by GitHub"* || "${out}" == *"gh auth login"* ]]; then
    CASE_ERR+="; an offline result printed a reauthentication instruction"
  fi
  finish_case "${name}"
}

case_credentials_token_absent() {
  local name="verify --credentials reports a missing token as exit 3 with a reauth step, even without a server response"
  local home="${WORK}/cred-notoken/home" out rc
  new_verify_home "${home}" >/dev/null

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" GNUPGHOME="${BASE}/gen" \
    PATH="${VERIFY_BIN}:${PATH}" FAKE_GH_SCENARIO=no-token \
    "${SCRIPT}" verify --credentials 2>&1)"
  rc=$?

  expect_eq "${rc}" 3 "exit status"
  expect_contains "${out}" "no credential stored for github.com" "names the missing token"
  expect_contains "${out}" "gh auth login -h github.com" "gives the reauth command"
  if [[ "${out}" == *"rejected by GitHub"* ]]; then
    CASE_ERR+="; a missing token was reported as a rejected one"
  fi
  if [[ "${out}" == *ghp_* ]]; then
    CASE_ERR+="; a token value reached the output"
  fi
  finish_case "${name}"
}

case_credentials_local_reject() {
  local name="verify --credentials does not treat a local refusal without an HTTP response as a rejected token"
  local home="${WORK}/cred-local/home" out rc
  new_verify_home "${home}" >/dev/null

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" GNUPGHOME="${BASE}/gen" \
    PATH="${VERIFY_BIN}:${PATH}" FAKE_GH_SCENARIO=local-reject \
    "${SCRIPT}" verify --credentials 2>&1)"
  rc=$?

  expect_eq "${rc}" 3 "exit status"
  expect_contains "${out}" "network state unknown" "classifies the local refusal as unknown"
  expect_contains "${out}" "| WARN" "reports WARN rather than FAIL"
  if [[ "${out}" == *"rejected by GitHub"* || "${out}" == *"gh auth login"* ]]; then
    CASE_ERR+="; a local refusal was reported as a server rejection with a reauth step"
  fi
  finish_case "${name}"
}

case_credentials_stale_status_api_wins() {
  local name="verify --credentials accepts the api probe over stale invalid-token text in the credential store"
  local home="${WORK}/cred-stale/home" args="${WORK}/cred-stale/args.log" out rc
  new_verify_home "${home}" >/dev/null
  mkdir -p "${WORK}/cred-stale"
  : >"${args}"

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" GNUPGHOME="${BASE}/gen" \
    PATH="${VERIFY_BIN}:${PATH}" FAKE_ARG_LOG="${args}" FAKE_GH_SCENARIO=stale-status \
    "${SCRIPT}" verify --credentials 2>&1)"
  rc=$?

  expect_verify_ok "${rc}" "exit status"
  expect_contains "${out}" "authenticated for github.com" "the reachable api probe decides"
  if [[ "${out}" == *"gh auth login"* || "${out}" == *"| FAIL"* ]]; then
    CASE_ERR+="; stale local text produced a reauth instruction or a failure"
  fi
  finish_case "${name}"
}

case_credentials_probes_pinned() {
  local name="verify --credentials pins both probes to github.com and names the credential source"
  local home="${WORK}/cred-pinned/home" args="${WORK}/cred-pinned/args.log" out rc
  new_verify_home "${home}" >/dev/null
  mkdir -p "${WORK}/cred-pinned"
  : >"${args}"

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" GNUPGHOME="${BASE}/gen" \
    PATH="${VERIFY_BIN}:${PATH}" FAKE_ARG_LOG="${args}" FAKE_GH_SCENARIO=healthy \
    "${SCRIPT}" verify --credentials 2>&1)"
  rc=$?

  expect_verify_ok "${rc}" "exit status"
  expect_contains "$(<"${args}")" "api rate_limit" "reachability probe runs"
  expect_contains "$(<"${args}")" "auth token -h github.com" "token-presence probe is pinned to github.com"
  expect_contains "${out}" "gh credential source" "prints the credential source row"
  if [[ "${out}" != *"GH_TOKEN environment variable"* && "${out}" != *"saved hosts.yml credential"* ]]; then
    CASE_ERR+="; did not name the credential source"
  fi
  if [[ "${out}" == *ghp_* ]]; then
    CASE_ERR+="; a token value reached the output"
  fi
  finish_case "${name}"
}

case_no_secret_diagnostics() {
  local name="verify never prints captured command output on failure and leaves no canary in temp files"
  local base="${WORK}/secret-diag" home="${WORK}/secret-diag/home" am="${WORK}/secret-diag/am"
  local tmp="${WORK}/secret-diag/tmp" cred_out cred_rc am_out am_rc
  mkdir -p "${base}" "${tmp}"
  new_verify_home "${home}" >/dev/null
  new_agentmemory_home "${am}" with-mcp >/dev/null

  cred_out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" GNUPGHOME="${BASE}/gen" \
    PATH="${VERIFY_BIN}:${PATH}" FAKE_GH_SCENARIO=secret TMPDIR="${tmp}" \
    "${SCRIPT}" verify --credentials 2>&1)"
  cred_rc=$?

  am_out="$(HOME="${am}" XDG_CONFIG_HOME="${am}/.config" PATH="${VERIFY_BIN}:${PATH}" \
    FAKE_AM_SERVICE=active FAKE_AM_HTTP=200 FAKE_MCP_SCENARIO=secret TMPDIR="${tmp}" \
    "${SCRIPT}" verify --agentmemory 2>&1)"
  am_rc=$?

  expect_eq "${cred_rc}" 3 "credential probe exit status"
  expect_eq "${am_rc}" 3 "MCP probe exit status"
  if [[ "${cred_out}" == *FAKE_SECRETCANARY* || "${am_out}" == *FAKE_SECRETCANARY* ]]; then
    CASE_ERR+="; captured command output reached stdout or stderr"
  fi
  if grep -r -q 'FAKE_SECRETCANARY' "${tmp}" 2>/dev/null; then
    CASE_ERR+="; a leftover temporary file contained the captured output"
  fi
  expect_contains "${cred_out}" "probe failed" "credential failure is classified"
  expect_contains "${am_out}" "recall returned a JSON-RPC error" "MCP failure is classified"
  finish_case "${name}"
}

case_no_secret_diagnostics_on_disk() {
  local name="gpg, git, and curl probe diagnostics reach neither the output nor a temp file"
  need_gpg "${name}" || return
  if ! command -v git >/dev/null 2>&1; then
    skip "${name} (git not available)"
    return
  fi
  local base="${WORK}/secret-disk"
  local home="${base}/home" am="${base}/am" tmp="${base}/tmp" bin="${base}/bin"
  local out rc am_out am_rc line invocations="${base}/invocations"
  mkdir -p "${base}" "${tmp}"
  : >"${invocations}"
  write_canary_stubs "${bin}" "${invocations}"
  new_verify_home "${home}" >/dev/null
  new_agentmemory_home "${am}" with-mcp >/dev/null

  # The wrapped gpg and git print a canary on stderr during a successful
  # gpg-restore (import plus signing probe); the wrapped curl does the same
  # during a successful endpoint probe.
  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" GNUPGHOME="${base}/gen" \
    PATH="${bin}:${VERIFY_BIN}:${PATH}" TMPDIR="${tmp}" FAKE_ARG_LOG="${invocations}" \
    "${SCRIPT}" gpg-restore "${BASE}/backup" --apply --gnupg-home "${base}/gnupg" 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "gpg-restore exit status"
  expect_contains "${out}" "Signing verification: good signature" "the wrapped probes still verified signing"

  am_out="$(HOME="${am}" XDG_CONFIG_HOME="${am}/.config" PATH="${bin}:${VERIFY_BIN}:${PATH}" \
    TMPDIR="${tmp}" FAKE_ARG_LOG="${invocations}" FAKE_AM_SERVICE=active FAKE_AM_HTTP=200 \
    "${SCRIPT}" verify --agentmemory 2>&1)"
  am_rc=$?
  expect_eq "${am_rc}" 0 "agentmemory verification exit status"

  if [[ "${out}" == *FAKE_SECRETCANARY* || "${am_out}" == *FAKE_SECRETCANARY* ]]; then
    CASE_ERR+="; probe diagnostics reached stdout or stderr"
  fi
  if grep -r -q 'FAKE_SECRETCANARY' "${tmp}" 2>/dev/null; then
    CASE_ERR+="; a temp file kept probe diagnostics"
  fi
  if [[ -n "$(find "${tmp}" -mindepth 1 -print -quit 2>/dev/null)" ]]; then
    CASE_ERR+="; a temporary file was left behind in TMPDIR"
  fi

  # Every captured probe diagnostic must have gone to /dev/null or to an
  # in-memory pipe. A regular-file target means the diagnostic was written to
  # disk, even if a trap later removed it.
  if [[ ! -s "${invocations}" ]]; then
    CASE_ERR+="; the wrapped probes were never invoked"
  fi
  while IFS= read -r line; do
    [[ "${line}" == *"stderr="* ]] || continue
    case "${line}" in
      *"stderr=/dev/null" | *"stderr=pipe:"* | *"stderr=unknown") ;;
      *) CASE_ERR+="; a probe captured diagnostics on disk: ${line}" ;;
    esac
  done <"${invocations}"
  finish_case "${name}"
}

case_credentials_gh_absent() {
  local name="verify --credentials skips the credential check when gh is absent"
  local home="${WORK}/cred-nogh/home" out rc
  new_verify_home "${home}" >/dev/null

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" GNUPGHOME="${BASE}/gen" \
    PATH="${MIN_BIN}" "${SCRIPT}" verify --credentials 2>&1)"
  rc=$?

  expect_eq "${rc}" 3 "exit status"
  expect_contains "${out}" "gh not installed" "explains the skip"
  expect_contains "${out}" "| SKIP" "reports SKIP rather than failure"
  if [[ "${out}" == *"| FAIL"* ]]; then
    CASE_ERR+="; an absent gh was reported as a failure"
  fi
  finish_case "${name}"
}

case_credentials_hosts_perms() {
  local name="verify warns on a group-readable hosts.yml and not on an owner-only one"
  local home="${WORK}/cred-perms/home" hosts out rc
  local -a env_args
  new_verify_home "${home}" >/dev/null
  hosts="${home}/.config/gh/hosts.yml"
  env_args=(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" GNUPGHOME="${BASE}/gen"
    PATH="${VERIFY_BIN}:${PATH}" FAKE_GH_SCENARIO=healthy)

  chmod 644 "${hosts}"
  out="$(env "${env_args[@]}" "${SCRIPT}" verify --credentials 2>&1)"
  rc=$?
  expect_eq "${rc}" 3 "exit status with group-readable permissions"
  expect_contains "${out}" "want 600" "permission warning"
  expect_contains "${out}" "chmod 600" "fix command"

  chmod 600 "${hosts}"
  out="$(env "${env_args[@]}" "${SCRIPT}" verify --credentials 2>&1)"
  rc=$?
  expect_verify_ok "${rc}" "exit status with owner-only permissions"
  if [[ "${out}" == *"want 600"* ]]; then
    CASE_ERR+="; warned on an owner-only file"
  fi
  finish_case "${name}"
}

case_credentials_staged_copy() {
  local name="verify --credentials fails on a hosts.yml copied into the staging directory (exit 2)"
  local home="${WORK}/cred-staged/home" stage="${WORK}/cred-staged/stage" out rc
  new_verify_home "${home}" >/dev/null
  mkdir -p "${stage}/tree/.config/gh"
  cp "${home}/.config/gh/hosts.yml" "${stage}/tree/.config/gh/hosts.yml"

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" GNUPGHOME="${BASE}/gen" \
    PATH="${VERIFY_BIN}:${PATH}" FAKE_GH_SCENARIO=healthy \
    "${SCRIPT}" verify --credentials --staging-dir "${stage}" 2>&1)"
  rc=$?

  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "FOUND ${stage}/tree/.config/gh/hosts.yml" "names the staged copy"
  expect_contains "${out}" "| FAIL" "reports FAIL for the copy"
  if [[ "${out}" == *ghp_* ]]; then
    CASE_ERR+="; a credential value reached the output"
  fi
  finish_case "${name}"
}

case_credentials_staged_copy_no_live() {
  local name="verify --credentials fails on a staged credential even when the live file is absent"
  local home="${WORK}/cred-staged-absent/home" stage="${WORK}/cred-staged-absent/stage" out rc
  mkdir -p "${home}" "${stage}/tree/.ssh"
  printf 'host github.com\n  user git\n' > "${stage}/tree/.ssh/config"
  printf 'PRIVATE-KEY-PLACEHOLDER\n' > "${stage}/tree/.ssh/id_ed25519"

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" GNUPGHOME="${BASE}/gen" \
    PATH="${VERIFY_BIN}:${PATH}" FAKE_GH_SCENARIO=healthy \
    "${SCRIPT}" verify --credentials --staging-dir "${stage}" 2>&1)"
  rc=$?

  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "FOUND ${stage}/tree/.ssh/id_ed25519" "names the staged key"
  expect_contains "${out}" "no saved credential file" "the live credential check still runs"
  finish_case "${name}"
}

case_credentials_staged_symlink() {
  local name="verify --credentials reports a symlinked staged credential by target and never reads it"
  local home="${WORK}/cred-staged-link/home" stage="${WORK}/cred-staged-link/stage" out rc
  new_verify_home "${home}" >/dev/null
  mkdir -p "${stage}/tree/.config/gh"
  ln -s "${home}/.config/gh/hosts.yml" "${stage}/tree/.config/gh/hosts.yml"

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" GNUPGHOME="${BASE}/gen" \
    PATH="${VERIFY_BIN}:${PATH}" FAKE_GH_SCENARIO=healthy \
    "${SCRIPT}" verify --credentials --staging-dir "${stage}" 2>&1)"
  rc=$?

  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "FOUND ${stage}/tree/.config/gh/hosts.yml -> ${home}/.config/gh/hosts.yml" \
    "reports the symlink and its target text"
  if [[ "${out}" == *ghp_* ]]; then
    CASE_ERR+="; the symlink target was read instead of just its path"
  fi
  finish_case "${name}"
}

case_credentials_staging_clean() {
  local name="verify --credentials reports a clean staging directory with no credential finding"
  local home="${WORK}/cred-staged-clean/home" stage="${WORK}/cred-staged-clean/stage" out rc
  new_verify_home "${home}" >/dev/null
  mkdir -p "${stage}/tree/.config/mise" "${stage}/tree/.ssh"
  printf 'tool\n' > "${stage}/tree/.config/mise/mise.toml"
  printf 'github.com ssh-ed25519 AAAA\n' > "${stage}/tree/.ssh/known_hosts"

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" GNUPGHOME="${BASE}/gen" \
    PATH="${VERIFY_BIN}:${PATH}" FAKE_GH_SCENARIO=healthy \
    "${SCRIPT}" verify --credentials --staging-dir "${stage}" 2>&1)"
  rc=$?

  expect_verify_ok "${rc}" "exit status"
  if [[ "${out}" == *"FOUND"* ]]; then
    CASE_ERR+="; a clean staging directory produced a credential finding"
  fi
  expect_contains "${out}" "is outside ${stage}" "keeps the live-path staging check"
  finish_case "${name}"
}

case_credentials_staging_live_overlap() {
  local name="verify --credentials still warns when the live credential file is inside the staging directory"
  local home="${WORK}/cred-staged-overlap/home" out rc
  new_verify_home "${home}" >/dev/null

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" GNUPGHOME="${BASE}/gen" \
    PATH="${VERIFY_BIN}:${PATH}" FAKE_GH_SCENARIO=healthy \
    "${SCRIPT}" verify --credentials --staging-dir "${home}" 2>&1)"
  rc=$?

  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "would be copied into a shared backup" "keeps the live-path warning"
  expect_contains "${out}" "FOUND ${home}/.config/gh/hosts.yml" "flags the overlapping copy"
  finish_case "${name}"
}

case_verify_no_keyring_created() {
  local name="verify --credentials leaves a fresh home without a keyring and still prints every row"
  local home="${WORK}/cred-fresh/home" out rc
  mkdir -p "${home}"

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" GNUPGHOME="${home}/.gnupg" \
    PATH="${VERIFY_BIN}:${PATH}" FAKE_GH_SCENARIO=healthy \
    "${SCRIPT}" verify --credentials 2>&1)"
  rc=$?

  expect_eq "${rc}" 3 "exit status (identity rows fail on an empty home)"
  if [[ -e "${home}/.gnupg" ]]; then
    CASE_ERR+="; the read-only report created ${home}/.gnupg"
  fi
  if (( HAVE_GPG )); then
    expect_contains "${out}" "no secret keyring" "explains the skipped signing row"
  else
    expect_contains "${out}" "git or gpg not installed" "explains the skipped signing row"
  fi
  expect_contains "${out}" "gh hosts.yml perms" "prints the credential rows"
  expect_contains "${out}" "gh credential" "prints the credential result"
  expect_contains "${out}" "git user.name" "prints the identity rows"
  expect_contains "${out}" "git user.email" "prints the identity rows"
  expect_contains "${out}" "git signing" "prints the signing row"
  finish_case "${name}"
}

case_verify_empty_keyring_untouched() {
  local name="verify --credentials leaves an existing empty keyring directory untouched"
  local home="${WORK}/cred-empty-ring/home" out rc before after
  mkdir -p "${home}/.gnupg"
  chmod 700 "${home}/.gnupg"
  before="$(find "${home}/.gnupg" -mindepth 1 | LC_ALL=C sort)"

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" GNUPGHOME="${home}/.gnupg" \
    PATH="${VERIFY_BIN}:${PATH}" FAKE_GH_SCENARIO=healthy \
    "${SCRIPT}" verify --credentials 2>&1)"
  rc=$?
  after="$(find "${home}/.gnupg" -mindepth 1 | LC_ALL=C sort)"

  expect_eq "${rc}" 3 "exit status"
  expect_eq "${after}" "${before}" "gpg never initialized the empty keyring"
  if (( HAVE_GPG )); then
    expect_contains "${out}" "gpg was not run" "states that no keyring probe ran"
  else
    expect_contains "${out}" "git or gpg not installed" "states that no keyring probe could run"
  fi
  finish_case "${name}"
}

case_network_probe_skipped_without_timeout() {
  local name="verify reports SKIP for network probes when no timeout command exists"
  local home="${WORK}/no-timeout/home" args="${WORK}/no-timeout/args.log" out rc
  new_verify_home "${home}" >/dev/null
  mkdir -p "${WORK}/no-timeout"
  : >"${args}"

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" GNUPGHOME="${BASE}/gen" \
    PATH="${VERIFY_BIN}:${NOTIMEOUT_BIN}" FAKE_ARG_LOG="${args}" FAKE_GH_SCENARIO=healthy \
    "${SCRIPT}" verify --credentials 2>&1)"
  rc=$?

  expect_eq "${rc}" 3 "exit status"
  expect_contains "${out}" "no timeout command" "explains the skipped probe"
  expect_contains "${out}" "| SKIP" "reports SKIP"
  if [[ "$(<"${args}")" == *rate_limit* ]]; then
    CASE_ERR+="; the network probe ran without a timeout bound"
  fi
  if [[ "${out}" == *"authenticated for github.com"* ]]; then
    CASE_ERR+="; an unbounded credential probe was reported as a success"
  fi
  finish_case "${name}"
}

case_agentmemory_active() {
  local name="verify --agentmemory reports an active service, a live endpoint, and a working recall"
  local home="${WORK}/am-active/home" args="${WORK}/am-active/args.log" out rc
  new_agentmemory_home "${home}" with-mcp >/dev/null
  mkdir -p "${WORK}/am-active"
  : >"${args}"

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" PATH="${VERIFY_BIN}:${PATH}" \
    FAKE_ARG_LOG="${args}" FAKE_AM_SERVICE=active FAKE_AM_HTTP=200 \
    "${SCRIPT}" verify --agentmemory 2>&1)"
  rc=$?

  expect_eq "${rc}" 0 "exit status"
  expect_contains "${out}" "active (enabled)" "service row"
  expect_contains "${out}" "HTTP 200" "endpoint row"
  expect_contains "${out}" "recall returned a response" "recall row"
  finish_case "${name}"
}

case_agentmemory_active_disabled() {
  local name="verify --agentmemory reports an active but disabled service as WARN (exit 3), not OK"
  local home="${WORK}/am-disabled/home" out rc
  new_agentmemory_home "${home}" with-mcp >/dev/null

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" PATH="${VERIFY_BIN}:${PATH}" \
    FAKE_AM_SERVICE=active-disabled FAKE_AM_HTTP=200 \
    "${SCRIPT}" verify --agentmemory 2>&1)"
  rc=$?

  expect_eq "${rc}" 3 "exit status"
  expect_contains "${out}" "active but not enabled" "names both states"
  expect_contains "${out}" "systemctl --user enable" "gives the enable command"
  if [[ "${out}" == *"active (enabled)"* ]]; then
    CASE_ERR+="; an active but disabled service was reported as enabled"
  fi
  finish_case "${name}"
}

case_agentmemory_enabled_runtime() {
  local name="verify --agentmemory reports enabled-runtime as WARN (exit 3), not boot-persistent"
  local home="${WORK}/am-runtime/home" out rc
  new_agentmemory_home "${home}" with-mcp >/dev/null

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" PATH="${VERIFY_BIN}:${PATH}" \
    FAKE_AM_SERVICE=active-runtime FAKE_AM_HTTP=200 \
    "${SCRIPT}" verify --agentmemory 2>&1)"
  rc=$?

  expect_eq "${rc}" 3 "exit status"
  expect_contains "${out}" "enabled-runtime only" "names the runtime-only state"
  expect_contains "${out}" "will not start at boot" "explains the consequence"
  expect_contains "${out}" "systemctl --user enable" "gives the enable command"
  if [[ "${out}" == *"active (enabled)"* ]]; then
    CASE_ERR+="; a runtime-only unit was reported as enabled"
  fi
  finish_case "${name}"
}

case_agentmemory_inactive() {
  local name="verify --agentmemory treats an installed but inactive service as unreachable (exit 2)"
  local home="${WORK}/am-inactive/home" out rc
  new_agentmemory_home "${home}" with-mcp >/dev/null

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" PATH="${VERIFY_BIN}:${PATH}" \
    FAKE_AM_SERVICE=inactive FAKE_AM_HTTP=refused \
    "${SCRIPT}" verify --agentmemory 2>&1)"
  rc=$?

  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "not active" "names the service state"
  expect_contains "${out}" "systemctl --user start agentmemory.service" "gives the recovery command"
  finish_case "${name}"
}

case_agentmemory_refused() {
  local name="verify --agentmemory separates an active service from an unreachable endpoint"
  local home="${WORK}/am-refused/home" out rc
  new_agentmemory_home "${home}" with-mcp >/dev/null

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" PATH="${VERIFY_BIN}:${PATH}" \
    FAKE_AM_SERVICE=active FAKE_AM_HTTP=refused \
    "${SCRIPT}" verify --agentmemory 2>&1)"
  rc=$?

  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "active (enabled)" "service is still reported as active"
  expect_contains "${out}" "connection refused" "names the endpoint failure"
  if [[ "${out}" == *"not active"* ]]; then
    CASE_ERR+="; an active service was reported as inactive"
  fi
  finish_case "${name}"
}

case_agentmemory_auth_required() {
  local name="verify --agentmemory reports HTTP 401 as reachable and never sends an auth header"
  local home="${WORK}/am-401/home" args="${WORK}/am-401/args.log" out rc
  new_agentmemory_home "${home}" with-mcp >/dev/null
  mkdir -p "${WORK}/am-401"
  : >"${args}"

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" PATH="${VERIFY_BIN}:${PATH}" \
    FAKE_ARG_LOG="${args}" FAKE_AM_SERVICE=active FAKE_AM_HTTP=401 \
    "${SCRIPT}" verify --agentmemory 2>&1)"
  rc=$?

  expect_eq "${rc}" 0 "exit status"
  expect_contains "${out}" "reachable, authentication required" "401 is not a failure"
  expect_contains "${out}" "| OK" "endpoint row is OK"
  if [[ "$(<"${args}")" == *"-H"* || "$(<"${args}")" == *"Authorization"* || "${out}" == *"Bearer"* ]]; then
    CASE_ERR+="; an auth header was sent or printed"
  fi
  finish_case "${name}"
}

case_agentmemory_no_mcp() {
  local name="verify --agentmemory prints a manual MCP step when no client is registered"
  local home="${WORK}/am-nomcp/home" out rc
  new_agentmemory_home "${home}" no-mcp >/dev/null

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" PATH="${VERIFY_BIN}:${PATH}" \
    FAKE_AM_SERVICE=active FAKE_AM_HTTP=200 \
    "${SCRIPT}" verify --agentmemory 2>&1)"
  rc=$?

  expect_eq "${rc}" 3 "exit status"
  expect_contains "${out}" "no agentmemory MCP entry" "names the missing registration"
  expect_contains "${out}" "register the agentmemory MCP server" "prints the manual step"
  if [[ "${out}" == *"recall returned a response"* ]]; then
    CASE_ERR+="; reported a recall that never ran"
  fi
  finish_case "${name}"
}

case_agentmemory_mcp_error() {
  local name="verify --agentmemory reports a recall error after a successful initialize as a failure"
  local home="${WORK}/am-mcp-error/home" out rc
  new_agentmemory_home "${home}" with-mcp >/dev/null

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" PATH="${VERIFY_BIN}:${PATH}" \
    FAKE_AM_SERVICE=active FAKE_AM_HTTP=200 FAKE_MCP_SCENARIO=error \
    "${SCRIPT}" verify --agentmemory 2>&1)"
  rc=$?

  expect_eq "${rc}" 3 "exit status"
  expect_contains "${out}" "recall returned a JSON-RPC error" "classifies the recall error"
  expect_contains "${out}" "| FAIL" "reports the MCP row as FAIL"
  if [[ "${out}" == *"recall returned a response"* ]]; then
    CASE_ERR+="; an initialize result was accepted as a recall result"
  fi
  finish_case "${name}"
}

case_agentmemory_mcp_timeout() {
  local name="verify --agentmemory treats a timed-out recall as a failure, never a pass"
  local home="${WORK}/am-mcp-timeout/home" out rc
  new_agentmemory_home "${home}" with-mcp >/dev/null

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" PATH="${VERIFY_BIN}:${PATH}" \
    FAKE_AM_SERVICE=active FAKE_AM_HTTP=200 FAKE_MCP_SCENARIO=timeout \
    "${SCRIPT}" verify --agentmemory 2>&1)"
  rc=$?

  expect_eq "${rc}" 3 "exit status"
  expect_contains "${out}" "recall timed out" "classifies the timeout"
  if grep -Eq -- 'agentmemory mcp *\| *OK' <<< "${out}"; then
    CASE_ERR+="; a timed-out recall was reported as OK"
  fi
  finish_case "${name}"
}

case_agentmemory_mcp_iserror() {
  local name="verify --agentmemory treats a recall result with isError true as a failure"
  local home="${WORK}/am-mcp-iserror/home" out rc
  new_agentmemory_home "${home}" with-mcp >/dev/null

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" PATH="${VERIFY_BIN}:${PATH}" \
    FAKE_AM_SERVICE=active FAKE_AM_HTTP=200 FAKE_MCP_SCENARIO=iserror \
    "${SCRIPT}" verify --agentmemory 2>&1)"
  rc=$?

  expect_eq "${rc}" 3 "exit status"
  expect_contains "${out}" "isError true" "names the error result"
  expect_contains "${out}" "| FAIL" "reports the MCP row as FAIL"
  if [[ "${out}" == *"recall returned a response"* ]]; then
    CASE_ERR+="; an isError result was reported as a working recall"
  fi
  finish_case "${name}"
}

case_agentmemory_mcp_stderr_only() {
  local name="verify --agentmemory does not read a response that arrives on stderr only"
  local home="${WORK}/am-mcp-stderr/home" out rc
  new_agentmemory_home "${home}" with-mcp >/dev/null

  out="$(HOME="${home}" XDG_CONFIG_HOME="${home}/.config" PATH="${VERIFY_BIN}:${PATH}" \
    FAKE_AM_SERVICE=active FAKE_AM_HTTP=200 FAKE_MCP_SCENARIO=stderr-only \
    "${SCRIPT}" verify --agentmemory 2>&1)"
  rc=$?

  expect_eq "${rc}" 3 "exit status"
  expect_contains "${out}" "no initialize response" "writes on stderr are not the protocol stream"
  expect_contains "${out}" "| FAIL" "reports the MCP row as FAIL"
  if [[ "${out}" == *"recall returned a response"* ]]; then
    CASE_ERR+="; a stderr response was accepted as a protocol response"
  fi
  finish_case "${name}"
}

case_stage_validation_interrupted() {
  local name="stage interruption during validation leaves status=failed and no tree"
  local dest="${WORK}/stage-validation" out rc
  out="$(DOTFILES_MIGRATE_TEST_STOP_DURING_VALIDATION=1 \
    "${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 1 "exit status"
  expect_eq "$(stage_status "${dest}")" failed "status"
  if [[ -d "${dest}/tree" ]]; then
    CASE_ERR+="; an interrupted validation created a tree"
  fi
  expect_contains "${out}" "interrupted" "reports the interruption"
  finish_case "${name}"
}

case_stage_extract_resume() {
  local name="stage resumes after an interrupted extraction and validates the exact file set"
  local dest="${WORK}/stage-resume" out rc files
  out="$(DOTFILES_MIGRATE_TEST_STOP_AFTER_ENTRIES=2 \
    "${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 1 "interrupted exit status"
  expect_eq "$(stage_status "${dest}")" failed "interrupted status"
  if [[ -n "$(stage_files "${dest}")" ]]; then
    CASE_ERR+="; an interrupted extraction promoted partial files into tree"
  fi

  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" --resume 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "resume exit status"
  expect_eq "$(stage_status "${dest}")" validated "resume status"
  files="$(stage_files "${dest}")"
  expect_eq "${files}" $'a/b/f2\na/f1\nf3' "exact file set"
  expect_eq "$(printf '%s\n' "${files}" | wc -l | tr -d ' ')" \
    "$(printf '%s\n' "${files}" | sort -u | wc -l | tr -d ' ')" "no duplicate entries"
  finish_case "${name}"
}

case_stage_resume_different_archive() {
  local name="stage refuses --resume with a different archive without --force"
  local dest="${WORK}/stage-different" out rc before
  if [[ ! -f "${STAGE}/archive.zip" ]]; then
    skip "${name} (zip not available)"
    return
  fi
  "${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" >/dev/null 2>&1 \
    || fail "${name} (could not stage the first archive)"
  before="$(stage_files "${dest}")"

  out="$("${SCRIPT}" stage "${STAGE}/archive.zip" "${dest}" --resume 2>&1)"
  rc=$?
  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "different archive" "names the digest mismatch"
  expect_eq "$(stage_status "${dest}")" validated "status is unchanged"
  expect_eq "$(stage_files "${dest}")" "${before}" "tree is unchanged"
  finish_case "${name}"
}

case_stage_unsafe_absolute() {
  local name="stage rejects an absolute archive entry and writes no tree"
  local base="${WORK}/stage-abs"
  local dest="${base}/dest" out rc
  mkdir -p "${base}"
  if ! tar -cPf "${base}/abs.tar" "${STAGE}/src/f3" >/dev/null 2>&1; then
    skip "${name} (tar -P not available)"
    return
  fi
  if ! grep -q '^/' < <(tar -tf "${base}/abs.tar" 2>/dev/null); then
    skip "${name} (could not create an absolute member)"
    return
  fi

  out="$("${SCRIPT}" stage "${base}/abs.tar" "${dest}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "absolute path" "names the unsafe entry"
  expect_eq "$(stage_status "${dest}")" failed "status"
  if [[ -d "${dest}/tree" ]]; then
    CASE_ERR+="; an unsafe archive produced a tree"
  fi
  finish_case "${name}"
}

case_stage_unsafe_parent() {
  local name="stage rejects a ../ archive entry and writes no tree"
  local base="${WORK}/stage-parent"
  local dest="${base}/dest" out rc
  mkdir -p "${base}/src"
  printf 'x\n' > "${base}/src/safe"
  if ! tar -cf "${base}/parent.tar" --transform='s|^safe$|../evil|' \
      -C "${base}/src" safe >/dev/null 2>&1; then
    skip "${name} (tar --transform not available)"
    return
  fi
  if ! grep -q '^\.\./' < <(tar -tf "${base}/parent.tar" 2>/dev/null); then
    skip "${name} (could not create a ../ member)"
    return
  fi

  out="$("${SCRIPT}" stage "${base}/parent.tar" "${dest}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "parent-directory segment" "names the unsafe entry"
  expect_eq "$(stage_status "${dest}")" failed "status"
  if [[ -d "${dest}/tree" ]]; then
    CASE_ERR+="; an unsafe archive produced a tree"
  fi
  finish_case "${name}"
}

case_stage_corrupt_before_tree() {
  local name="stage fails a corrupt archive before writing a tree"
  local base="${WORK}/stage-corrupt"
  local dest="${base}/dest" out rc
  mkdir -p "${base}"
  head -c 100 "${STAGE}/archive.tar.gz" > "${base}/corrupt.tar.gz"

  out="$("${SCRIPT}" stage "${base}/corrupt.tar.gz" "${dest}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 1 "exit status"
  expect_contains "${out}" "integrity check failed" "names the integrity failure"
  expect_eq "$(stage_status "${dest}")" failed "status"
  if [[ -d "${dest}/tree" ]]; then
    CASE_ERR+="; a corrupt archive produced a tree"
  fi
  finish_case "${name}"
}

case_stage_progress() {
  local name="stage reports per-entry progress and a final summary"
  local dest="${WORK}/stage-progress" out rc
  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "exit status"
  expect_contains "${out}" "to extract" "reports the remaining count"
  expect_contains "${out}" "[1/" "prints per-entry progress"
  expect_contains "${out}" "status=validated" "prints the final summary"
  if [[ ! -s "${dest}/.dotfiles-migrate/progress.tsv" ]]; then
    CASE_ERR+="; progress.tsv is missing or empty"
  fi
  finish_case "${name}"
}

case_stage_encrypted_zip() {
  local name="stage refuses an encrypted ZIP and points at the runbook"
  local base="${WORK}/stage-encrypted"
  local dest="${base}/dest" out rc
  if ! command -v zip >/dev/null 2>&1; then
    skip "${name} (zip not available)"
    return
  fi
  mkdir -p "${base}"
  ( cd "${STAGE}/src" && zip -q -P secret "${base}/encrypted.zip" a/f1 ) >/dev/null 2>&1

  out="$("${SCRIPT}" stage "${base}/encrypted.zip" "${dest}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "encrypted" "names the encryption"
  expect_contains "${out}" "Large encrypted backup" "points at the runbook section"
  if [[ -d "${dest}/tree" ]]; then
    CASE_ERR+="; an encrypted archive produced a tree"
  fi
  finish_case "${name}"
}

case_stage_zip() {
  local name="stage validates a ZIP archive"
  local dest="${WORK}/stage-zip" out rc
  if [[ ! -f "${STAGE}/archive.zip" ]] || ! command -v unzip >/dev/null 2>&1; then
    skip "${name} (zip or unzip not available)"
    return
  fi
  out="$("${SCRIPT}" stage "${STAGE}/archive.zip" "${dest}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "exit status"
  expect_eq "$(stage_status "${dest}")" validated "status"
  expect_eq "$(stage_files "${dest}")" $'a/b/f2\na/f1\nf3' "exact file set"
  finish_case "${name}"
}

case_stage_zip_pattern_members() {
  local name="stage selects ZIP members literally when their names contain unzip wildcards"
  local base="${WORK}/stage-zip-pattern" out rc dest
  if ! command -v zip >/dev/null 2>&1 || ! command -v unzip >/dev/null 2>&1; then
    skip "${name} (zip or unzip not available)"
    return
  fi
  mkdir -p "${base}/src"
  printf 'bracket\n' > "${base}/src/notes[1].txt"
  printf 'glob\n' > "${base}/src/a*?.txt"
  printf 'plain\n' > "${base}/src/plain.txt"
  ( cd "${base}/src" && zip -q "${base}/archive.zip" 'notes[1].txt' 'a*?.txt' plain.txt ) >/dev/null 2>&1 || {
    skip "${name} (could not build a zip with wildcard member names)"
    return
  }

  # Bulk extraction (the default) and per-entry extraction must both escape the
  # member names: unzip reads them as patterns, so `notes[1].txt` would exit 11.
  for mode in bulk per-entry; do
    dest="${base}/${mode}"
    if [[ "${mode}" = "per-entry" ]]; then
      out="$(DOTFILES_MIGRATE_THROTTLE_MS=1 "${SCRIPT}" stage "${base}/archive.zip" "${dest}" 2>&1)"
    else
      out="$("${SCRIPT}" stage "${base}/archive.zip" "${dest}" 2>&1)"
    fi
    rc=$?
    expect_eq "${rc}" 0 "exit status (${mode})"
    expect_eq "$(stage_status "${dest}")" validated "status (${mode})"
    expect_eq "$(stage_files "${dest}")" $'a*?.txt\nnotes[1].txt\nplain.txt' "exact file set (${mode})"
    expect_eq "$(cat "${dest}/tree/notes[1].txt" 2>/dev/null)" bracket "bracket member content (${mode})"
    expect_eq "$(cat "${dest}/tree/a*?.txt" 2>/dev/null)" glob "wildcard member content (${mode})"
  done
  finish_case "${name}"
}

case_stage_uppercase_extension() {
  local name="stage validates an archive with an uppercase extension (portable lowercase helper)"
  local base="${WORK}/stage-upper" dest="${WORK}/stage-upper/dest" out rc src
  mkdir -p "${base}"
  src="${base}/ARCHIVE.TAR.GZ"
  cp "${STAGE}/archive.tar.gz" "${src}"

  out="$("${SCRIPT}" stage "${src}" "${dest}" 2>&1)"
  rc=$?

  expect_eq "${rc}" 0 "exit status"
  expect_eq "$(stage_status "${dest}")" validated "status"
  expect_eq "$(stage_files "${dest}")" $'a/b/f2\na/f1\nf3' "exact file set"
  finish_case "${name}"
}

case_stage_zstd() {
  local name="stage validates a zstd-wrapped tar archive"
  local dest="${WORK}/stage-zstd" out rc
  if [[ ! -f "${STAGE}/archive.tar.zst" ]]; then
    skip "${name} (zstd not available)"
    return
  fi
  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.zst" "${dest}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "exit status"
  expect_eq "$(stage_status "${dest}")" validated "status"
  expect_eq "$(stage_files "${dest}")" $'a/b/f2\na/f1\nf3' "exact file set"
  finish_case "${name}"
}

case_stage_zst_zip() {
  local name="stage validates a zstd-wrapped ZIP archive"
  local dest="${WORK}/stage-zst-zip" out rc
  if [[ ! -f "${STAGE}/archive.zip.zst" ]] || ! command -v unzip >/dev/null 2>&1; then
    skip "${name} (zstd, zip, or unzip not available)"
    return
  fi
  out="$("${SCRIPT}" stage "${STAGE}/archive.zip.zst" "${dest}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "exit status"
  expect_eq "$(stage_status "${dest}")" validated "status"
  expect_eq "$(stage_files "${dest}")" $'a/b/f2\na/f1\nf3' "exact file set"
  finish_case "${name}"
}

case_stage_refuses_home() {
  local name="stage refuses a destination that is \$HOME or its parent"
  local fake_home="${WORK}/stage-home" out rc
  mkdir -p "${fake_home}"

  out="$(HOME="${fake_home}" "${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${fake_home}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 2 "exit status for \$HOME"
  expect_contains "${out}" "parent of \$HOME" "explains the refusal"
  if [[ -e "${fake_home}/.dotfiles-migrate" ]]; then
    CASE_ERR+="; \$HOME itself received staging state"
  fi

  out="$(HOME="${fake_home}" "${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${WORK}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 2 "exit status for a parent of \$HOME"
  finish_case "${name}"
}

# Build a tar whose member `link` is a symlink to an existing directory and
# whose member `link/child` would be written through it. Returns non-zero (so
# the caller skips) when the host cannot build the fixture.
new_symlink_ancestor_tar() {
  local base="$1"
  mkdir -p "${base}/src/real" "${base}/outside"
  printf 'pwned\n' > "${base}/src/real/child"
  ln -s "${base}/outside" "${base}/src/link" 2>/dev/null || return 1
  tar -cf "${base}/archive.tar" --transform='s|^real/|link/|' \
    -C "${base}/src" link real/child >/dev/null 2>&1 || return 1
  grep -q '^l' < <(tar -tvf "${base}/archive.tar" 2>/dev/null) || return 1
  return 0
}

case_stage_symlink_ancestor_refused() {
  local name="stage refuses a symlink that is an ancestor of another archive entry (exit 2)"
  local base="${WORK}/stage-symlink-ancestor" out rc
  local dest="${base}/dest"
  if ! new_symlink_ancestor_tar "${base}"; then
    skip "${name} (could not build a symlink-ancestor tar)"
    return
  fi

  out="$("${SCRIPT}" stage "${base}/archive.tar" "${dest}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "ancestor of another archive entry" "names the refusal"
  expect_contains "${out}" "symlink: link" "names the symlink member"
  expect_contains "${out}" "entry: link/child" "names the descendant member"
  if [[ -d "${dest}/tree" ]]; then
    CASE_ERR+="; a refused archive produced a tree"
  fi
  finish_case "${name}"
}

case_stage_post_extract_no_escape() {
  local name="stage does not validate a tree where a member resolves outside through a symlink"
  local base="${WORK}/stage-escape" out rc
  local dest="${base}/dest"
  if ! new_symlink_ancestor_tar "${base}"; then
    skip "${name} (could not build a symlink-ancestor tar)"
    return
  fi

  # The ancestor refusal is disabled for this case so the post-extraction
  # lexical check is the only thing standing between the archive and a
  # validated tree. Per-entry extraction makes the later member land through
  # the symlink the earlier member created.
  out="$(DOTFILES_MIGRATE_TEST_SKIP_ANCESTOR_GUARD=1 DOTFILES_MIGRATE_THROTTLE_MS=0 \
    "${SCRIPT}" stage "${base}/archive.tar" "${dest}" 2>&1)"
  rc=$?
  # tar versions differ. Some write the explicitly named later member through
  # the symlink the earlier member created; the post-extraction walk then
  # reports the escape. Others refuse the write-through themselves and staging
  # fails with an extraction error. Either way staging must fail and the tree
  # must never be validated. When tar refuses, nothing may have escaped; when
  # tar follows, the escaped copy is written before the check can run, so only
  # the explicit escape diagnostic is available.
  if [[ "${rc}" -eq 0 ]]; then
    CASE_ERR+="; stage accepted an archive whose member resolves outside the tree"
  fi
  if [[ "${out}" == *"resolves outside the tree through a symlink"* ]]; then
    expect_contains "${out}" "entry: link/child" "names the member that escapes"
  elif [[ "${out}" == *"extraction failed"* || "${out}" == *"failed to extract"* \
      || "${out}" == *"refused"* || "${out}" == *"cannot"* ]]; then
    if [[ -e "${base}/outside/child" ]]; then
      CASE_ERR+="; tar refused the entry but a member was written outside the staging tree"
    fi
  else
    CASE_ERR+="; the failure named neither the escape nor an extraction refusal"
  fi
  if [[ "$(stage_status "${dest}")" == validated ]]; then
    CASE_ERR+="; a tree that escapes the staging root was validated"
  fi
  finish_case "${name}"
}

case_stage_refuses_foreign_tree() {
  local name="stage refuses a non-empty tree it did not create and leaves no state"
  local dest="${WORK}/stage-foreign" out rc
  mkdir -p "${dest}/tree"
  printf 'keep me\n' > "${dest}/tree/important.txt"

  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" 2>&1)"
  rc=$?

  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "not a tree this tool owns" "explains the refusal"
  expect_eq "$(cat "${dest}/tree/important.txt" 2>/dev/null)" "keep me" "unrelated file intact"
  if [[ -e "${dest}/.dotfiles-migrate" ]]; then
    CASE_ERR+="; a refused run created staging state"
  fi
  finish_case "${name}"
}

case_stage_force_preserves_foreign_tree() {
  local name="stage --force preserves a foreign tree under tree.replaced-* and validates the new tree"
  local dest="${WORK}/stage-foreign-force" out rc moved
  mkdir -p "${dest}/tree"
  printf 'keep me\n' > "${dest}/tree/important.txt"

  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" --force 2>&1)"
  rc=$?

  expect_eq "${rc}" 0 "exit status"
  expect_eq "$(stage_status "${dest}")" validated "status"
  expect_eq "$(stage_files "${dest}")" $'a/b/f2\na/f1\nf3' "new tree file set"
  # The backup is a sibling of tree, outside .dotfiles-migrate, so a state
  # reset cannot delete it.
  moved="$(find "${dest}" -maxdepth 1 -type d -name 'tree.replaced-*' 2>/dev/null | head -n 1)"
  if [[ -z "${moved}" ]]; then
    CASE_ERR+="; the replaced tree was not preserved"
  else
    expect_eq "$(cat "${moved}/important.txt" 2>/dev/null)" "keep me" "preserved file content"
    expect_contains "${out}" "${moved}" "prints the preserved path"
  fi
  finish_case "${name}"
}

case_stage_force_interrupted_resume_uses_archive() {
  local name="forced stage interrupted before extraction resumes from the archive, never the foreign tree"
  local dest="${WORK}/stage-force-resume" out rc files
  mkdir -p "${dest}/tree"
  printf 'foreign\n' > "${dest}/tree/foreign.txt"

  out="$(DOTFILES_MIGRATE_TEST_STOP_DURING_VALIDATION=1 \
    "${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" --force 2>&1)"
  rc=$?
  expect_eq "${rc}" 1 "interrupted exit status"
  expect_eq "$(stage_status "${dest}")" failed "interrupted status"
  if [[ -e "${dest}/tree" ]]; then
    CASE_ERR+="; the foreign tree was left at the staging path"
  fi

  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" --resume 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "resume exit status"
  expect_eq "$(stage_status "${dest}")" validated "resume status"
  files="$(stage_files "${dest}")"
  expect_eq "${files}" $'a/b/f2\na/f1\nf3' "resume produced the archive tree"
  expect_eq "$(cat "${dest}/tree/a/f1" 2>/dev/null)" "one" "resume used archive content"
  if [[ -e "${dest}/tree/foreign.txt" ]]; then
    CASE_ERR+="; resume validated the foreign tree"
  fi
  finish_case "${name}"
}

case_stage_interrupted_after_replace_starts_fresh() {
  local name="interruption between moving the tree aside and writing state starts fresh next run"
  local dest="${WORK}/stage-after-replace" out rc before moved
  mkdir -p "${dest}/tree"
  printf 'foreign\n' > "${dest}/tree/foreign.txt"

  out="$(DOTFILES_MIGRATE_TEST_STOP_AFTER_REPLACE=1 \
    "${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" --force 2>&1)"
  rc=$?
  expect_eq "${rc}" 1 "interrupted exit status"
  if [[ -e "${dest}/tree" ]]; then
    CASE_ERR+="; the tree was still at the staging path after the rename"
  fi
  if [[ -e "${dest}/.dotfiles-migrate" ]]; then
    CASE_ERR+="; state was written before the replacement finished"
  fi
  moved="$(find "${dest}" -maxdepth 1 -type d -name 'tree.replaced-*' 2>/dev/null | head -n 1)"
  if [[ -z "${moved}" ]]; then
    CASE_ERR+="; the replaced tree was not preserved"
  else
    expect_eq "$(cat "${moved}/foreign.txt" 2>/dev/null)" "foreign" "backup content"
  fi

  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "next run exit status"
  expect_eq "$(stage_status "${dest}")" validated "next run status"
  expect_eq "$(stage_files "${dest}")" $'a/b/f2\na/f1\nf3' "next run file set"
  finish_case "${name}"
}

case_stage_tree_regular_file_refused() {
  local name="stage refuses a regular file at tree/ and preserves it"
  local dest="${WORK}/stage-tree-file" out rc
  mkdir -p "${dest}"
  printf 'keep me\n' > "${dest}/tree"

  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "not a tree this tool owns" "explains the refusal"
  expect_eq "$(cat "${dest}/tree" 2>/dev/null)" "keep me" "regular file preserved"
  if [[ -e "${dest}/.dotfiles-migrate" ]]; then
    CASE_ERR+="; a refused run created staging state"
  fi
  finish_case "${name}"
}

case_stage_tree_dangling_symlink_refused() {
  local name="stage refuses a dangling symlink at tree/ and preserves it"
  local dest="${WORK}/stage-tree-link" out rc
  mkdir -p "${dest}"
  ln -s "${dest}/missing-target" "${dest}/tree"

  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "not a tree this tool owns" "explains the refusal"
  if [[ ! -L "${dest}/tree" ]]; then
    CASE_ERR+="; the dangling symlink was removed"
  else
    expect_eq "$(readlink "${dest}/tree")" "${dest}/missing-target" "symlink target unchanged"
  fi
  finish_case "${name}"
}

case_stage_force_regular_file_preserved() {
  local name="stage --force moves a regular file at tree/ aside and preserves its content"
  local dest="${WORK}/stage-tree-file-force" out rc moved
  mkdir -p "${dest}"
  printf 'keep me\n' > "${dest}/tree"

  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" --force 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "exit status"
  expect_eq "$(stage_status "${dest}")" validated "status"
  if [[ ! -d "${dest}/tree" ]]; then
    CASE_ERR+="; the new tree is not a directory"
  fi
  moved="$(find "${dest}" -maxdepth 1 -type f -name 'tree.replaced-*' 2>/dev/null | head -n 1)"
  if [[ -z "${moved}" ]]; then
    CASE_ERR+="; the replaced file was not preserved"
  else
    expect_eq "$(cat "${moved}" 2>/dev/null)" "keep me" "preserved file content"
  fi
  finish_case "${name}"
}

case_stage_double_force_keeps_two_backups() {
  local name="two consecutive --force runs keep both replaced trees"
  local dest="${WORK}/stage-double-force" out rc count
  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" 2>&1)" || true

  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" --force 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "first force exit status"
  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" --force 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "second force exit status"
  count="$(find "${dest}" -maxdepth 1 -type d -name 'tree.replaced-*' 2>/dev/null | wc -l | tr -d ' ')"
  expect_eq "${count}" 2 "two preserved trees"
  finish_case "${name}"
}

case_stage_marker_required_for_resume() {
  local name="a tree without the ownership marker is foreign even with status started"
  local dest="${WORK}/stage-marker" out rc before
  "${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" >/dev/null 2>&1 \
    || fail "${name} (could not stage)"
  before="$(merge_snapshot "${dest}/tree")"
  rm -f "${dest}/.dotfiles-migrate/tree-owned"
  printf 'started\n' > "${dest}/.dotfiles-migrate/status"

  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" --resume 2>&1)"
  rc=$?
  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "not a tree this tool owns" "marker requirement reported"
  expect_eq "$(merge_snapshot "${dest}/tree")" "${before}" "tree unchanged"
  finish_case "${name}"
}

case_stage_digest_mismatch_untouched() {
  local name="stage refuses a different archive over an existing tree and leaves it untouched"
  local dest="${WORK}/stage-mismatch" out rc before
  "${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" >/dev/null 2>&1 \
    || fail "${name} (could not stage the first archive)"
  before="$(merge_snapshot "${dest}/tree")"

  out="$("${SCRIPT}" stage "${STAGE}/archive.tar" "${dest}" 2>&1)"
  rc=$?

  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "different archive" "names the digest mismatch"
  expect_eq "$(merge_snapshot "${dest}/tree")" "${before}" "tree unchanged"
  expect_eq "$(stage_status "${dest}")" validated "status unchanged"
  finish_case "${name}"
}

case_stage_corrupt_keeps_occupied_tree() {
  local name="a corrupt archive fails without moving or deleting an occupied tree"
  local base="${WORK}/stage-corrupt-tree" dest out rc before moved
  dest="${base}/dest"
  mkdir -p "${base}" "${dest}/tree"
  printf 'keep me\n' > "${dest}/tree/important.txt"
  head -c 100 "${STAGE}/archive.tar.gz" > "${base}/corrupt.tar.gz"
  before="$(merge_snapshot "${dest}/tree")"

  out="$("${SCRIPT}" stage "${base}/corrupt.tar.gz" "${dest}" --force 2>&1)"
  rc=$?

  if (( rc == 0 )); then
    CASE_ERR+="; a corrupt archive exited 0"
  fi
  expect_eq "$(merge_snapshot "${dest}/tree")" "${before}" "tree untouched"
  moved="$(find "${dest}" -maxdepth 2 -name 'tree*replaced-*' 2>/dev/null | head -n 1)"
  if [[ -n "${moved}" ]]; then
    CASE_ERR+="; a corrupt archive moved the tree aside (${moved})"
  fi
  finish_case "${name}"
}

case_stage_private_modes() {
  local name="stage under umask 022 writes 0700 directories and 0600 staged files"
  local dest="${WORK}/stage-modes" out rc mode
  out="$( umask 022; "${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" 2>&1 )"
  rc=$?

  expect_eq "${rc}" 0 "exit status"
  expect_eq "$(perm "${dest}/.dotfiles-migrate")" 700 "state directory mode"
  expect_eq "$(perm "${dest}/.dotfiles-migrate/tmp")" 700 "unwrap directory mode"
  expect_eq "$(perm "${dest}/tree")" 700 "tree directory mode"
  mode="$(perm "${dest}/tree/a/f1")"
  expect_eq "${mode}" 600 "extracted file mode"
  if [[ "${mode}" != ?00 ]]; then
    CASE_ERR+="; a staged file exposes group/other bits (${mode})"
  fi
  finish_case "${name}"
}

case_stage_tightens_loose_state() {
  local name="stage warns and tightens a pre-existing 0755 state directory on resume"
  local dest="${WORK}/stage-tighten" out rc
  DOTFILES_MIGRATE_TEST_STOP_AFTER_ENTRIES=2 \
    "${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" >/dev/null 2>&1 || true
  chmod 755 "${dest}/.dotfiles-migrate"

  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" --resume 2>&1)"
  rc=$?

  expect_eq "${rc}" 0 "exit status"
  expect_contains "${out}" "tightening" "warns about the loose mode"
  expect_eq "$(perm "${dest}/.dotfiles-migrate")" 700 "state directory tightened"
  finish_case "${name}"
}

case_stage_resume_requires_tree_identity() {
  local name="stage resume refuses a tree that does not carry this run's identity token"
  local dest="${WORK}/stage-identity" out rc before partial
  DOTFILES_MIGRATE_TEST_STOP_AFTER_ENTRIES=2 \
    "${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" >/dev/null 2>&1 || true
  expect_eq "$(stage_status "${dest}")" failed "interrupted status"
  if [[ ! -s "${dest}/.dotfiles-migrate/tree-id" ]]; then
    CASE_ERR+="; the state directory has no tree identity token"
  fi

  # A different directory placed at the tree path is foreign even though the
  # state still records this archive and an ownership marker. Its files carry
  # the manifest's names but foreign content: name-only validation would have
  # accepted it.
  partial="${dest}/tree.partial"
  mv "${dest}/tree" "${partial}"
  mkdir -p "${dest}/tree/a/b"
  printf 'foreign-1\n' > "${dest}/tree/a/f1"
  printf 'foreign-2\n' > "${dest}/tree/a/b/f2"
  printf 'foreign-3\n' > "${dest}/tree/f3"
  before="$(merge_snapshot "${dest}/tree")"

  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" --resume 2>&1)"
  rc=$?
  expect_eq "${rc}" 2 "foreign tree exit status"
  expect_contains "${out}" "not a tree this tool owns" "explains the refusal"
  expect_eq "$(stage_status "${dest}")" failed "status is not validated"
  expect_eq "$(merge_snapshot "${dest}/tree")" "${before}" "foreign tree untouched"
  expect_eq "$(cat "${dest}/tree/a/f1" 2>/dev/null)" "foreign-1" "foreign content was not replaced"
  if [[ ! -f "${partial}/.dotfiles-migrate-tree-id" ]]; then
    CASE_ERR+="; the interrupted tree lost its in-tree identity token"
  fi

  # The right tree with a token that does not match the state is foreign too.
  rm -rf "${dest}/tree"
  mv "${partial}" "${dest}/tree"
  printf 'not-the-state-token\n' > "${dest}/tree/.dotfiles-migrate-tree-id"
  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" --resume 2>&1)"
  rc=$?
  expect_eq "${rc}" 2 "tampered token exit status"
  expect_eq "$(stage_status "${dest}")" failed "a tampered tree is not validated"
  finish_case "${name}"
}

case_stage_refuses_symlinked_state() {
  local name="stage refuses a symlinked state directory and writes nothing through it"
  local base="${WORK}/stage-state-link" dest fixture out rc before
  dest="${base}/dest"
  fixture="${base}/fixture"
  mkdir -p "${dest}" "${fixture}"
  printf 'sentinel\n' > "${fixture}/keep"
  ln -s "${fixture}" "${dest}/.dotfiles-migrate"
  head -c 100 "${STAGE}/archive.tar.gz" > "${base}/corrupt.tar.gz"
  before="$(merge_snapshot "${fixture}")"

  out="$("${SCRIPT}" stage "${base}/corrupt.tar.gz" "${dest}" 2>&1)"
  rc=$?

  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "symlink" "names the symlink state directory"
  expect_eq "$(merge_snapshot "${fixture}")" "${before}" "fixture directory unchanged"
  finish_case "${name}"
}

case_stage_force_does_not_chmod_symlinked_tree() {
  local name="stage --force does not chmod through a replaced tree symlink"
  local base="${WORK}/stage-symlink-chmod" dest external out rc moved
  dest="${base}/dest"
  external="${base}/external"
  mkdir -p "${dest}"
  printf 'external\n' > "${external}"
  chmod 644 "${external}"
  ln -s "${external}" "${dest}/tree"

  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" --force 2>&1)"
  rc=$?

  expect_eq "${rc}" 0 "exit status"
  expect_eq "$(perm "${external}")" 644 "external target mode unchanged"
  expect_eq "$(cat "${external}")" "external" "external target content unchanged"
  moved="$(find "${dest}" -maxdepth 1 -type l -name 'tree.replaced-*' 2>/dev/null | head -n 1)"
  if [[ -z "${moved}" ]]; then
    CASE_ERR+="; the replaced symlink was not preserved as a symlink"
  fi
  finish_case "${name}"
}

case_stage_state_file_symlink_not_followed() {
  local name="stage replaces a symlinked error entry without truncating its target"
  local base dest fixture_error
  local archive digest out rc

  base="${WORK}/stage-state-file-link"
  dest="${base}/dest"
  fixture_error="${base}/error-fixture"
  mkdir -p "${base}" "${dest}/.dotfiles-migrate"
  # status is a regular entry here: reading a symlinked status is refused by a
  # separate case, so this one exercises the write for error.txt. A symlinked
  # archive.sha256 is refused by its own case and is not used here.
  printf 'status-sentinel\n' >"${dest}/.dotfiles-migrate/status"
  printf 'error-sentinel\n' >"${fixture_error}"
  ln -s "${fixture_error}" "${dest}/.dotfiles-migrate/error.txt"

  archive="${base}/corrupt.tar.gz"
  head -c 100 "${STAGE}/archive.tar.gz" >"${archive}"
  digest="$(file_sha256 "${archive}")"
  printf '%s\n' "${digest}" >"${dest}/.dotfiles-migrate/archive.sha256"

  out="$("${SCRIPT}" stage "${archive}" "${dest}" 2>&1)"
  rc=$?

  expect_eq "${rc}" 1 "exit status"
  expect_eq "$(cat "${fixture_error}")" "error-sentinel" "error.txt symlink target unchanged"
  if [[ -L "${dest}/.dotfiles-migrate/error.txt" ]]; then
    CASE_ERR+="; the error.txt entry is still a symlink"
  fi
  expect_eq "$(stage_status "${dest}")" failed "state entry holds the new status"
  expect_contains "$(cat "${dest}/.dotfiles-migrate/error.txt" 2>/dev/null)" \
    "integrity check failed" "error.txt entry holds the new failure detail"
  expect_eq "$(tr -d '[:space:]' <"${dest}/.dotfiles-migrate/archive.sha256")" \
    "${digest}" "archive.sha256 entry holds the digest"
  finish_case "${name}"
}

case_stage_state_entries_atomic() {
  local name="stage --resume replaces symlinked manifest, members, and progress without truncating their targets"
  local base dest fixtures out rc entry
  base="${WORK}/stage-entry-link"
  dest="${base}/dest"
  mkdir -p "${base}"

  # Interrupt after one entry so the state is resumable and already holds a
  # manifest, a members map, and a per-entry progress file.
  out="$(DOTFILES_MIGRATE_TEST_STOP_AFTER_ENTRIES=1 \
    "${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 1 "interrupted exit status"
  expect_eq "$(stage_status "${dest}")" failed "interrupted status"

  fixtures="${base}/fixtures"
  mkdir -p "${fixtures}"
  printf 'manifest-marker\n' >"${fixtures}/manifest"
  printf 'members-marker\n' >"${fixtures}/members"
  printf 'progress-marker\n' >"${fixtures}/progress"
  for entry in manifest.txt members.tsv progress.tsv; do
    rm -f "${dest}/.dotfiles-migrate/${entry}"
  done
  ln -s "${fixtures}/manifest" "${dest}/.dotfiles-migrate/manifest.txt"
  ln -s "${fixtures}/members" "${dest}/.dotfiles-migrate/members.tsv"
  ln -s "${fixtures}/progress" "${dest}/.dotfiles-migrate/progress.tsv"

  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" --resume 2>&1)"
  rc=$?

  expect_eq "${rc}" 0 "resume exit status"
  expect_eq "$(stage_status "${dest}")" validated "resume status"
  expect_eq "$(cat "${fixtures}/manifest")" "manifest-marker" "manifest symlink target unchanged"
  expect_eq "$(cat "${fixtures}/members")" "members-marker" "members symlink target unchanged"
  expect_eq "$(cat "${fixtures}/progress")" "progress-marker" "progress symlink target unchanged"
  for entry in manifest.txt members.tsv progress.tsv; do
    if [[ -L "${dest}/.dotfiles-migrate/${entry}" ]]; then
      CASE_ERR+="; ${entry} is still a symlink"
    elif [[ ! -f "${dest}/.dotfiles-migrate/${entry}" ]]; then
      CASE_ERR+="; ${entry} is not a regular file"
    fi
  done
  expect_eq "$(stage_files "${dest}")" $'a/b/f2\na/f1\nf3' "exact file set"
  finish_case "${name}"
}

case_stage_status_symlink_not_read() {
  local name="stage refuses a symlinked status entry and never prints its contents"
  local base dest fixture out rc
  base="${WORK}/stage-status-link"
  dest="${base}/dest"
  fixture="${base}/status-fixture"

  "${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" >/dev/null 2>&1 \
    || fail "${name} (could not stage the fixture archive)"
  printf 'STATUS-MARKER-do-not-print\n' >"${fixture}"
  rm -f "${dest}/.dotfiles-migrate/status"
  ln -s "${fixture}" "${dest}/.dotfiles-migrate/status"

  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" 2>&1)"
  rc=$?

  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "refusing to read staging state entry 'status'" \
    "fixed refusal message"
  if [[ "${out}" == *"STATUS-MARKER"* ]]; then
    CASE_ERR+="; the status symlink target contents were printed"
  fi
  expect_eq "$(cat "${fixture}")" "STATUS-MARKER-do-not-print" "fixture unchanged"
  if [[ ! -L "${dest}/.dotfiles-migrate/status" ]]; then
    CASE_ERR+="; the status entry was replaced instead of refused"
  fi
  finish_case "${name}"
}

case_stage_rejects_dash_member() {
  local name="stage rejects a member whose normalized name begins with '-' (exit 2)"
  local base="${WORK}/stage-dash" dest out rc
  dest="${base}/dest"
  mkdir -p "${base}/src"
  printf 'payload\n' >"${base}/src/safe"
  if ! tar -cf "${base}/dash.tar" --transform='s|^safe$|-x|' \
      -C "${base}/src" safe >/dev/null 2>&1; then
    skip "${name} (tar --transform not available)"
    return
  fi
  if ! grep -qx -- '-x' < <(tar -tf "${base}/dash.tar" 2>/dev/null); then
    skip "${name} (could not create a dash-prefixed member)"
    return
  fi

  out="$("${SCRIPT}" stage "${base}/dash.tar" "${dest}" 2>&1)"
  rc=$?

  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "begins with '-'" "names the unsafe member rule"
  expect_contains "${out}" "-x" "names the member"
  if [[ -d "${dest}/tree" ]]; then
    CASE_ERR+="; a dash-prefixed member produced a tree"
  fi
  finish_case "${name}"
}

case_stage_names_sharing_first_word() {
  local name="stage keeps distinct paths whose names share a first word"
  local base="${WORK}/stage-spaces" dest out rc files
  dest="${base}/dest"
  mkdir -p "${base}/src"
  printf 'agenda\n' >"${base}/src/meeting agenda.txt"
  printf 'notes\n' >"${base}/src/meeting notes.txt"
  tar -cf "${base}/spaces.tar" -C "${base}/src" \
    "meeting agenda.txt" "meeting notes.txt" >/dev/null 2>&1 || {
    skip "${name} (could not build a tar with spaced names)"
    return
  }

  out="$("${SCRIPT}" stage "${base}/spaces.tar" "${dest}" 2>&1)"
  rc=$?

  expect_eq "${rc}" 0 "exit status"
  expect_eq "$(stage_status "${dest}")" validated "status"
  files="$(stage_files "${dest}")"
  expect_eq "${files}" $'meeting agenda.txt\nmeeting notes.txt' "both paths staged"
  expect_eq "$(cat "${dest}/tree/meeting agenda.txt" 2>/dev/null)" "agenda" \
    "agenda content"
  expect_eq "$(cat "${dest}/tree/meeting notes.txt" 2>/dev/null)" "notes" \
    "notes content"
  finish_case "${name}"
}

case_stage_resume_rejects_tampered_recovery() {
  local name="stage --resume refuses tampered progress paths and a symlinked recovery directory"
  local base="${WORK}/stage-recovery-escape"
  local dest="${base}/dest" outside="${base}/outside" out rc tree_before
  local progress="${dest}/.dotfiles-migrate/progress.tsv"
  local work="${dest}/.dotfiles-migrate/extract.tmp" bad
  mkdir -p "${base}" "${outside}"
  printf 'keep\n' >"${outside}/keep"

  # Interrupt after one entry: this leaves a real per-entry workspace and a
  # progress file, exactly the state a --resume would replay.
  out="$(DOTFILES_MIGRATE_TEST_STOP_AFTER_ENTRIES=1 \
    "${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 1 "interrupted exit status"
  if [[ ! -d "${work}" ]]; then
    CASE_ERR+="; the interrupted run left no recovery directory"
    finish_case "${name}"
    return
  fi
  tree_before="$(stage_files "${dest}")"
  # Source that a '../escaped' progress row would copy through, outside the tree.
  printf 'escape\n' >"${dest}/.dotfiles-migrate/escaped"

  # A parent-directory path and an absolute path must each be refused before any
  # copy. The tree and everything outside it must be unchanged.
  for bad in "../escaped" "${outside}/escaped"; do
    printf '# mode\tper-entry\n1\t%s\n' "${bad}" >"${progress}"
    out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" --resume 2>&1)"
    rc=$?
    expect_eq "${rc}" 2 "exit status for progress path '${bad}'"
    expect_contains "${out}" "refusing recovery path" "fixed refusal for '${bad}'"
    if [[ -e "${dest}/escaped" || -e "${outside}/escaped" ]]; then
      CASE_ERR+="; a copy escaped through progress path '${bad}'"
    fi
    expect_eq "$(stage_files "${dest}")" "${tree_before}" "tree unchanged for '${bad}'"
  done
  expect_eq "$(cat "${outside}/keep")" "keep" "outside content unchanged"

  # A symlinked extract.tmp is refused even with a well-formed progress file.
  printf '# mode\tper-entry\n1\ta\n' >"${progress}"
  rm -rf "${work}"
  ln -s "${outside}" "${work}"
  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" --resume 2>&1)"
  rc=$?
  expect_eq "${rc}" 2 "symlinked recovery directory exit status"
  expect_contains "${out}" "refusing recovery directory" \
    "names the symlinked recovery directory"
  if [[ -e "${outside}/a" || -e "${dest}/a" ]]; then
    CASE_ERR+="; a copy escaped through the symlinked recovery directory"
  fi
  expect_eq "$(stage_files "${dest}")" "${tree_before}" "tree unchanged after the symlink refusal"
  finish_case "${name}"
}

case_stage_resume_rejects_symlinked_recovery_parent() {
  local name="stage --resume refuses a recovery path whose parent in the tree is a symlink"
  local base="${WORK}/stage-recovery-parent-link"
  local dest="${base}/dest" outside="${base}/outside" out rc
  local progress="${dest}/.dotfiles-migrate/progress.tsv"
  local work="${dest}/.dotfiles-migrate/extract.tmp"
  mkdir -p "${base}" "${outside}"
  printf 'keep\n' >"${outside}/keep"

  # Interrupt after one entry to leave a per-entry workspace and progress file,
  # exactly the state --resume replays.
  out="$(DOTFILES_MIGRATE_TEST_STOP_AFTER_ENTRIES=1 \
    "${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 1 "interrupted exit status"

  # Plant the source a recovery copy would take, then replace a tree directory
  # with a symlink to a directory outside the staging area and claim the entry
  # below it. The lexical name is a valid member, so only the symlink walk can
  # stop the copy from landing outside.
  mkdir -p "${work}/a/b"
  printf 'escape\n' >"${work}/a/b/f2"
  rm -rf "${dest}/tree/a"
  ln -s "${outside}" "${dest}/tree/a"
  printf '# mode\tper-entry\n1\ta/b/f2\n' >"${progress}"

  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" --resume 2>&1)"
  rc=$?

  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "refusing recovery path 'a/b/f2'" "names the refused recovery path"
  expect_contains "${out}" "is a symlink" "names the symlink"
  if [[ -e "${outside}/b" || -e "${outside}/b/f2" ]]; then
    CASE_ERR+="; a recovery copy was written through the symlinked parent"
  fi
  expect_eq "$(cat "${outside}/keep" 2>/dev/null)" "keep" "outside content unchanged"
  if [[ ! -L "${dest}/tree/a" ]]; then
    CASE_ERR+="; the symlinked parent was replaced instead of refused"
  fi
  finish_case "${name}"
}

case_stage_digest_nul_refused() {
  local name="stage refuses an archive digest holding an embedded NUL and never prints it"
  local base="${WORK}/stage-digest-nul" dest digest out rc
  dest="${base}/dest"
  mkdir -p "${base}"
  "${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" >/dev/null 2>&1 \
    || { fail "${name} (could not stage the fixture archive)"; return; }
  digest="$(file_sha256 "${STAGE}/archive.tar.gz")"

  # 64 valid hex bytes followed by a NUL. A shell string read drops the NUL, so
  # this used to look like a valid digest; the byte-level check must refuse it.
  printf '%s' "${digest}" >"${dest}/.dotfiles-migrate/archive.sha256"
  printf '\0' >>"${dest}/.dotfiles-migrate/archive.sha256"

  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" --force 2>&1)"
  rc=$?

  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "refusing staging state entry 'archive.sha256'" "fixed refusal message"
  expect_contains "${out}" "does not hold exactly one SHA-256 digest" "digest refusal reason"
  case "${out}" in
    *"${digest}"*) CASE_ERR+="; the digest entry content was printed" ;;
  esac
  expect_eq "$(stage_status "${dest}")" validated "status was not overwritten by the refused force"
  finish_case "${name}"
}

case_stage_digest_symlink_refused() {
  local name="stage refuses a symlinked archive digest and never prints its contents"
  local base="${WORK}/stage-digest-link" dest fixture out rc
  dest="${base}/dest"
  fixture="${base}/digest-fixture"
  mkdir -p "${base}"
  "${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" >/dev/null 2>&1 \
    || { fail "${name} (could not stage the fixture archive)"; return; }
  printf 'LEAK-DIGEST-MARKER-do-not-print\n' >"${fixture}"
  rm -f "${dest}/.dotfiles-migrate/archive.sha256"
  ln -s "${fixture}" "${dest}/.dotfiles-migrate/archive.sha256"

  out="$("${SCRIPT}" stage "${STAGE}/archive.tar.gz" "${dest}" 2>&1)"
  rc=$?

  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "refusing staging state entry 'archive.sha256'" \
    "fixed refusal message"
  if [[ "${out}" == *"LEAK"* ]]; then
    CASE_ERR+="; the symlinked digest contents were printed"
  fi
  expect_eq "$(cat "${fixture}")" "LEAK-DIGEST-MARKER-do-not-print" "fixture unchanged"
  if [[ ! -L "${dest}/.dotfiles-migrate/archive.sha256" ]]; then
    CASE_ERR+="; the digest entry was replaced instead of refused"
  fi
  finish_case "${name}"
}

# --- rebase-links cases ------------------------------------------------------
case_rebase_account_rename() {
  local name="rebase-links rewrites an old-home link only on --apply"
  local base="${WORK}/rebase-rename" root old new out rc
  new_rebase_fixture "${base}"
  root="${base}/tree"
  old="${base}/old-home/me"
  new="${base}/new-home"
  ln -s "${old}/.config/x" "${root}/.config/link"

  out="$("${SCRIPT}" rebase-links "${root}" --old-home "${old}" --new-home "${new}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "dry-run exit status"
  expect_contains "${out}" "LINK" "prints the table header"
  expect_contains "${out}" "| rewrite " "classifies the link as rewrite"
  expect_contains "${out}" "DRY-RUN" "labels the dry run"
  expect_eq "$(readlink "${root}/.config/link")" "${old}/.config/x" \
    "dry run left the link unchanged"

  out="$("${SCRIPT}" rebase-links "${root}" --old-home "${old}" --new-home "${new}" --apply 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "apply exit status"
  expect_contains "${out}" "rewrote .config/link" "reports the rewrite"
  expect_eq "$(readlink "${root}/.config/link")" "${new}/.config/x" "link was rewritten"
  finish_case "${name}"
}

case_rebase_link_to_directory_replaced_in_place() {
  local name="rebase-links replaces a link to a directory without writing inside the old target"
  local base="${WORK}/rebase-dirlink" root old new out rc leftovers
  new_rebase_fixture "${base}"
  root="${base}/tree"
  old="${base}/old-home/me"
  new="${base}/new-home"
  mkdir -p "${old}/dir" "${new}/dir"
  printf 'keep\n' > "${new}/dir/keep"
  ln -s "${old}/dir" "${root}/.config/dirlink"

  out="$("${SCRIPT}" rebase-links "${root}" --old-home "${old}" --new-home "${new}" --apply 2>&1)"
  rc=$?

  expect_eq "${rc}" 0 "exit status"
  expect_eq "$(readlink "${root}/.config/dirlink")" "${new}/dir" "the link itself was retargeted"
  leftovers="$(find "${old}" -name '.dotfiles-migrate-link.*' -print 2>/dev/null)"
  if [[ -n "${leftovers}" ]]; then
    CASE_ERR+="; a replacement link was written inside the old target: ${leftovers}"
  fi
  expect_eq "$(find "${old}/dir" -mindepth 1 -print 2>/dev/null | wc -l | tr -d ' ')" 0 \
    "the old target directory is untouched"
  finish_case "${name}"
}

case_rebase_chain() {
  local name="rebase-links reports a chain and rewrites only its first link"
  local base="${WORK}/rebase-chain" root old new out rc
  new_rebase_fixture "${base}"
  root="${base}/tree"
  old="${base}/old-home/me"
  new="${base}/new-home"
  ln -s b "${root}/a"
  ln -s "${old}/.config/x" "${root}/b"

  out="$("${SCRIPT}" rebase-links "${root}" --old-home "${old}" --new-home "${new}" --apply 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "exit status"
  expect_contains "${out}" "chain:" "reports the chain"
  expect_contains "${out}" "-> ${old}/.config/x" "reports the chain's final target"
  expect_contains "${out}" "chain member of a" "explains the intermediate link"
  expect_eq "$(readlink "${root}/a")" "${new}/.config/x" "first link was rewritten"
  expect_eq "$(readlink "${root}/b")" "${old}/.config/x" "intermediate link was left alone"
  finish_case "${name}"
}

case_rebase_dangling() {
  local name="rebase-links skips a link that is dangling after rebase (exit 3)"
  local base="${WORK}/rebase-dangling" root old new out rc
  new_rebase_fixture "${base}"
  root="${base}/tree"
  old="${base}/old-home/me"
  new="${base}/new-home"
  ln -s "${old}/.config/missing" "${root}/.config/link"

  out="$("${SCRIPT}" rebase-links "${root}" --old-home "${old}" --new-home "${new}" --apply 2>&1)"
  rc=$?
  expect_eq "${rc}" 3 "exit status"
  expect_contains "${out}" "dangling after rebase" "names the reason"
  expect_eq "$(readlink "${root}/.config/link")" "${old}/.config/missing" \
    "link was not rewritten"
  finish_case "${name}"
}

case_rebase_escape() {
  local name="rebase-links never rewrites a target that escapes the tree"
  local base="${WORK}/rebase-escape" root old new out rc
  new_rebase_fixture "${base}"
  root="${base}/tree"
  old="${base}/old-home/me"
  new="${base}/new-home"
  ln -s '../../../../../../../../../../etc/passwd' "${root}/.config/escape"

  out="$("${SCRIPT}" rebase-links "${root}" --old-home "${old}" --new-home "${new}" --apply 2>&1)"
  rc=$?
  expect_eq "${rc}" 3 "exit status"
  expect_contains "${out}" "escapes the staged tree" "names the reason"
  expect_eq "$(readlink "${root}/.config/escape")" '../../../../../../../../../../etc/passwd' \
    "escaping link was not rewritten"
  finish_case "${name}"
}

case_rebase_preserved() {
  local name="rebase-links preserves a relative in-tree link and a link already under the new home"
  local base="${WORK}/rebase-preserved" root old new out rc
  new_rebase_fixture "${base}"
  root="${base}/tree"
  old="${base}/old-home/me"
  new="${base}/new-home"
  ln -s x "${root}/.config/relative"
  ln -s "${new}/.config/x" "${root}/.config/already-new"

  out="$("${SCRIPT}" rebase-links "${root}" --old-home "${old}" --new-home "${new}" --apply 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "exit status"
  expect_contains "${out}" "relative link inside the staged tree" "explains the relative link"
  expect_contains "${out}" "already under the new home" "explains the new-home link"
  expect_eq "$(readlink "${root}/.config/relative")" "x" "relative link is unchanged"
  expect_eq "$(readlink "${root}/.config/already-new")" "${new}/.config/x" \
    "new-home link is unchanged"
  finish_case "${name}"
}

case_rebase_cycle() {
  local name="rebase-links skips a symlink cycle with a reason"
  local base="${WORK}/rebase-cycle" root old new out rc
  new_rebase_fixture "${base}"
  root="${base}/tree"
  old="${base}/old-home/me"
  new="${base}/new-home"
  ln -s loop-b "${root}/loop-a"
  ln -s loop-a "${root}/loop-b"

  out="$("${SCRIPT}" rebase-links "${root}" --old-home "${old}" --new-home "${new}" --apply 2>&1)"
  rc=$?
  expect_eq "${rc}" 3 "exit status"
  expect_contains "${out}" "symlink cycle" "names the cycle"
  expect_eq "$(readlink "${root}/loop-a")" "loop-b" "cyclic link is unchanged"
  finish_case "${name}"
}

case_rebase_needs_old_home() {
  local name="rebase-links reports absolute links outside the new home as undecided without --old-home"
  local base="${WORK}/rebase-undecided" root new out rc
  new_rebase_fixture "${base}"
  root="${base}/tree"
  new="${base}/new-home"
  ln -s "/previous/home/.config/x" "${root}/.config/link"

  out="$("${SCRIPT}" rebase-links "${root}" --new-home "${new}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 3 "exit status"
  expect_contains "${out}" "pass --old-home" "asks for the decision"
  expect_eq "$(readlink "${root}/.config/link")" "/previous/home/.config/x" \
    "link was not rewritten"
  finish_case "${name}"
}

case_rebase_refuses_without_replacement() {
  local name="rebase-links refuses when no atomic replacement primitive exists and keeps the link"
  local base="${WORK}/rebase-refuse" root old new out rc
  new_rebase_fixture "${base}"
  root="${base}/tree"
  old="${base}/old-home/me"
  new="${base}/new-home"
  mkdir -p "${old}/.config"
  printf 'old\n' >"${old}/.config/x"
  ln -s "${old}/.config/x" "${root}/.config/link"

  # No mv -T and no mv -h: there is no safe way to rename over the entry.
  out="$(DOTFILES_MIGRATE_TEST_NO_MV_T=1 DOTFILES_MIGRATE_TEST_NO_MV_H=1 \
    "${SCRIPT}" rebase-links "${root}" --old-home "${old}" --new-home "${new}" --apply 2>&1)"
  rc=$?
  expect_eq "${rc}" 2 "no-primitive exit status"
  expect_contains "${out}" "supports neither -T nor -h" "names the missing primitive"
  expect_eq "$(readlink "${root}/.config/link")" "${old}/.config/x" \
    "original link is untouched (not retargeted indirectly)"
  expect_eq "$(cat "${old}/.config/x" 2>/dev/null)" "old" "original target is intact"
  if [[ -n "$(find "${root}" -maxdepth 2 -name '.dotfiles-migrate-link.*' -print 2>/dev/null)" ]]; then
    CASE_ERR+="; a temporary replacement link was left behind"
  fi
  finish_case "${name}"
}

case_rebase_failure_keeps_original() {
  local name="rebase-links keeps the original link and target when the rename fails"
  local base="${WORK}/rebase-failure" root old new out rc
  new_rebase_fixture "${base}"
  root="${base}/tree"
  old="${base}/old-home/me"
  new="${base}/new-home"
  mkdir -p "${old}/.config"
  printf 'old\n' >"${old}/.config/x"
  ln -s "${old}/.config/x" "${root}/.config/link"

  out="$(DOTFILES_MIGRATE_TEST_MV_FAIL=1 \
    "${SCRIPT}" rebase-links "${root}" --old-home "${old}" --new-home "${new}" --apply 2>&1)"
  rc=$?
  if (( rc == 0 )); then
    CASE_ERR+="; a failed replacement exited 0"
  fi
  expect_eq "$(readlink "${root}/.config/link")" "${old}/.config/x" \
    "original link survives a failed replacement"
  expect_eq "$(cat "${old}/.config/x" 2>/dev/null)" "old" \
    "original target survives a failed replacement"
  expect_contains "${out}" "${root}/.config/link" "names the path that failed"
  if [[ -n "$(find "${root}" -maxdepth 2 -name '.dotfiles-migrate-link.*' -print 2>/dev/null)" ]]; then
    CASE_ERR+="; a temporary replacement link was left behind after a failure"
  fi
  finish_case "${name}"
}

# --- inventory cases ---------------------------------------------------------

case_inventory_present() {
  local name="inventory reports a link whose target is staged as present in tree"
  local base="${WORK}/inv-present" root home out rc
  mkdir -p "${base}/tree/.config" "${base}/home"
  printf 'x\n' > "${base}/tree/.config/x"
  root="${base}/tree"
  home="${base}/home"
  ln -s "${home}/.config/x" "${root}/.config/link"

  out="$("${SCRIPT}" inventory "${root}" --new-home "${home}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "exit status"
  expect_contains "${out}" "REQUIRED TARGET" "prints the table header"
  expect_contains "${out}" "present in tree" "names the status"
  finish_case "${name}"
}

case_inventory_missing_gstack() {
  local name="inventory groups a missing gstack target under its component (exit 3)"
  local base="${WORK}/inv-gstack" root home out rc
  mkdir -p "${base}/tree/.config" "${base}/home"
  root="${base}/tree"
  home="${base}/home"
  ln -s "/old/home/.gstack/bin/gstack" "${root}/.config/gstack"

  out="$("${SCRIPT}" inventory "${root}" --new-home "${home}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 3 "exit status"
  expect_contains "${out}" $'\ngstack\n' "prints a gstack section"
  expect_contains "${out}" "missing" "names the status"
  expect_contains "${out}" "Manual follow-up" "lists the follow-up"
  finish_case "${name}"
}

case_inventory_replacement() {
  local name="inventory recognizes current OpenClaw and AgentMemory install layouts"
  local base="${WORK}/inv-replacement" root home out rc
  root="${base}/tree"
  home="${base}/home"
  mkdir -p "${root}/.config" \
    "${home}/.local/share/mise/installs/openclaw/1.2.3/bin" \
    "${home}/.agentmemory/bin"
  printf 'x\n' > "${root}/.config/x"
  : > "${home}/.local/share/mise/installs/openclaw/1.2.3/bin/openclaw"
  : > "${home}/.agentmemory/bin/iii"
  ln -s "/old/home/.local/share/openclaw/bin/openclaw" "${root}/.config/openclaw"
  ln -s "/old/home/.agentmemory/bin/iii" "${root}/.config/agentmemory"

  out="$("${SCRIPT}" inventory "${root}" --new-home "${home}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "exit status"
  expect_contains "${out}" "mapped to ${home}/.local/share/mise/installs/openclaw/1.2.3/bin/openclaw" \
    "maps OpenClaw to the mise layout"
  expect_contains "${out}" "mapped to ${home}/.agentmemory/bin/iii" \
    "maps AgentMemory to its current layout"
  if [[ "${out}" == *"| missing"* ]]; then
    CASE_ERR+="; a supported replacement layout was reported missing"
  fi
  finish_case "${name}"
}

case_inventory_retired() {
  local name="inventory marks a retired Snap service DO NOT ENABLE (exit 3)"
  local base="${WORK}/inv-retired" root home out rc
  root="${base}/tree"
  home="${base}/home"
  mkdir -p "${root}/.config/systemd/user" "${home}"
  ln -s "/lib/systemd/system/snapd.service" "${root}/.config/snapd"
  printf '[Unit]\nDescription=test\n' > "${root}/.config/systemd/user/snapd.service"

  out="$("${SCRIPT}" inventory "${root}" --new-home "${home}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 3 "exit status"
  expect_contains "${out}" $'\nsnap\n' "prints a snap section"
  expect_contains "${out}" "retired" "names the status"
  expect_contains "${out}" "DO NOT ENABLE" "states the instruction"
  expect_contains "${out}" "unit:" "reports the unit file in the tree"
  finish_case "${name}"
}

case_inventory_map() {
  local name="inventory resolves a missing target through an explicit --map"
  local base="${WORK}/inv-map" root home out rc
  root="${base}/tree"
  home="${base}/home"
  mkdir -p "${root}/.config" "${root}/mapped" "${home}"
  : > "${root}/mapped/tool"
  ln -s "/opt/legacy/tool" "${root}/.config/legacy"

  out="$("${SCRIPT}" inventory "${root}" --new-home "${home}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 3 "exit status without a mapping"
  expect_contains "${out}" "missing" "names the missing target"

  out="$("${SCRIPT}" inventory "${root}" --new-home "${home}" \
    --map "/opt/legacy=${root}/mapped" 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "exit status with a mapping"
  expect_contains "${out}" "mapped to ${root}/mapped/tool" "prints the mapping"
  expect_contains "${out}" "explicit --map" "names the mapping source"
  finish_case "${name}"
}

case_inventory_all_resolved() {
  local name="inventory exits 0 when every required target resolves"
  local base="${WORK}/inv-all" root home out rc
  root="${base}/tree"
  home="${base}/home"
  mkdir -p "${root}/.config" "${home}/.agentmemory/bin"
  printf 'x\n' > "${root}/.config/x"
  : > "${home}/.agentmemory/bin/iii"
  ln -s x "${root}/.config/relative"
  ln -s "/old/home/.agentmemory/bin/iii" "${root}/.config/agentmemory"

  out="$("${SCRIPT}" inventory "${root}" --new-home "${home}" 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "exit status"
  expect_contains "${out}" "Manual follow-up: none" "reports no follow-up"
  expect_contains "${out}" "Verdict: every required target resolves" "prints the verdict"
  finish_case "${name}"
}

# --- merge-report cases ------------------------------------------------------

case_merge_identical() {
  local name="merge-report reports identical files as IDENTICAL with no conflict copies"
  local base="${WORK}/merge-identical" out rc copies
  new_merge_fixture "${base}"
  mkdir -p "${base}/staged/.local/bin" "${base}/live/.local/bin"
  ln -s ../share/tool "${base}/staged/.local/bin/same-link"
  ln -s ../share/tool "${base}/live/.local/bin/same-link"

  out="$("${SCRIPT}" merge-report "${base}/staged" "${base}/live" 2>&1)"
  rc=$?

  expect_eq "${rc}" 0 "exit status"
  expect_row "${out}" ".config/same" "IDENTICAL" "identical file classified"
  expect_row "${out}" ".local/bin/same-link" "IDENTICAL" "identical symlink classified"
  if [[ "${out}" == *"| CONFLICT"* ]]; then
    CASE_ERR+="; an identical path was reported as a conflict"
  fi
  copies="$(find "${base}/conflicts" -name '*.staged' -o -name '*.live' 2>/dev/null | wc -l | tr -d ' ')"
  expect_eq "${copies}" 0 "no conflict copies"
  finish_case "${name}"
}

case_merge_conflict_copies() {
  local name="merge-report keeps both versions of a real conflict and leaves the live root untouched"
  local base="${WORK}/merge-conflict" out rc before after
  new_merge_fixture "${base}"
  printf 'staged-version\n' > "${base}/staged/.config/differ"
  printf 'live-version\n' > "${base}/live/.config/differ"
  chmod 640 "${base}/staged/.config/differ"
  before="$(merge_snapshot "${base}/live")"

  out="$("${SCRIPT}" merge-report "${base}/staged" "${base}/live" 2>&1)"
  rc=$?

  expect_eq "${rc}" 3 "exit status"
  expect_row "${out}" ".config/differ" "CONFLICT" "differing file classified"
  expect_eq "$(cat "${base}/conflicts/.config/differ.staged")" "staged-version" \
    "staged copy content"
  expect_eq "$(cat "${base}/conflicts/.config/differ.live")" "live-version" \
    "live copy content"
  # A conflict copy is private evidence, not a restore: even when the source is
  # group-readable, the copy must not expose group or other bits.
  expect_eq "$(perm "${base}/conflicts/.config/differ.staged")" 600 \
    "staged copy is private"
  expect_eq "$(perm "${base}/conflicts/.config/differ.live")" 600 \
    "live copy is private"
  expect_contains "${out}" "${base}/conflicts/.config/differ.staged" "prints the staged copy path"
  expect_contains "${out}" "${base}/conflicts/.config/differ.live" "prints the live copy path"

  local follow="${out#*Manual follow-up:}"
  expect_contains "${follow}" ".config/differ" "follow-up names the unresolved conflict"
  expect_contains "${follow}" "diff -u" "follow-up names the two files to compare"

  after="$(merge_snapshot "${base}/live")"
  expect_eq "${after}" "${before}" "the live root is unchanged"
  finish_case "${name}"
}

case_merge_symlinks() {
  local name="merge-report compares symlink targets and flags a file-versus-link mismatch"
  local base="${WORK}/merge-links" out rc
  new_merge_fixture "${base}"
  mkdir -p "${base}/staged/.local/bin" "${base}/live/.local/bin"
  ln -s ../share/one "${base}/staged/.local/bin/diff-link"
  ln -s ../share/two "${base}/live/.local/bin/diff-link"
  printf 'file\n' > "${base}/staged/.local/bin/mismatch"
  ln -s ../share/file "${base}/live/.local/bin/mismatch"

  out="$("${SCRIPT}" merge-report "${base}/staged" "${base}/live" 2>&1)"
  rc=$?

  expect_eq "${rc}" 3 "exit status"
  expect_row "${out}" ".local/bin/diff-link" "CONFLICT" "differing symlink classified"
  expect_contains "${out}" "symlink target differs" "names the differing target"
  expect_row "${out}" ".local/bin/mismatch" "CONFLICT" "type mismatch classified"
  expect_contains "${out}" "type mismatch: staged file, live symlink" "names both types"
  if [[ ! -L "${base}/conflicts/.local/bin/diff-link.live" ]]; then
    CASE_ERR+="; the live symlink was not reproduced as a symlink"
  else
    expect_eq "$(readlink "${base}/conflicts/.local/bin/diff-link.live")" "../share/two" \
      "live copy keeps the target text"
  fi
  finish_case "${name}"
}

case_merge_live_symlink_not_followed() {
  local name="merge-report never reads or copies through a live symlink"
  local base="${WORK}/merge-live-link" out rc live_copy foreign
  new_merge_fixture "${base}"
  mkdir -p "${base}/staged/config" "${base}/external"
  printf 'SECRET\n' > "${base}/external/sample"
  printf 'staged\n' > "${base}/staged/config/sample"
  ln -s "${base}/external" "${base}/live/config"
  foreign="$(cksum < "${base}/external/sample")"

  out="$("${SCRIPT}" merge-report "${base}/staged" "${base}/live" 2>&1)"
  rc=$?

  expect_eq "${rc}" 3 "exit status"
  expect_row "${out}" "config/sample" "CONFLICT" "a path behind a live symlink is a conflict"
  expect_contains "${out}" "not dereferenced" "names the symlink boundary"
  live_copy="${base}/conflicts/config/sample.live"
  if [[ ! -L "${live_copy}" ]]; then
    CASE_ERR+="; the live copy is not a symlink"
  else
    expect_eq "$(readlink "${live_copy}")" "${base}/external/sample" \
      "the live copy holds the target text"
  fi
  if [[ -n "$(find "${base}/conflicts" -type f -exec grep -l 'SECRET' {} + 2>/dev/null)" ]]; then
    CASE_ERR+="; the external file's contents were copied"
  fi
  expect_eq "$(cksum < "${base}/external/sample")" "${foreign}" "the external file is untouched"
  finish_case "${name}"
}

case_merge_copy_failure_is_not_resolved() {
  local name="merge-report reports a conflict copy failure and never resolves it"
  local base="${WORK}/merge-copy-fail" out rc
  new_merge_fixture "${base}"
  printf 'staged\n' > "${base}/staged/.config/differ"
  printf 'live\n' > "${base}/live/.config/differ"
  printf '.config/differ\tprefer-staged\n' > "${base}/rules.tsv"
  mkdir -p "${base}/bin"
  cat > "${base}/bin/cp" <<'STUB'
#!/bin/bash
exit 1
STUB
  chmod +x "${base}/bin/cp"

  out="$(PATH="${base}/bin:${PATH}" "${SCRIPT}" merge-report "${base}/staged" "${base}/live" \
    --conflicts-dir "${base}/conflicts" --rules "${base}/rules.tsv" 2>&1)"
  rc=$?

  expect_eq "${rc}" 3 "exit status"
  expect_row "${out}" ".config/differ" "CONFLICT" "the failed path stays a conflict"
  expect_contains "${out}" "could not copy" "names the copy failure"
  expect_contains "${out}" "copy failed" "marks the action as failed"
  if grep -F '.config/differ' <<< "${out}" | grep -F 'resolved by rule' >/dev/null; then
    CASE_ERR+="; a conflict with failed copies was reported as resolved"
  fi
  finish_case "${name}"
}

case_merge_new_and_live_only() {
  local name="merge-report reports a staged-only path as NEW and counts live-only paths"
  local base="${WORK}/merge-new" out rc
  new_merge_fixture "${base}"
  printf 'new\n' > "${base}/staged/.config/added"
  printf 'live-only\n' > "${base}/live/.config/only-live"

  out="$("${SCRIPT}" merge-report "${base}/staged" "${base}/live" 2>&1)"
  rc=$?

  expect_eq "${rc}" 0 "exit status"
  expect_row "${out}" ".config/added" "NEW" "staged-only path classified"
  expect_contains "${out}" "would be added" "states the action"
  expect_contains "${out}" "Live-only paths (out of scope): 1" "counts the live-only path"
  if [[ "${out}" == *"| CONFLICT"* ]]; then
    CASE_ERR+="; an added path was reported as a conflict"
  fi
  finish_case "${name}"
}

case_merge_local_state() {
  local name="merge-report protects machine-local state and keeps managed config reportable"
  local base="${WORK}/merge-local" out rc rel
  new_merge_fixture "${base}"
  mkdir -p \
    "${base}/staged/.cache/app" "${base}/live/.cache/app" \
    "${base}/staged/.gnupg" "${base}/live/.gnupg" \
    "${base}/staged/.config/opencode" "${base}/live/.config/opencode" \
    "${base}/staged/.ssh" "${base}/live/.ssh" \
    "${base}/staged/.config/mise" "${base}/live/.config/mise" \
    "${base}/staged/custom" "${base}/live/custom"
  printf 'cache-staged\n' > "${base}/staged/.cache/app/state"
  printf 'cache-live\n' > "${base}/live/.cache/app/state"
  printf 'key-staged\n' > "${base}/staged/.gnupg/trustdb.gpg"
  printf 'key-live\n' > "${base}/live/.gnupg/trustdb.gpg"
  printf 'runtime-staged\n' > "${base}/staged/.config/opencode/state.json"
  printf 'runtime-live\n' > "${base}/live/.config/opencode/state.json"
  printf 'ssh-staged\n' > "${base}/staged/.ssh/known_hosts"
  printf 'ssh-live\n' > "${base}/live/.ssh/known_hosts"
  printf 'mise-staged\n' > "${base}/staged/.config/mise/mise.toml"
  printf 'mise-live\n' > "${base}/live/.config/mise/mise.toml"
  printf 'protected-staged\n' > "${base}/staged/custom/file"
  printf 'protected-live\n' > "${base}/live/custom/file"

  out="$("${SCRIPT}" merge-report "${base}/staged" "${base}/live" \
    --protect "${base}/live/custom" 2>&1)"
  rc=$?

  expect_eq "${rc}" 3 "exit status (the managed config file is a real conflict)"
  for rel in .cache/app/state .gnupg/trustdb.gpg .config/opencode/state.json \
    .ssh/known_hosts custom/file; do
    expect_row "${out}" "${rel}" "LOCAL-STATE" "${rel} classified"
    if [[ -e "${base}/conflicts/${rel}.staged" || -e "${base}/conflicts/${rel}.live" ]]; then
      CASE_ERR+="; ${rel} produced a conflict copy"
    fi
  done
  expect_row "${out}" ".config/mise/mise.toml" "CONFLICT" "managed config stays reportable"
  finish_case "${name}"
}

case_merge_rules() {
  local name="merge-report applies rules: prefer-staged resolves, skip does not, exact beats glob"
  local base="${WORK}/merge-rules" out rc follow
  new_merge_fixture "${base}"
  printf 'a-staged\n' > "${base}/staged/a.conf"
  printf 'a-live\n' > "${base}/live/a.conf"
  printf 'b-staged\n' > "${base}/staged/b.conf"
  printf 'b-live\n' > "${base}/live/b.conf"
  printf 'c-staged\n' > "${base}/staged/c.conf"
  printf 'c-live\n' > "${base}/live/c.conf"
  cat > "${base}/rules.tsv" <<'RULES'
# exact path wins over a glob; otherwise the first match wins
*.conf	prefer-live
a.conf	prefer-staged
b.conf	skip
RULES

  out="$("${SCRIPT}" merge-report "${base}/staged" "${base}/live" \
    --rules "${base}/rules.tsv" 2>&1)"
  rc=$?

  expect_eq "${rc}" 3 "exit status (one skipped conflict remains)"
  expect_row "${out}" "a.conf" "CONFLICT" "rule-resolved conflict classified"
  expect_contains "${out}" "keep staged" "prefer-staged direction is printed"
  expect_contains "${out}" "keep live" "prefer-live direction is printed"
  expect_contains "${out}" "leave unresolved" "skip leaves the conflict unresolved"
  if ! grep -F 'a.conf' <<< "${out}" | grep -F 'prefer-staged' >/dev/null; then
    CASE_ERR+="; the exact path rule did not beat the glob"
  fi
  follow="${out#*Manual follow-up:}"
  expect_contains "${follow}" "b.conf" "follow-up names the skipped conflict"
  if [[ "${follow}" == *"c.conf"* ]]; then
    CASE_ERR+="; a rule-resolved conflict was still listed as follow-up"
  fi
  finish_case "${name}"
}

case_merge_refuses_live_conflicts_dir() {
  local name="merge-report refuses a conflicts directory inside the live root"
  local base="${WORK}/merge-refuse" out rc
  new_merge_fixture "${base}"

  out="$("${SCRIPT}" merge-report "${base}/staged" "${base}/live" \
    --conflicts-dir "${base}/live/conflicts" 2>&1)"
  rc=$?

  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "inside the live root" "explains the refusal"
  if [[ -e "${base}/live/conflicts" ]]; then
    CASE_ERR+="; the refused run created the conflicts directory"
  fi
  finish_case "${name}"
}

case_merge_new_home_rebase() {
  local name="merge-report compares symlinks rebased onto --new-home"
  local base="${WORK}/merge-newhome" out rc
  new_merge_fixture "${base}"
  mkdir -p "${base}/staged/.config" "${base}/live/.config"
  ln -s "${base}/future-home/.config/tool" "${base}/staged/.config/tool-link"
  ln -s "${base}/live/.config/tool" "${base}/live/.config/tool-link"

  out="$("${SCRIPT}" merge-report "${base}/staged" "${base}/live" \
    --conflicts-dir "${base}/conflicts-default" 2>&1)"
  rc=$?
  expect_eq "${rc}" 3 "exit status without --new-home"
  expect_row "${out}" ".config/tool-link" "CONFLICT" "differing text is a conflict by default"

  out="$("${SCRIPT}" merge-report "${base}/staged" "${base}/live" \
    --conflicts-dir "${base}/conflicts-newhome" \
    --new-home "${base}/future-home" 2>&1)"
  rc=$?
  expect_eq "${rc}" 0 "exit status with --new-home"
  expect_row "${out}" ".config/tool-link" "IDENTICAL" "rebased target is identical"
  finish_case "${name}"
}

case_merge_conflicts_dir_symlink_parent() {
  local name="merge-report refuses a conflicts path with a symlink component and writes nothing"
  local base="${WORK}/merge-symlink-parent" out rc before
  new_merge_fixture "${base}"
  printf 'staged\n' > "${base}/staged/.config/differ"
  printf 'live\n' > "${base}/live/.config/differ"
  ln -s "${base}/live" "${base}/redirect"
  before="$(merge_snapshot "${base}/live")"

  out="$("${SCRIPT}" merge-report "${base}/staged" "${base}/live" \
    --conflicts-dir "${base}/redirect/conflicts" 2>&1)"
  rc=$?

  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "symlink" "names the symlink component"
  expect_eq "$(merge_snapshot "${base}/live")" "${before}" "live root untouched"
  if [[ -e "${base}/live/conflicts" ]]; then
    CASE_ERR+="; a refused run wrote through the symlink"
  fi
  finish_case "${name}"
}

case_merge_conflicts_dir_nonempty() {
  local name="merge-report refuses a non-empty conflicts directory"
  local base="${WORK}/merge-nonempty" out rc
  new_merge_fixture "${base}"
  mkdir -p "${base}/conflicts"
  printf 'stale\n' > "${base}/conflicts/old"

  out="$("${SCRIPT}" merge-report "${base}/staged" "${base}/live" 2>&1)"
  rc=$?

  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "not empty" "explains the refusal"
  expect_eq "$(cat "${base}/conflicts/old")" "stale" "existing file untouched"
  finish_case "${name}"
}

case_merge_conflicts_dir_empty_ok() {
  local name="merge-report accepts an existing empty conflicts directory and tightens it"
  local base="${WORK}/merge-empty" out rc
  new_merge_fixture "${base}"
  mkdir -p "${base}/conflicts"
  chmod 755 "${base}/conflicts"

  out="$("${SCRIPT}" merge-report "${base}/staged" "${base}/live" 2>&1)"
  rc=$?

  expect_eq "${rc}" 0 "exit status"
  expect_eq "$(perm "${base}/conflicts")" 700 "empty directory tightened"
  finish_case "${name}"
}

case_merge_conflicts_dir_unsecurable() {
  local name="merge-report aborts before copying when an empty conflicts directory cannot be made 0700"
  local base="${WORK}/merge-unsecurable" out rc
  new_merge_fixture "${base}"
  printf 'staged\n' > "${base}/staged/.config/differ"
  printf 'live\n' > "${base}/live/.config/differ"
  mkdir -p "${base}/conflicts" "${base}/bin"
  chmod 755 "${base}/conflicts"
  cat >"${base}/bin/chmod" <<'STUB'
#!/bin/bash
exit 1
STUB
  chmod +x "${base}/bin/chmod"

  out="$(PATH="${base}/bin:${PATH}" "${SCRIPT}" merge-report "${base}/staged" "${base}/live" \
    --conflicts-dir "${base}/conflicts" 2>&1)"
  rc=$?

  expect_eq "${rc}" 2 "exit status"
  expect_contains "${out}" "cannot set its mode to 0700" "names the unsecurable directory"
  if [[ -n "$(find "${base}/conflicts" -mindepth 1 -print -quit 2>/dev/null)" ]]; then
    CASE_ERR+="; a conflict copy was written before the abort"
  fi
  finish_case "${name}"
}

case_merge_conflicts_dir_private() {
  local name="merge-report creates a fresh conflicts directory 0700 and writes 0600 copies"
  local base="${WORK}/merge-private" out rc
  new_merge_fixture "${base}"
  printf 'staged\n' > "${base}/staged/.config/differ"
  chmod 644 "${base}/staged/.config/differ"
  printf 'live\n' > "${base}/live/.config/differ"

  out="$("${SCRIPT}" merge-report "${base}/staged" "${base}/live" \
    --conflicts-dir "${base}/conflicts" 2>&1)"
  rc=$?

  expect_eq "${rc}" 3 "exit status"
  expect_eq "$(perm "${base}/conflicts")" 700 "conflicts directory mode"
  expect_eq "$(perm "${base}/conflicts/.config")" 700 "conflict subdirectory mode"
  expect_eq "$(perm "${base}/conflicts/.config/differ.staged")" 600 "staged copy mode"
  expect_eq "$(perm "${base}/conflicts/.config/differ.live")" 600 "live copy mode"
  finish_case "${name}"
}

case_merge_conflicts_dir_relative() {
  local name="merge-report keeps resolving a relative conflicts directory against the working directory"
  local base="${WORK}/merge-relative" out rc
  new_merge_fixture "${base}"
  printf 'staged\n' > "${base}/staged/.config/differ"
  printf 'live\n' > "${base}/live/.config/differ"

  out="$( cd "${base}" && "${SCRIPT}" merge-report staged live \
    --conflicts-dir relative-conflicts 2>&1 )"
  rc=$?

  expect_eq "${rc}" 3 "exit status"
  expect_eq "$(cat "${base}/relative-conflicts/.config/differ.staged")" "staged" \
    "relative directory receives the copy"
  finish_case "${name}"
}

case_no_bash4_expansions() {
  local name="the CLI contains no bash-4-only case-modification parameter expansion"
  if grep -Eq '\$\{[0-9A-Za-z_]+(\[[^]]*\])?(,,|\^\^)\}' "${SCRIPT}"; then
    CASE_ERR+="; found a bash-4-only expansion (macOS bash 3.2 cannot parse it)"
  fi
  finish_case "${name}"
}

# --- main --------------------------------------------------------------------

BASE="${WORK}/base"
mkdir -p "${BASE}/backup" "${BASE}/gen" "${BASE}/other"
FPR=""
OTHER_FPR=""
OTHER_SECRET=""

if (( HAVE_GPG )); then
  new_gnupg_home "${BASE}/gen"
  FPR="$(generate_key "${BASE}/gen" 'Dotfiles Test <test@example.invalid>')"
  if [[ -z "${FPR}" ]]; then
    printf 'FATAL: could not generate the test signing key\n' >&2
    exit 1
  fi
  if ! export_secret "${BASE}/gen" "${FPR}" "${BASE}/backup/test-secret.asc"; then
    printf 'FATAL: could not export the test signing key\n' >&2
    exit 1
  fi

  # A second identity: proves the restore verifies the key it imported instead
  # of whatever the target keyring lists first.
  new_gnupg_home "${BASE}/other"
  OTHER_FPR="$(generate_key "${BASE}/other" 'Other Identity <other@example.invalid>')"
  if [[ -z "${OTHER_FPR}" ]]; then
    printf 'FATAL: could not generate the second test key\n' >&2
    exit 1
  fi
  OTHER_SECRET="${BASE}/other/test-secret.asc"
  if ! export_secret "${BASE}/other" "${OTHER_FPR}" "${OTHER_SECRET}"; then
    printf 'FATAL: could not export the second test key\n' >&2
    exit 1
  fi
else
  skip "gpg-restore and signing cases (gpg not available)"
fi

case_dry_run
case_apply_perms
case_signing_verification
case_existing_keyring
case_keyring_guard_fails_closed
case_import_identity
case_public_only_refused
case_no_key_files

VERIFY_BIN="${WORK}/bin"
MIN_BIN="${WORK}/minbin"
NOTIMEOUT_BIN="${WORK}/notimeout-bin"
write_stubs "${VERIFY_BIN}"
make_tool_path "${MIN_BIN}"
make_no_timeout_path "${NOTIMEOUT_BIN}"

case_credentials_healthy
case_signing_probe_isolated
case_signing_probe_hostile_env
case_credentials_invalid
case_credentials_offline
case_credentials_offline_stale
case_credentials_token_absent
case_credentials_local_reject
case_credentials_stale_status_api_wins
case_credentials_probes_pinned
case_no_secret_diagnostics
case_no_secret_diagnostics_on_disk
case_network_probe_skipped_without_timeout
case_credentials_gh_absent
case_credentials_hosts_perms
case_credentials_staged_copy
case_credentials_staged_copy_no_live
case_credentials_staged_symlink
case_credentials_staging_clean
case_credentials_staging_live_overlap
case_verify_no_keyring_created
case_verify_empty_keyring_untouched
case_agentmemory_active
case_agentmemory_active_disabled
case_agentmemory_enabled_runtime
case_agentmemory_inactive
case_agentmemory_refused
case_agentmemory_auth_required
case_agentmemory_no_mcp
case_agentmemory_mcp_error
case_agentmemory_mcp_iserror
case_agentmemory_mcp_stderr_only
case_agentmemory_mcp_timeout

STAGE="${WORK}/stage-fixtures"
new_stage_archives "${STAGE}"

case_stage_validation_interrupted
case_stage_extract_resume
case_stage_resume_different_archive
case_stage_unsafe_absolute
case_stage_unsafe_parent
case_stage_corrupt_before_tree
case_stage_progress
case_stage_encrypted_zip
case_stage_zip
case_stage_zip_pattern_members
case_stage_uppercase_extension
case_stage_zstd
case_stage_zst_zip
case_stage_refuses_home
case_stage_symlink_ancestor_refused
case_stage_post_extract_no_escape
case_stage_refuses_foreign_tree
case_stage_force_preserves_foreign_tree
case_stage_force_interrupted_resume_uses_archive
case_stage_interrupted_after_replace_starts_fresh
case_stage_tree_regular_file_refused
case_stage_tree_dangling_symlink_refused
case_stage_force_regular_file_preserved
case_stage_double_force_keeps_two_backups
case_stage_marker_required_for_resume
case_stage_digest_mismatch_untouched
case_stage_corrupt_keeps_occupied_tree
case_stage_private_modes
case_stage_tightens_loose_state
case_stage_resume_requires_tree_identity
case_stage_refuses_symlinked_state
case_stage_force_does_not_chmod_symlinked_tree
case_stage_state_file_symlink_not_followed
case_stage_state_entries_atomic
case_stage_status_symlink_not_read
case_stage_rejects_dash_member
case_stage_names_sharing_first_word
case_stage_resume_rejects_tampered_recovery
case_stage_resume_rejects_symlinked_recovery_parent
case_stage_digest_nul_refused
case_stage_digest_symlink_refused

case_rebase_account_rename
case_rebase_link_to_directory_replaced_in_place
case_rebase_chain
case_rebase_dangling
case_rebase_escape
case_rebase_preserved
case_rebase_cycle
case_rebase_needs_old_home
case_rebase_refuses_without_replacement
case_rebase_failure_keeps_original

case_inventory_present
case_inventory_missing_gstack
case_inventory_replacement
case_inventory_retired
case_inventory_map
case_inventory_all_resolved

case_merge_identical
case_merge_conflict_copies
case_merge_symlinks
case_merge_live_symlink_not_followed
case_merge_copy_failure_is_not_resolved
case_merge_new_and_live_only
case_merge_local_state
case_merge_rules
case_merge_refuses_live_conflicts_dir
case_merge_new_home_rebase
case_merge_conflicts_dir_symlink_parent
case_merge_conflicts_dir_nonempty
case_merge_conflicts_dir_empty_ok
case_merge_conflicts_dir_unsecurable
case_merge_conflicts_dir_private
case_merge_conflicts_dir_relative

case_no_bash4_expansions

printf '\nSummary: %d passed, %d failed, %d skipped\n' "${PASS}" "${FAIL}" "${SKIP}"
[[ "${FAIL}" -eq 0 ]]
