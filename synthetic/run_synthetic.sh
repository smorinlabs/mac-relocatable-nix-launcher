#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d /tmp/exp2-synthetic.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

LAUNCHER="$WORK/reloc-launcher"
clang -O2 -Wall -Wextra -o "$LAUNCHER" "$ROOT/src/launcher.c"
echo "Built launcher: $(wc -c < "$LAUNCHER" | tr -d ' ') bytes"

ORIG_STORE="$WORK/orig/nix/store"
LIB_HASH="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-libgreet-1.0"
APP_HASH="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-app-1.0"
SCR_HASH="cccccccccccccccccccccccccccccccc-script-1.0"

mkdir -p "$ORIG_STORE/$LIB_HASH/lib" "$ORIG_STORE/$APP_HASH/bin" "$ORIG_STORE/$SCR_HASH/bin"

clang -dynamiclib \
  -install_name "$ORIG_STORE/$LIB_HASH/lib/libgreet.dylib" \
  -o "$ORIG_STORE/$LIB_HASH/lib/libgreet.dylib" \
  "$ROOT/synthetic/libgreet.c"

clang \
  -o "$ORIG_STORE/$APP_HASH/bin/app" \
  "$ROOT/synthetic/app.c" \
  "$ORIG_STORE/$LIB_HASH/lib/libgreet.dylib"

# A shebang script using /bin/sh wouldn't test store-relative interp; point #! at our app binary
cat > "$ORIG_STORE/$SCR_HASH/bin/run-via-shebang" <<EOF
#!$ORIG_STORE/$APP_HASH/bin/app
EOF
chmod +x "$ORIG_STORE/$SCR_HASH/bin/run-via-shebang"

mkdir -p "$WORK/moved/nix"
cp -R "$ORIG_STORE" "$WORK/moved/nix/store"
rm -rf "$WORK/orig"

echo ""
echo "=== [Synthetic 1] Wrap relocated store with self-locating Mach-O launchers (no binary patching) ==="
python3 "$ROOT/scripts/wrap_store.py" "$WORK/moved/nix/store" --launcher "$LAUNCHER" --orig-prefix "$ORIG_STORE"

echo ""
echo "=== [Synthetic 2] Verify unpatched hidden binary still has original deleted store path in otool -L ==="
otool -L "$WORK/moved/nix/store/$APP_HASH/bin/.app.real"

echo ""
echo "=== [Synthetic 3] Run wrapped binary from relocated store (expect PASS via DYLD_LIBRARY_PATH) ==="
"$WORK/moved/nix/store/$APP_HASH/bin/app"

echo ""
echo "=== [Synthetic 4] Run wrapped #! script from relocated store (expect PASS) ==="
"$WORK/moved/nix/store/$SCR_HASH/bin/run-via-shebang"

echo ""
echo "=== [Synthetic 5] Move the already-wrapped store a SECOND time to prove location independence ==="
mv "$WORK/moved" "$WORK/moved-again"
"$WORK/moved-again/nix/store/$APP_HASH/bin/app"
"$WORK/moved-again/nix/store/$SCR_HASH/bin/run-via-shebang"
