#!/bin/bash
#
# immurok Build & Deploy Script
# Usage: ./build-deploy.sh [options]
#
# Options:
#   -f, --firmware    Build and flash firmware
#   -a, --app         Build app
#   -p, --pam         Build PAM module
#   -s, --sign        Sign and deploy to /Applications
#   --local-dev       Pin local peer trust and stage a signed development pair (-a required)
#   --all             Build everything and deploy (default if no options)
#

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
SIGN_IDENTITY=""

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

log_info() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

# ── Xcode 工具链兜底 ────────────────────────────────────────────────────
# swift build（尤其 release + SwiftUI）需要 Xcode 工具链自带的宏插件
# (SwiftUIMacros)。本机 xcode-select 若指向 CommandLineTools，它没有宏插件，
# 构建会报 "External macro implementation type 'SwiftUIMacros.StateMacro'
# could not be found" → Build failed。这里在脚本内强制切到 Xcode（若已装），
# 只作用于本次构建的子进程，不改全局 xcode-select、无需 sudo。
if [ -z "${DEVELOPER_DIR:-}" ]; then
    _dd="$(xcode-select -p 2>/dev/null || true)"
    case "$_dd" in
        *CommandLineTools*|"")
            if [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
                export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
                log_info "Using Xcode toolchain (xcode-select points at CLT): $DEVELOPER_DIR"
            else
                log_warn "Xcode.app 未找到；swift build 可能失败（CLT 缺 SwiftUI 宏插件）"
                log_warn "请安装 Xcode，或 sudo xcode-select -s /path/to/Xcode.app/Contents/Developer"
            fi
            ;;
    esac
fi

# Pin the exact certificate. Older checkouts stored the identity's display name.
select_sign_identity() {
    if [ -n "$SIGN_IDENTITY" ]; then return; fi

    local saved_id_file="$SCRIPT_DIR/.sign-identity"
    local saved="" line hash name i choice chosen=0
    local record='^[[:space:]]*[0-9]+\)[[:space:]]+([[:xdigit:]]{40})[[:space:]]+"(.*)"$'
    local hashes=() names=() matches=()
    if [ -f "$saved_id_file" ]; then saved=$(cat "$saved_id_file"); fi
    while IFS= read -r line; do
        [[ "$line" =~ $record ]] || continue
        hash="${BASH_REMATCH[1]}"
        name="${BASH_REMATCH[2]}"
        if [[ "$saved" == "$hash" || "$saved" == "$name" ]]; then
            matches+=("${#hashes[@]}")
        fi
        hashes+=("$hash")
        names+=("$name")
    done < <(security find-identity -v -p codesigning)

    if [ -f "$saved_id_file" ]; then
        if [ "${#matches[@]}" -ne 1 ]; then
            log_error "Pinned signing identity '$saved' is unavailable or ambiguous. Restore the certificate and private key or explicitly update $saved_id_file."
            return 1
        fi
        chosen=${matches[0]}
    elif [ "${#hashes[@]}" -eq 0 ]; then
        log_error "No valid code signing identity in Keychain."
        return 1
    elif [ "${#hashes[@]}" -gt 1 ]; then
        echo "Available signing identities:"
        for i in "${!hashes[@]}"; do
            echo "  $((i + 1))) ${names[i]} (${hashes[i]})"
        done
        while true; do
            read -rp "Select identity [1-${#hashes[@]}]: " choice || return 1
            if [[ "$choice" =~ ^[1-9][0-9]*$ ]] && ((choice <= ${#hashes[@]})); then
                chosen=$((choice - 1))
                break
            fi
        done
    fi

    if $LOCAL_DEV && [[ "${names[chosen]}" == "Developer ID Application:"* ]]; then
        log_error "Use the standard build for Developer ID Application signing."
        exit 1
    fi
    SIGN_IDENTITY=${hashes[chosen]}
    if [ "$saved" != "$SIGN_IDENTITY" ]; then
        local pin_tmp
        pin_tmp=$(mktemp "${saved_id_file}.XXXXXX")
        printf '%s\n' "$SIGN_IDENTITY" > "$pin_tmp"
        mv "$pin_tmp" "$saved_id_file"
    fi
    log_info "Using pinned signing identity: ${names[chosen]} ($SIGN_IDENTITY)"
}

# Pin the certificate at compile time, independently of the runtime user's
# environment, home directory and keychain selection. Swift imports the
# literal from a generated Clang module. No generated source is tracked.
prepare_local_signer() {
    select_sign_identity
    [[ "$SIGN_IDENTITY" =~ ^[[:xdigit:]]{40}$ ]] || exit 1
    BUILD_ROOT=".build/local-dev/$SIGN_IDENTITY"
    local include="$SCRIPT_DIR/$BUILD_ROOT/Signer"
    local module='module ImmurokLocalSigner { header "Signer.h" export * }'
    local header='#define IMMUROK_LOCAL_SIGNER "certificate leaf = H\"'"$SIGN_IDENTITY"'\""'
    mkdir -p "$include"
    # Keep Swift's module cache valid on repeat builds with the same signer.
    if [[ ! -f "$include/module.modulemap" || "$(cat "$include/module.modulemap")" != "$module" ]]; then
        printf '%s\n' "$module" > "$include/module.modulemap"
    fi
    if [[ ! -f "$include/Signer.h" || "$(cat "$include/Signer.h")" != "$header" ]]; then
        printf '%s\n' "$header" > "$include/Signer.h"
    fi
    log_warn "Local development peer trust enabled. Do not distribute these binaries."
}

verify_peer() {
    local args=("$1" "$2")
    if $LOCAL_DEV; then
        args+=(--local-dev "$SIGN_IDENTITY")
    fi
    /bin/bash "$SCRIPT_DIR/packaging/verify-approval-peer.sh" "${args[@]}"
}

# Build firmware
build_firmware() {
    log_info "Building firmware..."
    cd "$PROJECT_DIR/firmware"
    pio run
    log_info "Firmware build complete"
}

# Flash firmware
flash_firmware() {
    log_info "Flashing firmware..."
    cd "$PROJECT_DIR/firmware"
    pio run -t upload
    log_info "Firmware flashed"
}

# Build PAM module
build_pam() {
    log_info "Building PAM module..."
    cd "$SCRIPT_DIR/pam"
    make
    log_info "PAM module build complete"
}

# Build PAM installer packages
build_pam_pkg() {
    log_info "Building PAM installer packages..."
    "$PROJECT_DIR/scripts/build-pam-pkg.sh"
    log_info "PAM packages built"
}

# Build app (Menu Bar App with integrated BLE/PAM)
build_app() {
    log_info "Building macOS app ($APP_ARCH)..."
    cd "$SCRIPT_DIR"

    # imk 的版本号是编译进去的常量，必须在 swift build 之前从 app 的
    # CFBundleShortVersionString 同步过去。改了 Info.plist 版本号后，
    # 生成的 CLISources/Version.swift 会出现在 git status 里，记得一起提交。
    "$SCRIPT_DIR/packaging/sync-cli-version.sh" \
        "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Resources/Info.plist)"
    # swift build's `--arch arm64 --arch x86_64` flag needs the xcbuild backend
    # which only ships with full Xcode.app. To stay CLT-friendly we build each
    # arch separately and lipo-combine. Cross-compile from arm64 host to
    # x86_64 works fine on Apple Silicon + CLT.
    # Swift 6.4 起默认 build system 变成 swiftbuild，产物落在 .build/out/ 而不是
    # .build/<arch>-apple-macosx/release/，下面的 lipo 会拿到陈旧二进制。钉死
    # native 后端（已标 deprecated，但目前仍可用）保住每 arch 独立产物路径。
    local extra=(--build-system native)
    if $LOCAL_DEV; then
        extra+=(--scratch-path "$BUILD_ROOT" -Xswiftc -DIMMUROK_LOCAL_DEVELOPMENT
                -Xswiftc -I -Xswiftc "$SCRIPT_DIR/$BUILD_ROOT/Signer")
    fi
    if [ "$DO_TEST_HOOKS" = true ]; then
        extra+=(-Xswiftc -DTEST_HOOKS)
        log_warn "TEST_HOOKS build: TEST:* control plane compiled in — do not ship"
    fi
    if [ "$APP_ARCH" = universal ]; then
        swift build -c release --arch arm64 "${extra[@]}"
        swift build -c release --arch x86_64 "${extra[@]}"
        mkdir -p "$APP_BUILD_DIR"
        for product in immurokApp imk; do
            lipo -create -output "$APP_BUILD_DIR/$product" \
                "$BUILD_ROOT/arm64-apple-macosx/release/$product" \
                "$BUILD_ROOT/x86_64-apple-macosx/release/$product"
        done
    else
        swift build -c release --arch "$APP_ARCH" "${extra[@]}"
    fi
    log_info "App build complete: $(lipo -archs "$APP_BUILD_DIR/immurokApp")"
}

# Assemble + sign the app bundle (no sudo needed) — shared by sign_deploy / agent_deploy
prepare_bundle() {
    select_sign_identity
    log_info "Preparing app bundle..."
    cd "$SCRIPT_DIR"

    # Ensure app bundle structure exists
    mkdir -p "$APP_BUNDLE"/Contents/{MacOS,Resources}

    # Copy executable (must be named "immurok" per Info.plist).
    cp "$APP_BUILD_DIR/immurokApp" "$APP_BUNDLE"/Contents/MacOS/immurok

    # Copy Info.plist
    cp Resources/Info.plist "$APP_BUNDLE"/Contents/

    # Auto-increment build number
    BUILD_NUM=$(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$APP_BUNDLE"/Contents/Info.plist)
    NEW_BUILD=$((BUILD_NUM + 1))
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $NEW_BUILD" "$APP_BUNDLE"/Contents/Info.plist
    log_info "Build number: $BUILD_NUM -> $NEW_BUILD"

    # Build the uninstall pkg (nopayload, postinstall does all cleanup) and
    # bundle it in app Resources for the in-app "uninstall" action. Mirrors
    # build-pkg.sh (which additionally signs it for release). UNSIGNED here
    # for local dev — without it, SetupManager.uninstall() fails immediately
    # and the About page froze (nested modal inside the SwiftUI alert action).
    if [ -f "packaging/uninstall-postinstall" ]; then
        UNINST_SCRIPTS="$(mktemp -d)"
        cp packaging/uninstall-postinstall "$UNINST_SCRIPTS/postinstall"
        chmod +x "$UNINST_SCRIPTS/postinstall"
        pkgbuild --nopayload --scripts "$UNINST_SCRIPTS" \
            --identifier "com.immurok.uninstall" --version "1.0" \
            "$APP_BUNDLE"/Contents/Resources/immurok_uninstall.pkg >/dev/null
        rm -rf "$UNINST_SCRIPTS"
        log_info "Uninstall pkg (unsigned, dev) bundled in app Resources"
    else
        log_warn "packaging/uninstall-postinstall not found"
    fi

    # Copy bundled OTA bridge firmware (1.6.0 HMAC bridge, frozen forever)
    if [ -f "Resources/fw-1.6.0-bridge.imfw" ]; then
        cp "Resources/fw-1.6.0-bridge.imfw" "$APP_BUNDLE"/Contents/Resources/
        log_info "OTA bridge firmware bundled in app Resources"
    else
        log_warn "OTA bridge firmware not found in Resources/"
    fi

    # Copy app icon
    if [ -f "Resources/AppIcon.icns" ]; then
        cp Resources/AppIcon.icns "$APP_BUNDLE"/Contents/Resources/
        log_info "App icon bundled"
    fi

    # Copy About-page logo (template PNG, tinted by accent color)
    if [ -f "Resources/icon.png" ]; then
        cp Resources/icon.png "$APP_BUNDLE"/Contents/Resources/
        log_info "About logo bundled"
    fi

    # Copy status bar icon template
    for f in Resources/StatusBarIconTemplate*.png; do
        [ -f "$f" ] && cp "$f" "$APP_BUNDLE"/Contents/Resources/
    done

    # Build the repair pkg (re-adds the immurok PAM line after a macOS upgrade
    # strips it from /etc/pam.d/authorization). Must run via system_installd —
    # osascript admin root is TCC-blocked from writing /etc/pam.d. Mirrors the
    # uninstall pkg flow. UNSIGNED here for local dev; build-pkg.sh signs it for
    # release. An unsigned pkg still installs via Installer after a Gatekeeper
    # override (right-click → Open).
    if [ -f "packaging/repair-postinstall" ]; then
        REPAIR_SCRIPTS="$(mktemp -d)"
        cp packaging/repair-postinstall "$REPAIR_SCRIPTS/postinstall"
        chmod +x "$REPAIR_SCRIPTS/postinstall"
        pkgbuild --nopayload --scripts "$REPAIR_SCRIPTS" \
            --identifier "com.immurok.repair" --version "1.0" \
            "$APP_BUNDLE"/Contents/Resources/immurok_repair.pkg >/dev/null
        rm -rf "$REPAIR_SCRIPTS"
        log_info "Repair pkg (unsigned, dev) bundled in app Resources"
    else
        log_warn "packaging/repair-postinstall not found"
    fi

    # Copy localization files to app bundle
    if [ -d "Resources/Localization" ]; then
        mkdir -p "$APP_BUNDLE"/Contents/Resources/Localization
        cp Resources/Localization/*.json "$APP_BUNDLE"/Contents/Resources/Localization/
        log_info "Localization files bundled in app Resources"
    fi

    log_info "Signing app with: $SIGN_IDENTITY"
    codesign --force --deep --sign "$SIGN_IDENTITY" \
        --entitlements immurok.entitlements \
        --options runtime \
        "$APP_BUNDLE"

    # Verify signature
    verify_peer "$APP_BUNDLE" com.immurok.app
    codesign --force --identifier com.immurok.imk --options runtime --sign "$SIGN_IDENTITY" "$APP_BUILD_DIR/imk"
    verify_peer "$APP_BUILD_DIR/imk" com.immurok.imk
}

finish_deployment() {
    verify_peer /usr/local/bin/imk com.immurok.imk
    verify_peer /Applications/immurok.app com.immurok.app
    # Persist the build number only after verifying both installed copies.
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $NEW_BUILD" "$SCRIPT_DIR/Resources/Info.plist"
    log_info "Verified installed App and imk (build $NEW_BUILD). Relaunching immurok..."
    open /Applications/immurok.app
}

# Sign and deploy (interactive: sudo prompts in terminal)
sign_deploy() {
    prepare_bundle

    # Quit running immurok before deploying
    if pgrep -x immurok > /dev/null 2>&1; then
        log_info "Quitting running immurok..."
        osascript -e 'quit app "immurok"' 2>/dev/null || true
        sleep 1
        # Force kill if still running
        pkill -x immurok 2>/dev/null || true
        sleep 0.5
    fi

    log_info "Deploying to /Applications..."
    sudo rm -rf /Applications/immurok.app
    sudo cp -r "$APP_BUNDLE" /Applications/

    log_info "App deployed to /Applications/immurok.app"

    log_info "Installing imk CLI to /usr/local/bin..."
    sudo mkdir -p /usr/local/bin
    sudo cp "$APP_BUILD_DIR/imk" /usr/local/bin/imk
    sudo chmod 755 /usr/local/bin/imk
    finish_deployment
}

# Agent deploy: all privileged ops in ONE `imk run --agent -- sudo` —
# imk pre-auth is single-consume and sudo timestamps don't cache on this
# machine, so a second sudo would hit the fingerprint gate after the app
# is already dead. Killing the app severs the imk wrapper (its exit code
# becomes meaningless) but the root shell keeps running, so success is
# judged by the DEPLOY_OK sentinel in the output, not the exit code.
agent_deploy() {
    prepare_bundle

    if ! command -v imk >/dev/null || ! pgrep -x immurok >/dev/null; then
        log_error "imk not installed or immurok app not running — use -s for interactive deploy"
        exit 1
    fi

    log_info "Requesting single-sudo deploy via imk (touch the sensor)..."
    local out
    out=$(imk run --agent -- sudo /bin/bash -c "
        pkill -x immurok 2>/dev/null || true
        sleep 1
        rm -rf /Applications/immurok.app
        cp -R '$SCRIPT_DIR/$APP_BUNDLE' /Applications/
        mkdir -p /usr/local/bin
        cp '$SCRIPT_DIR/$APP_BUILD_DIR/imk' /usr/local/bin/imk
        chmod 755 /usr/local/bin/imk
        echo DEPLOY_OK
    " 2>&1) || true
    echo "$out"

    if ! grep -q DEPLOY_OK <<< "$out"; then
        log_error "Agent deploy failed — no DEPLOY_OK sentinel (denied or error above)"
        exit 1
    fi

    finish_deployment
}

# Parse arguments
DO_FIRMWARE=false
DO_FLASH=false
DO_PAM=false
DO_APP=false
APP_ARCH=universal
BUILD_ROOT=".build"
LOCAL_DEV=false
DO_SIGN=false
DO_AGENT=false
DO_ALL=false
DO_TEST_HOOKS=false

if [ $# -eq 0 ]; then
    DO_ALL=true
fi

while [[ $# -gt 0 ]]; do
    case $1 in
        -f|--firmware)
            DO_FIRMWARE=true
            DO_FLASH=true
            shift
            ;;
        --firmware-only)
            DO_FIRMWARE=true
            shift
            ;;
        --local-dev)
            LOCAL_DEV=true
            shift
            ;;
        --arch)
            case "${2:-}" in
                x86_64|arm64|universal) APP_ARCH=$2 ;;
                *) log_error "--arch requires x86_64, arm64 or universal"; exit 1 ;;
            esac
            shift 2
            ;;
        -p|--pam)
            DO_PAM=true
            shift
            ;;
        -a|--app)
            DO_APP=true
            shift
            ;;
        -s|--sign)
            DO_SIGN=true
            shift
            ;;
        --agent)
            DO_AGENT=true
            shift
            ;;
        -t|--test-hooks)
            DO_TEST_HOOKS=true
            shift
            ;;
        --all)
            DO_ALL=true
            shift
            ;;
        -h|--help)
            echo "Usage: $0 [options]"
            echo ""
            echo "Options:"
            echo "  -f, --firmware    Build and flash firmware"
            echo "  --firmware-only   Build firmware without flashing"
            echo "  -p, --pam         Build PAM module"
            echo "  -a, --app         Build app"
            echo "  --local-dev       With -a, stage a local certificate build. Add -s to install."
            echo "  --arch ARCH        App architecture: x86_64, arm64 or universal (default)"
            echo "  -s, --sign        Sign and deploy to /Applications"
            echo "  --agent           Sign and deploy via imk single-sudo (for AI agents)"
            echo "  -t, --test-hooks  Compile TEST:* hooks into the app (devtest only, never ship)"
            echo "  --all             Build everything and deploy (default)"
            echo "  -h, --help        Show this help"
            exit 0
            ;;
        *)
            log_error "Unknown option: $1"
            exit 1
            ;;
    esac
done

APP_BUNDLE="immurok.app"
if $LOCAL_DEV; then
    if ! $DO_APP || $DO_ALL; then
        log_error "--local-dev requires -a and cannot be used with --all."
        exit 1
    fi
    prepare_local_signer
    APP_BUNDLE="$BUILD_ROOT/immurok.app"
fi
APP_BUILD_DIR="$BUILD_ROOT/universal/release"
if [ "$APP_ARCH" != universal ]; then
    APP_BUILD_DIR="$BUILD_ROOT/$APP_ARCH-apple-macosx/release"
fi

# Execute based on options
if $DO_ALL; then
    build_pam
    build_app
    sign_deploy
    build_pam_pkg
    log_info "All done! (Use -f to also build/flash firmware)"
else
    $DO_FIRMWARE && build_firmware
    $DO_FLASH && flash_firmware
    $DO_PAM && build_pam
    $DO_APP && build_app
    if $LOCAL_DEV && ! $DO_SIGN && ! $DO_AGENT; then
        prepare_bundle
        log_info "Verified development pair: $APP_BUNDLE and $APP_BUILD_DIR/imk"
    fi
    $DO_SIGN && sign_deploy
    $DO_AGENT && agent_deploy
fi

log_info "Complete!"
