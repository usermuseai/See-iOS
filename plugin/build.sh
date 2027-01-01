#!/bin/bash
set -e
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
mkdir -p dist
clang -arch arm64 -isysroot "$SDK" -miphoneos-version-min=15.0 \
  -dynamiclib -fobjc-arc -O2 \
  -framework UIKit -framework Foundation -framework Photos \
  -framework AVFoundation -framework ImageIO -framework CoreGraphics \
  -install_name @rpath/SeePlugin.dylib \
  -o dist/SeePlugin.dylib plugin/SeePlugin.m
codesign -f -s - dist/SeePlugin.dylib || true
ls -l dist/SeePlugin.dylib
