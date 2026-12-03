#!/bin/bash
# Classic post-build patch driver (CI version of the local pipeline).
#
# For each ABI: apktool-decode the flutter-built APK, swap in the
# patched LocalizationPlugin smali + poc.App, rebuild with apktool,
# transplant manifest+dex into the release APK while patching
# libflutter.so and injecting libpocshim.so, then zipalign + sign
# with the Classic key and verify the result.
#
# Required env:
#   APKTOOL_JAR   path to apktool jar
#   BT            Android build-tools dir (zipalign/apksigner/aapt2)
#   KS            keystore path
#   STORE_PASS    keystore password
#   KEY_PASS      key password
#   KEY_ALIAS     key alias
#   VERSION       versionName to assert + use in output names (e.g. 1.6.5)
# Optional env:
#   WORK          scratch dir (default: ./classic-work)
#   OUTDIR        final APK dir (default: ./dist-classic)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PATCHES="$ROOT/classic/patches"
APKDIR="$ROOT/build/app/outputs/flutter-apk"
WORK="${WORK:-$ROOT/classic-work}"
OUTDIR="${OUTDIR:-$ROOT/dist-classic}"
mkdir -p "$WORK" "$OUTDIR"

do_abi() {
  local tag="$1" src="$2" mode="$3" abiname="$4"
  local decdir="$WORK/dec-$tag" decapk="$WORK/dec-$tag.apk"
  rm -rf "$decdir"
  java -jar "$APKTOOL_JAR" d -f -o "$decdir" "$src"

  # Locate the LocalizationPlugin smali (the only getLocales caller).
  local located
  located="$(grep -rl 'Configuration;->getLocales' "$decdir" --include='*.smali')"
  if [ "$(printf '%s\n' "$located" | wc -l)" != "1" ]; then
    echo "::error::expected exactly 1 getLocales smali, found: $located"; exit 1
  fi
  echo "getLocales smali: $located"
  mkdir -p "$WORK/orig"
  cp "$located" "$WORK/orig/$(basename "$located").orig"
  # Guard: the fresh decode must match the committed reference original
  # byte for byte, otherwise the drop-in patch is unsafe.
  cmp "$located" "$PATCHES/localization_plugin.smali.orig" \
    && echo "orig smali matches committed reference" \
    || { echo "::error::unpatched smali differs from classic/patches/localization_plugin.smali.orig — re-derive the patch"; exit 1; }
  # The patched file must declare the same class as the located file
  # (the obfuscated name changes between Flutter versions: k10 in
  # 3.47.9, o10 in 3.50.1).
  local located_class patched_class
  located_class="$(head -1 "$located")"
  patched_class="$(head -1 "$PATCHES/localization_plugin.patched.smali")"
  if [ "$located_class" != "$patched_class" ]; then
    echo "::error::patched smali declares '$patched_class' but the located class is '$located_class'"; exit 1
  fi
  cp "$PATCHES/localization_plugin.patched.smali" "$located"
  mkdir -p "$(dirname "$located")/poc"
  cp "$PATCHES/App.smali" "$(dirname "$located")/poc/App.smali"

  MANIFEST="$decdir/AndroidManifest.xml" python3 - <<'PYEOF'
import os, re
p = os.environ["MANIFEST"]
s = open(p, encoding="utf-8").read()
s2, n = re.subn(r'(<application[^>]*android:name=")[^"]*"', r'\1poc.App"', s, count=1)
assert n == 1, "application name replace failed"
open(p, "w", encoding="utf-8").write(s2)
print("manifest application -> poc.App")
PYEOF

  java -jar "$APKTOOL_JAR" b "$decdir" -o "$decapk"
  python3 "$ROOT/classic/transplant.py" "$src" "$decapk" "$WORK/raw-$tag.apk" "$mode"
  "$BT/zipalign" -p -f 4 "$WORK/raw-$tag.apk" "$WORK/aligned-$tag.apk"
  local final="$OUTDIR/tsumiru-v${VERSION}-classic-${abiname}-api23.apk"
  "$BT/apksigner" sign --ks "$KS" --ks-pass "pass:$STORE_PASS" \
    --key-pass "pass:$KEY_PASS" --ks-key-alias "$KEY_ALIAS" \
    --out "$final" "$WORK/aligned-$tag.apk"
  "$BT/apksigner" verify "$final" && echo "SIGN_OK $tag"
  "$BT/aapt2" dump badging "$final" | head -2
  "$BT/aapt2" dump badging "$final" | grep -q "sdkVersion:'23'" \
    || "$BT/aapt2" dump badging "$final" | grep -q "minSdkVersion:'23'" \
    || { echo "::error::minSdk is not 23 in $final"; exit 1; }
  "$BT/aapt2" dump badging "$final" | grep -q "versionName='${VERSION}'" \
    || { echo "::error::versionName mismatch in $final"; exit 1; }
  ls -la "$final"
  echo "ABI_DONE $tag"
}

do_abi arm64 "$APKDIR/app-arm64-v8a-release.apk" arm64 arm64-v8a
do_abi v7a "$APKDIR/app-armeabi-v7a-release.apk" arm armeabi-v7a
do_abi uni "$APKDIR/app-release.apk" universal universal
echo POST_PATCH_ALL_END
