#!/bin/bash
# =============================================================
# setup-metal-toolchain.sh
# Install Apple's Metal.xctoolchain on a Mac with CommandLineTools only
# (no full Xcode, no Apple ID) for the oMLX custom kernel build.
#
# Apple publishes the Metal toolchain as the MobileAsset
# com.apple.MobileAsset.MetalToolchain in its gdmf catalogue. This script
# fetches that asset, decrypts it with macOS's aea, extracts the DMG with
# scripts/lib/extract_apple_archive.py, and installs:
#   /Library/Developer/Toolchains/Metal.xctoolchain
#   /Library/Developer/CommandLineTools/usr/bin/metal -> .../Metal.xctoolchain/usr/bin/metal
# so `xcrun -sdk macosx metal` resolves without any Xcode.app.
#
# Usage:
#   ./scripts/setup-metal-toolchain.sh [BUILD]   # default 27B47 (metal 32023.922.4)
# Needs sudo for the /Library install.
# =============================================================

set -euo pipefail

BUILD="${1:-27B47}"
AUDIENCE="02d8e57e-dd1c-4090-aa50-b4ed2aef0062"
ASSET_TYPE="com.apple.MobileAsset.MetalToolchain"
GDMF="https://gdmf.apple.com/v2/assets"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
EXTRACTOR="$SCRIPT_DIR/lib/extract_apple_archive.py"
DEST="/Library/Developer/Toolchains/Metal.xctoolchain"
CLT_METAL="/Library/Developer/CommandLineTools/usr/bin/metal"

for tool in curl aea hdiutil xcrun shasum; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing required tool: $tool" >&2; exit 1; }
done
[ -f "$EXTRACTOR" ] || { echo "missing $EXTRACTOR" >&2; exit 1; }

WORK="$(mktemp -d /tmp/metal-toolchain.XXXXXX)"
MNT="$WORK/mnt"
cleanup() {
  if [ -d "$MNT" ]; then
    hdiutil detach "$MNT" >/dev/null 2>&1 || hdiutil detach -force "$MNT" >/dev/null 2>&1 || true
  fi
  rm -rf "$WORK" 2>/dev/null || true
}
trap cleanup EXIT

echo "== querying Apple gdmf for $ASSET_TYPE build $BUILD"
BODY="$(printf '{"AssetAudience":"%s","AssetType":"%s","ClientVersion":2,"CertIssuanceDay":"2023-12-10","RequestedBuild":"%s","Build":"%s","BuildVersion":"%s"}' "$AUDIENCE" "$ASSET_TYPE" "$BUILD" "$BUILD" "$BUILD")"
curl -fsS -m 30 -H 'Content-Type: application/json' -X POST --data "$BODY" "$GDMF" -o "$WORK/gdmf.jwt"

# Decode the JWT payload (no verification needed: the URLs are on Apple's CDN,
# the payload only chooses which asset and key to use).
python3 - "$WORK/gdmf.jwt" "$WORK/asset.json" <<'PY'
import base64, json, sys
t = open(sys.argv[1]).read().strip()
p = t.split(".")[1]
p += "=" * (-len(p) % 4)
d = json.loads(base64.urlsafe_b64decode(p))
assets = d.get("Assets") or []
if not assets:
    sys.exit("gdmf returned no asset: %s" % (d.get("Message") or d))
open(sys.argv[2], "w").write(json.dumps(assets[0]))
PY

read_fields() {
  python3 - "$WORK/asset.json" "$1" <<'PY'
import json, sys
a = json.load(open(sys.argv[1]))
k = sys.argv[2]
v = a.get(k)
if k == "url":
    v = (a.get("__BaseURL") or "") + (a.get("__RelativePath") or "")
print("" if v is None else v)
PY
}

URL="$(read_fields url)"
SIZE="$(read_fields _DownloadSize)"
KEYB64="$(read_fields ArchiveDecryptionKey)"
MEAS_ALG="$(read_fields _MeasurementAlgorithm)"
MEAS="$(read_fields _Measurement)"

echo "== downloading $SIZE bytes from Apple CDN"
curl -fsSL --retry 3 -o "$WORK/metal.aar" "$URL"
GOT="$(stat -f%z "$WORK/metal.aar")"
[ "$GOT" = "$SIZE" ] || { echo "size mismatch: got $GOT, expected $SIZE" >&2; exit 1; }
if [ "$MEAS_ALG" = "SHA-1" ] && [ -n "$MEAS" ]; then
  WANT="$(printf '%s' "$MEAS" | base64 -D | xxd -p | tr -d '\n')"
  HAVE="$(shasum -a 1 "$WORK/metal.aar" | awk '{print $1}')"
  [ "$HAVE" = "$WANT" ] || { echo "SHA-1 mismatch: $HAVE != $WANT" >&2; exit 1; }
  echo "   sha1 ok ($HAVE)"
fi

echo "== decrypting (aea)"
printf '%s' "$KEYB64" | base64 -D > "$WORK/key.bin"
aea decrypt -i "$WORK/metal.aar" -o "$WORK/metal.dec" -key "$WORK/key.bin" -v 2>&1 | tail -3

echo "== extracting archive"
python3 "$EXTRACTOR" "$WORK/metal.dec" "$WORK/inner" | tail -3

DMG="$(find "$WORK/inner" -name '*.dmg' -type f | head -1)"
[ -n "$DMG" ] || { echo "no DMG in extracted archive" >&2; exit 1; }
mkdir -p "$MNT"
hdiutil attach -nobrowse -readonly -mountpoint "$MNT" "$DMG" >/dev/null
[ -d "$MNT/Metal.xctoolchain" ] || { echo "no Metal.xctoolchain in $DMG" >&2; exit 1; }

echo "== installing $DEST"
sudo mkdir -p /Library/Developer/Toolchains
sudo rm -rf "$DEST"
sudo cp -R "$MNT/Metal.xctoolchain" "$DEST"
sudo chown -R root:wheel "$DEST"
sudo mkdir -p "$(dirname "$CLT_METAL")"
sudo ln -sfn "$DEST/usr/bin/metal" "$CLT_METAL"

echo "== verify"
xcrun -sdk macosx metal --version
