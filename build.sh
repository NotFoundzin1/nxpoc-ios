#!/bin/bash
# Builds the NxPoc IPAs on macOS (GitHub Actions runner or a Mac). No Xcode project, no Metal toolchain needed:
# the shader is compiled on the device from source. Output: out/NxPoc-A-memory.ipa, out/NxPoc-B-memory-va.ipa, out/NxPoc-C-none.ipa
set -euo pipefail
cd "$(dirname "$0")"
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
CC=(xcrun --sdk iphoneos clang -arch arm64 -mios-version-min=17.0 -isysroot "$SDK")
rm -rf build out && mkdir -p build out
"${CC[@]}" -fobjc-arc -O2 -Wall -Werror -Wno-deprecated-declarations -c src/main.m -o build/main.o
"${CC[@]}" -c src/embed.S -o build/embed.o
"${CC[@]}" -o build/NxPoc build/main.o build/embed.o -Wl,-segprot,__POCW,rw,rw \
  -framework UIKit -framework Foundation -framework CoreGraphics -framework Metal -framework QuartzCore -framework GameController -framework Security

check() {   # validation of the executable: arm64, iOS platform, a single executable segment, system libraries only
  local exe=$1
  lipo -info "$exe"
  vtool -show-build "$exe" | grep -E 'platform|minos|sdk'
  vtool -show-build "$exe" | grep -q 'platform IOS' || { echo "not an iOS binary"; exit 1; }
  local nx; nx=$(otool -l "$exe" | awk '/^ *segname/{n=$2} /^ *initprot/{print n, $2}' | while read -r n p; do if (( p & 4 )); then echo "$n"; fi; done | sort -u | xargs)
  echo "segments with execute permission: $nx"
  [ "$nx" = __TEXT ] || { echo "expected only __TEXT to be executable"; exit 1; }
  otool -l "$exe" | grep -A3 'segname __POCW' | head -4
  otool -L "$exe" | tail -n +2 | grep -vE '^\s+/(System/Library|usr/lib)/' && { echo "non-system library linked"; exit 1; } || true
}
check build/NxPoc

for variant in A-memory B-memory-va C-none; do
  APP=build/$variant/Payload/NxPoc.app
  mkdir -p "$APP"
  cp build/NxPoc "$APP/NxPoc"
  plutil -convert binary1 -o "$APP/Info.plist" Info.plist
  printf 'APPL????' > "$APP/PkgInfo"
  if [ "$variant" = C-none ]; then codesign --force --sign - "$APP"
  else codesign --force --sign - --entitlements "entitlements/$variant.plist" "$APP"; fi
  echo "--- $variant entitlements:"; codesign -d --entitlements - --xml "$APP" 2>/dev/null | plutil -p - 2>/dev/null || echo "(none)"
  (cd "build/$variant" && TZ=UTC find Payload -exec touch -t 202601010000 {} + && zip -qrX "../../out/NxPoc-$variant.ipa" Payload)
done
shasum -a 256 out/*.ipa build/NxPoc | tee out/SHA256SUMS.txt
