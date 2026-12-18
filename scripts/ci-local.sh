#!/usr/bin/env bash
# Local CI verification suite for flea-omadesign (michaelmonetized/flea-omadesign).
# Headless, OOM-safe, fail-closed (zero GUI display, zero AUR, zero GitHub Actions).
#
# Recommended invocation (handles flock, RAM/swap guard, cgroup, logging):
#   ~/Projects/fleet-ci/run-ci.sh --no-pull ~/Projects/flea-omadesign
set -euo pipefail

unset CDPATH GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR \
  GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX \
  DISPLAY WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS \
  HYPRLAND_INSTANCE_SIGNATURE SWAYSOCK \
  FLEA_BIN FLEA_UI FLEA_SYSTEM_BIN FLEA_PACKAGE_UI OMA_PREVIEW_BIN

usage() {
  cat <<'USAGE'
Usage: scripts/ci-local.sh [options]

Run flea-omadesign's headless, OOM-safe, fail-closed local CI suite:
  1. Shell syntax checks (bash -n) on scripts/ and tests/ + JS syntax (node --check)
  2. Offline verification suite (tests/offline.sh)
  3. Fail-closed gitleaks secret scan (git history, staged, and uncommitted files)

Options:
  --strict        Fail if optional tests/offline.sh tools (xmllint, Qt6 qmllint,
                  cc + gio-2.0, dbus-run-session + python3 gi) are missing
  -h, --help      Show this help and exit

Environment overrides:
  FLEET_CI_REPO_DIR   Override target repository root (non-symlink)
  FLEET_CI_STRICT=1   Equivalent to --strict
USAGE
}

die() {
  printf 'ERROR [ci-local]: %s\n' "$*" >&2
  exit 1
}

die_usage() {
  printf 'ERROR [ci-local]: %s\n' "$*" >&2
  exit 2
}

warn() {
  printf 'WARN [ci-local]: %s\n' "$*" >&2
}

bootstrap_path() {
  local new_path="" entry
  local -a preferred=(
    "$HOME/.local/bin"
    "$HOME/.vite-plus/bin"
    "$HOME/.bun/bin"
    "$HOME/.cargo/bin"
    "$HOME/.local/share/pnpm"
    "$HOME/.local/share/mise/shims"
  )
  for entry in "${preferred[@]}"; do
    if [[ -d "$entry" ]]; then
      case ":${new_path}:" in
        *":$entry:"*) ;;
        *) new_path="${new_path:+$new_path:}$entry" ;;
      esac
    fi
  done
  local -a old_entries=()
  IFS=':' read -r -a old_entries <<< "${PATH:-}"
  for entry in "${old_entries[@]}"; do
    [[ -n "$entry" ]] || continue
    case ":${new_path}:" in
      *":$entry:"*) ;;
      *) new_path="${new_path:+$new_path:}$entry" ;;
    esac
  done
  export PATH="$new_path"
}

STRICT=0
if [[ "${FLEET_CI_STRICT:-0}" == "1" ]]; then
  STRICT=1
fi

while (( $# > 0 )); do
  case "$1" in
    --strict) STRICT=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die_usage "Unknown option: $1 (use --help for usage)" ;;
  esac
done

bootstrap_path

SCRIPT_SOURCE="${BASH_SOURCE[0]}"
[[ -f "$SCRIPT_SOURCE" && ! -L "$SCRIPT_SOURCE" ]] || die "Refusing missing or symlinked script path: $SCRIPT_SOURCE"
SCRIPT_DIR="$(cd -- "$(dirname -- "$SCRIPT_SOURCE")" && pwd -P)"

if [[ -n "${FLEET_CI_REPO_DIR:-}" ]]; then
  [[ -d "$FLEET_CI_REPO_DIR" && ! -L "$FLEET_CI_REPO_DIR" ]] \
    || die "FLEET_CI_REPO_DIR must be an existing non-symlink directory: $FLEET_CI_REPO_DIR"
  REPO_DIR="$(realpath -e -- "$FLEET_CI_REPO_DIR")"
else
  REPO_DIR="$(realpath -e -- "$SCRIPT_DIR/..")"
fi

cd -- "$REPO_DIR"

# Fail-fast required tools (gitleaks is always required, fail-closed)
for tool in bash node git jq flock gitleaks; do
  command -v "$tool" >/dev/null 2>&1 || die "Required tool not found on PATH: $tool"
done

# Disk-backed TMPDIR strictly inside canonical $HOME (avoid /tmp tmpfs) + unconditional CI_WORK cleanup
[[ -n "${HOME:-}" && -d "$HOME" ]] || die "HOME must be an existing directory"
CANON_HOME="$(realpath -e -- "$HOME")"

CI_TMPDIR=""
CI_WORK=""
CLEANUP_DONE=0
cleanup() {
  local rc=$?
  if (( CLEANUP_DONE == 1 )); then
    return "$rc"
  fi
  CLEANUP_DONE=1
  set +e
  if [[ -n "${CI_WORK:-}" && -d "$CI_WORK" ]]; then
    rm -rf -- "$CI_WORK"
  fi
  if [[ -n "${CI_TMPDIR:-}" && -d "$CI_TMPDIR" ]]; then
    rm -rf -- "$CI_TMPDIR"
  fi
  return "$rc"
}
on_signal() {
  local sig_rc="$1"
  trap - INT TERM HUP
  cleanup
  exit "$sig_rc"
}
trap cleanup EXIT
trap 'on_signal 130' INT
trap 'on_signal 143' TERM
trap 'on_signal 129' HUP

use_caller_tmp=0
if [[ -n "${TMPDIR:-}" && -d "$TMPDIR" && ! -L "$TMPDIR" ]]; then
  canon_tmp="$(realpath -e -- "$TMPDIR")"
  if [[ "$canon_tmp" == "$CANON_HOME/"* ]]; then
    export TMPDIR="$canon_tmp"
    use_caller_tmp=1
  fi
fi
if (( use_caller_tmp == 0 )); then
  [[ ! -L "$CANON_HOME/.cache" ]] || die "Refusing symlink cache directory: $CANON_HOME/.cache"
  mkdir -p "$CANON_HOME/.cache"
  old_umask="$(umask)"
  umask 077
  CI_TMPDIR="$(mktemp -d "$CANON_HOME/.cache/flea-omadesign-ci.XXXXXX")"
  umask "$old_umask"
  export TMPDIR="$CI_TMPDIR"
fi
export TMP="$TMPDIR"
export TEMP="$TMPDIR"

old_umask="$(umask)"
umask 077
CI_WORK="$(mktemp -d "$TMPDIR/flea-ci-work.XXXXXX")"
mkdir -p -m 700 -- "$CI_WORK/tmp" "$CI_WORK/wt-scan"
EMPTY_IGNORE="$CI_WORK/empty.gitleaksignore"
: > "$EMPTY_IGNORE"
umask "$old_umask"

# 5 GB RAM / zram-safe Node heap cap
if [[ "${NODE_OPTIONS:-}" != *"--max-old-space-size"* ]]; then
  export NODE_OPTIONS="${NODE_OPTIONS:+${NODE_OPTIONS} }--max-old-space-size=1024"
fi

# Report (or require under --strict) optional tools exercised by tests/offline.sh
check_optional_tool() {
  local label="$1" ok="$2"
  if (( ok == 0 )); then
    if (( STRICT == 1 )); then
      die "Missing optional tests/offline.sh dependency under --strict: $label"
    fi
    warn "Optional tests/offline.sh dependency unavailable (sub-check will be skipped): $label"
  fi
}

opt_xmllint=0; command -v xmllint >/dev/null 2>&1 && opt_xmllint=1
opt_qmllint=0; { [[ -x /usr/lib/qt6/bin/qmllint ]] || command -v qmllint6 >/dev/null 2>&1; } && opt_qmllint=1
opt_portal_cc=0; { command -v cc >/dev/null 2>&1 && command -v pkg-config >/dev/null 2>&1 && pkg-config --exists gio-2.0; } && opt_portal_cc=1
opt_dbus_gi=0; { command -v dbus-run-session >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 && python3 -B -c 'import gi; from gi.repository import Gio, GLib' 2>/dev/null; } && opt_dbus_gi=1

check_optional_tool "xmllint" "$opt_xmllint"
check_optional_tool "Qt6 qmllint" "$opt_qmllint"
check_optional_tool "cc + gio-2.0" "$opt_portal_cc"
check_optional_tool "dbus-run-session + python3 gi" "$opt_dbus_gi"

stages_run=0
run_stage() {
  local label="$1"
  shift
  local start_s="$SECONDS"
  printf '\n=== [ci-local] %s ===\n' "$label"
  "$@"
  local elapsed=$((SECONDS - start_s))
  stages_run=$((stages_run + 1))
  printf -- '--- [ci-local] %s OK (%ds) ---\n' "$label" "$elapsed"
}

printf '[ci-local] repo=%s node=%s gitleaks=%s strict=%d tmpdir=%s\n' \
  "$REPO_DIR" "$(node --version)" "$(gitleaks version 2>/dev/null || echo unknown)" "$STRICT" "$TMPDIR"

# Stage 1: Syntax checks on all scripts/ and tests/ shell & JS files
check_syntax() {
  [[ -d scripts && ! -L scripts ]] || die "scripts/ must be an existing non-symlink directory"
  [[ -d tests && ! -L tests ]] || die "tests/ must be an existing non-symlink directory"

  local -a sh_files=()
  local -a js_files=()
  local f first_line

  while IFS= read -r -d '' f; do
    [[ -f "$f" && ! -L "$f" ]] || continue
    case "$f" in
      *.sh)
        sh_files+=("$f")
        ;;
      *.mjs|*.js)
        js_files+=("$f")
        ;;
      *)
        first_line=""
        IFS= read -r first_line < "$f" || true
        if [[ "$first_line" == '#!'* ]] && [[ "$first_line" =~ (^|[[:space:]/])(ba)?sh([[:space:]]|$) ]]; then
          sh_files+=("$f")
        fi
        ;;
    esac
  done < <(find scripts tests -maxdepth 3 -type f -print0 | LC_ALL=C sort -z)

  (( ${#sh_files[@]} > 0 )) || die "No shell scripts found under scripts/ and tests/"
  (( ${#js_files[@]} > 0 )) || die "No .mjs/.js files found under scripts/ and tests/"

  for f in "${sh_files[@]}"; do
    printf 'bash -n -- %s\n' "$f"
    bash -n -- "$f"
  done
  for f in "${js_files[@]}"; do
    printf 'node --check -- %s\n' "$f"
    node --check -- "$f"
  done
}
run_stage "syntax checks (scripts/ and tests/)" check_syntax

# Stage 2: Offline verification suite (zero GUI display required)
run_offline_suite() {
  [[ -f tests/offline.sh && ! -L tests/offline.sh ]] || die "tests/offline.sh missing or symlink"
  bash -- tests/offline.sh
}
run_stage "tests/offline.sh" run_offline_suite

# Stage 3: Fail-closed gitleaks secret scan
check_no_gitleaks_overrides() {
  local p
  for p in .gitleaks.toml .gitleaksignore; do
    if [[ -e "$p" || -L "$p" ]]; then
      die "Refusing unexpected gitleaks override file in repository root: $p"
    fi
  done
  local nested
  nested="$(find . \( -path './.git' -o -path './.build' -o -path './artifacts' -o -path './target' \) -prune \
    -o \( -name '.gitleaks.toml' -o -name '.gitleaksignore' \) -print)"
  if [[ -n "$nested" ]]; then
    printf 'Unexpected gitleaks override file in repository:\n%s\n' "$nested" >&2
    return 1
  fi
  printf 'No gitleaks override files found.\n'
}
run_stage "gitleaks override check" check_no_gitleaks_overrides

copy_for_scan() {
  local rel="$1"
  [[ -f "$rel" && ! -L "$rel" ]] || return 1
  local canon
  canon="$(realpath -e -- "$rel")"
  [[ "$canon" == "$REPO_DIR/"* ]] || die "Refusing file resolving outside repo during secret scan: $rel -> $canon"
  local parent
  parent="$(dirname -- "$rel")"
  mkdir -p -- "$CI_WORK/wt-scan/$parent"
  cp -P -- "./$rel" "$CI_WORK/wt-scan/$rel"
  return 0
}

run_gitleaks_scan() {
  local in_git=0 git_top canon_top
  git_top="$(git rev-parse --show-toplevel 2>/dev/null || true)"
  if [[ -n "$git_top" && -d "$git_top" ]]; then
    canon_top="$(realpath -e -- "$git_top")"
    if [[ "$canon_top" == "$REPO_DIR" ]]; then
      in_git=1
    fi
  fi

  if (( in_git == 1 )); then
    if git rev-parse --verify HEAD >/dev/null 2>&1; then
      printf 'Scanning git history with gitleaks...\n'
      env -u GITLEAKS_CONFIG -u GITLEAKS_CONFIG_TOML TMPDIR="$CI_WORK/tmp" \
        gitleaks git --no-banner --redact --ignore-gitleaks-allow --gitleaks-ignore-path "$EMPTY_IGNORE"
    fi

    local staged_rc=0
    git diff --cached --quiet -- || staged_rc=$?
    if (( staged_rc == 1 )); then
      printf 'Scanning staged changes with gitleaks...\n'
      env -u GITLEAKS_CONFIG -u GITLEAKS_CONFIG_TOML TMPDIR="$CI_WORK/tmp" \
        gitleaks git --staged --no-banner --redact --ignore-gitleaks-allow --gitleaks-ignore-path "$EMPTY_IGNORE"
    elif (( staged_rc > 1 )); then
      die "git diff --cached --quiet failed with exit code $staged_rc"
    fi

    local -A seen=()
    local copied=0 rel
    while IFS= read -r -d '' rel; do
      [[ -n "$rel" && -z "${seen[$rel]:-}" ]] || continue
      seen["$rel"]=1
      if copy_for_scan "$rel"; then
        copied=$((copied + 1))
      fi
    done < <(
      git diff -z --name-only --diff-filter=ACMRT
      git ls-files -z --others --exclude-standard
    )

    if (( copied > 0 )); then
      printf 'Scanning %d unstaged/untracked working-tree file(s) with gitleaks dir...\n' "$copied"
      env -u GITLEAKS_CONFIG -u GITLEAKS_CONFIG_TOML TMPDIR="$CI_WORK/tmp" \
        gitleaks dir --max-archive-depth 2 --no-banner --redact \
        --ignore-gitleaks-allow --gitleaks-ignore-path "$EMPTY_IGNORE" \
        -- "$CI_WORK/wt-scan"
    fi
  else
    local copied=0 rel
    while IFS= read -r -d '' rel; do
      rel="${rel#./}"
      [[ -n "$rel" ]] || continue
      if copy_for_scan "$rel"; then
        copied=$((copied + 1))
      fi
    done < <(find . \( -path './.git' -o -path './.build' -o -path './artifacts' -o -path './target' \) -prune -o -type f -print0)
    (( copied > 0 )) || die "No files found to scan in non-git directory $REPO_DIR"
    printf 'Scanning %d non-git file(s) with gitleaks dir...\n' "$copied"
    env -u GITLEAKS_CONFIG -u GITLEAKS_CONFIG_TOML TMPDIR="$CI_WORK/tmp" \
      gitleaks dir --max-archive-depth 2 --no-banner --redact \
      --ignore-gitleaks-allow --gitleaks-ignore-path "$EMPTY_IGNORE" \
      -- "$CI_WORK/wt-scan"
  fi
}
run_stage "gitleaks secret scan" run_gitleaks_scan

printf '\n[ci-local] ALL STAGES PASSED (%d stages)\n' "$stages_run"
