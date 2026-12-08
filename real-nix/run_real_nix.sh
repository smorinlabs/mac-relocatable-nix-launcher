#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d /tmp/exp2-real-nix.XXXXXX)"
trap 'chmod -R u+w "$WORK" 2>/dev/null || true; rm -rf "$WORK"' EXIT

LAUNCHER="$WORK/reloc-launcher"
clang -O2 -Wall -Wextra -o "$LAUNCHER" "$ROOT/src/launcher.c"

JQ_BIN="${JQ_BIN:-$(ls -d /nix/store/*-jq-*-bin | head -n 1)}"
BASH_PKG="${BASH_PKG:-$(for d in /nix/store/*-bash-interactive-*; do [[ -x "$d/bin/bash" ]] && { echo "$d"; break; }; done)}"
SANDBOX_PROFILE='(version 1)(allow default)(deny file-read* (subpath "/nix/store"))(deny process-exec* (subpath "/nix/store"))'

RELOC_STORE="$WORK/moved/nix/store"
mkdir -p "$RELOC_STORE"

for p in $(nix-store -qR "$JQ_BIN" "$BASH_PKG"); do
  base="$(basename "$p")"
  [[ ! -e "$RELOC_STORE/$base" ]] && cp -R "$p" "$RELOC_STORE/$base"
done
chmod -R u+w "$RELOC_STORE"

JQ_BASE="$(basename "$JQ_BIN")"
BASH_BASE="$(basename "$BASH_PKG")"

# Create a real Nix-style #! bash script that invokes relocated jq relative to itself
SCR_DIR="$RELOC_STORE/dddddddddddddddddddddddddddddddd-demo-script/bin"
mkdir -p "$SCR_DIR"
cat > "$SCR_DIR/demo.sh" <<EOF
#!$BASH_PKG/bin/bash
set -euo pipefail
SELF_DIR="\$(cd "\$(dirname "\$0")" && pwd)"
echo '{"mode":"launcher","bash":"'"\$BASH_VERSION"'"}' | "\$SELF_DIR/../../$JQ_BASE/bin/jq" -c .
EOF
chmod +x "$SCR_DIR/demo.sh"

# Create a nested script whose #! points to our wrapped demo.sh (tests XNU's recursive shebang rule!)
cat > "$SCR_DIR/caller.sh" <<EOF
#!$SCR_DIR/demo.sh
EOF
chmod +x "$SCR_DIR/caller.sh"

echo "=== [Real Nix 1] Wrap jq, bash, and demo.sh without patching any Mach-O binaries ==="
python3 "$ROOT/scripts/wrap_store.py" "$RELOC_STORE" --launcher "$LAUNCHER" --orig-prefix /nix/store

echo ""
echo "=== [Real Nix 2] Run unpatched wrapped jq under sandbox blocking /nix/store (expect PASS) ==="
OUT_JQ=$(echo '{"ok":"launcher-jq"}' | sandbox-exec -p "$SANDBOX_PROFILE" env DYLD_PRINT_LIBRARIES=1 "$RELOC_STORE/$JQ_BASE/bin/jq" -r .ok 2>"$WORK/dyld-jq.log")
echo "jq_output=$OUT_JQ"
grep -vE '/usr/lib/|/System/' "$WORK/dyld-jq.log"
NIX_HITS=$(grep -c ' /nix/store/' "$WORK/dyld-jq.log" || true)
echo "real_nix_store_loads=$NIX_HITS"
test "$OUT_JQ" = "launcher-jq"
test "$NIX_HITS" -eq 0

echo ""
echo "=== [Real Nix 3] Run wrapped #! bash script invoking wrapped jq under sandbox blocking /nix/store (expect PASS) ==="
OUT_SCR=$(sandbox-exec -p "$SANDBOX_PROFILE" "$SCR_DIR/demo.sh")
echo "script_output=$OUT_SCR"

echo ""
echo "=== [Real Nix 4] SIP child-process boundary test: /bin/sh strips DYLD_LIBRARY_PATH ==="
SIP_ENV=$(sandbox-exec -p "$SANDBOX_PROFILE" "$RELOC_STORE/$BASH_BASE/bin/bash" -c '/bin/sh -c "echo DYLD=\${DYLD_LIBRARY_PATH:-STRIPPED}"')
echo "inside_sip_bin_sh: $SIP_ENV"
SIP_REENTER=$(sandbox-exec -p "$SANDBOX_PROFILE" "$RELOC_STORE/$BASH_BASE/bin/bash" -c "/bin/sh -c 'printf %s \"{\\\"sip\\\":\\\"survived\\\"}\" | \"$RELOC_STORE/$JQ_BASE/bin/jq\" -r .sip'")
echo "wrapped_jq_invoked_by_sip_bin_sh: $SIP_REENTER"
test "$SIP_REENTER" = "survived"

echo ""
echo "=== [Real Nix 5] Bonus: because demo.sh is now a Mach-O launcher, XNU accepts #! pointing to it! ==="
OUT_NESTED=$(sandbox-exec -p "$SANDBOX_PROFILE" "$SCR_DIR/caller.sh")
echo "nested_shebang_output=$OUT_NESTED"
