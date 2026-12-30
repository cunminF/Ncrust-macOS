#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

UPSTREAM_REPO="${NCRUST_SPEC_UPSTREAM_REPO:-https://github.com/GuitaristRin/Ncrust.git}"
UPSTREAM_REF="${NCRUST_SPEC_UPSTREAM_REF:-CrateStack-20261210A}"

DEST="$ROOT_DIR/spec/fixtures"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "Fetching spec/fixtures from $UPSTREAM_REPO (ref: $UPSTREAM_REF) ..."
git -c advice.detachedHead=false clone --quiet --depth 1 --filter=blob:none --sparse \
    --branch "$UPSTREAM_REF" "$UPSTREAM_REPO" "$TMP_DIR/repo"
git -C "$TMP_DIR/repo" sparse-checkout set spec/fixtures

if [ ! -d "$TMP_DIR/repo/spec/fixtures/crypto" ]; then
    echo "error: 上游 $UPSTREAM_REPO 的 $UPSTREAM_REF 中未找到 spec/fixtures" >&2
    exit 1
fi

mkdir -p "$ROOT_DIR/spec"
rm -rf "$DEST"
cp -R "$TMP_DIR/repo/spec/fixtures" "$DEST"
git -C "$TMP_DIR/repo" rev-parse HEAD > "$ROOT_DIR/spec/.upstream-rev"

echo "Done: $DEST"
echo "Upstream commit: $(cat "$ROOT_DIR/spec/.upstream-rev") ($UPSTREAM_REF)"
echo "注意：spec/ 已被 .gitignore 忽略，只是本地测试缓存，不会提交到本仓库。"
