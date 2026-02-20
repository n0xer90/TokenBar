#!/bin/bash
set -e

echo "Compiling TokenBar..."
swiftc -O -o TokenBar main.swift -framework Cocoa -framework Security

echo "Building app bundle..."
mkdir -p TokenBar.app/Contents/MacOS
mkdir -p TokenBar.app/Contents/Resources
cp TokenBar TokenBar.app/Contents/MacOS/
cp Info.plist TokenBar.app/Contents/
cp AppIcon.icns TokenBar.app/Contents/Resources/

echo "Done. Run: open TokenBar.app"
