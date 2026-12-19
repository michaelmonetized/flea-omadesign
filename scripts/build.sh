#!/usr/bin/env bash
set -euo pipefail

unset CDPATH GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR \
  GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX \
  GIT_EXTERNAL_DIFF GIT_CONFIG GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM \
  GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT GIT_NAMESPACE GIT_GRAFT_FILE \
  GIT_SHALLOW_FILE GIT_EXEC_PATH
for _git_cfg_var in "${!GIT_CONFIG_KEY_@}" "${!GIT_CONFIG_VALUE_@}"; do
  unset "$_git_cfg_var"
done
unset _git_cfg_var

OMADESIGN_REPO="https://github.com/HurleyUS/omadesign.git"
OMADESIGN_TAG="v0.6.3"
OMADESIGN_COMMIT="5f3958b3b088ec8168ec6b5e77aa97d7e19be7ef"

CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-2}"
if [[ ! "$CARGO_BUILD_JOBS" =~ ^[1-9][0-9]*$ ]]; then
  echo "flea-omadesign build: CARGO_BUILD_JOBS must be a positive integer (got '$CARGO_BUILD_JOBS')." >&2
  exit 1
fi
export CARGO_BUILD_JOBS

SCRIPT_SOURCE="${BASH_SOURCE[0]}"
if [[ ! -f "$SCRIPT_SOURCE" || -L "$SCRIPT_SOURCE" ]]; then
  echo "flea-omadesign build: refusing missing or symlinked script path '$SCRIPT_SOURCE'." >&2
  exit 1
fi

root=$(cd -- "$(dirname -- "$SCRIPT_SOURCE")/.." && pwd -P)
if [[ -z "$root" || "$root" == "/" ]]; then
  echo "flea-omadesign build: invalid checkout root '$root'." >&2
  exit 1
fi

for tool in git cargo; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "flea-omadesign build: missing required tool '$tool'." >&2
    exit 1
  fi
done

tmp_clone=""
CLEANUP_DONE=0
safe_rm_dir() {
  local d="$1"
  if [[ -n "$d" && "$d" == /* && "$d" != "/" && ! -L "$d" && -d "$d" ]]; then
    find "$d" -type d ! -perm -u+rwx -exec chmod u+rwx -- {} \; 2>/dev/null || true
    rm -rf -- "$d"
  fi
}
cleanup() {
  local rc=$?
  if (( CLEANUP_DONE == 1 )); then
    return "$rc"
  fi
  CLEANUP_DONE=1
  set +e
  safe_rm_dir "${tmp_clone:-}"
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

reject_symlink_or_nondir() {
  local path="$1"
  if [[ -L "$path" ]]; then
    echo "flea-omadesign build: refusing symlinked path '$path'." >&2
    exit 1
  fi
  if [[ -e "$path" && ! -d "$path" ]]; then
    echo "flea-omadesign build: refusing non-directory path '$path'." >&2
    exit 1
  fi
}

require_regular_dir() {
  local path="$1"
  if [[ -L "$path" || ! -d "$path" ]]; then
    echo "flea-omadesign build: expected regular non-symlink directory at '$path'." >&2
    exit 1
  fi
}

source_dir="$root/.build/omadesign"
target_dir="$root/.build/target"

reject_symlink_or_nondir "$root/.build"
reject_symlink_or_nondir "$root/artifacts"
reject_symlink_or_nondir "$root/artifacts/tmp"
reject_symlink_or_nondir "$source_dir"
reject_symlink_or_nondir "$source_dir/.git"
reject_symlink_or_nondir "$target_dir"

if [[ -z "${CARGO_HOME:-}" ]]; then
  CARGO_HOME="$root/.build/cargo-home"
  reject_symlink_or_nondir "$CARGO_HOME"
else
  cargo_home_trimmed="$CARGO_HOME"
  while [[ "$cargo_home_trimmed" != "/" && "$cargo_home_trimmed" == */ ]]; do
    cargo_home_trimmed="${cargo_home_trimmed%/}"
  done
  if [[ ( -e "$cargo_home_trimmed" || -L "$cargo_home_trimmed" ) && ! -d "$cargo_home_trimmed" ]]; then
    echo "flea-omadesign build: CARGO_HOME exists and is not a directory: '$CARGO_HOME'." >&2
    exit 1
  fi
fi

if [[ ! -f "$root/renderer/oma-preview.rs" || -L "$root/renderer/oma-preview.rs" ]]; then
  echo "flea-omadesign build: missing or symlinked renderer source '$root/renderer/oma-preview.rs'." >&2
  exit 1
fi
if [[ ! -d "$root/renderer/oma_preview" || -L "$root/renderer/oma_preview" ]]; then
  echo "flea-omadesign build: missing or symlinked renderer directory '$root/renderer/oma_preview'." >&2
  exit 1
fi

mkdir -m 700 -p -- "$root/artifacts" "$root/artifacts/tmp" "$root/.build"
require_regular_dir "$root/artifacts"
require_regular_dir "$root/artifacts/tmp"
require_regular_dir "$root/.build"
chmod 700 -- "$root/artifacts/tmp" "$root/.build"

export TMPDIR="$root/artifacts/tmp"
export TMP="$TMPDIR"
export TEMP="$TMPDIR"
export CARGO_TARGET_DIR="$target_dir"
export CARGO_HOME

git_safe=(git -c core.hooksPath=/dev/null -c core.fsmonitor=false)

if [[ ! -d "$source_dir/.git" ]]; then
  if [[ -e "$source_dir" || -L "$source_dir" ]]; then
    echo "flea-omadesign build: unexpected path at $source_dir without .git. Remove .build/omadesign and rerun ./scripts/install.sh." >&2
    exit 1
  fi
  tmp_clone=$(mktemp -d -- "$root/.build/omadesign.tmp.XXXXXX")
  "${git_safe[@]}" \
      -c transfer.fsckObjects=true \
      -c protocol.file.allow=never \
      -C "$tmp_clone" init -q
  "${git_safe[@]}" \
      -c transfer.fsckObjects=true \
      -c protocol.file.allow=never \
      -C "$tmp_clone" fetch --depth 1 "$OMADESIGN_REPO" "$OMADESIGN_COMMIT"
  fetched=$("${git_safe[@]}" -C "$tmp_clone" rev-parse FETCH_HEAD)
  if [[ "$fetched" != "$OMADESIGN_COMMIT" ]]; then
    echo "flea-omadesign build: fetched commit $fetched does not match pinned Omadesign $OMADESIGN_TAG ($OMADESIGN_COMMIT)." >&2
    exit 1
  fi
  "${git_safe[@]}" -C "$tmp_clone" checkout -q --detach "$OMADESIGN_COMMIT"
  mv -T -- "$tmp_clone" "$source_dir"
  tmp_clone=""
fi

require_regular_dir "$source_dir"
require_regular_dir "$source_dir/.git"

actual=$("${git_safe[@]}" -C "$source_dir" rev-parse HEAD)
if [[ "$actual" != "$OMADESIGN_COMMIT" ]]; then
  echo "flea-omadesign build: expected pinned Omadesign $OMADESIGN_TAG ($OMADESIGN_COMMIT), found $actual. Remove .build/omadesign and rerun ./scripts/install.sh." >&2
  exit 1
fi

if ! "${git_safe[@]}" -C "$source_dir" diff --quiet HEAD; then
  echo "flea-omadesign build: .build/omadesign has modified tracked files. Remove .build/omadesign and rerun ./scripts/install.sh." >&2
  exit 1
fi

require_regular_dir "$source_dir/src"
require_regular_dir "$source_dir/src/bin"

rm -rf -- "$source_dir/src/bin/oma-preview.rs" "$source_dir/src/bin/oma_preview"
dirty=$("${git_safe[@]}" -C "$source_dir" status --porcelain --ignored=matching)
if [[ -n "$dirty" ]]; then
  echo "flea-omadesign build: .build/omadesign contains unexpected files. Remove .build/omadesign and rerun ./scripts/install.sh." >&2
  exit 1
fi

cp -- "$root/renderer/oma-preview.rs" "$source_dir/src/bin/oma-preview.rs"
cp -RP -- "$root/renderer/oma_preview" "$source_dir/src/bin/oma_preview"
cargo build --manifest-path "$source_dir/Cargo.toml" --release --locked --bin oma-preview
