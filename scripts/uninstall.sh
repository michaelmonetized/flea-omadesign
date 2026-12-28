#!/usr/bin/env bash
set -euo pipefail
unset CDPATH

LEGACY_FLEA_SHA256="1df13acb2da9101f055867b46bc45569a3fadfffe50be1442672eca0493fbf78"

keep_cache=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --keep-cache)
      keep_cache=1
      shift
      ;;
    -h|--help)
      echo 'Usage: uninstall.sh [--keep-cache]'
      exit 0
      ;;
    *)
      echo "Unknown option '$1'. Usage: uninstall.sh [--keep-cache]" >&2
      exit 2
      ;;
  esac
done

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
  echo 'flea-omadesign uninstall: run as your normal user, not root (sudo is used only for system files).' >&2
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
  echo 'flea-omadesign uninstall: HOME must be a valid absolute path.' >&2
  exit 1
fi
home_dir=$(strip_trailing_slashes "$HOME")
if [[ "$home_dir" == "/" ]]; then
  echo 'flea-omadesign uninstall: HOME must be a valid absolute path.' >&2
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

data=$(valid_xdg_dir "${XDG_DATA_HOME:-}" "$home_dir/.local/share")
config=$(valid_xdg_dir "${XDG_CONFIG_HOME:-}" "$home_dir/.config")
cache=$(valid_xdg_dir "${XDG_CACHE_HOME:-}" "$home_dir/.cache")
state="$data/flea-omadesign"
cache_dir="$cache/flea-omadesign"

# Perform privileged system removals first so cancelling sudo leaves user state intact.
if [[ -e /usr/local/bin/oma-preview || -L /usr/local/bin/oma-preview ]]; then
  sudo rm -f -- /usr/local/bin/oma-preview
fi
if [[ -e /usr/share/mime/packages/flea-omadesign.xml || -L /usr/share/mime/packages/flea-omadesign.xml ]]; then
  sudo rm -f -- /usr/share/mime/packages/flea-omadesign.xml
  if command -v update-mime-database >/dev/null 2>&1; then
    sudo update-mime-database /usr/share/mime
  fi
fi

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

launcher="$home_dir/.local/bin/flea"
if is_managed_flea "$launcher"; then
  rm -f -- "$launcher"
elif [[ -e "$launcher" || -L "$launcher" ]]; then
  echo "Note: preserved existing user launcher at $launcher (not managed by flea-omadesign)." >&2
fi

for managed_file in \
  "$data/thumbnailers/omadesign.thumbnailer" \
  "$config/environment.d/90-flea-omadesign.conf"; do
  if [[ -f "$managed_file" || -L "$managed_file" ]]; then
    rm -f -- "$managed_file"
  fi
done

# Clear D-Bus activation env FIRST (without --systemd), then unset from systemd --user.
if command -v dbus-update-activation-environment >/dev/null 2>&1; then
  dbus-update-activation-environment FLEA_UI= FLEA_BIN= 2>/dev/null || true
fi
if command -v systemctl >/dev/null 2>&1; then
  systemctl --user unset-environment FLEA_UI FLEA_BIN 2>/dev/null || true
fi

if [[ -d "$state" && ! -L "$state" && "$state" == /*/flea-omadesign ]] && ! has_dotdot "$state"; then
  if [[ -e "$state/.git" || -L "$state/.git" ]]; then
    echo "flea-omadesign uninstall: refusing to clean git checkout at $state." >&2
    exit 1
  fi
  shopt -s nullglob
  for entry in \
    "$state/plugin" \
    "$state/plugin.old" \
    "$state"/plugin.new.* \
    "$state/plugin.link.tmp" \
    "$state"/.plugin.link.* \
    "$state/ui" \
    "$state/ui.old" \
    "$state/ui.new" \
    "$state"/ui.stage.* \
    "$state/ui.link.tmp" \
    "$state"/.ui.link.* \
    "$state/ui.stamp" \
    "$state/ui.stamp.tmp" \
    "$state"/.ui.stamp.* \
    "$state/notified.stamp" \
    "$state/notified.stamp.tmp" \
    "$state"/.notified.stamp.* \
    "$state/node.path" \
    "$state/node.path.tmp" \
    "$state"/.node.path.* \
    "$state/refresh.lock"; do
    if [[ -L "$entry" ]]; then
      rm -f -- "$entry"
    else
      rm -rf -- "$entry"
    fi
  done
  shopt -u nullglob
  rmdir -- "$state" 2>/dev/null || true
fi

if [[ "$keep_cache" -eq 0 && -d "$cache_dir" && ! -L "$cache_dir" && "$cache_dir" == /*/flea-omadesign ]] && ! has_dotdot "$cache_dir"; then
  if [[ -e "$cache_dir/.git" || -L "$cache_dir/.git" ]]; then
    echo "flea-omadesign uninstall: refusing to clean git checkout at $cache_dir." >&2
    exit 1
  fi
  find -P "${cache_dir:?}" -maxdepth 1 -type f \
    \( -name '*.png' -o -name '*.mp4' -o -name '*.json' -o -name '*.part' \
       -o -name 'preview.lock' -o -name 'thumbnail.lock' -o -name 'cache.lock' \) \
    -delete
  rmdir -- "$cache_dir" 2>/dev/null || true
fi

echo 'The Omadesign adapter is removed; Flea remains the default file manager. Restart any open Flea windows.'
