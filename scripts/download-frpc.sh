#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${FRP_VERSION:-0.70.0}"
ARCH="${FRP_ARCH:-arm64}"
DEST="$ROOT/bin/frp"

if [ "$ARCH" != "arm64" ]; then
  echo "Mac MCP currently supports Apple Silicon (arm64) builds only." >&2
  exit 1
fi

ARCHIVE="frp_${VERSION}_darwin_${ARCH}.tar.gz"
URL="https://github.com/fatedier/frp/releases/download/v${VERSION}/${ARCHIVE}"
EXPECTED_SHA256="bb9cc92548cf7f304722beb244dc8a9b1fd3139e508309c8de6b780e2a166eba"

if [ -x "$DEST/frpc" ] && [ -f "$DEST/LICENSE" ]; then
  exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
curl --fail --location --retry 3 --output "$TMP/$ARCHIVE" "$URL"
ACTUAL_SHA256="$(shasum -a 256 "$TMP/$ARCHIVE" | awk '{print $1}')"
if [ "$ACTUAL_SHA256" != "$EXPECTED_SHA256" ]; then
  echo "frpc checksum mismatch: expected $EXPECTED_SHA256, got $ACTUAL_SHA256" >&2
  exit 1
fi

tar -xzf "$TMP/$ARCHIVE" -C "$TMP"
mkdir -p "$DEST"
install -m 0755 "$TMP/frp_${VERSION}_darwin_${ARCH}/frpc" "$DEST/frpc"
install -m 0644 "$TMP/frp_${VERSION}_darwin_${ARCH}/LICENSE" "$DEST/LICENSE"
echo "Downloaded frpc v${VERSION} for ${ARCH}."
