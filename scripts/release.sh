#!/bin/bash
# release.sh: build, package, optionally Developer-ID sign + notarize, and optionally
# publish a Visor release using the same signing env vars as xo-lang/xo.
#
# Examples:
#   ./scripts/release.sh v0.1.0
#   XO_SIGN_IDENTITY="Developer ID Application: ..." XO_NOTARY_PROFILE="xo-notary" \
#     ./scripts/release.sh v0.1.0 --sign --notarize --publish --notes-file notes.md
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
if [ $# -lt 1 ]; then
  echo "usage: release.sh <vX.Y.Z> [--sign] [--notarize] [--publish] [--notes <md>|--notes-file <path>]" >&2
  exit 2
fi

tag="$1"
shift
version="${tag#v}"
do_sign=0
do_notarize=0
do_publish=0
notes_text=""
notes_file=""

while [ $# -gt 0 ]; do
  case "$1" in
    --sign) do_sign=1; shift ;;
    --notarize) do_sign=1; do_notarize=1; shift ;;
    --publish) do_publish=1; shift ;;
    --notes) notes_text="$2"; shift 2 ;;
    --notes-file) notes_file="$2"; shift 2 ;;
    *) echo "release.sh: unknown flag $1" >&2; exit 2 ;;
  esac
done

dist="$root/build/release-$tag"
rm -rf "$dist"
mkdir -p "$dist"

"$root/scripts/build.sh"
"$root/scripts/package-app.sh" --version "$version" --out "$dist"

app="$dist/Visor.app"
app_zip="$dist/Visor-${tag}-darwin-arm64.zip"

if [ "$do_sign" -eq 1 ]; then
  if [ "$do_notarize" -eq 1 ]; then
    "$root/scripts/sign-macos.sh" --notarize --zip "$app_zip" "$app"
  else
    "$root/scripts/sign-macos.sh" --zip "$app_zip" "$app"
  fi
else
  ditto -c -k --keepParent "$app" "$app_zip"
fi

# Also emit a relocatable CLI tarball containing the exact signed binaries from Visor.app.
cli_stage="$dist/visor-${tag}-darwin-arm64"
mkdir -p "$cli_stage/bin" "$cli_stage/Frameworks"
cp -p "$app/Contents/MacOS/visor" "$cli_stage/bin/visor"
cp -p "$app/Contents/MacOS/visor-ui" "$cli_stage/bin/visor-ui"
cp -p "$app/Contents/Frameworks/libvisorhv.dylib" "$cli_stage/Frameworks/libvisorhv.dylib"
cp -p "$app/Contents/Frameworks/libvisorui.dylib" "$cli_stage/Frameworks/libvisorui.dylib"
if [ -f "$app/Contents/Resources/visor-agent.exe" ]; then
  cp -p "$app/Contents/Resources/visor-agent.exe" "$cli_stage/bin/visor-agent.exe"
fi
if [ -f "$app/Contents/Resources/visor-agent-linux" ]; then
  cp -p "$app/Contents/Resources/visor-agent-linux" "$cli_stage/bin/visor-agent-linux"
fi
if [ -f "$app/Contents/Resources/visor-sandboxd" ]; then
  cp -p "$app/Contents/Resources/visor-sandboxd" "$cli_stage/bin/visor-sandboxd"
fi
cp -p "$root/LICENSE" "$root/README.md" "$root/MANUAL.md" "$root/WHY_VISOR.md" "$root/AGENT_WORKFLOWS.md" "$cli_stage/"
printf '%s\n' "$version" > "$cli_stage/VERSION"

cli_tar="$dist/visor-${tag}-darwin-arm64.tar.gz"
tar -C "$dist" -czf "$cli_tar" "visor-${tag}-darwin-arm64"

(cd "$dist" && shasum -a 256 "Visor-${tag}-darwin-arm64.zip" "visor-${tag}-darwin-arm64.tar.gz" > SHA256SUMS)
cat "$dist/SHA256SUMS"

if [ "$do_publish" -eq 1 ]; then
  if [ -n "$notes_file" ]; then
    gh release create "$tag" \
      "$app_zip" "$cli_tar" "$dist/SHA256SUMS" \
      --title "Visor $tag" \
      --notes-file "$notes_file"
  elif [ -n "$notes_text" ]; then
    gh release create "$tag" \
      "$app_zip" "$cli_tar" "$dist/SHA256SUMS" \
      --title "Visor $tag" \
      --notes "$notes_text"
  else
    prev_tag=$(git -C "$root" describe --tags --abbrev=0 --match 'v*' 2>/dev/null || true)
    auto_notes="$dist/RELEASE_NOTES.md"
    {
      printf "## What's New in Visor %s\n\n" "$tag"
      if [ -n "$prev_tag" ]; then
        git -C "$root" log --no-merges --format='- %s' "${prev_tag}..HEAD"
        printf "\n**Full Changelog**: https://github.com/xo-lang/visor/compare/%s...%s\n" "$prev_tag" "$tag"
      else
        git -C "$root" log -n 10 --no-merges --format='- %s'
      fi
    } > "$auto_notes"
    gh release create "$tag" \
      "$app_zip" "$cli_tar" "$dist/SHA256SUMS" \
      --title "Visor $tag" \
      --notes-file "$auto_notes"
  fi
fi
