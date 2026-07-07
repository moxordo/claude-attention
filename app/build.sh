#!/usr/bin/env bash
# Builds "Claude Attention.app" into ~/Applications and (re)launches it.
set -euo pipefail
cd "$(dirname "$0")"

APP="$HOME/Applications/Claude Attention.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# Icon — generated once; delete AppIcon.icns to force regeneration.
if [ ! -f AppIcon.icns ]; then
  swift makeicon.swift
  iconutil -c icns AppIcon.iconset -o AppIcon.icns
  rm -rf AppIcon.iconset
fi

cp Info.plist "$APP/Contents/Info.plist"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

swiftc -O -swift-version 5 -o "$APP/Contents/MacOS/ClaudeAttention" main.swift

# Prefer a real signing identity when available; ad-hoc otherwise. Either way
# the app runs locally (built on this machine = no Gatekeeper quarantine).
IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/{print $2; exit}')
codesign --force --sign "${IDENTITY:--}" "$APP"

pkill -x ClaudeAttention 2>/dev/null || true
sleep 0.3
open -g "$APP"
echo "Built and launched: $APP"
