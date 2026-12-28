#!/usr/bin/env bash
set -euo pipefail
unset CDPATH

LEGACY_FLEA_SHA256="1df13acb2da9101f055867b46bc45569a3fadfffe50be1442672eca0493fbf78"

prebuilt_bin=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --prebuilt-bin)
      if [[ $# -lt 2 || -z "$2" || -n "$prebuilt_bin" ]]; then
        echo 'Usage: install.sh [--prebuilt-bin /abs/path/to/oma-preview]' >&2
        exit 2
      fi
      prebuilt_bin="$2"
      shift 2
      ;;
    -h|--help)
      echo 'Usage: install.sh [--prebuilt-bin /abs/path/to/oma-preview]'
      exit 0
      ;;
    *)
      echo "Unknown option '$1'. Usage: install.sh [--prebuilt-bin /abs/path/to/oma-preview]" >&2
      exit 2
      ;;
  esac
done

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
  echo 'flea-omadesign install: run as your normal user, not root (sudo is used only for system files).' >&2
  exit 1
fi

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
  echo 'flea-omadesign install: HOME must be a valid absolute path.' >&2
  exit 1
fi
home_dir=$(strip_trailing_slashes "$HOME")
if [[ "$home_dir" == "/" ]]; then
  echo 'flea-omadesign install: HOME must be a valid absolute path.' >&2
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
  echo 'flea-omadesign install: FLEA_SYSTEM_BIN must be an absolute path.' >&2
  exit 1
fi
flea_system_bin=$(strip_trailing_slashes "$flea_system_bin")
if [[ "$flea_system_bin" == "/" ]]; then
  echo 'flea-omadesign install: FLEA_SYSTEM_BIN must be an absolute path.' >&2
  exit 1
fi
if [[ "$flea_package_ui" != /* || "$flea_package_ui" == *$'\n'* || "$flea_package_ui" == *$'\r'* ]] || has_dotdot "$flea_package_ui"; then
  echo 'flea-omadesign install: FLEA_PACKAGE_UI must be an absolute path.' >&2
  exit 1
fi
flea_package_ui=$(strip_trailing_slashes "$flea_package_ui")
if [[ "$flea_package_ui" == "/" ]]; then
  echo 'flea-omadesign install: FLEA_PACKAGE_UI must be an absolute path.' >&2
  exit 1
fi

if [[ -n "$prebuilt_bin" ]]; then
  if [[ "$prebuilt_bin" != /* || "$prebuilt_bin" == *$'\n'* || "$prebuilt_bin" == *$'\r'* ]] || has_dotdot "$prebuilt_bin"; then
    echo "flea-omadesign install: --prebuilt-bin must be an absolute, regular, non-symlink executable file: $prebuilt_bin" >&2
    exit 1
  fi
  prebuilt_bin=$(strip_trailing_slashes "$prebuilt_bin")
  if [[ "$prebuilt_bin" == "/" || ! -f "$prebuilt_bin" || -L "$prebuilt_bin" || ! -r "$prebuilt_bin" || ! -x "$prebuilt_bin" ]]; then
    echo "flea-omadesign install: --prebuilt-bin must be an absolute, regular, non-symlink executable file: $prebuilt_bin" >&2
    exit 1
  fi
fi

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
data=$(valid_xdg_dir "${XDG_DATA_HOME:-}" "$home_dir/.local/share")
config=$(valid_xdg_dir "${XDG_CONFIG_HOME:-}" "$home_dir/.config")
state="$data/flea-omadesign"

if [[ "$root" == "$state" || "$root" == "$state/"* ]]; then
  echo "flea-omadesign install: run from a checkout outside $state." >&2
  exit 1
fi
if [[ -L "$state" || ( -e "$state" && ! -d "$state" ) ]]; then
  echo "flea-omadesign install: refusing non-directory or symlinked state path $state." >&2
  exit 1
fi

require_file() {
  local path="$1" msg="$2"
  if [[ ! -e "$path" ]]; then
    echo "flea-omadesign install: $msg ($path)." >&2
    exit 1
  fi
}

require_cmd() {
  local cmd="$1" msg="$2"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "flea-omadesign install: missing '$cmd' ($msg)." >&2
    exit 1
  fi
}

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

if [[ ! -f "$flea_system_bin" || ! -x "$flea_system_bin" ]]; then
  echo "flea-omadesign install: Flea is not installed; this QML adapter currently requires Flea 0.3.x ($flea_system_bin)." >&2
  exit 1
fi
if is_gpui_flea "$flea_system_bin"; then
  echo 'flea-omadesign install: Flea 0.4+ uses the GPUI frontend (flea-gui) and removed FLEA_UI QML overlays; this adapter currently supports QML-era Flea 0.3.x (tested on 0.3.7-2).' >&2
  exit 2
fi
require_file "$flea_package_ui/Preview.qml" 'Packaged Flea UI files are missing'
require_file /usr/bin/prlimit 'util-linux (/usr/bin/prlimit) is required'
require_file /usr/bin/env 'coreutils (/usr/bin/env) is required'
require_cmd ffmpeg 'install ffmpeg with libx264 for motion previews'
require_cmd flock 'install util-linux for lock coordination'
require_cmd sudo 'sudo is required to install /usr/local/bin/oma-preview and MIME rules'
require_cmd update-mime-database 'install shared-mime-info'
if [[ -z "$prebuilt_bin" ]]; then
  require_cmd git 'install git to fetch pinned Omadesign v0.6.3'
  require_cmd cargo 'install the Rust toolchain to build oma-preview'
fi

if [[ -f /usr/bin/node && -x /usr/bin/node ]]; then
  node_bin=/usr/bin/node
elif [[ -f /usr/local/bin/node && -x /usr/local/bin/node ]]; then
  node_bin=/usr/local/bin/node
elif node_bin=$(type -P node 2>/dev/null) && [[ -n "$node_bin" && -f "$node_bin" && -x "$node_bin" ]]; then
  :
else
  echo 'flea-omadesign install: Node.js is required for the Flea UI adapter.' >&2
  exit 1
fi

probe_dir=""
plugin_stage=""
link_dir=""
node_tmp=""
thumb_tmp=""
launcher_tmp=""
env_tmp=""
moved_old_plugin=0
installed_new_plugin=0
cleanup_done=0
cleanup() {
  local rc=$?
  if (( cleanup_done == 1 )); then
    return "$rc"
  fi
  cleanup_done=1
  set +e
  if [[ -n "$probe_dir" && ! -L "$probe_dir" && -d "$probe_dir" ]]; then
    rm -rf -- "$probe_dir"
  fi
  if [[ -n "$link_dir" && ! -L "$link_dir" && -d "$link_dir" ]]; then
    rm -rf -- "$link_dir"
  fi
  if [[ -n "$node_tmp" ]]; then
    rm -f -- "$node_tmp"
  fi
  if [[ -n "$thumb_tmp" ]]; then
    rm -f -- "$thumb_tmp"
  fi
  if [[ -n "$launcher_tmp" ]]; then
    rm -f -- "$launcher_tmp"
  fi
  if [[ -n "$env_tmp" ]]; then
    rm -f -- "$env_tmp"
  fi
  if [[ -n "$plugin_stage" && ! -L "$plugin_stage" && -d "$plugin_stage" ]]; then
    if [[ "$(readlink -- "$state/plugin" 2>/dev/null || true)" != "$(basename -- "$plugin_stage")" ]]; then
      rm -rf -- "$plugin_stage"
    fi
  fi
  if [[ "$moved_old_plugin" -eq 1 && "$installed_new_plugin" -eq 0 && ! -e "$state/plugin" && ! -L "$state/plugin" && -d "$state/plugin.old" && ! -L "$state/plugin.old" ]]; then
    mv -T -- "$state/plugin.old" "$state/plugin" 2>/dev/null || true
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

# Fail fast if the installed Flea UI changed before spending time on a Rust build.
probe_dir=$(mktemp -d)
"$node_bin" "$root/scripts/overlay.mjs" "$flea_package_ui" "$probe_dir/ui" "$root"
rm -rf -- "$probe_dir"
probe_dir=""

if [[ -n "$prebuilt_bin" ]]; then
  echo "flea-omadesign install: using prebuilt renderer $prebuilt_bin (bypassing scripts/build.sh)." >&2
  built_bin="$prebuilt_bin"
else
  "$root/scripts/build.sh"
  built_bin="$root/.build/target/release/oma-preview"
fi

refuse_unsafe_target_file() {
  local target="$1"
  if [[ -L "$target" || ( -e "$target" && ! -f "$target" ) ]]; then
    echo "flea-omadesign install: refusing symlinked or non-regular target file $target." >&2
    exit 1
  fi
}

install -dm700 -- "$state"
if [[ -L "$state" || ! -d "$state" ]]; then
  echo "flea-omadesign install: refusing non-directory or symlinked state path $state." >&2
  exit 1
fi
mkdir -p -- "$data/thumbnailers" "$home_dir/.local/bin" "$config/environment.d"

# Stage ONLY runtime files and atomically swap $state/plugin under refresh.lock.
plugin_stage=$(mktemp -d -- "$state/plugin.new.XXXXXX")
mkdir -p -- "$plugin_stage/scripts" "$plugin_stage/ui"
install -m755 -- "$root/scripts/flea" "$plugin_stage/scripts/flea"
install -m755 -- "$root/scripts/refresh.sh" "$plugin_stage/scripts/refresh.sh"
install -m644 -- "$root/scripts/overlay.mjs" "$plugin_stage/scripts/overlay.mjs"
install -m644 -- \
  "$root/ui/OmaQueue.js" \
  "$root/ui/OmaRender.qml" \
  "$root/ui/OmaThumbnail.qml" \
  "$root/ui/PreviewOma.qml" \
  "$plugin_stage/ui/"

plugin_stage_name=$(basename -- "$plugin_stage")
if [[ -L "$state/refresh.lock" || ( -e "$state/refresh.lock" && ! -f "$state/refresh.lock" ) ]]; then
  echo "flea-omadesign install: refusing symlinked or non-regular lock $state/refresh.lock." >&2
  exit 1
fi
exec 9>"$state/refresh.lock"
flock 9
if [[ ! -e "$state/plugin" && ! -L "$state/plugin" && -d "$state/plugin.old" && ! -L "$state/plugin.old" ]]; then
  mv -T -- "$state/plugin.old" "$state/plugin"
fi
link_dir=$(mktemp -d -- "$state/.plugin.link.XXXXXX")
ln -s -- "$plugin_stage_name" "$link_dir/plugin"
if [[ -d "$state/plugin" && ! -L "$state/plugin" ]]; then
  rm -rf -- "$state/plugin.old"
  mv -T -- "$state/plugin" "$state/plugin.old"
  moved_old_plugin=1
fi
mv -Tf -- "$link_dir/plugin" "$state/plugin"
installed_new_plugin=1
rmdir -- "$link_dir" 2>/dev/null || true
link_dir=""
plugin_stage=""
rm -rf -- "$state/plugin.old" || true
for old_plugin in "$state"/plugin.new.*; do
  [[ -e "$old_plugin" || -L "$old_plugin" ]] || continue
  if [[ "$(basename -- "$old_plugin")" != "$plugin_stage_name" ]]; then
    if [[ -L "$old_plugin" ]]; then
      rm -f -- "$old_plugin" || true
    else
      rm -rf -- "$old_plugin" || true
    fi
  fi
done
exec 9>&-

# Persist a stable Node.js path for systemd/D-Bus refreshes when /usr/bin/node is absent.
saved_node="$node_bin"
if [[ "$saved_node" == */mise/installs/* ]]; then
  mise_shim="${saved_node%/mise/installs/*}/mise/shims/node"
  if [[ -f "$mise_shim" && -x "$mise_shim" ]]; then
    saved_node="$mise_shim"
  fi
fi
refuse_unsafe_target_file "$state/node.path"
node_tmp=$(mktemp -- "$state/.node.path.XXXXXX")
printf '%s\n' "$saved_node" > "$node_tmp"
chmod 0600 -- "$node_tmp"
mv -Tf -- "$node_tmp" "$state/node.path"
node_tmp=""

# Build the user-owned UI overlay before touching system binaries, launcher, or env.
"$state/plugin/scripts/refresh.sh" --force

sudo install -o root -g root -Dm755 -- "$built_bin" /usr/local/bin/oma-preview
sudo install -o root -g root -Dm644 -- "$root/packaging/omadesign.xml" /usr/share/mime/packages/flea-omadesign.xml
sudo update-mime-database /usr/share/mime

refuse_unsafe_target_file "$data/thumbnailers/omadesign.thumbnailer"
thumb_tmp=$(mktemp -- "$data/thumbnailers/.omadesign.thumbnailer.XXXXXX")
cat > "$thumb_tmp" <<'ENTRY'
[Thumbnailer Entry]
TryExec=/usr/local/bin/oma-preview
Exec=/usr/bin/env RAYON_NUM_THREADS=2 MALLOC_ARENA_MAX=2 /usr/local/bin/oma-preview thumbnail --input %i --output %o --size %s
MimeType=application/x-omadesign;
ENTRY
chmod 0644 -- "$thumb_tmp"
mv -Tf -- "$thumb_tmp" "$data/thumbnailers/omadesign.thumbnailer"
thumb_tmp=""

is_managed_flea() {
  local target="$1"
  [[ -f "$target" && ! -L "$target" && -r "$target" ]] || return 1
  if grep -Fqx -- '# Managed by flea-omadesign' "$target"; then
    return 0
  fi
  local hash
  hash=$(sha256sum -- "$target" | awk '{print $1}')
  [[ "$hash" == "$LEGACY_FLEA_SHA256" ]]
}

stamp_flea_launcher() {
  local src="$1" dst="$2" default_state="$3"
  local escaped="${default_state//\'/\'\\\'\'}"
  local line stamped=0
  : > "$dst"
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" == 'DEFAULT_STATE=""' ]]; then
      printf "DEFAULT_STATE='%s'\n" "$escaped" >> "$dst"
      stamped=$((stamped + 1))
    else
      printf '%s\n' "$line" >> "$dst"
    fi
  done < "$src"
  if (( stamped != 1 )); then
    echo "flea-omadesign install: unexpected DEFAULT_STATE placeholder count ($stamped) in $src." >&2
    return 1
  fi
}

launcher="$home_dir/.local/bin/flea"
if [[ ! -e "$launcher" && ! -L "$launcher" ]] || is_managed_flea "$launcher"; then
  launcher_tmp=$(mktemp -- "$home_dir/.local/bin/.flea.XXXXXX")
  stamp_flea_launcher "$root/scripts/flea" "$launcher_tmp" "$state"
  chmod 0755 -- "$launcher_tmp"
  mv -Tf -- "$launcher_tmp" "$launcher"
  launcher_tmp=""
  flea_bin="$launcher"
  if [[ "$(type -P flea 2>/dev/null || true)" != "$launcher" ]]; then
    echo "Note: ensure $home_dir/.local/bin precedes /usr/bin in PATH so shell launches use the Omadesign adapter." >&2
  fi
else
  flea_bin="$state/plugin/scripts/flea"
  echo "Note: preserved existing user launcher at $launcher; configured FLEA_BIN=$flea_bin for desktop/D-Bus launches." >&2
fi

escape_envd() {
  local s="$1"
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//\`/\\\`}
  s=${s//\$/\$\$}
  printf '%s' "$s"
}

refuse_unsafe_target_file "$config/environment.d/90-flea-omadesign.conf"
env_tmp=$(mktemp -- "$config/environment.d/.90-flea-omadesign.conf.XXXXXX")
printf 'FLEA_UI="%s"\nFLEA_BIN="%s"\n' \
  "$(escape_envd "$state/ui")" \
  "$(escape_envd "$flea_bin")" > "$env_tmp"
chmod 0644 -- "$env_tmp"
mv -Tf -- "$env_tmp" "$config/environment.d/90-flea-omadesign.conf"
env_tmp=""

env_updated=1
if command -v systemctl >/dev/null 2>&1; then
  systemctl --user set-environment "FLEA_UI=$state/ui" "FLEA_BIN=$flea_bin" 2>/dev/null || env_updated=0
else
  env_updated=0
fi
if command -v dbus-update-activation-environment >/dev/null 2>&1; then
  dbus-update-activation-environment "FLEA_UI=$state/ui" "FLEA_BIN=$flea_bin" 2>/dev/null || env_updated=0
else
  env_updated=0
fi
if [[ "$env_updated" -eq 0 ]]; then
  echo "Note: no active user systemd/D-Bus session was updated; $config/environment.d/90-flea-omadesign.conf will apply on next login." >&2
fi

if command -v update-desktop-database >/dev/null 2>&1 && [[ -d "$data/applications" ]]; then
  update-desktop-database "$data/applications"
fi

echo 'Omadesign thumbnails, column previews, and Space Quick Look are installed. Restart any open Flea windows.'
