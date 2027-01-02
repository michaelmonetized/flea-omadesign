#!/usr/bin/env bash
# Local CI verification suite for flea-omadesign (michaelmonetized/flea-omadesign).
# Headless, OOM-safe, R2 fail-closed (zero GUI display, zero AUR, zero GitHub Actions).
#
# Recommended invocation (handles flock, RAM/swap guard, cgroup, logging):
#   ~/Projects/fleet-ci/run-ci.sh --no-pull ~/Projects/flea-omadesign
# Scrub any inherited exported shell functions (BASH_FUNC_*) and hostile shell
# options BEFORE enabling strict mode or invoking builtins/binaries so callers
# cannot shadow set, unset, builtin, command, compgen, read, true, :, shopt,
# export, exec, break, env, find, bash, git, python3, node, jq, flock, rustfmt,
# or gitleaks — even under simultaneous shadowing, TMOUT, hostile
# SHELLOPTS/BASHOPTS, or POSIXLY_CORRECT smuggling.
POSIXLY_CORRECT=1
unset -f -- unset builtin command compgen read set true : shopt export exec break 2>/dev/null || :
set +o posix +o errexit +o nounset +o pipefail +o allexport +o noclobber +o noglob +o keyword +o xtrace +o verbose +o monitor +o errtrace +o functrace +o physical +o histexpand
builtin export -n -- SHELLOPTS BASHOPTS 2>/dev/null || builtin true
builtin unset -v -- POSIXLY_CORRECT TMOUT BASH_COMPAT PS4 GLOBIGNORE FUNCNEST EXECIGNORE _fleet_ci_fd0 _fleet_ci_fd1 _fleet_ci_fd2 _fleet_ci_fd2_closed _fleet_ci_fn _fleet_ci_env _fleet_ci_env_bin
builtin shopt -u inherit_errexit nocasematch nocaseglob nullglob failglob dotglob extglob globstar localvar_inherit localvar_unset lastpipe xpg_echo expand_aliases execfail extdebug cdable_vars assoc_expand_once array_expand_once varredir_close bash_source_fullpath compat31 compat32 compat40 compat41 compat42 compat43 compat44 2>/dev/null || builtin true
# Track whether FD 2 started closed (or Bash 5.3 opened the script file O_RDONLY
# onto a closed FD 2) so BASH_XTRACEFD restore and procsub teardown never leave
# an O_RDONLY script or pipe descriptor attached to FD 2.
_fleet_ci_fd2_closed=0
if ! { builtin true 9>&2; }; then
  _fleet_ci_fd2_closed=1
elif [[ -r /proc/self/fdinfo/2 ]]; then
  while IFS=$' \t' builtin read -r _fleet_ci_fn _fleet_ci_env _fleet_ci_env_bin; do
    if [[ "$_fleet_ci_fn" == "flags:" ]]; then
      case "$_fleet_ci_env" in
        ''|*[!0-7]*) ;;
        *) if (( (8#"$_fleet_ci_env" & 3) == 0 )); then _fleet_ci_fd2_closed=1; fi ;;
      esac
      builtin break
    fi
  done < /proc/self/fdinfo/2
  builtin unset -v -- _fleet_ci_fn _fleet_ci_env _fleet_ci_env_bin
fi
# Bash 5.3 closes the descriptor named by BASH_XTRACEFD when unset; preserve
# any open standard FDs (0/1/2) via plain `exec` (never `builtin exec`, which
# does not persist {var} redirections) and leave closed FDs closed.
if [[ -n "${BASH_XTRACEFD+x}" ]]; then
  _fleet_ci_fd0="" _fleet_ci_fd1="" _fleet_ci_fd2=""
  if { builtin true 9<&0; } 2>/dev/null; then exec {_fleet_ci_fd0}<&0; fi
  if { builtin true 9>&1; } 2>/dev/null; then exec {_fleet_ci_fd1}>&1; fi
  if (( _fleet_ci_fd2_closed == 0 )) && { builtin true 9>&2; }; then exec {_fleet_ci_fd2}>&2; fi
  builtin unset -v -- BASH_XTRACEFD
  if [[ -n "$_fleet_ci_fd0" ]]; then exec 0<&"$_fleet_ci_fd0" {_fleet_ci_fd0}<&-; fi
  if [[ -n "$_fleet_ci_fd1" ]]; then exec 1>&"$_fleet_ci_fd1" {_fleet_ci_fd1}>&-; fi
  if [[ -n "$_fleet_ci_fd2" ]]; then exec 2>&"$_fleet_ci_fd2" {_fleet_ci_fd2}>&-; fi
  builtin unset -v -- _fleet_ci_fd0 _fleet_ci_fd1 _fleet_ci_fd2
fi
while IFS= builtin read -r _fleet_ci_fn; do
  if [[ -n "$_fleet_ci_fn" ]]; then
    builtin unset -f -- "$_fleet_ci_fn"
  fi
done < <(builtin compgen -A function || builtin true)
builtin wait "$!" 2>/dev/null || builtin true
builtin unset -v -- _fleet_ci_fn
builtin export -n -- IFS 2>/dev/null || builtin true
IFS=$' \t\n'
builtin set -euo pipefail
_fleet_ci_env_bin=""
if [[ -f /usr/bin/env && -x /usr/bin/env ]]; then
  _fleet_ci_env_bin="/usr/bin/env"
elif [[ -f /bin/env && -x /bin/env ]]; then
  _fleet_ci_env_bin="/bin/env"
else
  _fleet_ci_env_bin="$(builtin type -P -- env 2>/dev/null || builtin true)"
  if [[ -z "$_fleet_ci_env_bin" || "$_fleet_ci_env_bin" != /* || ! -f "$_fleet_ci_env_bin" || ! -x "$_fleet_ci_env_bin" ]]; then
    builtin printf 'ERROR [ci-local]: required env binary not found for residual BASH_FUNC_* check\n' >&2 || builtin true
    builtin exit 1
  fi
fi
while IFS= builtin read -r -d '' _fleet_ci_env || [[ -n "$_fleet_ci_env" ]]; do
  if [[ "${_fleet_ci_env%%=*}" == BASH_FUNC_* ]]; then
    builtin printf 'ERROR [ci-local]: refusing residual BASH_FUNC_* environment variable: %s\n' "${_fleet_ci_env%%=*}" >&2 || builtin true
    builtin exit 1
  fi
done < <("$_fleet_ci_env_bin" -0)
builtin wait "$!"
if (( _fleet_ci_fd2_closed == 1 )); then
  exec 2>&-
fi
builtin unset -v -- _fleet_ci_env _fleet_ci_env_bin _fleet_ci_fn _fleet_ci_fd2_closed

builtin unset -v -- CDPATH BASH_ENV ENV GLOBIGNORE FUNCNEST EXECIGNORE BASH_COMPAT \
  TAR_OPTIONS UNZIP UNZIPOPT GZIP BZIP BZIP2 XZ_OPT XZ_DEFAULTS \
  SHELLCHECK_OPTS \
  DISPLAY WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS \
  HYPRLAND_INSTANCE_SIGNATURE SWAYSOCK \
  XDG_CURRENT_DESKTOP XDG_SESSION_TYPE DESKTOP_SESSION \
  TEST_BUS_EXIT TEST_HYPR_FAIL_EVAL TEST_FT_DIR TEST_SB PORTAL_TIMEOUT_SECONDS \
  TMP TEMP CI_TMPDIR CI_WORK BASE_TMPDIR CLEANUP_DONE EMPTY_IGNORE EMPTY_RUSTFMT \
  SCRIPT_SOURCE INVOKED_SCRIPT SCRIPT_FILE INVOKED_FILE SCRIPT_PARENT INVOKED_PARENT \
  SCRIPT_DIR INVOKED_DIR SCRIPT_REPO_PARENT SCRIPT_REPO_DIR CANON_HOME REPO_DIR \
  READLINK_BIN PYTHON3_BIN ENV_BIN FIND_BIN MKTEMP_BIN DIRNAME_BIN SORT_BIN \
  BASH_BIN NODE_BIN GIT_BIN JQ_BIN FLOCK_BIN GITLEAKS_BIN \
  RUSTFMT_BIN XMLLINT_BIN QMLLINT_BIN CC_BIN PKG_CONFIG_BIN DBUS_RUN_SESSION_BIN \
  _mk_dir _mk_rc _mk_canon _py_rc \
  _fleet_ci_fd0 _fleet_ci_fd1 _fleet_ci_fd2 _fleet_ci_fd2_closed \
  _fleet_ci_fn _fleet_ci_env _fleet_ci_env_bin
for _ci_var in \
  "${!GIT_@}" \
  "${!GITLEAKS_@}" \
  "${!PYTHON@}" \
  "${!NODE_@}" \
  "${!BUN_@}" \
  "${!NPM_@}" \
  "${!npm_@}" \
  "${!FLEA_@}" \
  "${!OMA_@}"; do
  builtin unset -v -- "$_ci_var"
done
builtin unset -v -- _ci_var

export PYTHONDONTWRITEBYTECODE=1

usage() {
  cat <<'USAGE'
Usage: scripts/ci-local.sh [options]

Run flea-omadesign's headless, OOM-safe, R2 fail-closed local CI suite:
  1. Repo symlink hygiene (scripts/, tests/, ui/, renderer/, packaging/, docs/ + git index)
  2. Gitleaks override preflight (refuse .gitleaks.toml / .gitleaksignore)
  3. Shell syntax checks (bash -n) on scripts/ and tests/ + JS syntax (node --check)
  4. Rust formatting check (rustfmt --edition 2024 --check on renderer/)
  5. Offline verification suite (tests/offline.sh)
  6. Post-test symlink hygiene & gitleaks override check
  7. Fail-closed gitleaks secret scan (git HEAD, staged, and O_NOFOLLOW-staged working tree)

Options:
  --strict        Fail if optional CI tools (rustfmt, xmllint, Qt6 qmllint,
                  cc + gio-2.0, dbus-run-session + python3 gi) are missing
  -h, --help      Show this help and exit

Environment overrides:
  FLEET_CI_REPO_DIR   Override target repository root (non-symlink)
  FLEET_CI_STRICT=1   Equivalent to --strict (0|1)

Note: gitleaks secret scanning is always fail-closed (FLEET_CI_SKIP_GITLEAKS=1 is refused).
USAGE
}

die() {
  printf 'ERROR [ci-local]: %s\n' "$*" >&2 || true
  exit 1
}

die_usage() {
  printf 'ERROR [ci-local]: %s\n' "$*" >&2 || true
  exit 2
}

warn() {
  printf 'WARN [ci-local]: %s\n' "$*" >&2 || true
}

parse_bool_env() {
  local name="$1" raw="${2:-}" out_var="$3"
  case "$raw" in
    ""|0) printf -v "$out_var" '%s' "0" ;;
    1) printf -v "$out_var" '%s' "1" ;;
    *) die "$name must be 0 or 1 (got '$raw')" ;;
  esac
}

normalize_safe_home() {
  local out_var="$1" h="${HOME:-}"
  while [[ "$h" == *"//"* ]]; do
    h="${h//\/\//\/}"
  done
  while [[ "$h" != "/" && "$h" == */ ]]; do
    h="${h%/}"
  done
  if [[ -n "$h" \
    && "$h" == /* \
    && "$h" != "/" \
    && "$h" != *:* \
    && "$h" != *$'\n'* \
    && "$h" != *$'\r'* \
    && "${h}/" != *"/./"* \
    && "${h}/" != *"/../"* \
    && ! -L "$h" \
    && -d "$h" ]]; then
    printf -v "$out_var" '%s' "$h"
    return 0
  fi
  return 1
}

bootstrap_path() {
  local new_path="" entry entry_norm rest home_clean=""
  local caller_valid=0
  local -a preferred=()
  local -a deferred_shims=()
  local -a home_deferred_shims=()
  if normalize_safe_home home_clean; then
    preferred=(
      "$home_clean/.local/bin"
      "$home_clean/.bun/bin"
      "$home_clean/.cargo/bin"
      "$home_clean/.local/share/pnpm"
    )
    for entry in \
      "$home_clean/.vite-plus/bin" \
      "$home_clean/.local/share/mise/shims" \
      "$home_clean/.asdf/shims"; do
      if [[ -d "$entry" ]]; then
        home_deferred_shims+=("$entry")
      fi
    done
  fi
  for entry in "${preferred[@]+"${preferred[@]}"}"; do
    if [[ -d "$entry" ]]; then
      case ":${new_path}:" in
        *":$entry:"*) ;;
        *) new_path="${new_path:+$new_path:}$entry" ;;
      esac
    fi
  done
  rest="${PATH:-}"
  if [[ -n "$rest" ]]; then
    rest="${rest}:"
    while [[ -n "$rest" ]]; do
      entry="${rest%%:*}"
      rest="${rest#*:}"
      # Drop empty, relative/CWD, CR/LF, root, or '/.'/'/..' entries so tools
      # never resolve from CWD or tainted PATH segments.
      [[ -n "$entry" && "$entry" == /* && "$entry" != *$'\n'* && "$entry" != *$'\r'* ]] || continue
      entry_norm="$entry"
      while [[ "$entry_norm" == *"//"* ]]; do
        entry_norm="${entry_norm//\/\//\/}"
      done
      while [[ "$entry_norm" != "/" && "$entry_norm" == */ ]]; do
        entry_norm="${entry_norm%/}"
      done
      [[ "$entry_norm" != "/" \
        && "${entry_norm}/" != *"/./"* \
        && "${entry_norm}/" != *"/../"* ]] || continue
      caller_valid=1
      case "$entry_norm" in
        */mise/shims|*/.asdf/shims|*/asdf/shims|*/.vite-plus/bin)
          deferred_shims+=("$entry_norm")
          continue
          ;;
      esac
      case ":${new_path}:" in
        *":$entry_norm:"*) ;;
        *) new_path="${new_path:+$new_path:}$entry_norm" ;;
      esac
    done
  fi
  # Only fall back to /usr/bin:/bin when caller supplied zero valid absolute PATH
  # entries, preserving explicit allowlist PATHs while preventing PATH="" (CWD)
  # or missing core tools (e.g. cat in --help). Append before deferred shims.
  if (( caller_valid == 0 )); then
    for entry in /usr/bin /bin; do
      case ":${new_path}:" in
        *":$entry:"*) ;;
        *) new_path="${new_path:+$new_path:}$entry" ;;
      esac
    done
  fi
  for entry in "${deferred_shims[@]+"${deferred_shims[@]}"}" "${home_deferred_shims[@]+"${home_deferred_shims[@]}"}"; do
    case ":${new_path}:" in
      *":$entry:"*) ;;
      *) new_path="${new_path:+$new_path:}$entry" ;;
    esac
  done
  export PATH="$new_path"
}

# Resolve an executable regular file (or symlink to one) on PATH using pure Bash.
# Rejects relative paths, CR/LF, root, '.'/'..' segments, non-executable files,
# directories, and FIFOs (without opening/hanging on FIFOs), skipping invalid
# leading entries to locate a valid executable later on PATH.
resolve_exec() {
  local name="$1" rest="${PATH:-}" d d_norm cand
  [[ -n "$name" && "$name" != */* && -n "$rest" ]] || return 1
  rest="${rest}:"
  while [[ -n "$rest" ]]; do
    d="${rest%%:*}"
    rest="${rest#*:}"
    [[ -n "$d" && "$d" == /* && "$d" != *$'\n'* && "$d" != *$'\r'* ]] || continue
    d_norm="$d"
    while [[ "$d_norm" == *"//"* ]]; do
      d_norm="${d_norm//\/\//\/}"
    done
    while [[ "$d_norm" != "/" && "$d_norm" == */ ]]; do
      d_norm="${d_norm%/}"
    done
    [[ "$d_norm" != "/" \
      && "${d_norm}/" != *"/./"* \
      && "${d_norm}/" != *"/../"* ]] || continue
    cand="$d_norm/$name"
    if [[ -f "$cand" && -x "$cand" ]]; then
      printf '%s' "$cand"
      return 0
    fi
  done
  return 1
}

READLINK_BIN=""
_init_readlink_bin() {
  READLINK_BIN=""
  if [[ -f /usr/bin/readlink && -x /usr/bin/readlink ]]; then
    READLINK_BIN="/usr/bin/readlink"
    return 0
  elif [[ -f /bin/readlink && -x /bin/readlink ]]; then
    READLINK_BIN="/bin/readlink"
    return 0
  fi
  local rest="${PATH:-}" d d_norm cand
  [[ -n "$rest" ]] || return 0
  rest="${rest}:"
  while [[ -n "$rest" ]]; do
    d="${rest%%:*}"
    rest="${rest#*:}"
    [[ -n "$d" && "$d" == /* && "$d" != *$'\n'* && "$d" != *$'\r'* ]] || continue
    d_norm="$d"
    while [[ "$d_norm" == *"//"* ]]; do
      d_norm="${d_norm//\/\//\/}"
    done
    while [[ "$d_norm" != "/" && "$d_norm" == */ ]]; do
      d_norm="${d_norm%/}"
    done
    [[ "$d_norm" != "/" \
      && "${d_norm}/" != *"/./"* \
      && "${d_norm}/" != *"/../"* ]] || continue
    case "$d_norm" in
      */mise/shims|*/.asdf/shims|*/asdf/shims|*/.vite-plus/bin) continue ;;
    esac
    cand="$d_norm/readlink"
    if [[ -f "$cand" && -x "$cand" && ! -L "$cand" ]]; then
      READLINK_BIN="$cand"
      return 0
    fi
  done
  return 0
}

is_valid_nonshim_bin() {
  local p="$1" p_norm="" resolved=""
  [[ -n "$p" && "$p" == /* && "$p" != *$'\n'* && "$p" != *$'\r'* && -f "$p" && -x "$p" ]] || return 1
  p_norm="$p"
  while [[ "$p_norm" == *"//"* ]]; do
    p_norm="${p_norm//\/\//\/}"
  done
  [[ "${p_norm}/" != *"/./"* && "${p_norm}/" != *"/../"* ]] || return 1
  case "$p_norm" in
    */mise/shims/*|*/.asdf/shims/*|*/asdf/shims/*|*/.vite-plus/bin/*) return 1 ;;
  esac
  if [[ -n "$READLINK_BIN" ]]; then
    resolved="$("$READLINK_BIN" -f -- "$p" 2>/dev/null || true)"
    [[ -n "$resolved" && "$resolved" == /* && "$resolved" != *$'\n'* && "$resolved" != *$'\r'* && -f "$resolved" && -x "$resolved" ]] || return 1
    case "$resolved" in
      */mise/shims/*|*/.asdf/shims/*|*/asdf/shims/*|*/.vite-plus/bin/*) return 1 ;;
    esac
    case "${resolved##*/}" in
      mise|asdf|vp) return 1 ;;
    esac
  else
    [[ ! -L "$p" ]] || return 1
  fi
  return 0
}

resolve_nonshim() {
  local name="$1" rest="${PATH:-}" d d_norm cand
  [[ -n "$name" && "$name" != */* && -n "$rest" ]] || return 1
  rest="${rest}:"
  while [[ -n "$rest" ]]; do
    d="${rest%%:*}"
    rest="${rest#*:}"
    [[ -n "$d" && "$d" == /* && "$d" != *$'\n'* && "$d" != *$'\r'* ]] || continue
    d_norm="$d"
    while [[ "$d_norm" == *"//"* ]]; do
      d_norm="${d_norm//\/\//\/}"
    done
    while [[ "$d_norm" != "/" && "$d_norm" == */ ]]; do
      d_norm="${d_norm%/}"
    done
    [[ "$d_norm" != "/" \
      && "${d_norm}/" != *"/./"* \
      && "${d_norm}/" != *"/../"* ]] || continue
    case "$d_norm" in
      */mise/shims|*/.asdf/shims|*/asdf/shims|*/.vite-plus/bin) continue ;;
    esac
    cand="$d_norm/$name"
    if is_valid_nonshim_bin "$cand"; then
      printf '%s' "$cand"
      return 0
    fi
  done
  return 1
}

resolve_python3() {
  PYTHON3_BIN="$(resolve_nonshim python3)" \
    || die "Required non-shim tool not found on PATH: python3"
}

resolve_gitleaks() {
  resolve_nonshim gitleaks
}

# Sanitize PATH (drop relative/CWD/CR/LF entries, defer shims, guard colon/CR/LF/
# dot/'//'/symlink HOME) before invoking any external binary such as cat (in usage).
bootstrap_path

# Parse CLI args before validating ambient env vars so --help always exits 0.
CLI_STRICT=0
while (( $# > 0 )); do
  case "$1" in
    --strict) CLI_STRICT=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die_usage "Unknown option: $1 (use --help for usage)" ;;
  esac
done

env_strict=0
env_skip_gitleaks=0
parse_bool_env "FLEET_CI_STRICT" "${FLEET_CI_STRICT:-}" env_strict
parse_bool_env "FLEET_CI_SKIP_GITLEAKS" "${FLEET_CI_SKIP_GITLEAKS:-}" env_skip_gitleaks

if (( env_skip_gitleaks == 1 )); then
  die "Refusing FLEET_CI_SKIP_GITLEAKS=1 (gitleaks secret scanning is always fail-closed)"
fi

STRICT=0
if (( CLI_STRICT == 1 || env_strict == 1 )); then
  STRICT=1
fi

# Unified cleanup traps initialized before creating any temporary directories.
CI_TMPDIR=""
CI_WORK=""
BASE_TMPDIR=""
CLEANUP_DONE=0
FIND_BIN=""
safe_rm_dir() {
  local d="$1"
  if [[ -n "$d" && "$d" == /* && "$d" != "/" && ! -L "$d" && -d "$d" ]]; then
    "${FIND_BIN:-/usr/bin/find}" "$d" -type d ! -perm -u+rwx -exec chmod u+rwx -- {} + 2>/dev/null || true
    rm -rf -- "$d"
  fi
}
cleanup() {
  local rc=$?
  trap '' INT TERM HUP
  set +e
  if (( CLEANUP_DONE == 1 )); then
    return "$rc"
  fi
  CLEANUP_DONE=1
  safe_rm_dir "${CI_WORK:-}"
  safe_rm_dir "${CI_TMPDIR:-}"
  return "$rc"
}
on_signal() {
  local sig_rc="$1"
  trap '' INT TERM HUP
  set +e
  cleanup
  exit "$sig_rc"
}
trap cleanup EXIT
trap 'on_signal 130' INT
trap 'on_signal 143' TERM
trap 'on_signal 129' HUP

# Fail-fast required non-shim tools (python3 for atomic path/staging helpers;
# gitleaks is always fail-closed; rejects non-exec, dir, FIFO, and mise/asdf/vp shims).
PYTHON3_BIN=""
ENV_BIN=""
MKTEMP_BIN=""
DIRNAME_BIN=""
SORT_BIN=""
BASH_BIN=""
NODE_BIN=""
GIT_BIN=""
JQ_BIN=""
FLOCK_BIN=""
GITLEAKS_BIN=""
RUSTFMT_BIN=""
XMLLINT_BIN=""
QMLLINT_BIN=""
CC_BIN=""
PKG_CONFIG_BIN=""
DBUS_RUN_SESSION_BIN=""

_init_readlink_bin
resolve_python3

if [[ -f /usr/bin/env && -x /usr/bin/env ]]; then
  ENV_BIN="/usr/bin/env"
elif [[ -f /bin/env && -x /bin/env ]]; then
  ENV_BIN="/bin/env"
elif ENV_BIN="$(resolve_nonshim env)"; then
  :
else
  die "Required tool not found on PATH: env"
fi

FIND_BIN="$(resolve_nonshim find)" || die "Required tool not found on PATH: find"
MKTEMP_BIN="$(resolve_nonshim mktemp)" || die "Required tool not found on PATH: mktemp"
DIRNAME_BIN="$(resolve_nonshim dirname)" || die "Required tool not found on PATH: dirname"
SORT_BIN="$(resolve_nonshim sort)" || die "Required tool not found on PATH: sort"
BASH_BIN="$(resolve_nonshim bash)" || die "Required tool not found on PATH: bash"
NODE_BIN="$(resolve_nonshim node)" || die "Required tool not found on PATH: node"
GIT_BIN="$(resolve_nonshim git)" || die "Required tool not found on PATH: git"
[[ -n "$GIT_BIN" && "$GIT_BIN" == /*/* ]] || die "Invalid GIT_BIN path: $GIT_BIN"
JQ_BIN="$(resolve_nonshim jq)" || die "Required tool not found on PATH: jq"
FLOCK_BIN="$(resolve_nonshim flock)" || die "Required tool not found on PATH: flock"
GITLEAKS_BIN="$(resolve_gitleaks)" || die "Required tool not found on PATH: gitleaks"

# Validate paths via Python (zero realpath/cp PATH dependency, trailing-slash,
# lstat('/sym/.'), '..' symlink-traversal, and CPython 120 direct-FD-2 safe).
# mode=absdir: require absolute, non-'/', no '.'/'..', non-symlink existing dir, canonical != '/'.
# mode=tmpdir: require absolute, non-'/', no '.'/'..', zero symlink components anywhere, writable existing dir.
# mode=dir:    require non-empty, non-'/', no '.'/'..' symlink bypass, target non-symlink existing dir, canonical != '/'.
validate_dir_py() {
  local mode="$1" raw="$2" label="$3"
  "$PYTHON3_BIN" -I -B - "$mode" "$raw" "$label" <<'PY'
import os
import stat
import sys
import warnings


def err_write(msg):
    try:
        view = memoryview(msg.encode("utf-8", "replace"))
        while view:
            n = os.write(2, view)
            if n <= 0:
                break
            view = view[n:]
    except OSError:
        pass


_orig_showwarning = warnings.showwarning


def _showwarning(message, category, filename, lineno, file=None, line=None):
    if file is None:
        err_write(warnings.formatwarning(message, category, filename, lineno, line))
    else:
        _orig_showwarning(message, category, filename, lineno, file=file, line=line)


warnings.showwarning = _showwarning


def fail(msg):
    err_write(f"ERROR [ci-local]: {msg}\n")
    sys.exit(1)


mode, raw, label = sys.argv[1], sys.argv[2], sys.argv[3]
if not raw:
    fail(f"{label} is empty")
if "\n" in raw or "\r" in raw:
    fail(f"refusing newline in {label}")

trimmed = raw.rstrip("/") or "/"
if trimmed == "/":
    fail(f"refusing root directory as {label}")

if mode == "tmpdir":
    if not os.path.isabs(trimmed):
        fail(f"{label} must be an absolute path: {raw}")
    parts = [p for p in trimmed.split("/") if p]
    if "." in parts:
        fail(f"refusing '.' component in {label}: {raw}")
    if ".." in parts:
        fail(f"refusing '..' component in {label}: {raw}")
    cur = ""
    st = None
    for part in parts:
        cur = f"{cur}/{part}"
        try:
            st = os.lstat(cur)
        except OSError as exc:
            fail(f"{label} path inaccessible ({cur}): {exc}")
        if stat.S_ISLNK(st.st_mode):
            fail(f"refusing symlinked {label} or symlink component: {raw} ({cur})")
    if st is None or not stat.S_ISDIR(st.st_mode):
        fail(f"{label} is not a directory: {raw}")
    try:
        canon = os.path.realpath(trimmed, strict=True)
    except OSError as exc:
        fail(f"failed to canonicalize {label}: {raw} ({exc})")
    norm = os.path.normpath(trimmed)
    if "\n" in canon or "\r" in canon:
        fail(f"refusing newline in canonical {label}")
    if canon != norm or canon == "/":
        fail(f"refusing {label} resolving through symlink or root: {raw} -> {canon}")
    if not os.access(canon, os.R_OK | os.W_OK | os.X_OK):
        fail(f"{label} is not readable/writable/searchable: {raw}")
    sys.stdout.write(canon)
elif mode in ("absdir", "dir"):
    parts = [p for p in trimmed.split("/") if p]
    if mode == "absdir":
        if not os.path.isabs(trimmed):
            fail(f"{label} must be an absolute path: {raw}")
        if "." in parts:
            fail(f"refusing '.' component in {label}: {raw}")
        if ".." in parts:
            fail(f"refusing '..' component in {label}: {raw}")
    else:
        if os.path.isabs(trimmed):
            if "." in parts:
                fail(f"refusing '.' component in {label}: {raw}")
            if ".." in parts:
                fail(f"refusing '..' component in {label}: {raw}")
        elif trimmed != ".":
            check_parts = parts[1:] if parts and parts[0] == "." else parts
            if "." in check_parts:
                fail(f"refusing '.' component in {label}: {raw}")
            seen_non_dotdot = False
            for part in check_parts:
                if part == "..":
                    if seen_non_dotdot:
                        fail(f"refusing '..' component in {label}: {raw}")
                else:
                    seen_non_dotdot = True
    try:
        st = os.lstat(trimmed)
    except OSError as exc:
        fail(f"{label} does not exist: {raw} ({exc})")
    if stat.S_ISLNK(st.st_mode):
        fail(f"refusing symlink {label}: {raw}")
    if not stat.S_ISDIR(st.st_mode):
        fail(f"{label} is not a directory: {raw}")
    try:
        canon = os.path.realpath(trimmed, strict=True)
    except OSError as exc:
        fail(f"failed to canonicalize {label}: {raw} ({exc})")
    if "\n" in canon or "\r" in canon or canon == "/":
        fail(f"refusing invalid canonical {label}")
    sys.stdout.write(canon)
else:
    fail(f"unknown validation mode: {mode}")
PY
}

validate_regular_file_py() {
  local raw="$1" label="$2"
  "$PYTHON3_BIN" -I -B - "$raw" "$label" <<'PY'
import os
import stat
import sys
import warnings


def err_write(msg):
    try:
        view = memoryview(msg.encode("utf-8", "replace"))
        while view:
            n = os.write(2, view)
            if n <= 0:
                break
            view = view[n:]
    except OSError:
        pass


_orig_showwarning = warnings.showwarning


def _showwarning(message, category, filename, lineno, file=None, line=None):
    if file is None:
        err_write(warnings.formatwarning(message, category, filename, lineno, line))
    else:
        _orig_showwarning(message, category, filename, lineno, file=file, line=line)


warnings.showwarning = _showwarning


raw, label = sys.argv[1], sys.argv[2]


def fail(msg):
    err_write(f"ERROR [ci-local]: {msg}\n")
    sys.exit(1)


if not raw:
    fail(f"{label} is empty")
if "\n" in raw or "\r" in raw:
    fail(f"refusing newline in {label}")
if raw.endswith("/"):
    fail(f"{label} must be an existing regular non-symlink file: {raw}")

parent = os.path.dirname(raw) or "."
base = os.path.basename(raw)
if base in ("", ".", ".."):
    fail(f"refusing unsafe filename in {label}: {raw}")

p_trimmed = parent.rstrip("/") or "/"
if p_trimmed != "/":
    p_parts = [p for p in p_trimmed.split("/") if p]
    if os.path.isabs(p_trimmed):
        if "." in p_parts:
            fail(f"refusing '.' component in {label} parent directory: {raw}")
        if ".." in p_parts:
            fail(f"refusing '..' component in {label} parent directory: {raw}")
    elif p_trimmed != ".":
        check_parts = p_parts[1:] if p_parts and p_parts[0] == "." else p_parts
        if "." in check_parts:
            fail(f"refusing '.' component in {label} parent directory: {raw}")
        seen_non_dotdot = False
        for part in check_parts:
            if part == "..":
                if seen_non_dotdot:
                    fail(f"refusing '..' component in {label} parent directory: {raw}")
            else:
                seen_non_dotdot = True
    try:
        pst = os.lstat(p_trimmed)
    except OSError as exc:
        fail(f"{label} parent directory inaccessible: {raw} ({exc})")
    if stat.S_ISLNK(pst.st_mode):
        fail(f"refusing symlink parent directory for {label}: {raw}")
    if not stat.S_ISDIR(pst.st_mode):
        fail(f"{label} parent is not a directory: {raw}")

try:
    st = os.lstat(raw)
except OSError as exc:
    fail(f"{label} must be an existing regular non-symlink file: {raw} ({exc})")
if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
    fail(f"{label} must be an existing regular non-symlink file: {raw}")

try:
    canon = os.path.realpath(raw, strict=True)
except OSError as exc:
    fail(f"failed to canonicalize {label}: {raw} ({exc})")
if "\n" in canon or "\r" in canon:
    fail(f"refusing newline in canonical {label}")
sys.stdout.write(canon)
PY
}

# Resolve canonical HOME, script path, and REPO_DIR before evaluating TMPDIR or cd.
_py_rc=0
CANON_HOME="$(validate_dir_py absdir "${HOME:-}" "HOME")" || _py_rc=$?
(( _py_rc == 0 )) || exit "$_py_rc"

SCRIPT_SOURCE="${BASH_SOURCE[0]:-}"
[[ -n "$SCRIPT_SOURCE" \
  && "$SCRIPT_SOURCE" != *$'\n'* \
  && "$SCRIPT_SOURCE" != *$'\r'* \
  && "$SCRIPT_SOURCE" != */ \
  && -f "$SCRIPT_SOURCE" \
  && ! -L "$SCRIPT_SOURCE" ]] || die "Refusing missing or symlinked script path: $SCRIPT_SOURCE"
_py_rc=0
SCRIPT_FILE="$(validate_regular_file_py "$SCRIPT_SOURCE" "script path")" || _py_rc=$?
(( _py_rc == 0 )) || exit "$_py_rc"
SCRIPT_PARENT="$("$DIRNAME_BIN" -- "$SCRIPT_SOURCE")"
_py_rc=0
SCRIPT_DIR="$(validate_dir_py dir "$SCRIPT_PARENT" "script directory")" || _py_rc=$?
(( _py_rc == 0 )) || exit "$_py_rc"

# Bash 5.3's BASHOPTS=bash_source_fullpath pre-dereferences BASH_SOURCE[0]
# before line 1 executes, whereas $0 retains the un-dereferenced invoked path.
INVOKED_SCRIPT="${0:-}"
[[ -n "$INVOKED_SCRIPT" \
  && "$INVOKED_SCRIPT" != *$'\n'* \
  && "$INVOKED_SCRIPT" != *$'\r'* \
  && "$INVOKED_SCRIPT" != */ \
  && -f "$INVOKED_SCRIPT" \
  && ! -L "$INVOKED_SCRIPT" ]] || die "Refusing missing or symlinked invoked script path: $INVOKED_SCRIPT"
_py_rc=0
INVOKED_FILE="$(validate_regular_file_py "$INVOKED_SCRIPT" "invoked script path")" || _py_rc=$?
(( _py_rc == 0 )) || exit "$_py_rc"
INVOKED_PARENT="$("$DIRNAME_BIN" -- "$INVOKED_SCRIPT")"
_py_rc=0
INVOKED_DIR="$(validate_dir_py dir "$INVOKED_PARENT" "invoked script directory")" || _py_rc=$?
(( _py_rc == 0 )) || exit "$_py_rc"
[[ "$INVOKED_DIR" == "$SCRIPT_DIR" ]] \
  || die "Invoked script directory ($INVOKED_DIR) does not match script directory ($SCRIPT_DIR)"
[[ "$INVOKED_FILE" == "$SCRIPT_FILE" ]] \
  || die "Invoked script file ($INVOKED_FILE) does not match script file ($SCRIPT_FILE)"

SCRIPT_REPO_PARENT="$("$DIRNAME_BIN" -- "$SCRIPT_DIR")"
_py_rc=0
SCRIPT_REPO_DIR="$(validate_dir_py dir "$SCRIPT_REPO_PARENT" "script repository directory")" || _py_rc=$?
(( _py_rc == 0 )) || exit "$_py_rc"

if [[ -n "${FLEET_CI_REPO_DIR:-}" ]]; then
  _py_rc=0
  REPO_DIR="$(validate_dir_py dir "$FLEET_CI_REPO_DIR" "FLEET_CI_REPO_DIR")" || _py_rc=$?
  (( _py_rc == 0 )) || exit "$_py_rc"
else
  REPO_DIR="$SCRIPT_REPO_DIR"
fi

if [[ "${_FLEA_OMADESIGN_CI_ACTIVE_REPO:-}" == "$REPO_DIR" ]]; then
  die "Refusing nested recursive invocation on $REPO_DIR"
fi
export _FLEA_OMADESIGN_CI_ACTIVE_REPO="$REPO_DIR"

# Disk-backed TMPDIR strictly inside canonical $HOME (avoid /tmp tmpfs) and outside $REPO_DIR.
# Any explicit invalid/symlinked TMPDIR fails closed immediately. Never delete caller's
# adopted TMPDIR (fleet-ci/run-ci.sh stores output.fifo & watchdog there); isolate child
# TMPDIR/TMP/TEMP inside $CI_WORK/tmp.
use_caller_tmp=0
if [[ -n "${TMPDIR:-}" ]]; then
  _py_rc=0
  tmp_canon="$(validate_dir_py tmpdir "$TMPDIR" "TMPDIR")" || _py_rc=$?
  (( _py_rc == 0 )) || exit "$_py_rc"
  if [[ "$tmp_canon" == "$REPO_DIR" || "$tmp_canon" == "$REPO_DIR/"* ]]; then
    die "Refusing TMPDIR inside repository directory: $tmp_canon (repo: $REPO_DIR)"
  fi
  if [[ "$tmp_canon" == "$CANON_HOME/"* ]]; then
    BASE_TMPDIR="$tmp_canon"
    use_caller_tmp=1
  fi
fi
if (( use_caller_tmp == 0 )); then
  cache_dir="$CANON_HOME/.cache"
  if [[ "$cache_dir" == "$REPO_DIR" || "$cache_dir" == "$REPO_DIR/"* ]]; then
    die "Refusing cache directory inside repository directory: $cache_dir"
  fi
  [[ ! -L "$cache_dir" ]] || die "Refusing symlinked cache directory: $cache_dir"
  if [[ -e "$cache_dir" && ! -d "$cache_dir" ]]; then
    die "Cache path exists and is not a directory: $cache_dir"
  fi
  mkdir -p -- "$cache_dir"
  _py_rc=0
  cache_canon="$(validate_dir_py tmpdir "$cache_dir" "cache directory")" || _py_rc=$?
  (( _py_rc == 0 )) || exit "$_py_rc"
  if [[ "$cache_canon" == "$REPO_DIR" || "$cache_canon" == "$REPO_DIR/"* ]]; then
    die "Refusing cache directory inside repository directory: $cache_canon"
  fi
  old_umask="$(umask)"
  umask 077
  _mk_rc=0
  _mk_dir="$("$MKTEMP_BIN" -d -- "$cache_canon/flea-omadesign-ci.XXXXXX")" || _mk_rc=$?
  umask "$old_umask"
  if (( _mk_rc != 0 )) \
    || [[ -z "$_mk_dir" \
    || "$_mk_dir" == *$'\n'* \
    || "$_mk_dir" == *$'\r'* \
    || "$_mk_dir" != "$cache_canon/flea-omadesign-ci."?* \
    || "${_mk_dir#"$cache_canon/"}" == */* \
    || "$_mk_dir" == "/" \
    || ! -d "$_mk_dir" \
    || -L "$_mk_dir" ]]; then
    die "Failed to create private temporary directory"
  fi
  _py_rc=0
  _mk_canon="$(validate_dir_py tmpdir "$_mk_dir" "temporary directory")" || _py_rc=$?
  (( _py_rc == 0 )) || exit "$_py_rc"
  [[ "$_mk_canon" == "$_mk_dir" ]] || die "Failed to validate private temporary directory: $_mk_dir"
  if [[ "$_mk_dir" == "$REPO_DIR" || "$_mk_dir" == "$REPO_DIR/"* || "$REPO_DIR" == "$_mk_dir/"* ]]; then
    die "Refusing TMPDIR overlapping repository directory: $_mk_dir (repo: $REPO_DIR)"
  fi
  CI_TMPDIR="$_mk_dir"
  builtin unset -v -- _mk_dir _mk_rc _mk_canon _py_rc
  BASE_TMPDIR="$CI_TMPDIR"
fi
if [[ "$BASE_TMPDIR" == "$REPO_DIR" || "$BASE_TMPDIR" == "$REPO_DIR/"* ]]; then
  die "Refusing TMPDIR inside repository directory: $BASE_TMPDIR (repo: $REPO_DIR)"
fi

old_umask="$(umask)"
umask 077
_mk_rc=0
_mk_dir="$("$MKTEMP_BIN" -d -- "$BASE_TMPDIR/flea-ci-work.XXXXXX")" || _mk_rc=$?
if (( _mk_rc != 0 )) \
  || [[ -z "$_mk_dir" \
  || "$_mk_dir" == *$'\n'* \
  || "$_mk_dir" == *$'\r'* \
  || "$_mk_dir" != "$BASE_TMPDIR/flea-ci-work."?* \
  || "${_mk_dir#"$BASE_TMPDIR/"}" == */* \
  || "$_mk_dir" == "/" \
  || ! -d "$_mk_dir" \
  || -L "$_mk_dir" ]]; then
  umask "$old_umask"
  die "Failed to create private CI work directory"
fi
_py_rc=0
_mk_canon="$(validate_dir_py tmpdir "$_mk_dir" "CI work directory")" || _py_rc=$?
if (( _py_rc != 0 )); then
  umask "$old_umask"
  exit "$_py_rc"
fi
if [[ "$_mk_canon" != "$_mk_dir" ]]; then
  umask "$old_umask"
  die "Failed to validate private CI work directory: $_mk_dir"
fi
if [[ "$_mk_dir" == "$REPO_DIR" || "$_mk_dir" == "$REPO_DIR/"* || "$REPO_DIR" == "$_mk_dir/"* ]]; then
  umask "$old_umask"
  die "Refusing CI work directory overlapping repository directory: $_mk_dir (repo: $REPO_DIR)"
fi
CI_WORK="$_mk_dir"
builtin unset -v -- _mk_dir _mk_rc _mk_canon _py_rc
mkdir -p -m 700 -- "$CI_WORK/tmp" "$CI_WORK/wt-scan"
EMPTY_IGNORE="$CI_WORK/empty.gitleaksignore"
EMPTY_RUSTFMT="$CI_WORK/empty.rustfmt.toml"
: > "$EMPTY_IGNORE"
: > "$EMPTY_RUSTFMT"
chmod 600 -- "$EMPTY_IGNORE" "$EMPTY_RUSTFMT"
umask "$old_umask"

export TMPDIR="$CI_WORK/tmp"
export TMP="$CI_WORK/tmp"
export TEMP="$CI_WORK/tmp"

cd -- "$REPO_DIR"

IN_GIT_REPO=0
detect_git_repo() {
  IN_GIT_REPO=0
  if [[ -e "$REPO_DIR/.git" || -L "$REPO_DIR/.git" ]]; then
    [[ ! -L "$REPO_DIR/.git" ]] || die "Refusing symlinked .git in repository root: $REPO_DIR/.git"
    [[ -d "$REPO_DIR/.git" || -f "$REPO_DIR/.git" ]] || die "Refusing non-regular/non-directory .git in repository root: $REPO_DIR/.git"
    local git_top canon_top _py_rc=0
    git_top="$("$GIT_BIN" rev-parse --show-toplevel)" || die "Failed to inspect git repository at $REPO_DIR"
    canon_top="$(validate_dir_py dir "$git_top" "git toplevel")" || _py_rc=$?
    (( _py_rc == 0 )) || return "$_py_rc"
    [[ "$canon_top" == "$REPO_DIR" ]] || die "git toplevel ($canon_top) does not match repository root ($REPO_DIR)"
    IN_GIT_REPO=1
  fi
}
detect_git_repo

# 5 GB RAM / zram-safe Node heap cap
if [[ "${NODE_OPTIONS:-}" != *"--max-old-space-size"* ]]; then
  export NODE_OPTIONS="${NODE_OPTIONS:+${NODE_OPTIONS} }--max-old-space-size=1024"
fi

# Report (or require under --strict) optional tools exercised by CI and tests/offline.sh
check_optional_tool() {
  local label="$1" scope="$2" ok="$3"
  if (( ok == 0 )); then
    if (( STRICT == 1 )); then
      die "Missing optional CI dependency ($scope) under --strict: $label"
    fi
    warn "Optional CI dependency ($scope) unavailable (sub-check will be skipped): $label"
  fi
}

# Optional probes stay unset until after cheap fail-closed stages so nested
# fail-fast CI regressions do not pay rustfmt/gi/node/gitleaks startup.
opt_rustfmt=0
opt_xmllint=0
opt_qmllint=0
opt_portal_cc=0
opt_dbus_gi=0

probe_dbus_gi_py() {
  "$PYTHON3_BIN" -I -B - <<'PY'
import os
import sys
import warnings


def err_write(msg):
    try:
        view = memoryview(msg.encode("utf-8", "replace"))
        while view:
            n = os.write(2, view)
            if n <= 0:
                break
            view = view[n:]
    except OSError:
        pass


_orig_showwarning = warnings.showwarning


def _showwarning(message, category, filename, lineno, file=None, line=None):
    if file is None:
        err_write(warnings.formatwarning(message, category, filename, lineno, line))
    else:
        _orig_showwarning(message, category, filename, lineno, file=file, line=line)


warnings.showwarning = _showwarning

try:
    import gi

    gi.require_version("Gio", "2.0")
    from gi.repository import Gio, GLib
except Exception:
    sys.exit(1)
PY
}

probe_optional_tools() {
  RUSTFMT_BIN="$(resolve_nonshim rustfmt || true)"
  opt_rustfmt=0; { [[ -n "$RUSTFMT_BIN" ]] && "$RUSTFMT_BIN" --version >/dev/null 2>&1; } && opt_rustfmt=1
  XMLLINT_BIN="$(resolve_nonshim xmllint || true)"
  opt_xmllint=0; [[ -n "$XMLLINT_BIN" ]] && opt_xmllint=1
  QMLLINT_BIN=""
  if is_valid_nonshim_bin /usr/lib/qt6/bin/qmllint; then
    QMLLINT_BIN="/usr/lib/qt6/bin/qmllint"
  else
    QMLLINT_BIN="$(resolve_nonshim qmllint6 || true)"
  fi
  opt_qmllint=0; [[ -n "$QMLLINT_BIN" ]] && opt_qmllint=1
  CC_BIN="$(resolve_nonshim cc || true)"
  PKG_CONFIG_BIN="$(resolve_nonshim pkg-config || true)"
  opt_portal_cc=0; { [[ -n "$CC_BIN" && -n "$PKG_CONFIG_BIN" ]] && "$PKG_CONFIG_BIN" --exists gio-2.0 2>/dev/null; } && opt_portal_cc=1
  DBUS_RUN_SESSION_BIN="$(resolve_nonshim dbus-run-session || true)"
  opt_dbus_gi=0; { [[ -n "$DBUS_RUN_SESSION_BIN" ]] && probe_dbus_gi_py >/dev/null 2>&1; } && opt_dbus_gi=1

  check_optional_tool "rustfmt" "renderer/ formatting check" "$opt_rustfmt"
  check_optional_tool "xmllint" "tests/offline.sh" "$opt_xmllint"
  check_optional_tool "Qt6 qmllint" "tests/offline.sh" "$opt_qmllint"
  check_optional_tool "cc + gio-2.0" "tests/offline.sh" "$opt_portal_cc"
  check_optional_tool "dbus-run-session + python3 gi" "tests/offline.sh" "$opt_dbus_gi"

  # Resolved PATH entries are enough for the banner; `gitleaks version` / `node --version`
  # cost ~1s each and Suite 8 re-enters ci-local.sh many times.
  printf '[ci-local] repo=%s node=%s gitleaks=%s rustfmt=%d strict=%d tmpdir=%s\n' \
    "$REPO_DIR" "$NODE_BIN" "$GITLEAKS_BIN" "$opt_rustfmt" "$STRICT" "$TMPDIR"
}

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

# Stage 1: Fail-closed repo symlink hygiene
check_repo_symlinks() {
  local d
  for d in scripts tests ui renderer packaging docs; do
    [[ -d "$d" && ! -L "$d" ]] || die "Required source directory missing or symlinked: $d"
  done

  local links_file="$CI_WORK/symlinks.nul"
  "$FIND_BIN" . \( -type d \( -path './.git' -o -path './.build' -o -path './artifacts' -o -path './target' \) -prune \) \
    -o -type l -print0 > "$links_file" \
    || die "find failed while checking repository symlinks"
  if [[ -s "$links_file" ]]; then
    printf 'ERROR [ci-local]: Symlinks are forbidden in repository:\n' >&2 || true
    local _sl=""
    while IFS= read -r -d '' _sl || [[ -n "$_sl" ]]; do
      printf '%s\n' "$_sl" >&2 || true
    done < "$links_file"
    return 1
  fi

  detect_git_repo
  if (( IN_GIT_REPO == 1 )); then
    local tracked_modes="$CI_WORK/tracked-modes.nul"
    "$GIT_BIN" ls-files -z -s > "$tracked_modes" \
      || die "git ls-files -z -s failed while checking tracked symlinks"
    local -a tracked_symlinks=()
    local entry=""
    while IFS= read -r -d '' entry || [[ -n "$entry" ]]; do
      if [[ "$entry" == "120000 "* ]]; then
        if [[ "$entry" == *$'\t'* ]]; then
          tracked_symlinks+=("${entry#*$'\t'}")
        else
          tracked_symlinks+=("$entry")
        fi
      fi
    done < "$tracked_modes"
    if (( ${#tracked_symlinks[@]} > 0 )); then
      printf 'ERROR [ci-local]: Tracked git symlinks (mode 120000) are forbidden:\n' >&2 || true
      local item
      for item in "${tracked_symlinks[@]}"; do
        printf '  %s\n' "$item" >&2 || true
      done
      return 1
    fi
  fi
  printf 'Zero symlinks found across source trees and repository.\n'
}
run_stage "repo symlink hygiene" check_repo_symlinks

# Stage 2: Fail-fast gitleaks override preflight
check_no_gitleaks_overrides() {
  local p
  for p in .gitleaks.toml .gitleaksignore; do
    if [[ -e "$p" || -L "$p" ]]; then
      die "Refusing unexpected gitleaks override file in repository root: $p"
    fi
  done
  local nested_file="$CI_WORK/gitleaks-overrides.nul"
  "$FIND_BIN" . \( -type d \( -path './.git' -o -path './.build' -o -path './artifacts' -o -path './target' \) -prune \) \
    -o \( -name '.gitleaks.toml' -o -name '.gitleaksignore' \) -print0 > "$nested_file" \
    || die "find failed while checking gitleaks overrides"
  if [[ -s "$nested_file" ]]; then
    printf 'ERROR [ci-local]: Unexpected gitleaks override file in repository:\n' >&2 || true
    local _ov=""
    while IFS= read -r -d '' _ov || [[ -n "$_ov" ]]; do
      printf '%s\n' "$_ov" >&2 || true
    done < "$nested_file"
    return 1
  fi

  detect_git_repo
  if (( IN_GIT_REPO == 1 )); then
    local tracked_list="$CI_WORK/tracked-files.nul"
    "$GIT_BIN" ls-files -z > "$tracked_list" \
      || die "git ls-files -z failed while checking gitleaks overrides"
    local -a bad_tracked=()
    local rel=""
    while IFS= read -r -d '' rel || [[ -n "$rel" ]]; do
      case "/$rel/" in
        */.gitleaks.toml/*|*/.gitleaksignore/*)
          bad_tracked+=("$rel")
          ;;
      esac
    done < "$tracked_list"
    if (( ${#bad_tracked[@]} > 0 )); then
      printf 'ERROR [ci-local]: Unexpected tracked gitleaks override file in git index:\n' >&2 || true
      local item
      for item in "${bad_tracked[@]}"; do
        printf '  %s\n' "$item" >&2 || true
      done
      return 1
    fi
  fi
  printf 'No gitleaks override files found.\n'
}
run_stage "gitleaks override preflight" check_no_gitleaks_overrides

probe_optional_tools

# Stage 3: Syntax checks on all scripts/ and tests/ shell & JS files
check_syntax() {
  [[ -d scripts && ! -L scripts ]] || die "scripts/ must be an existing non-symlink directory"
  [[ -d tests && ! -L tests ]] || die "tests/ must be an existing non-symlink directory"

  local syntax_list="$CI_WORK/syntax-files.nul"
  "$FIND_BIN" scripts tests -maxdepth 3 \( -type f -o -type l \) -print0 | LC_ALL=C "$SORT_BIN" -z > "$syntax_list" \
    || die "find/sort failed while enumerating syntax-check files"

  local -a sh_files=()
  local -a js_files=()
  local f first_line

  while IFS= read -r -d '' f || [[ -n "$f" ]]; do
    [[ ! -L "$f" ]] || die "Refusing symlink during syntax check: $f"
    [[ -f "$f" ]] || die "Refusing non-regular file during syntax check: $f"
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
  done < "$syntax_list"

  (( ${#sh_files[@]} > 0 )) || die "No shell scripts found under scripts/ and tests/"
  (( ${#js_files[@]} > 0 )) || die "No .mjs/.js files found under scripts/ and tests/"

  for f in "${sh_files[@]}"; do
    printf 'bash -n -- %s\n' "$f"
    "$BASH_BIN" -n -- "$f"
  done
  for f in "${js_files[@]}"; do
    printf 'node --check -- %s\n' "$f"
    "$NODE_BIN" --check -- "$f"
  done
}
run_stage "syntax checks (scripts/ and tests/)" check_syntax

# Stage 4: Lightweight Rust formatting check on renderer/ (zero Cargo build)
check_rustfmt() {
  [[ -d renderer && ! -L renderer ]] || die "renderer/ must be an existing non-symlink directory"
  [[ -d renderer/oma_preview && ! -L renderer/oma_preview ]] || die "renderer/oma_preview/ must be an existing non-symlink directory"
  [[ -f renderer/oma-preview.rs && ! -L renderer/oma-preview.rs ]] || die "renderer/oma-preview.rs missing or symlink"
  [[ -f renderer/oma_preview/cache.rs && ! -L renderer/oma_preview/cache.rs ]] || die "renderer/oma_preview/cache.rs missing or symlink"

  local rs_list="$CI_WORK/renderer-rs.txt"
  "$FIND_BIN" renderer -type f -name '*.rs' | LC_ALL=C "$SORT_BIN" > "$rs_list" \
    || die "find/sort failed while enumerating Rust source files"
  local expected_rs
  expected_rs="$(printf 'renderer/oma-preview.rs\nrenderer/oma_preview/cache.rs\n')"
  if [[ "$(<"$rs_list")" != "$expected_rs" ]]; then
    printf 'ERROR [ci-local]: Unexpected Rust source set under renderer/:\n' >&2 || true
    local _rline=""
    while IFS= read -r _rline || [[ -n "$_rline" ]]; do
      printf '%s\n' "$_rline" >&2 || true
    done < "$rs_list"
    return 1
  fi

  # Single-pass rustfmt on crate root traverses #[path = "oma_preview/cache.rs"] mod cache; once.
  printf 'rustfmt --edition 2024 --config-path %s --color never --check -- renderer/oma-preview.rs\n' "$EMPTY_RUSTFMT"
  "$RUSTFMT_BIN" --edition 2024 --config-path "$EMPTY_RUSTFMT" --color never --check -- renderer/oma-preview.rs
}
if (( opt_rustfmt == 1 )); then
  run_stage "rustfmt --edition 2024 --check (renderer/)" check_rustfmt
fi

# Stage 5: Offline verification suite (zero GUI display required)
run_offline_suite() {
  [[ -f tests/offline.sh && ! -L tests/offline.sh ]] || die "tests/offline.sh missing or symlink"
  "$BASH_BIN" -- tests/offline.sh
}
run_stage "tests/offline.sh" run_offline_suite

# Stage 6: Post-test hygiene & gitleaks override check
check_post_test_hygiene() {
  check_repo_symlinks
  check_no_gitleaks_overrides
}
run_stage "post-test symlink & gitleaks override check" check_post_test_hygiene

# Stage 7: Atomic dual-dir_fd O_NOFOLLOW staging + fail-closed gitleaks secret scan
copy_for_scan_batch() {
  local tracked_list="$1"
  local untracked_list="$2"
  "$PYTHON3_BIN" -I -B - "$REPO_DIR" "$CI_WORK/wt-scan" "$tracked_list" "$untracked_list" <<'PY'
import os
import shutil
import stat
import sys
import warnings


def err_write(msg):
    try:
        view = memoryview(msg.encode("utf-8", "replace"))
        while view:
            n = os.write(2, view)
            if n <= 0:
                break
            view = view[n:]
    except OSError:
        pass


_orig_showwarning = warnings.showwarning


def _showwarning(message, category, filename, lineno, file=None, line=None):
    if file is None:
        err_write(warnings.formatwarning(message, category, filename, lineno, line))
    else:
        _orig_showwarning(message, category, filename, lineno, file=file, line=line)


warnings.showwarning = _showwarning


def fail(msg):
    err_write(f"ERROR [ci-local]: {msg}\n")
    sys.exit(1)


def _safe_close(fd):
    if fd >= 0:
        try:
            os.close(fd)
        except OSError:
            pass


if not (hasattr(os, "O_NOFOLLOW") and hasattr(os, "O_DIRECTORY") and hasattr(os, "O_NONBLOCK")):
    fail("os.O_NOFOLLOW/O_DIRECTORY/O_NONBLOCK are required for safe secret-scan staging")

repo_dir, scan_dir, tracked_path, untracked_path = sys.argv[1:5]
repo_prefix = repo_dir + os.sep
heavy_top_dirs = {".build", "artifacts", "target"}
heavy_nested_dirs = {".git", "node_modules", ".next", ".turbo", ".venv"}
override_names = {".gitleaks.toml", ".gitleaksignore"}


def read_nul_paths(path):
    if not path:
        return []
    try:
        with open(path, "rb") as f:
            raw = f.read()
    except OSError as exc:
        fail(f"failed to read secret-scan path list ({path}): {exc}")
    out = []
    for item in raw.split(b"\0"):
        if not item:
            continue
        rel = os.fsdecode(item)
        if rel.startswith("./"):
            rel = rel[2:]
        if not rel:
            fail("refusing empty relative path during secret scan")
        out.append(rel)
    return out


def is_heavy_untracked(parts):
    if parts[0] in heavy_top_dirs and len(parts) > 1:
        return True
    return any(p in heavy_nested_dirs for p in parts[:-1])


dir_flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | getattr(os, "O_CLOEXEC", 0)
leaf_flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | getattr(os, "O_CLOEXEC", 0)
dst_flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | getattr(os, "O_CLOEXEC", 0)


def stage_one(root_fd, scan_root_fd, rel):
    if not rel or rel.startswith("/") or rel == ".":
        fail(f"refusing unsafe relative path during secret scan: {rel}")
    parts = rel.split("/")
    if any(p in ("", ".", "..") for p in parts):
        fail(f"refusing unsafe path component during secret scan: {rel}")
    if any(p in override_names for p in parts):
        fail(f"refusing gitleaks override file during secret scan: {rel}")

    cur_fd = root_fd
    dst_cur_fd = scan_root_fd
    leaf_fd = -1
    dst_fd = -1
    try:
        for comp in parts[:-1]:
            try:
                next_fd = os.open(comp, dir_flags, dir_fd=cur_fd)
            except OSError as exc:
                fail(f"refusing unsafe or symlinked directory component '{comp}' in {rel}: {exc}")
            prev_fd = cur_fd
            cur_fd = next_fd
            if prev_fd != root_fd:
                _safe_close(prev_fd)

        try:
            leaf_fd = os.open(parts[-1], leaf_flags, dir_fd=cur_fd)
        except OSError as exc:
            fail(f"refusing symlink or unreadable file during secret scan: {rel} ({exc})")

        try:
            st_fd = os.fstat(leaf_fd)
        except OSError as exc:
            fail(f"failed to stat opened file during secret scan: {rel} ({exc})")
        if not stat.S_ISREG(st_fd.st_mode):
            fail(f"refusing non-regular file during secret scan: {rel}")

        full = os.path.join(repo_dir, *parts)
        try:
            canon = os.path.realpath(full, strict=True)
            st_canon = os.lstat(canon)
        except OSError as exc:
            fail(f"failed to canonicalize file during secret scan: {rel} ({exc})")
        if canon != os.path.normpath(full) or not canon.startswith(repo_prefix):
            fail(f"refusing file resolving outside repo or via symlink: {rel} -> {canon}")
        if (st_fd.st_dev, st_fd.st_ino) != (st_canon.st_dev, st_canon.st_ino):
            fail(f"refusing file whose inode changed during secret scan: {rel}")

        for comp in parts[:-1]:
            try:
                os.mkdir(comp, 0o700, dir_fd=dst_cur_fd)
            except FileExistsError:
                pass
            except OSError as exc:
                fail(f"failed to create staging directory '{comp}' for {rel}: {exc}")
            try:
                next_dst_fd = os.open(comp, dir_flags, dir_fd=dst_cur_fd)
            except OSError as exc:
                fail(f"failed to open staging directory '{comp}' for {rel}: {exc}")
            prev_dst_fd = dst_cur_fd
            dst_cur_fd = next_dst_fd
            if prev_dst_fd != scan_root_fd:
                _safe_close(prev_dst_fd)

        try:
            dst_fd = os.open(parts[-1], dst_flags, 0o600, dir_fd=dst_cur_fd)
        except OSError as exc:
            fail(f"failed to create staged file for secret scan: {rel} ({exc})")
        try:
            with os.fdopen(leaf_fd, "rb", closefd=True) as src:
                leaf_fd = -1
                with os.fdopen(dst_fd, "wb", closefd=True) as dst:
                    dst_fd = -1
                    shutil.copyfileobj(src, dst, length=1024 * 1024)
        except OSError as exc:
            fail(f"failed to copy file during secret scan: {rel} ({exc})")
        return True
    finally:
        try:
            _safe_close(dst_fd)
        finally:
            try:
                _safe_close(leaf_fd)
            finally:
                try:
                    if dst_cur_fd != scan_root_fd:
                        _safe_close(dst_cur_fd)
                finally:
                    if cur_fd != root_fd:
                        _safe_close(cur_fd)


root_fd = -1
scan_root_fd = -1
try:
    try:
        root_fd = os.open(repo_dir, dir_flags)
    except OSError as exc:
        fail(f"failed to open repository root for secret scan ({repo_dir}): {exc}")
    try:
        scan_root_fd = os.open(scan_dir, dir_flags)
    except OSError as exc:
        fail(f"failed to open staging root for secret scan ({scan_dir}): {exc}")
    seen = set()
    copied = 0

    for rel in read_nul_paths(tracked_path):
        if rel in seen:
            continue
        seen.add(rel)
        parts = rel.split("/")
        if ".git" in parts[:-1]:
            continue
        if stage_one(root_fd, scan_root_fd, rel):
            copied += 1

    for rel in read_nul_paths(untracked_path):
        if rel in seen:
            continue
        seen.add(rel)
        parts = rel.split("/")
        if is_heavy_untracked(parts):
            continue
        if stage_one(root_fd, scan_root_fd, rel):
            copied += 1
finally:
    try:
        _safe_close(scan_root_fd)
    finally:
        _safe_close(root_fd)

sys.stdout.write(str(copied))
PY
}

run_gitleaks_git() {
  [[ -n "$GIT_BIN" && "$GIT_BIN" == /*/* ]] || die "Invalid GIT_BIN path: $GIT_BIN"
  local git_dir="${GIT_BIN%/*}"
  "$ENV_BIN" -u GITLEAKS_CONFIG -u GITLEAKS_CONFIG_TOML \
    PATH="${git_dir}${PATH:+:$PATH}" \
    TMPDIR="$CI_WORK/tmp" TMP="$CI_WORK/tmp" TEMP="$CI_WORK/tmp" \
    "$GITLEAKS_BIN" git --no-banner --no-color --redact --ignore-gitleaks-allow \
    --gitleaks-ignore-path "$EMPTY_IGNORE" "$@"
}

run_gitleaks_dir() {
  "$ENV_BIN" -u GITLEAKS_CONFIG -u GITLEAKS_CONFIG_TOML \
    TMPDIR="$CI_WORK/tmp" TMP="$CI_WORK/tmp" TEMP="$CI_WORK/tmp" \
    "$GITLEAKS_BIN" dir --max-archive-depth 2 --no-banner --no-color --redact \
    --ignore-gitleaks-allow --gitleaks-ignore-path "$EMPTY_IGNORE" "$@"
}

run_gitleaks_scan() {
  detect_git_repo
  safe_rm_dir "$CI_WORK/wt-scan"
  mkdir -p -m 700 -- "$CI_WORK/wt-scan"

  local scans_run=0
  local copied=0
  if (( IN_GIT_REPO == 1 )); then
    if "$GIT_BIN" rev-parse --verify HEAD >/dev/null 2>&1; then
      printf 'Scanning HEAD commit history with gitleaks...\n'
      run_gitleaks_git --log-opts="HEAD"
      scans_run=$((scans_run + 1))
    fi

    local staged_rc=0
    "$GIT_BIN" diff --cached --quiet -- || staged_rc=$?
    if (( staged_rc == 1 )); then
      printf 'Scanning staged changes with gitleaks...\n'
      run_gitleaks_git --staged
      scans_run=$((scans_run + 1))
    elif (( staged_rc > 1 )); then
      die "git diff --cached --quiet failed with exit code $staged_rc"
    fi

    local wt_tracked="$CI_WORK/wt-tracked.nul"
    local wt_untracked="$CI_WORK/wt-untracked.nul"
    "$GIT_BIN" diff --no-renames -z --name-only --diff-filter=d > "$wt_tracked" \
      || die "git diff failed while enumerating working-tree files"
    "$GIT_BIN" ls-files -z --others --exclude-standard > "$wt_untracked" \
      || die "git ls-files -z --others failed while enumerating untracked files"
    "$FIND_BIN" . \( -type d \( -path './.git' -o -path './.build' -o -path './artifacts' -o -path './target' -o -name 'node_modules' -o -name '.next' -o -name '.turbo' -o -name '.venv' \) -prune \) \
      -o \( ! -type d ! -type f ! -type l \) -print0 >> "$wt_untracked" \
      || die "find failed while enumerating special working-tree files"

    if [[ -s "$wt_tracked" || -s "$wt_untracked" ]]; then
      local _py_rc=0
      copied="$(copy_for_scan_batch "$wt_tracked" "$wt_untracked")" || _py_rc=$?
      (( _py_rc == 0 )) || return "$_py_rc"
      [[ "$copied" =~ ^[0-9]+$ ]] || die "Invalid copied file count from copy_for_scan_batch: '$copied'"
    else
      copied=0
    fi
    if (( copied > 0 )); then
      printf 'Scanning %d unstaged/untracked working-tree file(s) with gitleaks dir...\n' "$copied"
      run_gitleaks_dir -- "$CI_WORK/wt-scan"
      scans_run=$((scans_run + 1))
    fi

    (( scans_run > 0 )) || die "No commits, staged changes, or working-tree files were scanned by gitleaks in $REPO_DIR"
  else
    local nongit_files="$CI_WORK/nongit-files.nul"
    "$FIND_BIN" . \( -type d \( -path './.git' -o -path './.build' -o -path './artifacts' -o -path './target' -o -name 'node_modules' -o -name '.next' -o -name '.turbo' -o -name '.venv' \) -prune \) \
      -o \( ! -type d \) -print0 > "$nongit_files" \
      || die "find failed while enumerating non-git files"

    local _py_rc=0
    copied="$(copy_for_scan_batch "" "$nongit_files")" || _py_rc=$?
    (( _py_rc == 0 )) || return "$_py_rc"
    [[ "$copied" =~ ^[0-9]+$ ]] || die "Invalid copied file count from copy_for_scan_batch: '$copied'"
    (( copied > 0 )) || die "No files found to scan in non-git directory $REPO_DIR"
    printf 'Scanning %d non-git file(s) with gitleaks dir...\n' "$copied"
    run_gitleaks_dir -- "$CI_WORK/wt-scan"
  fi
}
run_stage "gitleaks secret scan" run_gitleaks_scan

printf '\n[ci-local] ALL STAGES PASSED (%d stages)\n' "$stages_run"
