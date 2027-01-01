#!/bin/bash
set -e
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
mkdir -p dist
clang -arch arm64 -isysroot "$SDK" -miphoneos-version-min=15.0 \
  -dynamiclib -fobjc-arc -O2 \
  -framework UIKit -framework Foundation -framework Photos \
  -framework AVFoundation -framework CoreMedia -framework ImageIO -framework CoreGraphics \
  -install_name @rpath/SeePlugin-v5.dylib \
  -o dist/SeePlugin-v5.dylib plugin/SeePlugin.m
codesign -f -s - dist/SeePlugin-v5.dylib || true
ls -l dist/SeePlugin-v5.dylib
