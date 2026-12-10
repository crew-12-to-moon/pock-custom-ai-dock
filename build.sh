#!/bin/zsh
# Builds "AI Dock.pock" and "Focus.pock" (universal arm64 + x86_64) with only the Command Line Tools.
set -e
cd "$(dirname "$0")"
rm -rf build && mkdir -p build/obj

bundle() {   # name exe module plist sources...
  local NAME="$1" EXE="$2" MOD="$3" PLIST="$4"; shift 4
  local OUT="build/$NAME.pock"
  mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"
  for arch in arm64 x86_64; do
    swiftc -O -module-name "$MOD" -target $arch-apple-macos11.0 \
      -emit-library -Xlinker -bundle -o "build/obj/$EXE-$arch" "$@" \
      -framework AppKit -framework ApplicationServices
  done
  lipo -create build/obj/$EXE-arm64 build/obj/$EXE-x86_64 -output "$OUT/Contents/MacOS/$EXE"
  cp "$PLIST" "$OUT/Contents/Info.plist"
  xattr -cr "$OUT"                      # iCloud/Finder metadata breaks codesign
  codesign --force --sign - "$OUT"
  echo "Built: $PWD/$OUT"
}

bundle "AI Dock" AIDock AIDock Resources/AIDock-Info.plist Sources/AIDockWidget.swift Sources/Shared/FocusState.swift
bundle "Focus" Focus FocusDock Resources/Focus-Info.plist Sources/Focus/FocusWidget.swift Sources/Shared/FocusState.swift
rm -rf build/obj
