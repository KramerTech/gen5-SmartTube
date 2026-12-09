#!/bin/bash
# Build a Gen5W SmartTube release from an official upstream APK.
#
# usage: ./build.sh <SmartTube_stable_X_armeabi-v7a.apk> <revision 1-99> [release notes file]
#        ./build.sh "$(tools/fetch-upstream.sh)" 1
#
# Outputs in dist/:
#   smarttube-<ver>-gen5w.<rev>.zip   NEMESIS package (depends on media.codecs)
#   $APK_ASSET                        the patched, signed APK
#   $MANIFEST_ASSET                   in-app update manifest (only if UPDATE_REPO is set)
#   SHA256SUMS
#
# Needs: python3, apktool (2.9+), Java, and Android build-tools (aapt, zipalign,
# apksigner) under $ANDROID_HOME (default ~/Library/Android/sdk).
# Settings: smarttube.conf, then $SMARTTUBE_CONF if set.
# Signing: $SMARTTUBE_KEYSTORE (default ../smarttube-signing/smarttube.jks),
# alias $SMARTTUBE_KEY_ALIAS (default smarttube), password from
# $SMARTTUBE_KEY_PASS or else pass.txt beside the keystore. Every release must
# use the same key, or installs over an older one fail and NEMESIS reinstalls
# (wiping SmartTube's data and sign-in). The signer must match
# SIGNING_CERT_SHA256 in smarttube.conf.
set -euo pipefail

SRC_APK=${1:?usage: build.sh <upstream apk> <revision> [notes file]}
REV=${2:?usage: build.sh <upstream apk> <revision> [notes file]}
NOTES=${3:-}

HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/smarttube.conf"
# Optional overrides (e.g. CI, or a test build pointed at another repo).
[ -n "${SMARTTUBE_CONF:-}" ] && . "$SMARTTUBE_CONF"
ANDROID_HOME=${ANDROID_HOME:-$HOME/Library/Android/sdk}
BT=$(ls -d "$ANDROID_HOME"/build-tools/* 2>/dev/null | tail -1)
APKTOOL=${APKTOOL:-$(command -v apktool || echo "$HOME/.local/bin/apktool")}
KEYSTORE=${SMARTTUBE_KEYSTORE:-$HERE/../smarttube-signing/smarttube.jks}
KEY_ALIAS=${SMARTTUBE_KEY_ALIAS:-smarttube}
if [ -n "${SMARTTUBE_KEY_PASS:-}" ]; then KS_PASS=env:SMARTTUBE_KEY_PASS
else KS_PASS=file:$(dirname "$KEYSTORE")/pass.txt; fi
DIST=$HERE/dist

die() { echo "build: $*" >&2; exit 1; }
[[ $REV =~ ^[0-9]+$ ]] && [ "$REV" -ge 1 ] && [ "$REV" -le 99 ] || die "revision must be 1-99"
[ -f "$SRC_APK" ] || die "no such APK: $SRC_APK"
[ -x "$BT/aapt" ] && [ -x "$BT/zipalign" ] && [ -x "$BT/apksigner" ] || die "Android build-tools not found under $ANDROID_HOME"
[ -x "$APKTOOL" ] || die "apktool not found (set APKTOOL)"
[ -f "$KEYSTORE" ] || die "keystore not found: $KEYSTORE"
[ "${KS_PASS#file:}" = "$KS_PASS" ] || [ -f "${KS_PASS#file:}" ] || die "no SMARTTUBE_KEY_PASS and no ${KS_PASS#file:}"

# Upstream identity
badging=$("$BT/aapt" dump badging "$SRC_APK")
pkg=$(sed -n "s/^package: name='\([^']*\)'.*/\1/p" <<< "$badging")
up_code=$(sed -n "s/^package: .*versionCode='\([0-9]*\)'.*/\1/p" <<< "$badging")
up_name=$(sed -n "s/^package: .*versionName='\([^']*\)'.*/\1/p" <<< "$badging")
[ "$pkg" = org.smarttube.stable ] || die "not SmartTube stable: $pkg"
grep -q "^native-code: .*'armeabi-v7a'" <<< "$badging" || die "not an armeabi-v7a build"
code=$((up_code * 100 + REV))
label=$up_name-gen5w.$REV
# NEMESIS's package-version must be dotted numbers.
pkgver=$up_name.$REV
[[ $pkgver =~ ^[0-9]+(\.[0-9]+)+$ ]] || die "upstream version $up_name doesn't make a dotted package-version"
url=
[ -n "$UPDATE_REPO" ] && url="https://github.com/$UPDATE_REPO/releases/latest/download/$MANIFEST_ASSET"
echo "SmartTube $up_name ($up_code) -> $label, versionCode $code"
[ -n "$url" ] || echo "note: UPDATE_REPO is empty in smarttube.conf - the in-app update check will be off"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Patch
"$APKTOOL" d -f -o "$work/src" "$SRC_APK" >/dev/null
python3 -I "$HERE/tools/patch.py" "$work/src" "$code" "$url"
"$APKTOOL" b -o "$work/unsigned.apk" "$work/src" >/dev/null
"$BT/zipalign" -f -p 4 "$work/unsigned.apk" "$work/aligned.apk"
"$BT/apksigner" sign --ks "$KEYSTORE" --ks-key-alias "$KEY_ALIAS" --ks-pass "$KS_PASS" \
    --min-sdk-version 19 --out "$work/SmartTube.apk" "$work/aligned.apk" 2>/dev/null
rm -f "$work/SmartTube.apk.idsig"

# Check the result, not just that the patch script ran
certs=$("$BT/apksigner" verify --min-sdk-version 19 --print-certs "$work/SmartTube.apk" 2>/dev/null) \
    || die "signature doesn't verify for API 19"
if [ -n "$SIGNING_CERT_SHA256" ]; then
    grep -qi "certificate SHA-256 digest: $SIGNING_CERT_SHA256\$" <<< "$certs" \
        || die "signed with the wrong key (expected certificate SHA-256 $SIGNING_CERT_SHA256)"
fi
out_badging=$("$BT/aapt" dump badging "$work/SmartTube.apk")
grep -q "versionCode='$code'" <<< "$out_badging" || die "versionCode not $code"
grep -q "uses-permission: name='android.permission.GET_TASKS'" <<< "$out_badging" || die "GET_TASKS missing"
urls=$("$BT/aapt" dump --values resources "$work/SmartTube.apk" | python3 -I "$HERE/tools/resource_array.py" update_urls) \
    || die "update_urls missing from the built APK"
[ "$urls" = "$url" ] || die "update_urls is '$urls', expected '$url'"

# Package
stage=$work/package
cp -R "$HERE/package" "$stage"
mkdir -p "$stage/app" "$stage/notices"
cp "$work/SmartTube.apk" "$stage/app/SmartTube.apk"
cp "$HERE"/notices/* "$stage/notices/"
# favicon= (NEMESIS Store and package lists): SmartTube's own launcher icon, the
# pre-Android-11 one KitKat shows. NEMESIS takes a PNG up to 256 KiB.
icon=$work/src/res/mipmap-nodpi/app_icon.png
[ -f "$icon" ] || die "upstream icon res/mipmap-nodpi/app_icon.png not found"
[ "$(head -c 8 "$icon" | od -An -tx1 | tr -d ' \n')" = 89504e470d0a1a0a ] || die "upstream icon isn't a PNG"
[ "$(wc -c < "$icon")" -le 262144 ] || die "upstream icon is over NEMESIS's 256 KiB favicon limit"
cp "$icon" "$stage/icon.png"
# changelog= is NEMESIS's "What's new" line: the notes' first line (the tag
# subject in CI). NEMESIS refuses a package whose changelog is over 64
# characters.
changelog="SmartTube $up_name for Gen5W"
if [ -n "$NOTES" ]; then
    first=$(grep -m1 -v '^[[:space:]]*$' "$NOTES" || true)
    first=$(sed 's/^[[:space:]]*//; s/[[:space:]]*$//' <<< "$first")
    [ -n "$first" ] && changelog=$first
fi
[ ${#changelog} -le 64 ] || die "first line of the notes is over 64 characters (NEMESIS changelog limit): $changelog"
python3 -I - "$stage/NEMESIS.data" "$pkgver" "$CODECS_MIN_VERSION" "$NEMESIS_MIN_VERSION" "$changelog" <<'EOF'
import sys
p, v, codecs, nemesis, changelog = sys.argv[1:6]
s = open(p).read()
for k, x in (("@PACKAGE_VERSION@", v), ("@CODECS_MIN_VERSION@", codecs),
             ("@NEMESIS_MIN_VERSION@", nemesis), ("@CHANGELOG@", changelog)):
    assert k in s, k
    s = s.replace(k, x)
open(p, "w").write(s)
EOF

# The package zip is for `nemesis install`. The USB handler only reads a
# `type=` descriptor at the drive root, so extracting the package itself onto
# a drive gives "Invalid package descriptor". The -usb zip wraps it in the
# layout of NEMESIS's own release zips: extract it onto the drive root.
rm -rf "$DIST" && mkdir -p "$DIST"
zipname=smarttube-$label.zip
python3 -I - "$stage" "$DIST/$zipname" "$DIST/smarttube-$label-usb.zip" <<'EOF'
import sys, zipfile
from pathlib import Path
src, out, usb = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
    for p in sorted(src.rglob("*")):
        if p.is_file() and not p.name.startswith((".", "._")):
            z.write(p, p.relative_to(src).as_posix())
with zipfile.ZipFile(usb, "w", zipfile.ZIP_DEFLATED) as z:
    z.writestr("NEMESIS.data", "[nemesis]\nversion=1.0\ntype=install\npath=packages/smarttube.zip\n")
    z.write(out, "packages/smarttube.zip")
EOF
cp "$work/SmartTube.apk" "$DIST/$APK_ASSET"

if [ -n "$url" ]; then
    python3 -I - "$DIST/$MANIFEST_ASSET" "$up_name" "$code" "$REV" "https://github.com/$UPDATE_REPO/releases/latest/download/$APK_ASSET" "$NOTES" <<'EOF'
import json, sys
out, name, code, rev, apk_url, notes = sys.argv[1:7]
changelog = [l.strip() for l in open(notes)] if notes else []
changelog = [l for l in changelog if l] or [f"SmartTube {name} for Gen5W head units (build {rev})"]
# Same shape as upstream's smarttube_stable2.json.
manifest = {"package": {"downloadUrlList": [apk_url]}, name: {"versionCode": int(code), "changelog": changelog}}
json.dump(manifest, open(out, "w"), indent=2)
EOF
fi

(cd "$DIST" && shasum -a 256 * > SHA256SUMS)
echo "built:"
ls -l "$DIST" | tail -n +2
