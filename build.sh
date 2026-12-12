#!/bin/zsh
# Builds the app (self-contained, with bundled helper tools), signs it locally and installs it to /Applications.
# ./build.sh               build + install
# ./build.sh --no-install  build only (folder: $BUILD_DIR, default ~/Library/Caches/Isomer.noindex)
# Every build also creates Isomer.dmg in the build folder.
set -euo pipefail
cd "${0:A:h}"
NAME=$(/usr/libexec/PlistBuddy -c "Print CFBundleName" App/Info.plist)
B="${BUILD_DIR:-$HOME/Library/Caches/Isomer.noindex}"   # .noindex: keeps the build copy from being registered as a service
APP="$B/$NAME.app"
# the folder is emptied: never a folder that holds anything else
case "${B:A}" in /|"$HOME"|"$HOME/Library"|"${0:A:h}"|"${PWD:A}") echo "BUILD_DIR must be a separate build folder: $B" >&2; exit 1 ;; esac
rm -rf "$B"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

SOURCES=(Shared/Kinds.swift App/Convert.swift App/Ebooks.swift App/Text.swift App/Settings.swift App/Dialog.swift App/AppWindow.swift
         App/Progress.swift App/AppDelegate.swift App/Intents.swift App/CLI.swift App/main.swift)
# The actions for Shortcuts and Spotlight are described in Metadata.appintents, made from the compiler's constant values
# (what Xcode does on its own). Whole-module, so there is a single constant-values file.
echo '["AppIntent","EntityQuery","AppEntity","TransientEntity","AppEnum","AppShortcutProviding","AppShortcutsProvider","AnyResolverProviding","AppIntentsPackage","DynamicOptionsProvider","_IntentValueRepresentable","_AssistantIntentsProvider","IntentValueQuery"]' > "$B/protocols.json"
swiftc -O -wmo -swift-version 5 -target arm64-apple-macos15.0 -module-name Isomer "${SOURCES[@]}" -o "$APP/Contents/MacOS/$NAME" \
  -emit-const-values-path "$B/$NAME.swiftconstvalues" -Xfrontend -const-gather-protocols-file -Xfrontend "$B/protocols.json"
printf '%s\n' "${SOURCES[@]:a}" > "$B/sources.txt"
echo "$B/$NAME.swiftconstvalues" > "$B/constvalues.txt"
xcrun appintentsmetadataprocessor --toolchain-dir "${$(xcrun --find swiftc):h:h:h}" --module-name Isomer \
  --sdk-root "$(xcrun --show-sdk-path)" --xcode-version "$(xcodebuild -version | awk '/Build version/ {print $3}')" \
  --platform-family macOS --deployment-target 15.0 --bundle-identifier "$(/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" App/Info.plist)" \
  --target-triple arm64-apple-macos15.0 --binary-file "$APP/Contents/MacOS/$NAME" --output "$APP/Contents/Resources" \
  --source-file-list "$B/sources.txt" --swift-const-vals-list "$B/constvalues.txt" \
  --compile-time-extraction --deployment-aware-processing --force --quiet-warnings 2>&1 | grep -v "^20.. .*appintentsmetadataprocessor" || true
[[ -f "$APP/Contents/Resources/Metadata.appintents/extract.actionsdata" ]] || { echo "Metadata.appintents missing" >&2; exit 1; }
cp App/Info.plist "$APP/Contents/Info.plist"
cp -R App/de.lproj App/en.lproj "$APP/Contents/Resources/"   # German or English, following the system language
# Icon with light and dark appearance (Icon Composer). Compiling it needs macOS 26 or later, so the compiled icon
# is kept in App/Icon and used as it is on older systems (the release build runs on macOS 15).
# Compiled under the app name: actool caches icons by name, otherwise another app's icon can end up in the bundle.
if [[ $(sw_vers -productVersion | cut -d. -f1) -ge 26 ]]; then
  cp -R App/Symbol.icon "$B/$NAME.icon"
  xcrun actool "$B/$NAME.icon" --compile "$APP/Contents/Resources" --platform macosx --minimum-deployment-target 15.0 \
    --app-icon "$NAME" --output-partial-info-plist "$B/icon.plist" >/dev/null
  mkdir -p App/Icon
  for f in Assets.car "$NAME.icns"; do cmp -s "$APP/Contents/Resources/$f" "App/Icon/$f" || cp "$APP/Contents/Resources/$f" "App/Icon/$f"; done
else
  cp App/Icon/Assets.car "App/Icon/$NAME.icns" "$APP/Contents/Resources/"
fi
/usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string $NAME" -c "Add :CFBundleIconName string $NAME" "$APP/Contents/Info.plist" >/dev/null
python3 scripts/bundle-helpers.py "$APP"
# `isomer` for the command line (scripts, AI agents): link it into a folder on the PATH
cp App/isomer "$APP/Contents/Resources/isomer" && chmod +x "$APP/Contents/Resources/isomer"
codesign -f -s - "$APP"
echo "built: $APP ($(du -sh "$APP" | cut -f1))"

# DMG: app, arrow to /Applications and a note about the first launch (layout in dmg/)
DMGBUILD=$(command -v dmgbuild || true)
[[ -z $DMGBUILD ]] && python3 -m venv "$B/venv" >/dev/null && "$B/venv/bin/pip" install -q dmgbuild && DMGBUILD="$B/venv/bin/dmgbuild"
if [[ -n ${DMGBUILD:-} ]]; then
  "$DMGBUILD" -s dmg/settings.py -D app="$APP" "$NAME" "$B/$NAME.dmg" >/dev/null
else
  D="$B/dmg"; mkdir -p "$D"; cp -R "$APP" "$D/"; ln -s /Applications "$D/Applications"
  hdiutil create -quiet -volname "$NAME" -srcfolder "$D" -fs APFS -format ULFO -ov "$B/$NAME.dmg"
  rm -rf "$D"
fi
echo "DMG: $B/$NAME.dmg ($(du -h "$B/$NAME.dmg" | cut -f1))"
# the build copy must not show up as a second "Convert" in Finder
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$APP" 2>/dev/null || true
[[ "${1:-}" == --no-install ]] && exit 0

pkill -x "$NAME" 2>/dev/null || true
if [[ -d "/Applications/$NAME.app" ]]; then
  # keep the old version (not deleted); .noindex stops Spotlight from registering it as a second service
  A="${OLD_DIR:-$HOME/Library/Caches/$NAME old versions.noindex}"; mkdir -p "$A"
  OLD="$A/$NAME-$(date +%H%M%S).app"
  mv "/Applications/$NAME.app" "$OLD"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$OLD" 2>/dev/null || true
  # only the three newest are kept; older ones go to the Trash (unregistered first, or "Convert" shows up once per copy)
  # An app moved to the Trash makes macOS register every app lying there again, so each goes inside a .noindex folder first
  for X in "$A"/*.app(Nom[4,-1]); do
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$X" 2>/dev/null || true
    W="$A/${X:t:r}.noindex"; mkdir -p "$W" && mv "$X" "$W/" && trash "$W" 2>/dev/null || true
  done
fi
cp -R "$APP" /Applications/
LS=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
$LS -u "$APP" 2>/dev/null || true   # unregister the build copy, otherwise the menu item shows up twice
$LS -f "/Applications/$NAME.app"
# any other copy LaunchServices still knows (Trash, disk images, old builds) adds one more "Convert" to the menu
$LS -dump | sed -n "s/^path: *\(.*\/${NAME}[^/]*\.app\) (0x[0-9a-f]*)\$/\1/p" | sort -u | while IFS= read -r X; do
  [[ "$X" == "/Applications/$NAME.app" ]] || $LS -u "$X" 2>/dev/null || true
done
/System/Library/CoreServices/pbs -flush >/dev/null 2>&1 || true
/System/Library/CoreServices/pbs -update >/dev/null 2>&1 || true
echo "installed: /Applications/$NAME.app"
