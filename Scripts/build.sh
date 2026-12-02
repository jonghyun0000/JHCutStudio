#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Resolve both the compiler and the SDK from the developer tools selected on this Mac.
# JHCUT_DEVELOPER_DIR still lets CI or a contributor select one for this process.
if [[ -n "${JHCUT_DEVELOPER_DIR:-}" ]]; then export DEVELOPER_DIR="$JHCUT_DEVELOPER_DIR"; fi
if ! compiler="$(xcrun --sdk macosx --find swiftc)"; then
  echo 'Install or select Apple developer tools with Swift and the macOS 26+ SDK.' >&2
  exit 1
fi
sdk="${JHCUT_SDK:-$(xcrun --sdk macosx --show-sdk-path)}"
if [[ ! -d "$sdk" ]]; then
  echo "macOS SDK directory does not exist: $sdk" >&2
  exit 1
fi
arch="$(uname -m)"
build_dir="${JHCUT_BUILD_DIR:-Build}"
mkdir -p "$build_dir"
flags=(-swift-version 5 -target "$arch-apple-macos14.0" -sdk "$sdk" -O -g)
core=(Domain/*.swift Persistence/*.swift MediaEngine/*.swift)
if compgen -G 'Services/*.swift' > /dev/null; then core+=(Services/*.swift); fi
echo "Building core with $compiler and $sdk"
"$compiler" "${flags[@]}" -emit-library -emit-module -enable-testing -module-name JHCutCore \
  -emit-module-path "$build_dir/JHCutCore.swiftmodule" -Xlinker -install_name -Xlinker @rpath/libJHCutCore.dylib \
  "${core[@]}" -o "$build_dir/libJHCutCore.dylib"
echo "Building editor and validation tool"
"$compiler" "${flags[@]}" -parse-as-library -I "$build_dir" -L "$build_dir" -lJHCutCore \
  -Xlinker -rpath -Xlinker @executable_path -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  App/*.swift -o "$build_dir/JHCutStudio"
"$compiler" "${flags[@]}" -parse-as-library -I "$build_dir" -L "$build_dir" -lJHCutCore \
  -Xlinker -rpath -Xlinker @executable_path Validation/*.swift -o "$build_dir/JHCutValidate"
bundle="$build_dir/JH CUT Studio.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Frameworks" "$bundle/Contents/Resources"
cp "$build_dir/JHCutStudio" "$bundle/Contents/MacOS/JHCutStudio"
cp "$build_dir/libJHCutCore.dylib" "$bundle/Contents/Frameworks/"
cp Resources/Info.plist "$bundle/Contents/Info.plist"
# Bundle-root lproj directories are required for SwiftUI LocalizedStringKey lookup.
for language in ko en; do
  mkdir -p "$bundle/Contents/Resources/$language.lproj"
  rsync -a --delete "Resources/Localization/$language.lproj/" "$bundle/Contents/Resources/$language.lproj/"
done
mkdir -p "$bundle/Contents/Resources/Legal"
cp LICENSE "$bundle/Contents/Resources/Legal/LICENSE.txt"
cp THIRD_PARTY_NOTICES.md "$bundle/Contents/Resources/Legal/THIRD_PARTY_NOTICES.md"
cp Resources/Brand/README.md "$bundle/Contents/Resources/Legal/BRAND.md"
JHCUT_BUILD_DIR="$build_dir" JHCUT_ICON_OUTPUT="$build_dir/JHCutStudio.icns" bash Scripts/build-icon.sh
cp "$build_dir/JHCutStudio.icns" "$bundle/Contents/Resources/"
if [[ -f Resources/Library/manifest.json ]]; then
  mkdir -p "$bundle/Contents/Resources/Library"
  rsync -a --delete Resources/Library/ "$bundle/Contents/Resources/Library/"
fi
if [[ -f Resources/Whisper/whisper-cli ]]; then
  mkdir -p "$bundle/Contents/Resources/Whisper"
  rsync -a --delete Resources/Whisper/ "$bundle/Contents/Resources/Whisper/"
  codesign --force --sign - "$bundle/Contents/Resources/Whisper/whisper-cli"
fi
# Keep local standalone binaries and their dSYMs for debugging. Remove only
# debug symbol entries from the copied distribution binaries before signing;
# otherwise their symbol tables retain private compiler/workspace paths.
for distribution_binary in "$bundle/Contents/MacOS/JHCutStudio" "$bundle/Contents/Frameworks/libJHCutCore.dylib"; do
  /usr/bin/strip -S "$distribution_binary"
done
codesign --force --sign - "$bundle/Contents/Frameworks/libJHCutCore.dylib"
codesign --force --sign - "$bundle"
touch "$bundle"
echo "Built $PWD/$bundle (local ad-hoc signature; not notarized)"
