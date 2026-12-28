#!/usr/bin/env bash
set -euo pipefail
unset CDPATH

force=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --force)
      force=1
      shift
      ;;
    -h|--help)
      echo 'Usage: refresh.sh [--force]'
      exit 0
      ;;
    *)
      echo "flea-omadesign refresh: unknown option '$1'." >&2
      exit 1
      ;;
  esac
done

strip_trailing_slashes() {
  local p="$1"
  while [[ "$p" != "/" && "$p" == */ ]]; do
    p="${p%/}"
  done
  printf '%s' "$p"
}

has_dotdot() {
  case "/$1/" in
    */./*|*/../*) return 0 ;;
    *) return 1 ;;
  esac
}

if [[ -z "${HOME:-}" || "$HOME" != /* || "$HOME" == *$'\n'* || "$HOME" == *$'\r'* ]] || has_dotdot "$HOME"; then
  echo 'flea-omadesign refresh: HOME must be a valid absolute path.' >&2
  exit 1
fi
home_dir=$(strip_trailing_slashes "$HOME")
if [[ "$home_dir" == "/" ]]; then
  echo 'flea-omadesign refresh: HOME must be a valid absolute path.' >&2
  exit 1
fi

valid_xdg_dir() {
  local val="$1" fallback="$2" clean
  if [[ -n "$val" && "$val" == /* && "$val" != *$'\n'* && "$val" != *$'\r'* ]] && ! has_dotdot "$val"; then
    clean=$(strip_trailing_slashes "$val")
    if [[ "$clean" != "/" ]]; then
      printf '%s' "$clean"
      return 0
    fi
  fi
  printf '%s' "$fallback"
}

flea_system_bin="${FLEA_SYSTEM_BIN:-/usr/bin/flea}"
flea_package_ui="${FLEA_PACKAGE_UI:-/usr/share/flea/ui}"
if [[ "$flea_system_bin" != /* || "$flea_system_bin" == *$'\n'* || "$flea_system_bin" == *$'\r'* ]] || has_dotdot "$flea_system_bin"; then
  echo 'flea-omadesign refresh: FLEA_SYSTEM_BIN must be an absolute path.' >&2
  exit 1
fi
flea_system_bin=$(strip_trailing_slashes "$flea_system_bin")
if [[ "$flea_system_bin" == "/" ]]; then
  echo 'flea-omadesign refresh: FLEA_SYSTEM_BIN must be an absolute path.' >&2
  exit 1
fi
if [[ "$flea_package_ui" != /* || "$flea_package_ui" == *$'\n'* || "$flea_package_ui" == *$'\r'* ]] || has_dotdot "$flea_package_ui"; then
  echo 'flea-omadesign refresh: FLEA_PACKAGE_UI must be an absolute path.' >&2
  exit 1
fi
flea_package_ui=$(strip_trailing_slashes "$flea_package_ui")
if [[ "$flea_package_ui" == "/" ]]; then
  echo 'flea-omadesign refresh: FLEA_PACKAGE_UI must be an absolute path.' >&2
  exit 1
fi
if [[ ! -f "$flea_system_bin" || ! -x "$flea_system_bin" ]]; then
  echo "flea-omadesign refresh: Flea binary not found at $flea_system_bin." >&2
  exit 1
fi

is_gpui_flea() {
  local bin="$1" dir candidate real_bin real_dir
  dir=$(dirname -- "$bin")
  candidate="${dir%/}/flea-gui"
  if [[ -f "$candidate" && -x "$candidate" ]]; then
    return 0
  fi
  if real_bin=$(realpath -- "$bin" 2>/dev/null) && [[ -n "$real_bin" ]]; then
    real_dir=$(dirname -- "$real_bin")
    candidate="${real_dir%/}/flea-gui"
    if [[ -f "$candidate" && -x "$candidate" ]]; then
      return 0
    fi
  fi
  return 1
}

if is_gpui_flea "$flea_system_bin"; then
  echo 'flea-omadesign refresh: Flea 0.4+ (GPUI / flea-gui) replaced the QML/Quickshell frontend (FLEA_UI); this adapter currently supports QML-era Flea 0.3.x.' >&2
  exit 2
fi

if [[ ! -d "$flea_package_ui" ]]; then
  echo "flea-omadesign refresh: Flea UI directory not found at $flea_package_ui." >&2
  exit 1
fi

data=$(valid_xdg_dir "${XDG_DATA_HOME:-}" "$home_dir/.local/share")
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
root_base=$(basename -- "$root")
root_parent=$(dirname -- "$root")
case "$root_base" in
  plugin|plugin.new.*)
    if [[ "$root_parent" == /*/flea-omadesign ]]; then
      state="$root_parent"
    else
      state="$data/flea-omadesign"
    fi
    ;;
  *)
    state="$data/flea-omadesign"
    ;;
esac

if [[ -z "$state" || "$state" != /*/flea-omadesign ]]; then
  echo "flea-omadesign refresh: refusing invalid state path $state." >&2
  exit 1
fi

if [[ -L "$state" || ( -e "$state" && ! -d "$state" ) ]]; then
  echo "flea-omadesign refresh: refusing non-directory or symlinked state path $state." >&2
  exit 1
fi

compute_stamp() {
  {
    stat -L -c 'bin:%Y:%s:%Z' "$flea_system_bin"
    find -H "$flea_package_ui" -mindepth 1 -printf 'ui:%P:%i:%T@:%s:%C@\n' | LC_ALL=C sort
    stat -L -c 'plugin:%n:%Y:%s:%Z' \
      "$root/scripts/overlay.mjs" \
      "$root/ui/OmaQueue.js" \
      "$root/ui/OmaRender.qml" \
      "$root/ui/OmaThumbnail.qml" \
      "$root/ui/PreviewOma.qml"
  } | sha256sum | awk '{print $1}'
}

stamp=$(compute_stamp)
if [[ "$force" -eq 0 && -f "$state/ui.stamp" && ! -L "$state/ui.stamp" && -f "$state/ui/boot/shell.qml" && ! -L "$state/ui/boot/shell.qml" ]]; then
  if [[ "$(<"$state/ui.stamp")" == "$stamp" ]]; then
    exit 0
  fi
fi

install -dm700 -- "$state"
if [[ -L "$state" || ! -d "$state" ]]; then
  echo "flea-omadesign refresh: refusing non-directory or symlinked state path $state." >&2
  exit 1
fi
if [[ -L "$state/refresh.lock" || ( -e "$state/refresh.lock" && ! -f "$state/refresh.lock" ) ]]; then
  echo "flea-omadesign refresh: refusing symlinked or non-regular lock $state/refresh.lock." >&2
  exit 1
fi
exec 9>"$state/refresh.lock"
flock 9

# Recover from an interrupted legacy migration if needed.
if [[ ! -e "$state/ui" && ! -L "$state/ui" && -d "$state/ui.old" && ! -L "$state/ui.old" && -f "$state/ui.old/boot/shell.qml" && ! -L "$state/ui.old/boot/shell.qml" ]]; then
  mv -T -- "$state/ui.old" "$state/ui"
fi

if [[ "$force" -eq 0 && -f "$state/ui.stamp" && ! -L "$state/ui.stamp" && -f "$state/ui/boot/shell.qml" && ! -L "$state/ui/boot/shell.qml" ]]; then
  if [[ "$(<"$state/ui.stamp")" == "$stamp" ]]; then
    exit 0
  fi
fi

if [[ -L "$state/ui.stamp" || ( -e "$state/ui.stamp" && ! -f "$state/ui.stamp" ) ]]; then
  echo "flea-omadesign refresh: refusing symlinked or non-regular stamp $state/ui.stamp." >&2
  exit 1
fi

resolve_node() {
  if [[ -f /usr/bin/node && -x /usr/bin/node ]]; then
    printf '%s' /usr/bin/node
    return 0
  fi
  if [[ -f /usr/local/bin/node && -x /usr/local/bin/node ]]; then
    printf '%s' /usr/local/bin/node
    return 0
  fi
  local found=""
  if found=$(type -P node 2>/dev/null) && [[ -n "$found" && -f "$found" && -x "$found" ]]; then
    printf '%s' "$found"
    return 0
  fi
  if [[ -f "$state/node.path" && ! -L "$state/node.path" ]]; then
    local saved=""
    IFS= read -r saved < "$state/node.path" || saved=""
    if [[ -n "$saved" && "$saved" == /* && "$saved" != *$'\n'* && "$saved" != *$'\r'* ]] && ! has_dotdot "$saved" && [[ -f "$saved" && -x "$saved" ]]; then
      printf '%s' "$saved"
      return 0
    fi
  fi
  local candidate
  for candidate in \
    "$data/mise/shims/node" \
    "$home_dir/.local/share/mise/shims/node" \
    "$home_dir/.volta/bin/node" \
    "$home_dir/.asdf/shims/node"; do
    if [[ -f "$candidate" && -x "$candidate" ]]; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

if ! node_bin=$(resolve_node); then
  echo 'flea-omadesign refresh: Node.js was not found. Install nodejs or rerun ./scripts/install.sh.' >&2
  exit 3
fi

stage=""
link_dir=""
stamp_tmp=""
moved_old=0
installed_new=0
cleanup_done=0

cleanup() {
  local rc=$?
  if (( cleanup_done == 1 )); then
    return "$rc"
  fi
  cleanup_done=1
  set +e
  if [[ -n "$stamp_tmp" ]]; then
    rm -f -- "$stamp_tmp"
  fi
  if [[ -n "$link_dir" && ! -L "$link_dir" && -d "$link_dir" ]]; then
    rm -rf -- "$link_dir"
  fi
  if [[ -n "$stage" && ! -L "$stage" && -d "$stage" ]]; then
    if [[ "$(readlink -- "$state/ui" 2>/dev/null || true)" != "$(basename -- "$stage")/ui" ]]; then
      rm -rf -- "$stage"
    fi
  fi
  if [[ "$moved_old" -eq 1 && "$installed_new" -eq 0 && ! -e "$state/ui" && ! -L "$state/ui" && -d "$state/ui.old" && ! -L "$state/ui.old" ]]; then
    mv -T -- "$state/ui.old" "$state/ui" 2>/dev/null || true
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

stage=$(mktemp -d -- "$state/ui.stage.XXXXXX")
rc=0
"$node_bin" "$root/scripts/overlay.mjs" "$flea_package_ui" "$stage/ui" "$root" 9>&- || rc=$?
if [[ "$rc" -ne 0 ]]; then
  exit "$rc"
fi
if [[ ! -f "$stage/ui/boot/shell.qml" || -L "$stage/ui/boot/shell.qml" ]]; then
  echo 'flea-omadesign refresh: generated UI is missing boot/shell.qml.' >&2
  exit 1
fi

stage_name=$(basename -- "$stage")
link_dir=$(mktemp -d -- "$state/.ui.link.XXXXXX")
ln -s -- "$stage_name/ui" "$link_dir/ui"

if [[ -d "$state/ui" && ! -L "$state/ui" ]]; then
  rm -rf -- "$state/ui.old"
  mv -T -- "$state/ui" "$state/ui.old"
  moved_old=1
fi

mv -Tf -- "$link_dir/ui" "$state/ui"
installed_new=1
active_stage="$stage_name"
stage=""
rmdir -- "$link_dir" 2>/dev/null || true
link_dir=""

stamp_tmp=$(mktemp -- "$state/.ui.stamp.XXXXXX")
printf '%s\n' "$stamp" > "$stamp_tmp"
chmod 0600 -- "$stamp_tmp"
mv -Tf -- "$stamp_tmp" "$state/ui.stamp"
stamp_tmp=""

rm -rf -- "$state/ui.old"
for old_stage in "$state"/ui.stage.*; do
  [[ -e "$old_stage" || -L "$old_stage" ]] || continue
  if [[ "$(basename -- "$old_stage")" != "$active_stage" ]]; then
    if [[ -L "$old_stage" ]]; then
      rm -f -- "$old_stage"
    else
      rm -rf -- "$old_stage"
    fi
  fi
done
