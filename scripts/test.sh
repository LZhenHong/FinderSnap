#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/findersnap-tests.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "Building WindowFixer regression tests..."
swiftc -parse-as-library \
  "$ROOT_DIR/FinderSnap/FinderSnap/Core/WindowFixer.swift" \
  "$ROOT_DIR/FinderSnap/FinderSnap/Extensions/AXUIElement+.swift" \
  "$ROOT_DIR/FinderSnap/FinderSnapTests/WindowFixerTests.swift" \
  -o "$TMP_DIR/window_fixer_tests"

# Build a minimal LSUIElement target app for non-intrusive live macOS AX tests
DUMMY_APP="$TMP_DIR/DummyTarget.app"
mkdir -p "$DUMMY_APP/Contents/MacOS"
cat > "$DUMMY_APP/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.test.findersnap.dummytarget</string>
  <key>CFBundleExecutable</key><string>DummyTarget</string>
  <key>CFBundleName</key><string>DummyTarget</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
EOF

cat > "$TMP_DIR/dummy.swift" << 'EOF'
import Cocoa

final class Delegate: NSObject, NSApplicationDelegate {
  private var window: NSWindow?

  func applicationDidFinishLaunching(_ notification: Notification) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
      let window = NSWindow(
        contentRect: NSRect(x: -2000, y: -2000, width: 200, height: 200),
        styleMask: [.titled, .resizable],
        backing: .buffered,
        defer: false
      )
      window.title = "DummyTargetWindow"
      window.orderBack(nil)
      self.window = window
    }
  }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = Delegate()
app.delegate = delegate
app.run()
EOF

swiftc "$TMP_DIR/dummy.swift" -o "$DUMMY_APP/Contents/MacOS/DummyTarget"

echo "Running WindowFixer tests..."
"$TMP_DIR/window_fixer_tests" --live-ax "$DUMMY_APP"
