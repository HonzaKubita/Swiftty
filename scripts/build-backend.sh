#!/usr/bin/env bash
# Build swiftty-backend (Go) for every machine Swiftty can put it on:
# build/backend/swiftty-backend-<os>-<arch>. Needs Go (brew install go).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/backend"
mkdir -p "$OUT"
cd "$ROOT/backend"
for target in darwin/arm64 darwin/amd64 linux/amd64 linux/arm64; do
  os="${target%/*}" arch="${target#*/}"
  CGO_ENABLED=0 GOOS="$os" GOARCH="$arch" go build -trimpath -ldflags "-s -w" -o "$OUT/swiftty-backend-$os-$arch" .
done
ls -l "$OUT" | awk 'NR>1 {print $5, $9}'
