#!/bin/bash
set -euo pipefail
output=${1:?separate derived data directory required}
delegate=Limelight/macOS/AppDelegateForAppKit.m
settings=Limelight/macOS/ViewControllers/SettingsView.swift
mkdir -p "$output"
cp "$delegate" "$output/Delegate.orig"
cp "$settings" "$output/Settings.orig"
trap 'cp "$output/Delegate.orig" "$delegate"; cp "$output/Settings.orig" "$settings"' EXIT
cat tests/release-smoke/Driver.m >> "$delegate"
cat tests/release-smoke/Panes.swift >> "$settings"
xcodebuild -project Moonlight.xcodeproj -scheme 'Moonlight for macOS' \
  -configuration Release -derivedDataPath "$output" -destination 'platform=macOS,arch=arm64' \
  -jobs 4 ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
python3 scripts/sign_app_bundle.py "$output/Build/Products/Release/MoonlightEnhanced.app" \
  --entitlements Moonlight.entitlements --extension-entitlements FileProviderExtension/FileProvider.entitlements
