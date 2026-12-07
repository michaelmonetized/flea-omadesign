#!/usr/bin/env bash
set -euo pipefail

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

if [[ -z "${HOME:-}" || "$HOME" != /* || "$HOME" == "/" || "$HOME" == *$'\n'* ]]; then
  echo 'flea-omadesign refresh: HOME must be a valid absolute path.' >&2
  exit 1
fi

valid_xdg_dir() {
  local val="$1" fallback="$2"
  if [[ -n "$val" && "$val" == /* && "$val" != "/" && "$val" != *$'\n'* ]]; then
    printf '%s' "${val%/}"
  else
    printf '%s' "$fallback"
  fi
}

flea_system_bin="${FLEA_SYSTEM_BIN:-/usr/bin/flea}"
flea_package_ui="${FLEA_PACKAGE_UI:-/usr/share/flea/ui}"
if [[ "$flea_system_bin" != /* || "$flea_system_bin" == *$'\n'* ]]; then
  echo 'flea-omadesign refresh: FLEA_SYSTEM_BIN must be an absolute path.' >&2
  exit 1
fi
if [[ "$flea_package_ui" != /* || "$flea_package_ui" == *$'\n'* ]]; then
  echo 'flea-omadesign refresh: FLEA_PACKAGE_UI must be an absolute path.' >&2
  exit 1
fi
if [[ ! -e "$flea_system_bin" ]]; then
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

data=$(valid_xdg_dir "${XDG_DATA_HOME:-}" "${HOME%/}/.local/share")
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
if [[ "$force" -eq 0 && -f "$state/ui.stamp" && ! -L "$state/ui.stamp" && -f "$state/ui/boot/shell.qml" ]]; then
  if [[ "$(<"$state/ui.stamp")" == "$stamp" ]]; then
    exit 0
  fi
fi

install -dm700 "$state"
if [[ -L "$state/refresh.lock" ]]; then
  echo "flea-omadesign refresh: refusing symlinked lock $state/refresh.lock." >&2
  exit 1
fi
exec 9>"$state/refresh.lock"
flock 9

# Recover from an interrupted legacy migration if needed.
if [[ ! -e "$state/ui" && ! -L "$state/ui" && -f "$state/ui.old/boot/shell.qml" ]]; then
  mv -T "$state/ui.old" "$state/ui"
fi

if [[ "$force" -eq 0 && -f "$state/ui.stamp" && ! -L "$state/ui.stamp" && -f "$state/ui/boot/shell.qml" ]]; then
  if [[ "$(<"$state/ui.stamp")" == "$stamp" ]]; then
    exit 0
  fi
fi

resolve_node() {
  if [[ -x /usr/bin/node ]]; then
    printf '%s' /usr/bin/node
    return 0
  fi
  if [[ -x /usr/local/bin/node ]]; then
    printf '%s' /usr/local/bin/node
    return 0
  fi
  local found=""
  if found=$(command -v node 2>/dev/null) && [[ -n "$found" && -x "$found" ]]; then
    printf '%s' "$found"
    return 0
  fi
  if [[ -f "$state/node.path" && ! -L "$state/node.path" ]]; then
    local saved=""
    IFS= read -r saved < "$state/node.path" || saved=""
    if [[ -n "$saved" && "$saved" == /* && "$saved" != *$'\n'* && -x "$saved" ]]; then
      printf '%s' "$saved"
      return 0
    fi
  fi
  local candidate
  for candidate in \
    "$data/mise/shims/node" \
    "${HOME%/}/.local/share/mise/shims/node" \
    "${HOME%/}/.volta/bin/node" \
    "${HOME%/}/.asdf/shims/node"; do
    if [[ -x "$candidate" ]]; then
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
link_tmp="$state/ui.link.tmp"
stamp_tmp="$state/ui.stamp.tmp"
moved_old=0
installed_new=0

cleanup() {
  rm -f -- "$link_tmp" "$stamp_tmp"
  if [[ -n "$stage" && -e "$stage" ]]; then
    rm -rf -- "$stage"
  fi
  if [[ "$moved_old" -eq 1 && "$installed_new" -eq 0 && ! -e "$state/ui" && ! -L "$state/ui" && -d "$state/ui.old" ]]; then
    mv -T "$state/ui.old" "$state/ui" 2>/dev/null || true
  fi
}
trap cleanup EXIT

stage=$(mktemp -d "$state/ui.stage.XXXXXX")
rc=0
"$node_bin" "$root/scripts/overlay.mjs" "$flea_package_ui" "$stage/ui" "$root" 9>&- || rc=$?
if [[ "$rc" -ne 0 ]]; then
  exit "$rc"
fi
if [[ ! -f "$stage/ui/boot/shell.qml" ]]; then
  echo 'flea-omadesign refresh: generated UI is missing boot/shell.qml.' >&2
  exit 1
fi

stage_name=$(basename -- "$stage")
rm -f -- "$link_tmp"
ln -sfn "$stage_name/ui" "$link_tmp"

if [[ -d "$state/ui" && ! -L "$state/ui" ]]; then
  rm -rf -- "$state/ui.old"
  mv -T "$state/ui" "$state/ui.old"
  moved_old=1
fi

mv -Tf "$link_tmp" "$state/ui"
installed_new=1
active_stage="$stage_name"
stage=""

printf '%s\n' "$stamp" > "$stamp_tmp"
mv -f "$stamp_tmp" "$state/ui.stamp"

rm -rf -- "$state/ui.old"
for old_stage in "$state"/ui.stage.*; do
  [[ -e "$old_stage" || -L "$old_stage" ]] || continue
  if [[ "$(basename -- "$old_stage")" != "$active_stage" ]]; then
    rm -rf -- "$old_stage"
  fi
done
