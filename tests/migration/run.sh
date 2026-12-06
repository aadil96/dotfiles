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

printf '\nSummary: %d passed, %d failed, %d skipped\n' "${PASS}" "${FAIL}" "${SKIP}"
[[ "${FAIL}" -eq 0 ]]
