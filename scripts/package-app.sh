#!/bin/bash
# Builds a self-contained, relocatable Visor.app bundle (and optional CLI tarball)
# with @executable_path/../Frameworks dylib references and com.apple.security.hypervisor.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
version="0.1.0"
out_dir="$root/build"

while [ $# -gt 0 ]; do
  case "$1" in
    --version) version="${2#v}"; shift 2 ;;
    --out) out_dir="$2"; shift 2 ;;
    *) echo "usage: package-app.sh [--version X.Y.Z] [--out DIR]" >&2; exit 2 ;;
  esac
done

for f in "$root/bin/visor" "$root/bin/visor-ui" "$root/hv/libvisorhv.dylib" "$root/ui/libvisorui.dylib"; do
  if [ ! -f "$f" ]; then
    echo "package-app.sh: missing $f; run ./scripts/build.sh first" >&2
    exit 1
  fi
done

app="$out_dir/Visor.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks" "$app/Contents/Resources"

cp -p "$root/bin/visor" "$app/Contents/MacOS/visor"
cp -p "$root/bin/visor-ui" "$app/Contents/MacOS/visor-ui"
cp -p "$root/hv/libvisorhv.dylib" "$app/Contents/Frameworks/libvisorhv.dylib"
cp -p "$root/ui/libvisorui.dylib" "$app/Contents/Frameworks/libvisorui.dylib"
for vlib in libEGL.dylib libGLESv2.dylib libvulkan_kosmickrisp.dylib libMoltenVK.dylib libdxmt-native.dylib libvkd3d-proton-d3d12.dylib libvkd3d-proton-d3d12core.dylib libepoxy.0.dylib libvirglrenderer.1.dylib; do
  if [ -f "$root/work/virgl/lib/$vlib" ]; then
    cp -p "$root/work/virgl/lib/$vlib" "$app/Contents/Frameworks/$vlib"
  fi
done
if [ -f "$root/bin/visor-agent.exe" ]; then
  cp -p "$root/bin/visor-agent.exe" "$app/Contents/Resources/visor-agent.exe"
fi
if [ -f "$root/bin/visor-agent-linux" ]; then
  cp -p "$root/bin/visor-agent-linux" "$app/Contents/Resources/visor-agent-linux"
fi
if [ -f "$root/bin/visor-sandboxd" ]; then
  cp -p "$root/bin/visor-sandboxd" "$app/Contents/Resources/visor-sandboxd"
fi
if [ -f "$root/ui/Visor.icns" ]; then
  cp -p "$root/ui/Visor.icns" "$app/Contents/Resources/Visor.icns"
fi

# Verify all macOS Mach-O binaries target macOS 15.0 (Sequoia/Tahoe/Golden Gate compatible).
for bin in "$app/Contents/MacOS/visor" "$app/Contents/MacOS/visor-ui" \
           "$app/Contents/Frameworks/libvisorhv.dylib" "$app/Contents/Frameworks/libvisorui.dylib"; do
  minos=$(otool -l "$bin" | awk '/LC_BUILD_VERSION/,/sdk/ {if ($1 == "minos") {print $2; exit}}')
  if [ "$minos" != "15.0" ]; then
    echo "package-app.sh: ERROR: $bin has minos=$minos (expected 15.0); rebuild with ./scripts/build.sh" >&2
    exit 1
  fi
done

# Rewrite absolute build-tree dylib install names to relocatable @executable_path paths.
hv_old=$(otool -L "$app/Contents/MacOS/visor" | awk '/libvisorhv\.dylib/ {print $1; exit}')
ui_old=$(otool -L "$app/Contents/MacOS/visor" | awk '/libvisorui\.dylib/ {print $1; exit}')

install_name_tool -id "@rpath/libvisorhv.dylib" "$app/Contents/Frameworks/libvisorhv.dylib"
install_name_tool -id "@rpath/libvisorui.dylib" "$app/Contents/Frameworks/libvisorui.dylib"
if [ -n "$hv_old" ]; then
  install_name_tool -change "$hv_old" "@executable_path/../Frameworks/libvisorhv.dylib" "$app/Contents/MacOS/visor"
fi
if [ -n "$ui_old" ]; then
  install_name_tool -change "$ui_old" "@executable_path/../Frameworks/libvisorui.dylib" "$app/Contents/MacOS/visor"
fi

# Verify zero absolute references to the build workspace or Homebrew remain in linked dependencies.
if otool -L "$app/Contents/MacOS/visor" "$app/Contents/MacOS/visor-ui" \
     "$app"/Contents/Frameworks/*.dylib | grep '^[[:space:]]' | grep -E "$root|/opt/homebrew|/usr/local" >/dev/null; then
  echo "package-app.sh: ERROR: build-tree or Homebrew path still referenced in packaged binary" >&2
  exit 1
fi

cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>Visor</string>
  <key>CFBundleExecutable</key>
  <string>visor</string>
  <key>CFBundleIconFile</key>
  <string>Visor</string>
  <key>CFBundleIdentifier</key>
  <string>dev.xolang.visor</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Visor</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${version}</string>
  <key>CFBundleVersion</key>
  <string>${version}</string>
  <key>LSMinimumSystemVersion</key>
  <string>15.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSAppSleepDisabled</key>
  <true/>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key>
      <string>Visor Virtual Machine</string>
      <key>CFBundleTypeRole</key>
      <string>Editor</string>
      <key>LSTypeIsPackage</key>
      <true/>
      <key>LSItemContentTypes</key>
      <array>
        <string>dev.xolang.visor.vm</string>
      </array>
    </dict>
  </array>
  <key>UTExportedTypeDeclarations</key>
  <array>
    <dict>
      <key>UTTypeIdentifier</key>
      <string>dev.xolang.visor.vm</string>
      <key>UTTypeDescription</key>
      <string>Visor Virtual Machine Bundle</string>
      <key>UTTypeConformsTo</key>
      <array>
        <string>com.apple.package</string>
      </array>
      <key>UTTypeTagSpecification</key>
      <dict>
        <key>public.filename-extension</key>
        <array>
          <string>visorvm</string>
        </array>
      </dict>
    </dict>
  </array>
</dict>
</plist>
EOF

# Ad-hoc re-sign after install_name_tool edits so the bundle runs immediately on Apple Silicon.
# (scripts/sign-macos.sh replaces this with a Developer ID + Hardened Runtime signature.)
for dylib in "$app"/Contents/Frameworks/*.dylib; do
  [ -f "$dylib" ] || continue
  codesign --force --sign - "$dylib"
done
codesign --force --sign - "$app/Contents/MacOS/visor-ui"
codesign --force --sign - --entitlements "$root/entitlements.plist" "$app/Contents/MacOS/visor"
codesign --force --sign - --entitlements "$root/entitlements.plist" "$app"

echo "packaged $app (version $version)"
