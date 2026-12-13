#!/bin/bash
# sign-macos.sh: sign Visor.app (and/or standalone binaries) with a Developer ID,
# verify strict signatures, and optionally notarize + staple using the exact same
# credentials convention as xo-lang/xo:
#
#   XO_SIGN_IDENTITY="Developer ID Application: NAME (TEAMID)" \
#     scripts/sign-macos.sh [--notarize] [--zip OUT.zip] build/Visor.app
#
# Notarization credentials:
#   - XO_NOTARY_PROFILE (keychain profile from `xcrun notarytool store-credentials`), OR
#   - APPLE_API_KEY (path to .p8), APPLE_API_KEY_ID, APPLE_API_ISSUER.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
ents="$root/entitlements.plist"
notarize=0
zip_out=""

while [ $# -gt 0 ]; do
  case "$1" in
    --notarize) notarize=1; shift ;;
    --zip) zip_out="$2"; shift 2 ;;
    --) shift; break ;;
    -*) echo "sign-macos.sh: unknown flag $1" >&2; exit 2 ;;
    *) break ;;
  esac
done

if [ $# -ne 1 ]; then
  echo "usage: XO_SIGN_IDENTITY=... sign-macos.sh [--notarize] [--zip OUT.zip] PATH_TO_VISOR_APP" >&2
  exit 2
fi
app="$1"
if [ ! -d "$app/Contents/MacOS" ]; then
  echo "sign-macos.sh: expected a Visor.app bundle, got: $app" >&2
  exit 2
fi
if [ -z "${XO_SIGN_IDENTITY:-}" ]; then
  echo "sign-macos.sh: set XO_SIGN_IDENTITY to your Developer ID Application identity (security find-identity -v -p codesigning)" >&2
  exit 2
fi

# Sign inside-out with Hardened Runtime + secure timestamp.
for dylib in "$app"/Contents/Frameworks/*.dylib; do
  [ -f "$dylib" ] || continue
  codesign --force --sign "$XO_SIGN_IDENTITY" --options runtime --timestamp "$dylib"
  codesign --verify --strict --verbose=2 "$dylib"
done

codesign --force --sign "$XO_SIGN_IDENTITY" --options runtime --timestamp "$app/Contents/MacOS/visor-ui"
codesign --verify --strict --verbose=2 "$app/Contents/MacOS/visor-ui"

codesign --force --sign "$XO_SIGN_IDENTITY" --options runtime --timestamp --entitlements "$ents" "$app/Contents/MacOS/visor"
codesign --verify --strict --verbose=2 "$app/Contents/MacOS/visor"

codesign --force --sign "$XO_SIGN_IDENTITY" --options runtime --timestamp --entitlements "$ents" "$app"
codesign --verify --deep --strict --verbose=2 "$app"

if [ "$notarize" -eq 0 ]; then
  if [ -n "$zip_out" ]; then
    ditto -c -k --keepParent "$app" "$zip_out"
  fi
  exit 0
fi

if [ -n "${XO_NOTARY_PROFILE:-}" ]; then
  auth=(--keychain-profile "$XO_NOTARY_PROFILE")
else
  for v in APPLE_API_KEY APPLE_API_KEY_ID APPLE_API_ISSUER; do
    if [ -z "${!v:-}" ]; then
      echo "sign-macos.sh: --notarize needs XO_NOTARY_PROFILE, or $v in the environment" >&2
      exit 2
    fi
  done
  auth=(--key "$APPLE_API_KEY" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER")
fi

tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT

submit_zip="$tmp/Visor-submit.zip"
ditto -c -k --keepParent "$app" "$submit_zip"

xcrun notarytool submit "$submit_zip" "${auth[@]}" --wait --output-format json > "$tmp/submit.json"
id=$(plutil -extract id raw "$tmp/submit.json")
status=$(plutil -extract status raw "$tmp/submit.json")
echo "notarytool: submission $id: $status"
if [ "$status" != "Accepted" ]; then
  xcrun notarytool log "$id" "${auth[@]}"
  exit 1
fi

xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute -vv "$app"

if [ -n "$zip_out" ]; then
  rm -f "$zip_out"
  ditto -c -k --keepParent "$app" "$zip_out"
fi
echo "signed, notarized, and stapled $app"
