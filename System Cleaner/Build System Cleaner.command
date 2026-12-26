#!/bin/bash
# Double-click to build System Cleaner and open it.
cd "$(dirname "$0")" || exit 1
HERE="$PWD"
APP="$HOME/Applications/System Cleaner.app"
# Built outside the Desktop, because Desktop file tags can break the signing step.
WORK="$(mktemp -d)" || exit 1
trap 'rm -rf "$WORK"' EXIT
(
  set -e
  NEW="$WORK/System Cleaner.app"
  mkdir -p "$NEW/Contents/MacOS" "$NEW/Contents/Resources" "$WORK/AppIcon.iconset"
  cat > "$NEW/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>System Cleaner</string>
<key>CFBundleIdentifier</key><string>local.systemcleaner</string>
<key>CFBundleExecutable</key><string>SystemCleaner</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>2.0</string>
<key>CFBundleVersion</key><string>2</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSAppleEventsUsageDescription</key><string>Used to bring your browser tabs back after a restart, and to empty the Bin when you ask.</string>
<key>NSDownloadsFolderUsageDescription</key><string>Used to find big files and old installers. Nothing is moved unless you tick it and confirm.</string>
<key>NSDesktopFolderUsageDescription</key><string>Used to find big files. Nothing is moved unless you tick it and confirm.</string>
<key>NSDocumentsFolderUsageDescription</key><string>Used to find big files. Nothing is moved unless you tick it and confirm.</string>
</dict></plist>
PLIST
  xcrun swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macos14.0 \
    "$HERE/CleanerCore.swift" "$HERE/MemoryCleaner.swift" "$HERE/SystemCleaner.swift" -o "$NEW/Contents/MacOS/SystemCleaner" &
  APPJOB=$!
  xcrun swiftc "$HERE/Resources/MakeIcon.swift" -o "$WORK/MakeIcon"
  "$WORK/MakeIcon" "$WORK/AppIcon.iconset"
  iconutil -c icns "$WORK/AppIcon.iconset" -o "$NEW/Contents/Resources/AppIcon.icns"
  wait "$APPJOB"
  codesign --force --sign - "$NEW"
  codesign --verify "$NEW"
  # Close an older copy that is still running, then swap in the new one.
  pkill -x SystemCleaner || true
  mkdir -p "$HOME/Applications"
  rm -rf "$APP"
  mv "$NEW" "$APP"
  echo "BUILD OK"
) > build.log 2>&1
if grep -q "BUILD OK" build.log; then
  [ "$1" = "--no-open" ] || open "$APP"
  echo "Done. System Cleaner is in your home Applications folder."
else
  echo "The build did not work. Tell Claude, and it will read build.log."
  tail -20 build.log
  exit 1
fi
