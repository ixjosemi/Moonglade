#!/bin/sh
# Package Sources/ into .build/Moonglade.app.
#
# MOONGLADE_SIGN_IDENTITY selects the codesign identity. It defaults to "-",
# an ad-hoc signature, which is right for a build that never leaves the machine
# that made it. The release workflow overrides it with a self-signed identity
# that stays the same across releases, because TCC keys the automation grant to
# the signer: under an ad-hoc signature, whose identity is the binary's own
# hash, every update would look like a different app and lose the permission to
# focus your terminal.
set -eu

cd "$(dirname "$0")/.."

sign_identity="${MOONGLADE_SIGN_IDENTITY:--}"

swift build -c release
# Ask SwiftPM where it wrote the products rather than assuming .build/release:
# that symlink exists only under the native build system, and Swift Build, the
# default from Swift 6.4, writes them elsewhere.
products="$(swift build -c release --show-bin-path)"
bundle=".build/Moonglade.app"
/bin/rm -rf "$bundle"
/bin/mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources/bin"
/bin/cp config/Info.plist "$bundle/Contents/Info.plist"
/bin/cp config/AppIcon.icns "$bundle/Contents/Resources/AppIcon.icns"
/bin/cp "$products/MoongladeApp" "$bundle/Contents/MacOS/Moonglade"
/bin/cp "$products/moonglade" "$bundle/Contents/Resources/bin/moonglade"
/bin/cp -R "$products/Moonglade_MoongladeCore.bundle" "$bundle/Contents/Resources/"
/bin/cp -R "$products/Moonglade_MoongladeApp.bundle" "$bundle/Contents/Resources/"
/bin/cp scripts/install-app.sh "$bundle/Contents/Resources/install-app.sh"
# The app updates itself by running this copy: the same download, checksum
# and signer verification as `curl … | sh`, from a script it already trusts.
/bin/cp scripts/install-remote.sh "$bundle/Contents/Resources/install-remote.sh"
/bin/chmod 755 "$bundle/Contents/MacOS/Moonglade" "$bundle/Contents/Resources/bin/moonglade" \
    "$bundle/Contents/Resources/install-app.sh" "$bundle/Contents/Resources/install-remote.sh"
/usr/bin/codesign --force --sign "$sign_identity" --identifier com.moonglade.cli \
    "$bundle/Contents/Resources/bin/moonglade"
/usr/bin/codesign --force --sign "$sign_identity" "$bundle"
/usr/bin/printf 'Built %s\n' "$bundle"
