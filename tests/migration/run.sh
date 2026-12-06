#!/usr/bin/env bash
# Offline tests for dotfiles-migrate.
#
# Fixtures live in a mktemp workspace and every GPG operation uses an isolated
# GNUPGHOME, so the real $HOME and keyring are never touched. Add new cases as
# later subcommands land; shared fixture helpers stay at the top.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="${REPO}/dot_local/bin/executable_dotfiles-migrate"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-migration-tests.XXXXXX")"

HOMES=()
PASS=0
FAIL=0
SKIP=0
CASE_ERR=""

cleanup() {
  local home
  for home in "${HOMES[@]}"; do
    [[ -n "${home}" ]] && gpgconf --homedir "${home}" --kill all >/dev/null 2>&1
  done
  rm -rf "${WORK}"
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

# Stub for gh. It logs its argv so a case can prove no token or key value is
# passed on a command line.
write_stubs() {
  local bin="$1"
  mkdir -p "${bin}"

  cat >"${bin}/gh" <<'STUB'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >>"${FAKE_ARG_LOG:-/dev/null}"
case "${FAKE_GH_SCENARIO:-healthy}" in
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
  offline)
    printf 'dial tcp 140.82.121.6:443: i/o timeout\n' >&2
    exit 1
    ;;
esac
exit 1
STUB

  chmod +x "${bin}/gh"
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

# --- cases -------------------------------------------------------------------

case_dry_run() {
  local name="gpg-restore dry-run changes nothing and reports the key file"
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

case_existing_keyring() {
  local name="gpg-restore refuses a non-empty keyring without --force and accepts --force"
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

  expect_eq "${rc}" 0 "exit status"
  expect_contains "${out}" "CHECK" "prints the table header"
  expect_contains "${out}" "authenticated for github.com" "healthy credential row"
  expect_contains "${out}" "good signature" "signing row"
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
  expect_eq "${rc}" 0 "exit status with owner-only permissions"
  if [[ "${out}" == *"want 600"* ]]; then
    CASE_ERR+="; warned on an owner-only file"
  fi
  finish_case "${name}"
}

# --- main --------------------------------------------------------------------

if ! command -v gpg >/dev/null 2>&1; then
  skip "gpg not available; all gpg-restore cases skipped"
  printf '\nSummary: %d passed, %d failed, %d skipped\n' "${PASS}" "${FAIL}" "${SKIP}"
  exit 0
fi

BASE="${WORK}/base"
mkdir -p "${BASE}/backup" "${BASE}/gen"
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

case_dry_run
case_apply_perms
case_signing_verification
case_existing_keyring
case_no_key_files

VERIFY_BIN="${WORK}/bin"
MIN_BIN="${WORK}/minbin"
write_stubs "${VERIFY_BIN}"
make_tool_path "${MIN_BIN}"

case_credentials_healthy
case_credentials_invalid
case_credentials_offline
case_credentials_gh_absent
case_credentials_hosts_perms

printf '\nSummary: %d passed, %d failed, %d skipped\n' "${PASS}" "${FAIL}" "${SKIP}"
[[ "${FAIL}" -eq 0 ]]
