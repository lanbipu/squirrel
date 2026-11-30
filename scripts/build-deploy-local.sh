#!/usr/bin/env bash
# Standalone native arm64 build & atomic deploy script for Squirrel.app
# Uses macOS Command Line Tools (swiftc) — no Xcode.app required.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_DIR="$REPO_ROOT/build/arm64"
APP_BUNDLE="$BUILD_DIR/Squirrel.app"
INSTALL_ROOT="$HOME/Library/Input Methods"
INSTALL_APP="$INSTALL_ROOT/Squirrel.app"
RIME_USER_DIR="$HOME/Library/Rime"

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
PLIST_BUDDY="/usr/libexec/PlistBuddy"

BUNDLE_ID="im.rime.inputmethod.Squirrel"
BUNDLE_VERSION="1.1.2"
BUNDLE_DISPLAY_NAME="Squirrel Input Method"
MIN_MACOS_VERSION="15.0"
SWIFT_TARGET="arm64-apple-macosx15.0"

BUILD_ONLY=false
FLUSH_ICONS=false
STAGE_DIR=""

resolve_tmpdir() {
  local base="${TMPDIR:-}"
  if [[ -z "$base" ]]; then
    base="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)"
  fi
  base="${base:-/tmp}"
  base="${base%/}"
  printf '%s' "${base:-/tmp}"
}

cleanup_stage_dir() {
  if [[ -n "${STAGE_DIR:-}" && -d "$STAGE_DIR" ]]; then
    rm -rf "$STAGE_DIR"
  fi
}
trap cleanup_stage_dir EXIT

usage() {
  cat <<'EOF'
Usage: scripts/build-deploy-local.sh [OPTIONS]

Build a native arm64 Squirrel.app using Command Line Tools (swiftc) with
librime-octagram.dylib only, sign ad-hoc inside-out, and atomically deploy
to ~/Library/Input Methods/Squirrel.app.

Options:
  --build-only    Compile, assemble, and verify build/arm64/Squirrel.app without deploying
  --flush-icons   Restart user-owned icon/IMK agents after deploy (TextInputMenuAgent,
                  imklaunchagent, CursorUIViewService, TextInputSwitcher)
  -h, --help      Show this help message
EOF
}

while (($# > 0)); do
  case "$1" in
    --build-only)
      BUILD_ONLY=true
      shift
      ;;
    --flush-icons)
      FLUSH_ICONS=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

log() {
  printf '[build-deploy] %s\n' "$*"
}

die() {
  printf '[build-deploy] ERROR: %s\n' "$*" >&2
  exit 1
}

require_path() {
  local path="$1"
  [[ -e "$path" ]] || die "Required path missing: $path"
}

copy_thin_arm64() {
  local src="$1"
  local dst="$2"
  mkdir -p "$(dirname "$dst")"
  local archs
  archs="$(lipo -archs "$src")"
  if [[ "$archs" == "arm64" ]]; then
    cp -f "$src" "$dst"
  elif [[ " $archs " == *" arm64 "* ]]; then
    lipo -thin arm64 "$src" -output "$dst"
  else
    die "Binary does not contain arm64 slice: $src (archs: $archs)"
  fi
  chmod 755 "$dst"
}

thin_arm64_inplace() {
  local bin="$1"
  require_path "$bin"
  local archs
  archs="$(lipo -archs "$bin")"
  if [[ "$archs" == "arm64" ]]; then
    return 0
  elif [[ " $archs " == *" arm64 "* ]]; then
    local tmp="${bin}.arm64.tmp"
    local mode
    mode="$(stat -f '%Lp' "$bin")"
    lipo -thin arm64 "$bin" -output "$tmp"
    chmod "$mode" "$tmp"
    mv -f "$tmp" "$bin"
  else
    die "Binary does not contain arm64 slice: $bin (archs: $archs)"
  fi
}

verify_all_macho_arm64() {
  local bundle="$1"
  local macho archs count=0
  while IFS= read -r macho; do
    [[ -n "$macho" ]] || continue
    archs="$(lipo -archs "$macho")"
    [[ "$archs" == "arm64" ]] || die "Non-arm64 Mach-O in bundle: ${macho#"$bundle/"} (archs: $archs)"
    count=$((count + 1))
  done < <(find "$bundle" -type f -exec file -b {} \; -print | awk 'NR%2==1 { desc=$0 } NR%2==0 { if (desc ~ /Mach-O/) print $0 }')
  ((count > 0)) || die "No Mach-O binaries found in $bundle"
  log "Verified all $count Mach-O binaries in bundle are strictly thin arm64"
}

set_plist_key() {
  local plist="$1"
  local key="$2"
  local type="$3"
  local value="$4"
  if "$PLIST_BUDDY" -c "Print :$key" "$plist" >/dev/null 2>&1; then
    "$PLIST_BUDDY" -c "Set :$key $value" "$plist"
  else
    "$PLIST_BUDDY" -c "Add :$key $type $value" "$plist"
  fi
}

generate_icns() {
  local pdf_src="$1"
  local icns_dst="$2"
  local iconset_dir="$BUILD_DIR/RimeIcon.iconset"
  rm -rf "$iconset_dir"
  mkdir -p "$iconset_dir"

  swift - "$pdf_src" "$iconset_dir" <<'SWIFT'
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count == 3 else {
  fputs("Expected <pdf_path> <iconset_dir>\n", stderr)
  exit(1)
}
let pdfURL = URL(fileURLWithPath: CommandLine.arguments[1])
let outDir = URL(fileURLWithPath: CommandLine.arguments[2])

guard let doc = CGPDFDocument(pdfURL as CFURL), let page = doc.page(at: 1) else {
  fputs("Failed to load PDF: \(pdfURL.path)\n", stderr)
  exit(1)
}

let mediaBox = page.getBoxRect(.mediaBox)
let specs: [(String, Int)] = [
  ("icon_16x16.png", 16),
  ("icon_16x16@2x.png", 32),
  ("icon_32x32.png", 32),
  ("icon_32x32@2x.png", 64),
  ("icon_128x128.png", 128),
  ("icon_128x128@2x.png", 256),
  ("icon_256x256.png", 256),
  ("icon_256x256@2x.png", 512),
  ("icon_512x512.png", 512),
  ("icon_512x512@2x.png", 1024),
]

let colorSpace = CGColorSpaceCreateDeviceRGB()
for (name, px) in specs {
  guard let ctx = CGContext(
    data: nil,
    width: px,
    height: px,
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
  ) else {
    fputs("Failed to create CGContext for \(name)\n", stderr)
    exit(1)
  }
  ctx.interpolationQuality = .high
  ctx.setAllowsAntialiasing(true)
  ctx.setShouldAntialias(true)
  let scale = min(CGFloat(px) / mediaBox.width, CGFloat(px) / mediaBox.height)
  let drawW = mediaBox.width * scale
  let drawH = mediaBox.height * scale
  ctx.translateBy(x: (CGFloat(px) - drawW) / 2.0, y: (CGFloat(px) - drawH) / 2.0)
  ctx.scaleBy(x: scale, y: scale)
  ctx.translateBy(x: -mediaBox.origin.x, y: -mediaBox.origin.y)
  ctx.drawPDFPage(page)

  guard let image = ctx.makeImage() else {
    fputs("Failed to render CGImage for \(name)\n", stderr)
    exit(1)
  }
  let rep = NSBitmapImageRep(cgImage: image)
  guard let pngData = rep.representation(using: .png, properties: [:]) else {
    fputs("Failed to encode PNG for \(name)\n", stderr)
    exit(1)
  }
  try pngData.write(to: outDir.appendingPathComponent(name))
}
SWIFT

  iconutil -c icns "$iconset_dir" -o "$icns_dst"
}

convert_xcstrings() {
  local resources_src="$1"
  local resources_dst="$2"

  python3 - "$resources_src" "$resources_dst" <<'PY'
import json
import os
import plistlib
import sys

src_dir, dst_dir = sys.argv[1], sys.argv[2]

for catalog in ("InfoPlist", "Localizable"):
    path = os.path.join(src_dir, f"{catalog}.xcstrings")
    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)

    source_lang = data.get("sourceLanguage", "en")
    strings = data.get("strings", {})
    langs = {source_lang}
    for entry in strings.values():
        langs.update(entry.get("localizations", {}).keys())

    for lang in sorted(langs):
        table = {}
        for key, entry in strings.items():
            loc = entry.get("localizations", {}).get(lang)
            if loc and "stringUnit" in loc and "value" in loc["stringUnit"]:
                table[key] = loc["stringUnit"]["value"]
            elif lang == source_lang:
                table[key] = key

        lproj = os.path.join(dst_dir, f"{lang}.lproj")
        os.makedirs(lproj, exist_ok=True)
        out_path = os.path.join(lproj, f"{catalog}.strings")
        with open(out_path, "wb") as out:
            plistlib.dump(table, out, fmt=plistlib.FMT_BINARY)
PY
}

verify_inputs() {
  require_path "$REPO_ROOT/sources/Squirrel-Bridging-Header.h"
  require_path "$REPO_ROOT/librime/src/rime_api.h"
  require_path "$REPO_ROOT/lib/librime.1.dylib"
  require_path "$REPO_ROOT/lib/rime-plugins/librime-octagram.dylib"
  require_path "$REPO_ROOT/bin/rime_deployer"
  require_path "$REPO_ROOT/bin/rime_dict_manager"
  require_path "$REPO_ROOT/bin/rime-install"
  require_path "$REPO_ROOT/Frameworks/Sparkle.framework"
  require_path "$REPO_ROOT/resources/Info.plist"
  require_path "$REPO_ROOT/resources/Squirrel.entitlements"
  require_path "$REPO_ROOT/resources/InfoPlist.xcstrings"
  require_path "$REPO_ROOT/resources/Localizable.xcstrings"
  require_path "$REPO_ROOT/resources/rime.pdf"
  require_path "$REPO_ROOT/resources/pinyin.pdf"
  require_path "$REPO_ROOT/resources/squirrel_hans.tiff"
  require_path "$REPO_ROOT/data/squirrel.yaml"
  require_path "$REPO_ROOT/data/plum"
  require_path "$REPO_ROOT/data/opencc"
  require_path "$REPO_ROOT/LICENSE.txt"
  require_path "$REPO_ROOT/README.md"
}

compile_swift() {
  mkdir -p "$BUILD_DIR"
  local sdk_path
  sdk_path="$(xcrun --show-sdk-path)"
  local swift_files=()
  while IFS= read -r file; do
    swift_files+=("$file")
  done < <(find "$REPO_ROOT/sources" -maxdepth 1 -name '*.swift' | sort)
  ((${#swift_files[@]} > 0)) || die "No Swift source files found in $REPO_ROOT/sources"

  log "Compiling ${#swift_files[@]} Swift files for $SWIFT_TARGET..."
  swiftc \
    -O \
    -whole-module-optimization \
    -swift-version 5 \
    -enable-bare-slash-regex \
    -module-name Squirrel \
    -target "$SWIFT_TARGET" \
    -sdk "$sdk_path" \
    -import-objc-header "$REPO_ROOT/sources/Squirrel-Bridging-Header.h" \
    -I "$REPO_ROOT/librime/src" \
    -I "$REPO_ROOT/librime/include" \
    -F "$REPO_ROOT/Frameworks" \
    -L "$REPO_ROOT/lib" \
    -lrime.1 \
    -framework Cocoa \
    -framework InputMethodKit \
    -framework Carbon \
    -framework QuartzCore \
    -framework UserNotifications \
    -framework Sparkle \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    -Xlinker -rpath -Xlinker @loader_path/../Frameworks \
    -o "$BUILD_DIR/Squirrel" \
    "${swift_files[@]}"

  local built_archs
  built_archs="$(lipo -archs "$BUILD_DIR/Squirrel")"
  [[ "$built_archs" == "arm64" ]] || die "Expected thin arm64 binary, got: $built_archs"
  log "Compiled $BUILD_DIR/Squirrel ($(stat -f%z "$BUILD_DIR/Squirrel") bytes, $built_archs)"
}

assemble_bundle() {
  log "Assembling $APP_BUNDLE..."
  rm -rf "$APP_BUNDLE"

  local contents="$APP_BUNDLE/Contents"
  local macos_dir="$contents/MacOS"
  local frameworks_dir="$contents/Frameworks"
  local plugins_dir="$frameworks_dir/rime-plugins"
  local resources_dir="$contents/Resources"
  local shared_dir="$contents/SharedSupport"

  mkdir -p "$macos_dir" "$plugins_dir" "$resources_dir" "$shared_dir/opencc"

  # PkgInfo
  printf 'APPL????' > "$contents/PkgInfo"

  # Executables (thin arm64; keep repo lib/ and bin/ untouched)
  cp -f "$BUILD_DIR/Squirrel" "$macos_dir/Squirrel"
  chmod 755 "$macos_dir/Squirrel"
  copy_thin_arm64 "$REPO_ROOT/bin/rime_deployer" "$macos_dir/rime_deployer"
  copy_thin_arm64 "$REPO_ROOT/bin/rime_dict_manager" "$macos_dir/rime_dict_manager"
  cp -f "$REPO_ROOT/bin/rime-install" "$macos_dir/rime-install"
  chmod 755 "$macos_dir/rime-install"

  # Frameworks & plugins (librime.1.dylib + librime-octagram.dylib ONLY; no lua/predict)
  copy_thin_arm64 "$REPO_ROOT/lib/librime.1.dylib" "$frameworks_dir/librime.1.dylib"
  copy_thin_arm64 "$REPO_ROOT/lib/rime-plugins/librime-octagram.dylib" "$plugins_dir/librime-octagram.dylib"

  # Sparkle.framework (preserve symlinks, strip Headers / PrivateHeaders / Modules, thin all 5 Mach-O binaries to arm64)
  cp -RP "$REPO_ROOT/Frameworks/Sparkle.framework" "$frameworks_dir/Sparkle.framework"
  rm -rf \
    "$frameworks_dir/Sparkle.framework/Headers" \
    "$frameworks_dir/Sparkle.framework/PrivateHeaders" \
    "$frameworks_dir/Sparkle.framework/Modules" \
    "$frameworks_dir/Sparkle.framework/Versions/Current/Headers" \
    "$frameworks_dir/Sparkle.framework/Versions/Current/PrivateHeaders" \
    "$frameworks_dir/Sparkle.framework/Versions/Current/Modules"
  local sparkle_ver
  sparkle_ver="$(cd "$frameworks_dir/Sparkle.framework/Versions/Current" && pwd -P)"
  thin_arm64_inplace "$sparkle_ver/Sparkle"
  thin_arm64_inplace "$sparkle_ver/Autoupdate"
  thin_arm64_inplace "$sparkle_ver/Updater.app/Contents/MacOS/Updater"
  thin_arm64_inplace "$sparkle_ver/XPCServices/Downloader.xpc/Contents/MacOS/Downloader"
  thin_arm64_inplace "$sparkle_ver/XPCServices/Installer.xpc/Contents/MacOS/Installer"

  # Resources & localizations (keep repo resources/pinyin.pdf out of deployed bundle)
  cp -f \
    "$REPO_ROOT/resources/rime.pdf" \
    "$REPO_ROOT/resources/squirrel_hans.tiff" \
    "$REPO_ROOT/LICENSE.txt" \
    "$REPO_ROOT/README.md" \
    "$resources_dir/"
  generate_icns "$REPO_ROOT/resources/rime.pdf" "$resources_dir/RimeIcon.icns"
  convert_xcstrings "$REPO_ROOT/resources" "$resources_dir"

  # Info.plist (local build metadata; disable Sparkle auto-checks & strip Sparkle feed/installer/key entries)
  local plist="$contents/Info.plist"
  cp -f "$REPO_ROOT/resources/Info.plist" "$plist"
  set_plist_key "$plist" "CFBundleIdentifier" string "$BUNDLE_ID"
  set_plist_key "$plist" "CFBundleVersion" string "$BUNDLE_VERSION"
  set_plist_key "$plist" "CFBundleShortVersionString" string "$BUNDLE_VERSION"
  set_plist_key "$plist" "CFBundleDisplayName" string "$BUNDLE_DISPLAY_NAME"
  set_plist_key "$plist" "LSApplicationCategoryType" string "public.app-category.utilities"
  set_plist_key "$plist" "LSMinimumSystemVersion" string "$MIN_MACOS_VERSION"
  set_plist_key "$plist" "SUEnableAutomaticChecks" bool "false"
  "$PLIST_BUDDY" -c "Delete :SUFeedURL" "$plist" >/dev/null 2>&1 || true
  "$PLIST_BUDDY" -c "Delete :SUEnableInstallerLauncherService" "$plist" >/dev/null 2>&1 || true
  "$PLIST_BUDDY" -c "Delete :SUPublicEDKey" "$plist" >/dev/null 2>&1 || true
  plutil -lint "$plist" >/dev/null

  # SharedSupport (squirrel.yaml, plum/*, opencc/*)
  cp -f "$REPO_ROOT/data/squirrel.yaml" "$shared_dir/"
  cp -f "$REPO_ROOT"/data/plum/* "$shared_dir/"
  cp -f "$REPO_ROOT"/data/opencc/* "$shared_dir/opencc/"

  # Verify every Mach-O in the assembled bundle is strictly arm64
  verify_all_macho_arm64 "$APP_BUNDLE"

  # Strip extended attributes before signing
  xattr -cr "$APP_BUNDLE"
}

sign_bundle() {
  local bundle="$1"
  local contents="$bundle/Contents"
  local sparkle_ver
  sparkle_ver="$(cd "$contents/Frameworks/Sparkle.framework/Versions/Current" && pwd -P)"

  log "Signing $bundle inside-out (ad-hoc)..."
  codesign --force --sign - "$contents/Frameworks/librime.1.dylib"
  codesign --force --sign - "$contents/Frameworks/rime-plugins/librime-octagram.dylib"

  codesign --force --sign - "$sparkle_ver/XPCServices/Downloader.xpc"
  codesign --force --sign - "$sparkle_ver/XPCServices/Installer.xpc"
  codesign --force --sign - "$sparkle_ver/Updater.app"
  codesign --force --sign - "$sparkle_ver/Autoupdate"
  codesign --force --sign - "$sparkle_ver"

  codesign --force --sign - "$contents/MacOS/rime_deployer"
  codesign --force --sign - "$contents/MacOS/rime_dict_manager"
  codesign --force --sign - "$contents/MacOS/rime-install"

  codesign --force --sign - --entitlements "$REPO_ROOT/resources/Squirrel.entitlements" "$bundle"
  codesign --verify --deep --strict "$bundle"
  log "Code signature verified: $bundle"
}

stop_running_squirrel() {
  local uid
  uid="$(id -u)"
  if ! pgrep -u "$uid" -x Squirrel >/dev/null 2>&1; then
    return 0
  fi

  log "Stopping running Squirrel instance..."
  if [[ -x "$INSTALL_APP/Contents/MacOS/Squirrel" ]]; then
    "$INSTALL_APP/Contents/MacOS/Squirrel" --quit >/dev/null 2>&1 || true
  fi

  local i
  for i in $(seq 1 50); do
    if ! pgrep -u "$uid" -x Squirrel >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.1
  done

  log "Squirrel still running after --quit; sending SIGTERM..."
  pkill -TERM -u "$uid" -x Squirrel >/dev/null 2>&1 || true
  for i in $(seq 1 30); do
    if ! pgrep -u "$uid" -x Squirrel >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.1
  done

  log "Squirrel still running after SIGTERM; escalating to SIGKILL..."
  pkill -KILL -u "$uid" -x Squirrel >/dev/null 2>&1 || true
  for i in $(seq 1 20); do
    if ! pgrep -u "$uid" -x Squirrel >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.1
  done

  die "Failed to stop running Squirrel process (PIDs: $(pgrep -u "$uid" -x Squirrel | tr '\n' ' '))"
}

sync_custom_dicts_backup() {
  local inst_yaml="$RIME_USER_DIR/installation.yaml"
  [[ -f "$inst_yaml" ]] || return 0

  local sync_dir
  sync_dir="$(python3 -c '
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r"^\s*sync_dir\s*:\s*[\"\x27]?([^\"\x27\n#]+?)[\"\x27]?\s*$", text, re.M)
print(m.group(1).strip() if m else "")
' "$inst_yaml")"

  if [[ -z "$sync_dir" || ! -d "$sync_dir" || ! -w "$sync_dir" ]]; then
    log "Skipping custom_dicts_backup sync (sync_dir unavailable or not writable)"
    return 0
  fi

  local backup_root="$sync_dir/custom_dicts_backup"
  local rel src dst copied=0 unchanged=0
  for rel in \
    "cn_dicts/domain_tech_vp.dict.yaml" \
    "en_dicts/en_domain.dict.yaml" \
    "en_dicts/en_ext.dict.yaml" \
    "en_dicts/en.dict.yaml" \
    "en_dicts/cn_en.txt"; do
    src="$RIME_USER_DIR/$rel"
    [[ -f "$src" ]] || continue
    dst="$backup_root/$rel"
    mkdir -p "$(dirname "$dst")"
    if [[ -f "$dst" ]] && cmp -s "$src" "$dst"; then
      unchanged=$((unchanged + 1))
    else
      cp -f "$src" "$dst"
      copied=$((copied + 1))
    fi
  done
  log "Synced custom_dicts_backup -> $backup_root ($copied updated, $unchanged unchanged)"
}

flush_icon_caches() {
  local uid
  uid="$(id -u)"
  log "Flushing user-owned macOS input method & icon caches..."
  pkill -TERM -u "$uid" -x TextInputMenuAgent >/dev/null 2>&1 || true
  pkill -TERM -u "$uid" -x imklaunchagent >/dev/null 2>&1 || true
  # CursorUIViewService and TextInputSwitcher ignore SIGTERM; launchd respawns them on demand.
  pkill -KILL -u "$uid" -x CursorUIViewService >/dev/null 2>&1 || true
  pkill -KILL -u "$uid" -x TextInputSwitcher >/dev/null 2>&1 || true
  sleep 0.5
}

deploy_atomically() {
  local tmp_base
  tmp_base="$(resolve_tmpdir)"
  STAGE_DIR="$(mktemp -d "$tmp_base/squirrel-deploy.XXXXXX")"

  mkdir -p "$INSTALL_ROOT"
  log "Staging bundle outside $INSTALL_ROOT..."
  cp -RP "$APP_BUNDLE" "$STAGE_DIR/Squirrel.app"
  codesign --verify --deep --strict "$STAGE_DIR/Squirrel.app"

  stop_running_squirrel

  # Atomic swap into ~/Library/Input Methods prevents imklaunchagent from calling
  # CFBundleCreate on a half-copied bundle and poisoning its path cache with status=-50.
  # Move any existing bundle to $STAGE_DIR/Squirrel.app.bak first so a failed swap rolls back cleanly.
  local backup_app="$STAGE_DIR/Squirrel.app.bak"
  if [[ -e "$INSTALL_APP" ]]; then
    mv "$INSTALL_APP" "$backup_app"
  fi
  if ! mv "$STAGE_DIR/Squirrel.app" "$INSTALL_APP"; then
    if [[ -e "$backup_app" && ! -e "$INSTALL_APP" ]]; then
      mv "$backup_app" "$INSTALL_APP" || true
    fi
    die "Failed to move staged Squirrel.app into $INSTALL_APP"
  fi
  codesign --verify --deep --strict "$INSTALL_APP"
  log "Atomically deployed to $INSTALL_APP"

  # Ensure LaunchServices registers only the installed bundle, not build/arm64/Squirrel.app.
  "$LSREGISTER" -u "$APP_BUNDLE" >/dev/null 2>&1 || true
  "$LSREGISTER" -f "$INSTALL_APP"
  "$INSTALL_APP/Contents/MacOS/Squirrel" --register-input-source

  # Build/deploy user Rime configuration & dictionaries with the newly deployed arm64 rime_deployer.
  if [[ -d "$RIME_USER_DIR" ]]; then
    log "Running rime_deployer --build..."
    "$INSTALL_APP/Contents/MacOS/rime_deployer" --build \
      "$RIME_USER_DIR" \
      "$INSTALL_APP/Contents/SharedSupport"
    sync_custom_dicts_backup
  else
    log "Skipping rime_deployer --build ($RIME_USER_DIR does not exist)"
  fi

  if [[ "$FLUSH_ICONS" == true ]]; then
    flush_icon_caches
  fi

  # Clean launch-loop guard file so rapid dev deploys never trigger false problematic-launch alerts.
  rm -f "$tmp_base/squirrel_launch.json"

  rm -rf "$STAGE_DIR"
  STAGE_DIR=""
}

main() {
  verify_inputs
  compile_swift
  assemble_bundle
  sign_bundle "$APP_BUNDLE"

  log "Build bundle size: $(du -sh "$APP_BUNDLE" | awk '{print $1}')"
  "$LSREGISTER" -u "$APP_BUNDLE" >/dev/null 2>&1 || true
  if [[ "$BUILD_ONLY" == true ]]; then
    log "Build-only mode complete: $APP_BUNDLE"
    exit 0
  fi

  deploy_atomically
  log "Deploy complete: $INSTALL_APP ($(du -sh "$INSTALL_APP" | awk '{print $1}'))"
}

main
