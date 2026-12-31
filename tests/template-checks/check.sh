#!/bin/bash
# tests/template-checks/check.sh — CI-safe, offline template rendering checks.
# No Docker, no network (the CI job installs chezmoi beforehand).
#
# Requires chezmoi v2.x on PATH (bootstrap: sh -c "$(curl -fsLS https://get.chezmoi.io)").
#
# Flow:
#   0. `chezmoi init --source <repo>` under a throwaway HOME with
#      DOTFILES_NONINTERACTIVE=1 — the real init-template/config render must
#      succeed (this is where missing identity would fail clearly);
#   1. render every *.tmpl with `chezmoi execute-template --source <repo>`
#      (config data available, includes resolve from the repo) — must succeed;
#   2. render again WITHOUT DOTFILES_NONINTERACTIVE in a per-file FRESH HOME
#      with stdin closed and `timeout 30` — must EXIT rather than hang
#      (chezmoi promptStringOnce on a non-TTY is expected to fail fast /
#      return silently; a hang is a hard failure);
#   3. bash -n every rendered .sh output and every dot_bashrc.tmpl /
#      dot_zshrc.tmpl render.
# Also asserts .chezmoiignore.tmpl renders, and (optional nicety) runs
# Run `shellcheck -S error` over rendered hook scripts when available.
#
# Prints `Verdict: PASS` or `Verdict: FAIL` with the failing file list.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

command -v chezmoi >/dev/null 2>&1 || { echo "FATAL: chezmoi not on PATH"; exit 1; }
CHEZ="$(command -v chezmoi)"

TH="$(mktemp -d)"
trap 'rm -rf "$TH"' EXIT

# Shared throwaway HOME for step 0 + pass-1 renders — the real user HOME is
# never touched.
export HOME="$TH/home"
mkdir -p "$HOME"
export XDG_CONFIG_HOME="$TH/home/.config" \
       XDG_DATA_HOME="$TH/home/.local/share" \
       XDG_STATE_HOME="$TH/home/.local/state" \
       XDG_CACHE_HOME="$TH/home/.cache"

RENDER_DIR="$TH/rendered"
SHELL_DIR="$TH/rendered-shell"
mkdir -p "$RENDER_DIR" "$SHELL_DIR"

FAILED_FILES=()

# Mise binary pin: the chezmoi external and CI must download the same release.
# Checksums stay in the external; this only stops the version strings drifting.
check_mise_version_pin() {
  local mise_ext ci_file ext_vers ci_vers ext_n ci_n plat dollar url_needle
  # Octal keeps a literal "$" out of the source so shellcheck does not treat it as an expansion.
  dollar=$(printf '\044')
  mise_ext="$REPO/.chezmoiexternals/mise.toml.tmpl"
  ci_file="$REPO/.github/workflows/ci.yml"
  # The assignment is "$version := ..."; the leading "$" is omitted so it is not an end anchor.
  ext_vers="$(grep -oE 'version := "v[0-9]+\.[0-9]+\.[0-9]+"' "$mise_ext" | sed -E 's/.*"([^"]+)".*/\1/' | sort -u || true)"
  ci_vers="$(grep -oE 'MISE_VERSION=v[0-9]+\.[0-9]+\.[0-9]+' "$ci_file" | sed -E 's/^MISE_VERSION=//' | sort -u || true)"
  ext_n="$(printf '%s\n' "$ext_vers" | grep -c . || true)"
  ci_n="$(printf '%s\n' "$ci_vers" | grep -c . || true)"
  if [ "$ext_n" -ne 1 ] || [ "$ci_n" -ne 1 ] || [ "$ext_vers" != "$ci_vers" ]; then
    FAILED_FILES+=("mise version pin: .chezmoiexternals/mise.toml.tmpl [${ext_vers:-missing}] != .github/workflows/ci.yml MISE_VERSION [${ci_vers:-missing}]")
  fi
  url_needle="releases/download/{{ ${dollar}version }}/mise-{{ ${dollar}version }}-"
  if ! grep -F -q "$url_needle" "$mise_ext"; then
    FAILED_FILES+=(".chezmoiexternals/mise.toml.tmpl download URL must use ${dollar}version")
  fi
  if ! grep -F -q 'checksum.sha256' "$mise_ext"; then
    FAILED_FILES+=(".chezmoiexternals/mise.toml.tmpl missing checksum.sha256")
  fi
  for plat in linux-x64 linux-arm64 macos-x64 macos-arm64; do
    if ! grep -F -q "\"${plat}\"" "$mise_ext"; then
      FAILED_FILES+=(".chezmoiexternals/mise.toml.tmpl missing checksum for ${plat}")
    fi
  done
}

# Render .chezmoiexternals/mise.toml.tmpl against one throwaway HOME.
# Sets MISE_RC. The shared test HOME is not used.
render_mise_external() {
  local home="$1" out="$2"
  mkdir -p "$home"
  set +e
  (
    cd "$REPO" &&
      HOME="$home" \
        XDG_CONFIG_HOME="$home/.config" \
        XDG_DATA_HOME="$home/.local/share" \
        XDG_STATE_HOME="$home/.local/state" \
        XDG_CACHE_HOME="$home/.cache" \
        DOTFILES_NONINTERACTIVE=1 \
        GIT_USER_NAME=T \
        GIT_USER_EMAIL=t@e \
        DOTFILES_TEST_SKIP_PACKAGES=1 \
        timeout 30 "$CHEZ" execute-template --source "$REPO" \
        <"$REPO/.chezmoiexternals/mise.toml.tmpl" >"$out" 2>"$out.err"
  )
  MISE_RC=$?
  set -e
}

write_fake_mise() {
  local home="$1" body="$2"
  mkdir -p "$home/.local/bin"
  printf '%s\n' "$body" >"$home/.local/bin/mise"
  chmod +x "$home/.local/bin/mise"
}

# Missing or older than the pin must render the checksummed external.
# The same version or a newer one must render nothing. A binary that exits
# non-zero must not fail the render and must be left alone.
# 2026.9.0 is older than 2026.12.20 numerically and newer as a string, so a
# lexical compare would leave that binary on the old release.
check_mise_upgrade_policy() {
  local mise_ext pin pin_n spec kind rest line expect
  local case_home case_out shown err body
  mise_ext="$REPO/.chezmoiexternals/mise.toml.tmpl"
  pin="$(grep -oE 'version := "v[0-9]+\.[0-9]+\.[0-9]+"' "$mise_ext" | sed -E 's/.*"v([^"]+)".*/\1/' | sort -u || true)"
  pin_n="$(printf '%s\n' "$pin" | grep -c . || true)"
  if [ "$pin_n" -ne 1 ]; then
    FAILED_FILES+=("mise external: upgrade policy needs exactly one \$version")
    return
  fi

  for spec in \
    'missing||install' \
    'older|2026.1.0 linux-x64|install' \
    'older-calver|2026.9.0|install' \
    'newer|2099.1.0|leave' \
    "equal|${pin} linux-x64|leave" \
    'broken||leave'
  do
    kind="${spec%%|*}"
    rest="${spec#*|}"
    line="${rest%%|*}"
    expect="${rest#*|}"
    case_home="$TH/mise-policy-$kind"
    case_out="$TH/mise-policy-$kind.out"
    rm -rf "$case_home"
    mkdir -p "$case_home"
    if [ "$kind" = "broken" ]; then
      write_fake_mise "$case_home" '#!/bin/sh
exit 1'
    elif [ -n "$line" ]; then
      write_fake_mise "$case_home" "#!/bin/sh
printf '%s\\n' '$line'"
    fi

    render_mise_external "$case_home" "$case_out"
    if [ "$MISE_RC" -ne 0 ]; then
      err="$(tail -1 "$case_out.err" 2>/dev/null | tr '\n' ' ' || true)"
      FAILED_FILES+=("mise external: ${kind} render failed: ${err}")
      continue
    fi

    if [ "$expect" = "install" ]; then
      if ! grep -F -q "releases/download/v${pin}/mise-v${pin}-" "$case_out" \
        || ! grep -F -q 'checksum.sha256 = "' "$case_out" \
        || ! grep -F -q 'refreshPeriod = "0s"' "$case_out" \
        || grep -F -q 'mise-latest' "$case_out"; then
        shown="$(tr '\n' ' ' <"$case_out")"
        FAILED_FILES+=("mise external: ${kind} (${line:-no binary}) should install pin v${pin}, rendered: ${shown:-<empty>}")
      fi
      if [ "$kind" = "older" ] && [ -f "$TH/mise-policy-missing.out" ]; then
        if ! cmp -s "$TH/mise-policy-missing.out" "$case_out"; then
          FAILED_FILES+=("mise external: older binary should render the same pin as a missing binary")
        fi
      fi
    else
      body="$(tr -d '[:space:]' <"$case_out")"
      if [ -n "$body" ]; then
        shown="$(tr '\n' ' ' <"$case_out")"
        FAILED_FILES+=("mise external: ${kind} (${line:-no binary}) should leave the binary alone, rendered: ${shown}")
      fi
    fi
  done
}

check_mise_version_pin

# --- step 0: init-template / config render ---------------------------------------
set +e
( cd "$REPO" && DOTFILES_NONINTERACTIVE=1 GIT_USER_NAME=T GIT_USER_EMAIL=t@e \
    DOTFILES_TEST_SKIP_PACKAGES=1 timeout 30 "$CHEZ" init --source "$REPO" >"$TH/init.log" 2>&1 )
INIT_RC=$?
set -e
if [ "$INIT_RC" -ne 0 ]; then
  echo "Verdict: FAIL"
  echo "  - chezmoi init (config generation) failed: $(tail -2 "$TH/init.log" | tr '\n' ' ')"
  for f in "${FAILED_FILES[@]}"; do
    echo "  - $f"
  done
  exit 1
fi
[ -f "$XDG_CONFIG_HOME/chezmoi/chezmoi.toml" ] || {
  echo "Verdict: FAIL"
  echo "  - chezmoi init completed but config missing at \$XDG_CONFIG_HOME/chezmoi/chezmoi.toml"
  for f in "${FAILED_FILES[@]}"; do
    echo "  - $f"
  done
  exit 1
}

check_mise_upgrade_policy

# render_pass1 <tmpl-file> — noninteractive render with saved config; sets RC1
render_pass1() {
  local f="$1" out="$2"
  set +e
  ( cd "$REPO" && DOTFILES_NONINTERACTIVE=1 GIT_USER_NAME=T GIT_USER_EMAIL=t@e \
      DOTFILES_TEST_SKIP_PACKAGES=1 timeout 30 "$CHEZ" execute-template --source "$REPO" <"$f" >"$out" 2>"$out.err" )
  RC1=$?
  set -e
}

# render_pass2 <tmpl-file> <fresh-home> — interactive-ish, stdin closed,
# timeout-guarded; must not hang (timeout exit code 124). Sets RC2.
render_pass2() {
  local f="$1" p2home="$2"
  set +e
  ( cd "$REPO" && HOME="$p2home" XDG_CONFIG_HOME="$p2home/.config" \
      XDG_DATA_HOME="$p2home/.local/share" XDG_STATE_HOME="$p2home/.local/state" \
      XDG_CACHE_HOME="$p2home/.cache" \
      GIT_USER_NAME=T GIT_USER_EMAIL=t@e timeout 30 "$CHEZ" execute-template --init --source "$REPO" </dev/null >/dev/null 2>&1 )
  RC2=$?
  set -e
}

mapfile -t TMPLS < <(cd "$REPO" && find . -name '*.tmpl' -not -path './node_modules/*' -not -path './.git/*' | sort)

for f in "${TMPLS[@]}"; do
  rel="${f#./}"
  out="$RENDER_DIR/$rel"
  mkdir -p "$(dirname "$out")"

  # .chezmoi.toml.tmpl is the init template: already rendered by step 0
  # (execute-template lacks promptStringOnce, an init-only function).
  if [ "$rel" = ".chezmoi.toml.tmpl" ]; then
    p2home="$TH/p2/chezmoi_toml_tmpl"
    mkdir -p "$p2home"
    render_pass2 "$f" "$p2home"
    if [ "$RC2" -eq 124 ]; then
      FAILED_FILES+=("$rel (prompt hung on non-TTY; killed by timeout 30)")
    fi
    continue
  fi

  # pass 1: render with saved config data
  render_pass1 "$f" "$out"
  if [ "$RC1" -ne 0 ]; then
    FAILED_FILES+=("$rel (render exit $RC1: $(tail -1 "$out.err" 2>/dev/null))")
    continue
  fi

  # pass 2: no hang on non-TTY prompt (fresh HOME per file so no saved prompt state)
  p2home="$TH/p2/$(printf '%s' "$rel" | tr '/.' '__')"
  mkdir -p "$p2home"
  render_pass2 "$f" "$p2home"
  if [ "$RC2" -eq 124 ]; then
    FAILED_FILES+=("$rel (prompt hung on non-TTY; killed by timeout 30)")
    continue
  fi

  case "$rel" in
    *.sh.tmpl | dot_bashrc.tmpl | dot_zshrc.tmpl | dot_local/bin/executable_gpg-sign-preset.tmpl)
      if ! bash -n "$out" 2>"$out.syn"; then
        FAILED_FILES+=("$rel (bash -n failed: $(tail -1 "$out.syn" 2>/dev/null))")
        continue
      fi
      # Static analysis is scoped to rendered HOOK scripts (.sh.tmpl): rc files
      # are shebang-less by design and would trip SC2148.
      case "$rel" in
        *.sh.tmpl) cp "$out" "$SHELL_DIR/$(printf '%s' "$rel" | tr '/.' '__').sh" ;;
      esac
      ;;
  esac
done

# explicit .chezmoiignore.tmpl render assertion
if [ ! -s "$RENDER_DIR/.chezmoiignore.tmpl" ]; then
  FAILED_FILES+=(".chezmoiignore.tmpl render missing/empty")
fi

# REGRESSION GUARD: ignore patterns for dot_-prefixed directories are matched
# by chezmoi (v2.72+) against TARGET paths — .config/systemd/** — never source
# paths (dot_config/systemd/** silently ignores nothing, which let systemd
# units apply in the sandbox). The source must contain the target-form line; a
# systemd host renders the gate closed (line absent) by design, and a
# non-systemd host must render the line verbatim.
if ! grep -q '\.config/systemd/\*\*' "$REPO/.chezmoiignore.tmpl"; then
  FAILED_FILES+=(".chezmoiignore.tmpl missing .config/systemd/** gate")
fi
if grep -q 'dot_config/systemd/\*\*' "$REPO/.chezmoiignore.tmpl"; then
  FAILED_FILES+=(".chezmoiignore.tmpl contains source-form gate dot_config/systemd/** — target form .config/systemd/** required")
fi
if ! grep -q 'systemd' /proc/1/comm 2>/dev/null; then
  if ! grep -q '^\.config/systemd/\*\*$' "$RENDER_DIR/.chezmoiignore.tmpl"; then
    FAILED_FILES+=(".chezmoiignore.tmpl render missing .config/systemd/** gate on non-systemd host")
  fi
fi

# Configs written before gemini_api_key existed have no [data] key. chezmoi
# templates use missingkey=error, so a direct .gemini_api_key lookup fails apply.
cfg="$XDG_CONFIG_HOME/chezmoi/chezmoi.toml"
if [ -f "$cfg" ] && grep -q 'gemini_api_key' "$cfg"; then
  mv "$cfg" "$cfg.bak"
  grep -v 'gemini_api_key' "$cfg.bak" >"$cfg"
  nokey_ignore="$TH/ignore-nokey"
  nokey_ai="$TH/aicommits-nokey"
  set +e
  ( cd "$REPO" && DOTFILES_NONINTERACTIVE=1 GIT_USER_NAME=T GIT_USER_EMAIL=t@e \
      "$CHEZ" execute-template --source "$REPO" <"$REPO/.chezmoiignore.tmpl" >"$nokey_ignore" 2>"$nokey_ignore.err" )
  nokey_rc=$?
  ( cd "$REPO" && DOTFILES_NONINTERACTIVE=1 GIT_USER_NAME=T GIT_USER_EMAIL=t@e \
      "$CHEZ" execute-template --source "$REPO" <"$REPO/private_dot_aicommits.tmpl" >"$nokey_ai" 2>"$nokey_ai.err" )
  nokey_ai_rc=$?
  set -e
  mv "$cfg.bak" "$cfg"
  if [ "$nokey_rc" -ne 0 ] || ! grep -q '^\.aicommits$' "$nokey_ignore"; then
    FAILED_FILES+=(".chezmoiignore.tmpl missing gemini_api_key should ignore .aicommits ($(tr '\n' ' ' <"$nokey_ignore.err" 2>/dev/null))")
  fi
  if [ "$nokey_ai_rc" -ne 0 ] || grep -q 'OPENAI_API_KEY' "$nokey_ai"; then
    FAILED_FILES+=("private_dot_aicommits.tmpl missing gemini_api_key should render without a key ($(tr '\n' ' ' <"$nokey_ai.err" 2>/dev/null))")
  fi
fi

# Linux login-shell hook: read the passwd entry, honor the override, print the
# manual chsh command, and never write the shells file.
login_rendered="$RENDER_DIR/.chezmoiscripts/run_once_after_04-login-shell.sh.tmpl"
if [ ! -s "$login_rendered" ]; then
  FAILED_FILES+=("run_once_after_04-login-shell.sh.tmpl render missing/empty")
else
  if ! grep -q 'getent passwd' "$login_rendered"; then
    FAILED_FILES+=("login-shell hook does not read the login shell with getent passwd")
  fi
  if ! grep -q 'DOTFILES_LOGIN_SHELL' "$login_rendered"; then
    FAILED_FILES+=("login-shell hook missing DOTFILES_LOGIN_SHELL")
  fi
  if ! grep -Fq 'CHSH_HINT=' "$login_rendered" || ! grep -Fq 'command -v zsh' "$login_rendered"; then
    FAILED_FILES+=("login-shell hook missing the non-interactive chsh hint")
  fi
  if ! grep -q 'Switch your login shell to zsh?' "$login_rendered"; then
    FAILED_FILES+=("login-shell hook missing the TTY question")
  fi
  if grep -q 'sudo' "$login_rendered"; then
    FAILED_FILES+=("login-shell hook must not write with sudo")
  fi
fi

# optional nicety: shellcheck rendered hooks (error level only) when available
if command -v shellcheck >/dev/null 2>&1 && ls "$SHELL_DIR"/*.sh >/dev/null 2>&1; then
  set +e
  shellcheck -S error "$SHELL_DIR"/*.sh
  SCR=$?
  set -e
  if [ "$SCR" -ne 0 ]; then
    echo "note: rendered-hook shellcheck found errors (warn-only; see above)"
  fi
fi

if [ "${#FAILED_FILES[@]}" -eq 0 ]; then
  echo "Rendered ${#TMPLS[@]} templates (two passes each)."
  echo "Verdict: PASS"
  exit 0
fi

echo "Verdict: FAIL"
for f in "${FAILED_FILES[@]}"; do
  echo "  - $f"
done
exit 1
