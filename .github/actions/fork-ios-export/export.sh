#!/usr/bin/env bash
# Archives the iPhone app in the current checkout and exports it, signed for distribution. The
# fork-ios-export action runs it on GitHub's Macs, and `hex-main.py ship --on-mac` on Adrian's
# MacBook. The Apple Distribution identity must be in an unlocked keychain.
#
# BUILD         CFBundleVersion
# METHOD        ExportOptions method, such as release-testing or app-store-connect
# DESTINATION   export to write the IPA to $WORK/export, upload to send it to App Store Connect
# WORK          folder for the archive, the export and Hex.dSYMs.zip
# APPLE_API_KEY_PATH, APPLE_API_KEY_ID, APPLE_API_ISSUER   App Store Connect API key, which lets
#               Xcode fetch provisioning profiles
set -euo pipefail
: "$BUILD" "$METHOD" "$DESTINATION" "$WORK" "$APPLE_API_KEY_PATH" "$APPLE_API_KEY_ID" "$APPLE_API_ISSUER"

ios/ci_scripts/ci_post_clone.sh
cd ios

# Export signs for distribution; signing the archive for real would need a development
# certificate. The archive is ad hoc signed instead: export keeps only the entitlements it
# finds there, and an unsigned archive would ship without the App Group.
archive="$WORK/HEX.xcarchive"
xcodebuild -project HEXMobile.xcodeproj -scheme HEXMobile -configuration Release \
  -destination generic/platform=iOS -archivePath "$archive" \
  -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
  CURRENT_PROJECT_VERSION="$BUILD" DEBUG_INFORMATION_FORMAT=dwarf-with-dsym \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- \
  AD_HOC_CODE_SIGNING_ALLOWED=YES PROVISIONING_PROFILE_SPECIFIER= archive
app="$archive/Products/Applications/HEX.app"
for bundle in "$app" "$app/PlugIns/HEXKeyboard.appex"; do
  codesign -d --entitlements - --xml "$bundle" | grep -q group.akelly.hex.mobile ||
    { echo "::error::$bundle lacks the App Group entitlement"; exit 1; }
done
for bundle in "$app" "$app/PlugIns/HEXKeyboard.appex" "$app/PlugIns/HEXWidgets.appex"; do
  name=$(basename "$bundle")
  executable="${name%.*}"
  binary_uuid=$(xcrun dwarfdump --uuid "$bundle/$executable" | cut -d ' ' -f 2-3)
  dsym_uuid=$(xcrun dwarfdump --uuid "$archive/dSYMs/$name.dSYM" | cut -d ' ' -f 2-3)
  if [[ -z "$binary_uuid" || "$binary_uuid" != "$dsym_uuid" ]]; then
    echo "::error::Missing matching dSYM for $name"
    exit 1
  fi
done
ditto -c -k --keepParent "$archive/dSYMs" "$WORK/Hex.dSYMs.zip"

cat > "$WORK/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>$METHOD</string>
  <key>destination</key><string>$DESTINATION</string>
  <key>teamID</key><string>T3TBGN4UX7</string>
  <key>signingStyle</key><string>automatic</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict></plist>
PLIST
# Homebrew's rsync breaks exportArchive ("Copy failed"); Xcode needs /usr/bin/rsync.
PATH=/usr/bin:$PATH xcodebuild -exportArchive -archivePath "$archive" \
  -exportPath "$WORK/export" -exportOptionsPlist "$WORK/ExportOptions.plist" \
  -allowProvisioningUpdates -authenticationKeyPath "$APPLE_API_KEY_PATH" \
  -authenticationKeyID "$APPLE_API_KEY_ID" -authenticationKeyIssuerID "$APPLE_API_ISSUER"
