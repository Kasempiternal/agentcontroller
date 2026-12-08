#!/bin/bash
# AgentController build + sign + (optionally) notarize + install pipeline.
# Usage:
#   ./build.sh                 full release: Developer ID sign + notarize + staple + install
#   ./build.sh --skip-notarize Developer ID sign, skip notarization (first-launch may Gatekeeper-prompt)
#   ./build.sh --dev           ad-hoc sign only (fastest; TCC grants won't persist rebuilds)
#   ./build.sh --check         run preflight guardrails and contract checks only (no build/install)

set -euo pipefail

MODE="${1:-release}"
SIGN_ID="${SIGN_ID:-Developer ID Application: Izotz Cristobal Mota (U4VYZ8CUN9)}"
ENTITLEMENTS="Resources/AgentController.entitlements"
BUILD_DIR="build/AgentController.app"
NOTARY_PROFILE="${NOTARY_PROFILE:-agentcontroller-notary}"

cd "$(dirname "$0")"

# Marketing version straight from the bundle so the DMG name + volume match the app.
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist 2>/dev/null || echo 0.0.0)"
DMG="build/AgentController-${VERSION}.dmg"

say() { printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }
die() { printf '\n\033[1;31m== ERROR: %s ==\033[0m\n' "$*" >&2; exit 1; }

run_quiet_or_die() {
    local label="$1"
    shift
    local log_file
    log_file="$(mktemp -t agentcontroller-build.XXXXXX)"
    if ! "$@" >"$log_file" 2>&1; then
        printf '\n--- %s output ---\n' "$label" >&2
        cat "$log_file" >&2
        rm -f "$log_file"
        die "$label failed"
    fi
    rm -f "$log_file"
}

run_preflight() {
    say "Preflight checks (focus-guard + architecture guardrails)"
    run_quiet_or_die "focus-guard self-test" python3 -I Integrations/claude/hooks/focus-guard.py --self-test
    run_quiet_or_die "architecture guardrails" bash Scripts/arch-guardrails.sh
}

case "$MODE" in
    --check)
        run_preflight
        say "Contract check"
        bash Scripts/check-tool-contract.sh
        printf '\n\033[1;32mPreflight checks passed.\033[0m\n'
        exit 0
        ;;
    --dev|--skip-notarize|release)
        ;;
    *)
        echo "Unknown mode: $MODE (use --dev, --skip-notarize, --check, or no arg for full release)" >&2
        exit 1
        ;;
esac

# Fail fast if Developer ID signing is requested but the identity isn't in the keychain.
# Ad-hoc (--dev) signing uses the "-" pseudo-identity and needs no lookup.
if [ "$MODE" = "release" ] || [ "$MODE" = "--skip-notarize" ]; then
    if ! security find-identity -v -p codesigning 2>/dev/null | grep -qF "$SIGN_ID"; then
        die "Signing identity not found in keychain: '$SIGN_ID'
       Available codesigning identities:
$(security find-identity -v -p codesigning 2>/dev/null | sed 's/^/         /')
       Set a valid one with:  SIGN_ID='Developer ID Application: ...' ./build.sh $MODE"
    fi
fi

run_preflight

say "Swift build (release, arm64, warnings as errors)"
swift build -c release --arch arm64 -Xswiftc -warnings-as-errors
# Where the products went depends on the toolchain (`.build/arm64-apple-macosx/release` before,
# `.build/out/Products/Release` since Xcode 27): ask SwiftPM instead of copying a stale path.
BIN_DIR="$(swift build -c release --arch arm64 --show-bin-path)"
[ -x "$BIN_DIR/AgentController" ] || die "swift build did not produce $BIN_DIR/AgentController"
[ -x "$BIN_DIR/agentcontroller-cli" ] || die "swift build did not produce $BIN_DIR/agentcontroller-cli"

say "Generating macOS app icon"
ICON_SOURCE="Resources/AgentControllerIcon.png"
ICONSET="build/AgentController.iconset"
ICON_FILE="build/AgentController.icns"
rm -rf "$ICONSET" "$ICON_FILE"
mkdir -p "$ICONSET"
sips -z 16 16     "$ICON_SOURCE" --out "$ICONSET/icon_16x16.png" >/dev/null
sips -z 32 32     "$ICON_SOURCE" --out "$ICONSET/icon_16x16@2x.png" >/dev/null
sips -z 32 32     "$ICON_SOURCE" --out "$ICONSET/icon_32x32.png" >/dev/null
sips -z 64 64     "$ICON_SOURCE" --out "$ICONSET/icon_32x32@2x.png" >/dev/null
sips -z 128 128   "$ICON_SOURCE" --out "$ICONSET/icon_128x128.png" >/dev/null
sips -z 256 256   "$ICON_SOURCE" --out "$ICONSET/icon_128x128@2x.png" >/dev/null
sips -z 256 256   "$ICON_SOURCE" --out "$ICONSET/icon_256x256.png" >/dev/null
sips -z 512 512   "$ICON_SOURCE" --out "$ICONSET/icon_256x256@2x.png" >/dev/null
sips -z 512 512   "$ICON_SOURCE" --out "$ICONSET/icon_512x512.png" >/dev/null
sips -z 1024 1024 "$ICON_SOURCE" --out "$ICONSET/icon_512x512@2x.png" >/dev/null
iconutil -c icns "$ICONSET" -o "$ICON_FILE"
rm -rf "$ICONSET"

say "Assembling .app bundle"
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR/Contents/MacOS" "$BUILD_DIR/Contents/Resources" "$BUILD_DIR/Contents/Helpers"
cp "$BIN_DIR/AgentController" "$BUILD_DIR/Contents/MacOS/"
cp Resources/Info.plist "$BUILD_DIR/Contents/"
cp "$ICON_FILE" "$BUILD_DIR/Contents/Resources/AgentController.icns"

# Bundle the compiled CLI (also the sole MCP stdio bridge `agentcontroller mcp`),
# the Claude Code and Antigravity integration kits, and the iOS MCP server.
# Helpers/, not MacOS/: on a case-insensitive disk `agentcontroller` IS `AgentController`.
cp "$BIN_DIR/agentcontroller-cli" "$BUILD_DIR/Contents/Helpers/agentcontroller"
chmod 755 "$BUILD_DIR/Contents/Helpers/agentcontroller"

KIT_STAGE="$BUILD_DIR/Contents/Resources/claude"
mkdir -p "$KIT_STAGE/skills/agentcontroller"
cp Integrations/claude/install.sh Integrations/claude/CLAUDE-block.md "$KIT_STAGE/"
cp Integrations/claude/hooks/focus-guard.py "$KIT_STAGE/focus-guard.py"
cp Integrations/claude/skills/agentcontroller/SKILL.md "$KIT_STAGE/skills/agentcontroller/SKILL.md"
python3 -I "$KIT_STAGE/focus-guard.py" --self-test >/dev/null || die "bundled focus-guard hook self-test failed"

AGY_STAGE="$BUILD_DIR/Contents/Resources/antigravity"
mkdir -p "$AGY_STAGE"
cp Integrations/antigravity/install.sh Integrations/antigravity/autonomy-rule.md "$AGY_STAGE/"

say "Building the iOS MCP server"
command -v npm >/dev/null || die "npm not found: the iOS server needs Node 18+ to build"
run_quiet_or_die "iOS npm ci" bash -c 'cd iOS && npm ci --no-audit --no-fund'
run_quiet_or_die "iOS npm run build" bash -c 'cd iOS && npm run build'
IOS_STAGE="$BUILD_DIR/Contents/Resources/ios-server"
mkdir -p "$IOS_STAGE/src/idb"
cp -R iOS/dist iOS/proto "$IOS_STAGE/"
cp iOS/package.json iOS/package-lock.json iOS/LICENSE "$IOS_STAGE/"
cp -R iOS/src/idb/ax-scan "$IOS_STAGE/src/idb/"   # compiled on the Mac by `--setup` (Xcode tools)
# Production dependencies only, and no optional native addon: nothing unsigned may ride along.
run_quiet_or_die "iOS production dependencies" bash -c 'cd "$1" && npm ci --omit=dev --omit=optional --no-audit --no-fund' _ "$IOS_STAGE"
if find "$IOS_STAGE" -type f -exec file {} + 2>/dev/null | grep -q "Mach-O"; then
    die "A Mach-O binary is inside the bundled iOS server; it would fail notarization unsigned"
fi
printf '%s %s %s\n' "$VERSION" "$(git rev-parse --short HEAD 2>/dev/null || echo src)" "$(date +%s)" > "$IOS_STAGE/.bundle-stamp"

case "$MODE" in
    --dev)
        say "Signing ad-hoc (dev mode: TCC will NOT persist across rebuilds)"
        codesign --force --sign - "$BUILD_DIR/Contents/Helpers/agentcontroller"
        codesign --force --sign - "$BUILD_DIR"
        ;;
    --skip-notarize|release)
        say "Signing with Developer ID + hardened runtime"
        # Nested code first, then the app that seals it.
        codesign --force --options runtime --timestamp --sign "$SIGN_ID" \
            "$BUILD_DIR/Contents/Helpers/agentcontroller"
        codesign --force --options runtime \
            --entitlements "$ENTITLEMENTS" \
            --sign "$SIGN_ID" \
            --timestamp \
            "$BUILD_DIR"
        ;;
esac

if [ "$MODE" = "release" ]; then
    say "Notarizing (this takes 1-3 min)"
    ZIP="build/AgentController.zip"
    rm -f "$ZIP"
    ditto -c -k --keepParent "$BUILD_DIR" "$ZIP"

    # Capture notarytool output so we can confirm Apple actually Accepted the build
    # before stapling. --wait blocks until the submission reaches a terminal state.
    NOTARY_OUT="$(xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait 2>&1)"
    printf '%s\n' "$NOTARY_OUT"
    rm -f "$ZIP"

    if ! printf '%s\n' "$NOTARY_OUT" | grep -Eq 'status:[[:space:]]*Accepted'; then
        die "Notarization did not reach 'status: Accepted'. Aborting before staple.
       Inspect the submission with:
         xcrun notarytool log <submission-id> --keychain-profile '$NOTARY_PROFILE'"
    fi

    say "Stapling notarization ticket"
    xcrun stapler staple "$BUILD_DIR"
fi

# --- Distributable DMG -------------------------------------------------------
# Built for the distribution modes (release / --skip-notarize), skipped for the
# fast --dev iteration loop. In release the DMG is itself signed + notarized +
# stapled so it opens with NO Gatekeeper warning on any Mac.
if [ "$MODE" != "--dev" ]; then
    say "Building DMG ($DMG)"
    STAGING="build/dmg-staging"
    rm -rf "$STAGING" "$DMG"
    mkdir -p "$STAGING"
    cp -R "$BUILD_DIR" "$STAGING/AgentController.app"
    ln -s /Applications "$STAGING/Applications"     # drag-to-install target
    hdiutil create -volname "AgentController $VERSION" \
        -srcfolder "$STAGING" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
    rm -rf "$STAGING"

    # Sign the DMG wrapper in both distribution modes (the final message says
    # "signed", so keep that true for --skip-notarize too, not just release).
    codesign --force --sign "$SIGN_ID" --timestamp "$DMG"
    if [ "$MODE" = "release" ]; then
        say "Notarizing DMG (1-3 min)"
        DMG_NOTARY_OUT="$(xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait 2>&1)"
        printf '%s\n' "$DMG_NOTARY_OUT"
        printf '%s\n' "$DMG_NOTARY_OUT" | grep -Eq 'status:[[:space:]]*Accepted' \
            || die "DMG notarization did not reach 'status: Accepted'. Aborting before staple."
        xcrun stapler staple "$DMG"
        say "Verifying stapled DMG (Gatekeeper)"
        spctl -a -t open --context context:primary-signature -vv "$DMG" 2>&1 | head -3 || true
    fi
fi

# Stop the running app only now, after the build, signing and notarization have all
# succeeded. Killing it first meant any compile or notary failure left every open
# session without AgentController.
say "Stopping the running AgentController"
pkill -x AgentController 2>/dev/null || true
for _ in $(seq 1 20); do pgrep -x AgentController >/dev/null || break; sleep 0.25; done

say "Installing to /Applications (atomic Contents swap)"
# Replace the bundle's Contents by staging + rename swap, never deleting the
# outer /Applications/AgentController.app directory (macOS App Management refuses
# deletion of the bundle folder itself from a terminal) and never leaving an
# empty .app if `ditto` fails mid-copy.
APP_DST="/Applications/AgentController.app"
mkdir -p "$APP_DST"
rm -rf "$APP_DST/Contents.new" "$APP_DST/Contents.old"
ditto "$BUILD_DIR/Contents" "$APP_DST/Contents.new"
if [ -d "$APP_DST/Contents" ]; then
    mv "$APP_DST/Contents" "$APP_DST/Contents.old"
fi
if ! mv "$APP_DST/Contents.new" "$APP_DST/Contents"; then
    [ -d "$APP_DST/Contents.old" ] && mv "$APP_DST/Contents.old" "$APP_DST/Contents"
    die "Failed to swap $APP_DST/Contents into place"
fi
rm -rf "$APP_DST/Contents.old"
xattr -cr "$APP_DST"

say "Installing the agentcontroller CLI to ~/.agentcontroller/bin/"
# Built as the product `agentcontroller-cli` and installed under the name users type.
# SwiftPM writes every product into one directory, and on macOS's case-insensitive
# filesystem a product named `agentcontroller` collides with `AgentController`.
mkdir -p ~/.agentcontroller/bin
chmod 700 ~/.agentcontroller
# Stage then rename into place: this binary is also the live MCP bridge
# (`agentcontroller mcp`) for every open session; overwriting a running Mach-O
# in place invalidates its code signature and the kernel SIGKILLs it on page-in.
CLI_STAGED=~/.agentcontroller/bin/.agentcontroller.new
cp "$BUILD_DIR/Contents/Helpers/agentcontroller" "$CLI_STAGED"
chmod 755 "$CLI_STAGED"
mv -f "$CLI_STAGED" ~/.agentcontroller/bin/agentcontroller

~/.agentcontroller/bin/agentcontroller mcp --check >/dev/null \
    || die "Installed CLI does not run \`agentcontroller mcp\` (compiled MCP bridge)"

say "Installing the iOS MCP server to ~/.agentcontroller/ios-server"
# Swapped by rename: open sessions keep the files they already loaded.
rm -rf ~/.agentcontroller/.ios-server.new ~/.agentcontroller/.ios-server.old
ditto "$BUILD_DIR/Contents/Resources/ios-server" ~/.agentcontroller/.ios-server.new
[ -d ~/.agentcontroller/ios-server ] && mv ~/.agentcontroller/ios-server ~/.agentcontroller/.ios-server.old
mv ~/.agentcontroller/.ios-server.new ~/.agentcontroller/ios-server
rm -rf ~/.agentcontroller/.ios-server.old

if [ "${AGENTCONTROLLER_SKIP_CLAUDE:-0}" != "1" ]; then
    say "Setting up Claude Code (MCP servers, autonomy rule, focus-guard hook, skill)"
    bash Integrations/claude/install.sh || printf '\033[1;33m== Claude Code setup reported gaps (see above); rerun: agentcontroller install-claude ==\033[0m\n'
fi

say "Launching"
# Launch by path, not `open -a AgentController`: LaunchServices hasn't necessarily
# indexed the just-copied bundle by name yet, which makes `-a` fail on a fresh install.
# -g: the user keeps their frontmost app; the app shows its window itself if it needs grants.
open -g "/Applications/AgentController.app"

sleep 1
say "Verification"
codesign -dvv /Applications/AgentController.app 2>&1 | grep -E "Identifier|TeamIdentifier|Authority|flags" || true
if [ "$MODE" = "release" ]; then
    spctl -a -vvv /Applications/AgentController.app 2>&1 | head -5 || true
fi
pgrep -fl AgentController || echo "(not running; check Console for crash)"

printf '\n\033[1;32mDone.\033[0m First launch: grant Accessibility + Screen Recording once; they persist forever with Team ID U4VYZ8CUN9.\n'
printf '\033[1;32mMCP bridge:\033[0m command ~/.agentcontroller/bin/agentcontroller, args ["mcp"]\n'
if ! command -v agentcontroller >/dev/null 2>&1; then
    printf '\033[1;33mCLI:\033[0m installed at ~/.agentcontroller/bin/agentcontroller. Put it on your PATH to use it:\n'
    printf '        echo '"'"'export PATH="$HOME/.agentcontroller/bin:$PATH"'"'"' >> ~/.zshrc\n'
else
    printf '\033[1;32mCLI:\033[0m agentcontroller is on your PATH. Try `agentcontroller tools`\n'
fi
if [ "$MODE" != "--dev" ] && [ -f "$DMG" ]; then
    if [ "$MODE" = "release" ]; then
        printf '\033[1;32mDistributable:\033[0m %s  (signed + notarized + stapled; ships anywhere)\n' "$DMG"
    else
        # shellcheck disable=SC2016  # the backticks are literal punctuation in the hint text, not a subshell
        printf '\033[1;33mDistributable:\033[0m %s  (signed, NOT notarized; for local testing; use `./build.sh` for a notarized DMG)\n' "$DMG"
    fi
fi
