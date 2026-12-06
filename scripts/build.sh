#!/usr/bin/env bash
set -euo pipefail

OMADESIGN_REPO="https://github.com/michaelmonetized/omadesign.git"
OMADESIGN_TAG="v0.6.3"
OMADESIGN_COMMIT="5f3958b3b088ec8168ec6b5e77aa97d7e19be7ef"

for tool in git cargo; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "flea-omadesign build: missing required tool '$tool'." >&2
    exit 1
  fi
done

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
source_dir="$root/.build/omadesign"
mkdir -m 700 -p "$root/artifacts/tmp" "$root/.build"
chmod 700 "$root/artifacts/tmp" "$root/.build"

export TMPDIR="$root/artifacts/tmp"
export CARGO_TARGET_DIR="$root/.build/target"
export CARGO_HOME="${CARGO_HOME:-$root/.build/cargo-home}"

tmp_clone=""
cleanup() {
  if [[ -n "$tmp_clone" && -e "$tmp_clone" ]]; then
    rm -rf -- "$tmp_clone"
  fi
}
trap cleanup EXIT

if [[ ! -d "$source_dir/.git" ]]; then
  tmp_clone=$(mktemp -d "$root/.build/omadesign.tmp.XXXXXX")
  git -c core.hooksPath=/dev/null \
      -c transfer.fsckObjects=true \
      -c protocol.file.allow=never \
      -C "$tmp_clone" init -q
  git -c core.hooksPath=/dev/null \
      -c transfer.fsckObjects=true \
      -c protocol.file.allow=never \
      -C "$tmp_clone" fetch --depth 1 "$OMADESIGN_REPO" "$OMADESIGN_COMMIT"
  fetched=$(git -C "$tmp_clone" rev-parse FETCH_HEAD)
  if [[ "$fetched" != "$OMADESIGN_COMMIT" ]]; then
    echo "flea-omadesign build: fetched commit $fetched does not match pinned Omadesign $OMADESIGN_TAG ($OMADESIGN_COMMIT)." >&2
    exit 1
  fi
  git -c core.hooksPath=/dev/null -C "$tmp_clone" checkout -q --detach "$OMADESIGN_COMMIT"
  if [[ -e "$source_dir" || -L "$source_dir" ]] && [[ ! -d "$source_dir/.git" ]]; then
    [[ "$source_dir" == "$root/.build/omadesign" ]]
    rm -rf -- "${source_dir:?}"
  fi
  mv -T "$tmp_clone" "$source_dir"
  tmp_clone=""
fi

actual=$(git -C "$source_dir" rev-parse HEAD)
if [[ "$actual" != "$OMADESIGN_COMMIT" ]]; then
  echo "flea-omadesign build: expected pinned Omadesign $OMADESIGN_TAG ($OMADESIGN_COMMIT), found $actual. Remove .build/omadesign and rerun ./scripts/install.sh." >&2
  exit 1
fi

if ! git -C "$source_dir" diff --quiet HEAD; then
  echo "flea-omadesign build: .build/omadesign has modified tracked files. Remove .build/omadesign and rerun ./scripts/install.sh." >&2
  exit 1
fi

rm -rf -- "$source_dir/src/bin/oma-preview.rs" "$source_dir/src/bin/oma_preview"
dirty=$(git -C "$source_dir" status --porcelain --ignored=matching)
if [[ -n "$dirty" ]]; then
  echo "flea-omadesign build: .build/omadesign contains unexpected files. Remove .build/omadesign and rerun ./scripts/install.sh." >&2
  exit 1
fi

cp "$root/renderer/oma-preview.rs" "$source_dir/src/bin/oma-preview.rs"
cp -r "$root/renderer/oma_preview" "$source_dir/src/bin/oma_preview"
cargo build --manifest-path "$source_dir/Cargo.toml" --release --locked --bin oma-preview
