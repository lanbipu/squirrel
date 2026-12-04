#!/usr/bin/env bash
# Standalone repeatable regression & benchmark suite for local arm64 Squirrel.app
# Tests:
#   1. Bundle, signature, thin arm64, plugin isolation, LaunchServices, config & live icon split
#   2. Swift Core + UI unit tests (compiled against sources/*.swift + deployed librime.1.dylib)
#   3. Rime typing, AI/VP/UE/IT domain terms, octagram grammar accuracy, latency & RSS benchmark
#   4. Google Drive sync configuration & writability verification

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
INSTALL_APP="$HOME/Library/Input Methods/Squirrel.app"
RIME_USER_DIR="$HOME/Library/Rime"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
PLIST_BUDDY="/usr/libexec/PlistBuddy"

resolve_tmpdir() {
  local base="${TMPDIR:-}"
  if [[ -z "$base" ]]; then
    base="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)"
  fi
  base="${base:-/tmp}"
  base="${base%/}"
  printf '%s' "${base:-/tmp}"
}

TMP_BASE="$(resolve_tmpdir)"
TMP_WORK="$(mktemp -d "$TMP_BASE/squirrel-test.XXXXXX")"
cleanup() {
  rm -rf "$TMP_WORK"
  rm -f "$TMP_BASE/squirrel_launch.json"
}
trap cleanup EXIT

PASS_COUNT=0
FAIL_COUNT=0

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf '  [PASS] %s\n' "$*"
}

fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf '  [FAIL] %s\n' "$*" >&2
}

assert_eq() {
  local expected="$1"
  local actual="$2"
  local desc="$3"
  if [[ "$expected" == "$actual" ]]; then
    pass "$desc"
  else
    fail "$desc (expected='$expected', actual='$actual')"
  fi
}

section() {
  printf '\n=== %s ===\n' "$*"
}

# ---------------------------------------------------------------------------
# Section 1: Bundle, Signature, Plugin, Registration & Icon-Split Verification
# ---------------------------------------------------------------------------
run_bundle_checks() {
  section "1. Bundle, Signature, Plugin, Config & Icon-Split Verification"

  if [[ -d "$INSTALL_APP" ]]; then
    pass "Installed bundle exists at $INSTALL_APP"
  else
    fail "Installed bundle missing at $INSTALL_APP"
    return
  fi

  if codesign --verify --deep --strict "$INSTALL_APP" >/dev/null 2>&1; then
    pass "codesign --verify --deep --strict valid"
  else
    fail "codesign --verify --deep --strict failed"
  fi

  local bin
  local sparkle_ver="$INSTALL_APP/Contents/Frameworks/Sparkle.framework/Versions/Current"
  for bin in \
    "$INSTALL_APP/Contents/MacOS/Squirrel" \
    "$INSTALL_APP/Contents/MacOS/rime_deployer" \
    "$INSTALL_APP/Contents/MacOS/rime_dict_manager" \
    "$INSTALL_APP/Contents/Frameworks/librime.1.dylib" \
    "$INSTALL_APP/Contents/Frameworks/rime-plugins/librime-octagram.dylib" \
    "$sparkle_ver/Sparkle" \
    "$sparkle_ver/Autoupdate" \
    "$sparkle_ver/Updater.app/Contents/MacOS/Updater" \
    "$sparkle_ver/XPCServices/Downloader.xpc/Contents/MacOS/Downloader" \
    "$sparkle_ver/XPCServices/Installer.xpc/Contents/MacOS/Installer"; do
    if [[ -f "$bin" ]]; then
      assert_eq "arm64" "$(lipo -archs "$bin")" "Thin arm64: ${bin#"$INSTALL_APP/"}"
    else
      fail "Missing binary: ${bin#"$INSTALL_APP/"}"
    fi
  done

  local bad_macho="" total_macho=0 macho_file macho_arch
  while IFS= read -r macho_file; do
    [[ -n "$macho_file" ]] || continue
    total_macho=$((total_macho + 1))
    macho_arch="$(lipo -archs "$macho_file")"
    if [[ "$macho_arch" != "arm64" ]]; then
      bad_macho+="${macho_file#"$INSTALL_APP/"}($macho_arch) "
    fi
  done < <(find "$INSTALL_APP" -type f -exec file -b {} \; -print | awk 'NR%2==1 { desc=$0 } NR%2==0 { if (desc ~ /Mach-O/) print $0 }')
  if ((total_macho >= 10)) && [[ -z "$bad_macho" ]]; then
    pass "Full Mach-O sweep: all $total_macho binaries inside Squirrel.app are strictly arm64"
  else
    fail "Full Mach-O sweep failed (total=$total_macho, non-arm64='$bad_macho')"
  fi

  local plugins=""
  if [[ -d "$INSTALL_APP/Contents/Frameworks/rime-plugins" ]]; then
    plugins="$(ls -1 "$INSTALL_APP/Contents/Frameworks/rime-plugins" | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
  fi
  assert_eq "librime-octagram.dylib" "$plugins" "rime-plugins contains ONLY librime-octagram.dylib"

  local plist="$INSTALL_APP/Contents/Info.plist"
  assert_eq "15.0" "$("$PLIST_BUDDY" -c "Print :LSMinimumSystemVersion" "$plist" 2>/dev/null || echo MISSING)" \
    "Info.plist LSMinimumSystemVersion=15.0"
  assert_eq "false" "$("$PLIST_BUDDY" -c "Print :SUEnableAutomaticChecks" "$plist" 2>/dev/null || echo MISSING)" \
    "Info.plist SUEnableAutomaticChecks=false"
  local sparkle_key
  for sparkle_key in SUFeedURL SUEnableInstallerLauncherService SUPublicEDKey; do
    if "$PLIST_BUDDY" -c "Print :$sparkle_key" "$plist" >/dev/null 2>&1; then
      fail "Info.plist $sparkle_key should be absent"
    else
      pass "Info.plist $sparkle_key absent"
    fi
  done
  if [[ -e "$INSTALL_APP/Contents/Resources/pinyin.pdf" ]]; then
    fail "Contents/Resources/pinyin.pdf should be absent from deployed bundle"
  else
    pass "Contents/Resources/pinyin.pdf absent from deployed bundle"
  fi
  assert_eq "true" "$("$PLIST_BUDDY" -c "Print :TISIconIsTemplate" "$plist" 2>/dev/null || echo MISSING)" \
    "Info.plist TISIconIsTemplate=true"
  assert_eq "squirrel_hans.tiff" \
    "$("$PLIST_BUDDY" -c "Print :ComponentInputModeDict:tsInputModeListKey:im.rime.inputmethod.Squirrel.Hans:tsInputModeMenuIconFileKey" "$plist" 2>/dev/null || echo MISSING)" \
    "Squirrel.Hans menu icon uses squirrel_hans.tiff"

  local lproj strings_file strings_ok=true strings_count=0
  for lproj in en.lproj zh-Hans.lproj zh-Hant.lproj; do
    for strings_file in InfoPlist.strings Localizable.strings; do
      local path="$INSTALL_APP/Contents/Resources/$lproj/$strings_file"
      if [[ -s "$path" ]] && plutil -lint "$path" >/dev/null 2>&1; then
        strings_count=$((strings_count + 1))
      else
        fail "Missing or invalid localization file: Resources/$lproj/$strings_file"
        strings_ok=false
      fi
    done
  done
  if [[ "$strings_ok" == true ]]; then
    pass "All $strings_count .lproj/*.strings localizations exist and pass plutil -lint"
  fi

  # Single LaunchServices registration check
  local ls_paths
  ls_paths="$("$LSREGISTER" -dump | awk '
    /^path:[[:space:]]/ { p=$0; sub(/^path:[[:space:]]*/, "", p); sub(/[[:space:]]*\(0x[0-9a-f]+\).*$/, "", p) }
    /identifier:[[:space:]]*im\.rime\.inputmethod\.Squirrel($|[[:space:]])/ { print p }
  ' | sort -u)"
  local ls_count
  ls_count="$(printf '%s\n' "$ls_paths" | sed '/^$/d' | wc -l | tr -d ' ')"
  if [[ "$ls_count" == "1" && "$ls_paths" == "$INSTALL_APP" ]]; then
    pass "Single LaunchServices registration -> $INSTALL_APP"
  else
    fail "LaunchServices registrations unexpected (count=$ls_count, paths='$ls_paths')"
  fi

  # Zero ascii_mode: true in compiled ~/Library/Rime/build/squirrel.yaml
  local built_sq="$RIME_USER_DIR/build/squirrel.yaml"
  if [[ -f "$built_sq" ]]; then
    local ascii_hits
    ascii_hits="$(grep -cE 'ascii_mode:[[:space:]]*true' "$built_sq" || true)"
    assert_eq "0" "$ascii_hits" "Zero ascii_mode: true in ~/Library/Rime/build/squirrel.yaml"
  else
    fail "Missing compiled config: $built_sq"
  fi

  # Verify melt_eng/enable_user_dict: true in compiled ~/Library/Rime/build/rime_ice.schema.yaml
  local built_ice="$RIME_USER_DIR/build/rime_ice.schema.yaml"
  if [[ -f "$built_ice" ]]; then
    local melt_user_dict
    melt_user_dict="$(awk '
      /^melt_eng:[[:space:]]*$/ { in_melt=1; next }
      in_melt && /^[^[:space:]#]/ { in_melt=0 }
      in_melt && /^[[:space:]]+enable_user_dict:[[:space:]]*/ {
        val=$0; sub(/^.*enable_user_dict:[[:space:]]*/, "", val); sub(/[[:space:]]*(#.*)?$/, "", val); print val; exit
      }
    ' "$built_ice")"
    assert_eq "true" "${melt_user_dict:-MISSING}" "melt_eng/enable_user_dict=true in ~/Library/Rime/build/rime_ice.schema.yaml"
    local pp_user_dict
    pp_user_dict="$(awk '
      /^personal_phrases:[[:space:]]*$/ { in_pp=1; next }
      in_pp && /^[^[:space:]#]/ { in_pp=0 }
      in_pp && /^[[:space:]]+user_dict:[[:space:]]*/ {
        val=$0; sub(/^.*user_dict:[[:space:]]*/, "", val); sub(/[[:space:]]*(#.*)?$/, "", val); gsub(/^["\x27]|["\x27]$/, "", val); print val; exit
      }
    ' "$built_ice")"
    assert_eq "personal_phrases" "${pp_user_dict:-MISSING}" "personal_phrases/user_dict=personal_phrases in ~/Library/Rime/build/rime_ice.schema.yaml"
  else
    fail "Missing compiled schema: $built_ice"
  fi

  # Live macOS icon-split verification:
  # - TextInputMenuUI InputSource.icon (TextInputMenuAgent pipeline) renders ㄓ (matches resources/rime.pdf)
  # - KeyboardLayouts KLInputSourceIconManager.indicatorImageForInputSource: (CursorUIViewService pipeline)
  #   renders pure white 拼 directly on blue pill (matches resources/pinyin.pdf & SCIM.ITABC proportions)
  local icon_swift="$TMP_WORK/icon_split_check.swift"
  cat > "$icon_swift" <<'SWIFT'
import AppKit
import Carbon
import CoreGraphics
import Foundation

guard CommandLine.arguments.count == 3 else {
  fputs("Usage: icon_split_check <rime.pdf> <pinyin.pdf>\n", stderr)
  exit(2)
}
let rimePDF = URL(fileURLWithPath: CommandLine.arguments[1])
let pinyinPDF = URL(fileURLWithPath: CommandLine.arguments[2])

guard dlopen("/System/Library/PrivateFrameworks/KeyboardLayouts.framework/KeyboardLayouts", RTLD_NOW) != nil,
      dlopen("/System/Library/PrivateFrameworks/TextInputMenuUI.framework/TextInputMenuUI", RTLD_NOW) != nil else {
  fputs("Failed to load macOS private icon frameworks\n", stderr)
  exit(1)
}

func check(_ cond: Bool, _ msg: String) {
  if !cond {
    fputs("ICON CHECK FAILED: \(msg)\n", stderr)
    exit(1)
  }
}

func renderAlphaMask(_ image: NSImage, widthPx: Int, heightPx: Int) -> [Bool] {
  let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: widthPx, pixelsHigh: heightPx,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
  )!
  rep.size = NSSize(width: CGFloat(widthPx) / 2.0, height: CGFloat(heightPx) / 2.0)
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
  NSColor.clear.setFill()
  NSRect(origin: .zero, size: rep.size).fill()
  image.draw(in: NSRect(origin: .zero, size: rep.size), from: .zero, operation: .copy, fraction: 1.0)
  NSGraphicsContext.restoreGraphicsState()
  var mask = [Bool](repeating: false, count: widthPx * heightPx)
  for y in 0..<heightPx {
    for x in 0..<widthPx {
      let a = rep.colorAt(x: x, y: y)?.alphaComponent ?? 0
      mask[y * widthPx + x] = a > 0.25
    }
  }
  return mask
}

func renderPDFMask(_ pdfURL: URL, canvasW: Int, canvasH: Int, drawRectPx: CGRect) -> [Bool] {
  guard let doc = CGPDFDocument(pdfURL as CFURL), let page = doc.page(at: 1) else {
    fputs("Failed to load PDF \(pdfURL.path)\n", stderr)
    exit(1)
  }
  let cs = CGColorSpaceCreateDeviceRGB()
  let ctx = CGContext(
    data: nil, width: canvasW, height: canvasH, bitsPerComponent: 8, bytesPerRow: 0,
    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
  )!
  ctx.clear(CGRect(x: 0, y: 0, width: canvasW, height: canvasH))
  let mb = page.getBoxRect(.mediaBox)
  ctx.saveGState()
  ctx.translateBy(x: drawRectPx.origin.x, y: drawRectPx.origin.y)
  ctx.scaleBy(x: drawRectPx.width / mb.width, y: drawRectPx.height / mb.height)
  ctx.translateBy(x: -mb.origin.x, y: -mb.origin.y)
  ctx.drawPDFPage(page)
  ctx.restoreGState()
  let cg = ctx.makeImage()!
  let rep = NSBitmapImageRep(cgImage: cg)
  var mask = [Bool](repeating: false, count: canvasW * canvasH)
  for y in 0..<canvasH {
    for x in 0..<canvasW {
      let a = rep.colorAt(x: x, y: y)?.alphaComponent ?? 0
      mask[y * canvasW + x] = a > 0.25
    }
  }
  return mask
}

func bboxAndCount(_ mask: [Bool], w: Int, h: Int) -> (minX: Int, maxX: Int, minY: Int, maxY: Int, count: Int) {
  var minX = w, maxX = -1, minY = h, maxY = -1, cnt = 0
  for y in 0..<h {
    for x in 0..<w where mask[y * w + x] {
      cnt += 1
      if x < minX { minX = x }
      if x > maxX { maxX = x }
      if y < minY { minY = y }
      if y > maxY { maxY = y }
    }
  }
  return (minX, maxX, minY, maxY, cnt)
}

func iou(_ a: [Bool], _ b: [Bool]) -> Double {
  var inter = 0, uni = 0
  for i in 0..<a.count {
    if a[i] && b[i] { inter += 1 }
    if a[i] || b[i] { uni += 1 }
  }
  return uni > 0 ? Double(inter) / Double(uni) : 0
}

// 1) Cursor pill indicator (KLInputSourceIconManager.indicatorImageForInputSource:)
let klCls: AnyClass = NSClassFromString("KLInputSourceIconManager")!
let initSel = NSSelectorFromString("initWithEnableInputSources:")
let allocObj = (klCls as AnyObject).perform(NSSelectorFromString("alloc"))!.takeUnretainedValue()
let klMgr = (allocObj as AnyObject).perform(initSel, with: ["com.apple.keylayout.ABC", "com.apple.inputmethod.SCIM.ITABC", "im.rime.inputmethod.Squirrel.Hans"] as NSArray)!.takeUnretainedValue()
let indSel = NSSelectorFromString("indicatorImageForInputSource:")
let hansInd = (klMgr as AnyObject).perform(indSel, with: "im.rime.inputmethod.Squirrel.Hans" as NSString)!.takeUnretainedValue() as! NSImage
let scimInd = (klMgr as AnyObject).perform(indSel, with: "com.apple.inputmethod.SCIM.ITABC" as NSString)!.takeUnretainedValue() as! NSImage

check(hansInd.size == NSSize(width: 30, height: 23), "Hans cursor indicator size expected 30x23, got \(hansInd.size)")
check(hansInd.isTemplate, "Hans cursor indicator must be template")
check(scimInd.size == NSSize(width: 30, height: 23), "SCIM cursor indicator size expected 30x23")

let hansIndMask = renderAlphaMask(hansInd, widthPx: 60, heightPx: 46)
let scimIndMask = renderAlphaMask(scimInd, widthPx: 60, heightPx: 46)
let hansIndStats = bboxAndCount(hansIndMask, w: 60, h: 46)
let scimIndStats = bboxAndCount(scimIndMask, w: 60, h: 46)

// Verify Hans indicator matches SCIM pure glyph proportions (no outer square box!)
check(hansIndStats.count > 180 && hansIndStats.count < 420, "Hans cursor indicator pixel count \(hansIndStats.count) outside pure-glyph range (180..420)")
check(abs(hansIndStats.minX - scimIndStats.minX) <= 3 && abs(hansIndStats.maxX - scimIndStats.maxX) <= 3,
      "Hans cursor indicator X bbox \(hansIndStats.minX)..\(hansIndStats.maxX) diverges from SCIM \(scimIndStats.minX)..\(scimIndStats.maxX)")
check(abs(hansIndStats.minY - scimIndStats.minY) <= 3 && abs(hansIndStats.maxY - scimIndStats.maxY) <= 3,
      "Hans cursor indicator Y bbox \(hansIndStats.minY)..\(hansIndStats.maxY) diverges from SCIM \(scimIndStats.minY)..\(scimIndStats.maxY)")

// Compare against resources/pinyin.pdf placed at (7,3,16,16)pt -> (14,6,32,32)px
let refPinyinMask = renderPDFMask(pinyinPDF, canvasW: 60, canvasH: 46, drawRectPx: CGRect(x: 14, y: 6, width: 32, height: 32))
let refRimeInPill = renderPDFMask(rimePDF, canvasW: 60, canvasH: 46, drawRectPx: CGRect(x: 14, y: 6, width: 32, height: 32))
let pillPinyinIoU = iou(hansIndMask, refPinyinMask)
let pillRimeIoU = iou(hansIndMask, refRimeInPill)
check(pillPinyinIoU > 0.75, "Cursor pill should match pinyin.pdf (IoU=\(String(format: "%.3f", pillPinyinIoU)))")
check(pillPinyinIoU > pillRimeIoU + 0.4, "Cursor pill should not match rime.pdf (pinyinIoU=\(pillPinyinIoU), rimeIoU=\(pillRimeIoU))")

// 2) Menu bar icon (TextInputMenuAgent InputSource.icon pipeline)
let isCls: AnyClass = NSClassFromString("InputSource")!
let isObj = (isCls as AnyObject).perform(NSSelectorFromString("inputSourceWithInputSourceID:andOwner:"),
                                         with: "im.rime.inputmethod.Squirrel.Hans" as NSString, with: nil)!.takeUnretainedValue()
let menuIcon = (isObj as AnyObject).perform(NSSelectorFromString("icon"))!.takeUnretainedValue() as! NSImage
check(menuIcon.isTemplate, "Menu bar icon must be template")
let menuW = Int(round(menuIcon.size.width * 2))
let menuH = Int(round(menuIcon.size.height * 2))
let menuMask = renderAlphaMask(menuIcon, widthPx: menuW, heightPx: menuH)
let menuStats = bboxAndCount(menuMask, w: menuW, h: menuH)
let badgeW = menuStats.maxX - menuStats.minX + 1
let badgeH = menuStats.maxY - menuStats.minY + 1
check(badgeW >= 30 && badgeW <= 34 && badgeH >= 30 && badgeH <= 34, "Menu bar icon badge expected ~32x32px, got \(badgeW)x\(badgeH)")
check(menuStats.count >= 650, "Menu bar icon expected filled rounded-square ㄓ cutout (>=650px), got \(menuStats.count)")

let refRimeMenu = renderPDFMask(rimePDF, canvasW: menuW, canvasH: menuH, drawRectPx: CGRect(x: CGFloat(menuStats.minX), y: 0, width: 32, height: 32))
let refPinyinMenu = renderPDFMask(pinyinPDF, canvasW: menuW, canvasH: menuH, drawRectPx: CGRect(x: CGFloat(menuStats.minX), y: 0, width: 32, height: 32))
let menuRimeIoU = iou(menuMask, refRimeMenu)
let menuPinyinIoU = iou(menuMask, refPinyinMenu)
check(menuRimeIoU > 0.80, "Menu bar icon should match rime.pdf ㄓ (IoU=\(String(format: "%.3f", menuRimeIoU)))")
check(menuRimeIoU > menuPinyinIoU + 0.4, "Menu bar icon should not match pinyin.pdf (rimeIoU=\(menuRimeIoU), pinyinIoU=\(menuPinyinIoU))")

print(String(format: "ICON_SPLIT_OK pill_pinyin_iou=%.3f pill_px=%d (scim=%d) menu_rime_iou=%.3f menu_px=%d",
             pillPinyinIoU, hansIndStats.count, scimIndStats.count, menuRimeIoU, menuStats.count))
SWIFT

  local icon_out
  if icon_out="$(swift "$icon_swift" "$REPO_ROOT/resources/rime.pdf" "$REPO_ROOT/resources/pinyin.pdf" 2>&1)"; then
    pass "Live icon split verified: $icon_out"
  else
    fail "Live icon split verification failed: $icon_out"
  fi
}

# ---------------------------------------------------------------------------
# Section 2: Swift Core + UI Unit Tests
# ---------------------------------------------------------------------------
run_swift_unit_tests() {
  section "2. Swift Core + UI Unit Tests"

  local swift_test_src="$TMP_WORK/swift_unit_tests.swift"
  local swift_test_bin="$TMP_WORK/swift_unit_tests"
  local test_rime_dir="$TMP_WORK/swift_rime_cfg"
  local test_log_dir="$TMP_WORK/swift_rime_log"
  mkdir -p "$test_rime_dir/build" "$test_log_dir"

  # Symlink compiled user schema/tables read-only (except squirrel.yaml); never symlink *.userdb (rime_ice.userdb / melt_eng.userdb)
  local f
  for f in "$RIME_USER_DIR"/build/*; do
    [[ -e "$f" ]] || continue
    [[ "$(basename "$f")" == "squirrel.yaml" ]] && continue
    ln -s "$f" "$test_rime_dir/build/$(basename "$f")"
  done
  for f in "$RIME_USER_DIR"/*.gram "$RIME_USER_DIR"/en_dicts "$RIME_USER_DIR"/custom_phrase.txt "$RIME_USER_DIR"/personal_phrases.txt; do
    [[ -e "$f" ]] || continue
    ln -s "$f" "$test_rime_dir/$(basename "$f")"
  done

  # Create isolated compiled build/squirrel.yaml + build/test_overlay.schema.yaml + build/test_macos_light.schema.yaml for Swift unit tests
  cat > "$test_rime_dir/build/squirrel.yaml" <<'YAML'
config_version: "test"
style:
  candidate_list_layout: linear
  horizontal: true
  inline_preedit: true
  corner_radius: 7.5
  hilited_corner_radius: 0
  border_height: -4
  border_width: 1
  border_line_width: 0.5
  linear_separator: "   "
  font_face: "PingFang SC-Regular"
  back_color: 0xF8F6F6
  border_color: 0x26000000
preset_color_schemes:
  macos_light:
    name: macOS Light
    back_color: 0xF8F6F6
    border_color: 0x26000000
    text_color: 0x807C7C
    hilited_text_color: 0x1F1D1D
    candidate_text_color: 0x3E3C3C
    label_color: 0x807C7C
    comment_text_color: 0x807C7C
    hilited_candidate_back_color: 0xDC6900
    hilited_candidate_text_color: 0xFFFFFF
    hilited_candidate_label_color: 0xFFFFFF
    hilited_comment_text_color: 0xFFEEE0
    candidate_list_layout: linear
    text_orientation: horizontal
    inline_preedit: true
    inline_candidate: false
    translucency: false
    mutual_exclusive: false
    show_paging: false
    shadow_size: 0
    alpha: 1.0
    corner_radius: 7
    hilited_corner_radius: 0
    border_height: -4
    border_width: 1
    border_line_width: 0.5
    linear_separator: "   "
    line_spacing: 0
    spacing: 6
    candidate_format: "[label]  [candidate][comment]"
    font_face: "PingFang SC-Regular"
    font_point: 16
    label_font_face: ".AppleSystemUIFont"
    label_font_point: 10
    comment_font_face: ".AppleSystemUIFont"
    comment_font_point: 10
app_options:
  com.apple.Terminal:
    no_inline: true
    vim_mode: false
  org.vim.MacVim:
    no_inline: true
    vim_mode: true
  com.google.Chrome:
    inline: true
test_lists:
  normal:
    - alpha
    - beta
    - gamma
  empty: []
YAML

  cat > "$test_rime_dir/build/test_overlay.schema.yaml" <<'YAML'
schema:
  schema_id: test_overlay
  name: TestOverlay
style:
  corner_radius: 9.0
  back_color: not_a_valid_color
  candidate_text_color: 0x3E3C3C
test_lists:
  empty: []
YAML

  cat > "$test_rime_dir/build/test_macos_light.schema.yaml" <<'YAML'
schema:
  schema_id: test_macos_light
  name: TestMacOSLight
style:
  color_scheme: macos_light
  color_scheme_dark: macos_light
YAML

  cat > "$test_rime_dir/build/test_policy_on.schema.yaml" <<'YAML'
schema:
  schema_id: test_policy_on
  name: TestPolicyOn
slash_command:
  enable: true
  trigger_after_space: false
  trigger_after_punct: true
  idle_timeout: 22
auto_switch:
  enable: true
  verify_bounce: true
  ascii_input_source: com.apple.keylayout.US
  chinese_input_source: im.rime.inputmethod.Squirrel.Hans
  launcher_apps:
    - com.apple.Spotlight
  ascii_apps:
    - com.apple.Terminal
    - org.blenderfoundation.blender
  chinese_apps:
    - com.tencent.xinWeChat
    - com.apple.Notes
YAML

  cat > "$test_rime_dir/build/test_policy_off.schema.yaml" <<'YAML'
schema:
  schema_id: test_policy_off
  name: TestPolicyOff
slash_command:
  enable: false
  trigger_at: false
  idle_timeout: -5
auto_switch:
  enable: false
  launcher_apps:
    - com.apple.Spotlight
  ascii_apps:
    - com.apple.Terminal
  chinese_apps:
    - com.tencent.xinWeChat
YAML

  cat > "$test_rime_dir/build/test_policy_conflict.schema.yaml" <<'YAML'
schema:
  schema_id: test_policy_conflict
  name: TestPolicyConflict
slash_command:
  enable: true
  idle_timeout: 0
auto_switch:
  enable: true
  launcher_apps:
    - com.apple.Spotlight
  ascii_apps:
    - com.apple.Terminal
  chinese_apps:
    - com.apple.Spotlight
    - com.apple.Terminal
    - com.tencent.xinWeChat
YAML

  cat > "$test_rime_dir/build/test_policy_addr_caps.schema.yaml" <<'YAML'
schema:
  schema_id: test_policy_addr_caps
  name: TestPolicyAddrCaps
auto_switch:
  enable: true
  caps_toggle: false
  launcher_apps:
    - com.apple.Spotlight
  ascii_apps:
    - com.apple.Terminal
  chinese_apps:
    - com.google.Chrome
    - com.tencent.xinWeChat
  address_bar_apps:
    - com.google.Chrome
    - com.apple.Terminal
    - com.apple.Spotlight
    - "   "
YAML

  cat > "$swift_test_src" <<'SWIFT'
import AppKit
import Carbon
import Foundation
import InputMethodKit
import QuartzCore

struct SquirrelApp {
  static var userDir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TEST_RIME_USER_DIR"]!)
  static var appDir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TEST_INSTALL_APP"]!)
  static var logDir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TEST_RIME_LOG_DIR"]!)
}

var passed = 0
var failed = 0

func expect(_ cond: Bool, _ msg: String) {
  if cond {
    passed += 1
    print("  [PASS] \(msg)")
  } else {
    failed += 1
    fputs("  [FAIL] \(msg)\n", stderr)
  }
}

func runAllTests() {
  // --- 1. MacOSKeyCodes ---
  do {
    let aCapShift = SquirrelKeycode.osxKeycodeToRime(keycode: UInt16(kVK_ANSI_A), keychar: "a", shift: true, caps: true)
    let ACapShift = SquirrelKeycode.osxKeycodeToRime(keycode: UInt16(kVK_ANSI_A), keychar: "A", shift: true, caps: true)
    let aCapsOnly = SquirrelKeycode.osxKeycodeToRime(keycode: UInt16(kVK_ANSI_A), keychar: "a", shift: false, caps: true)
    let aShiftOnly = SquirrelKeycode.osxKeycodeToRime(keycode: UInt16(kVK_ANSI_A), keychar: "a", shift: true, caps: false)
    let ANone = SquirrelKeycode.osxKeycodeToRime(keycode: UInt16(kVK_ANSI_A), keychar: "A", shift: false, caps: false)
    expect(aCapShift == UInt32(Character("a").asciiValue!), "MacOSKeyCodes: CapsLock+Shift on 'a' -> 'a'")
    expect(ACapShift == UInt32(Character("a").asciiValue!), "MacOSKeyCodes: CapsLock+Shift on 'A' -> 'a'")
    expect(aCapsOnly == UInt32(Character("A").asciiValue!), "MacOSKeyCodes: CapsLock on 'a' -> 'A'")
    expect(aShiftOnly == UInt32(Character("A").asciiValue!), "MacOSKeyCodes: Shift on 'a' -> 'A'")
    expect(ANone == UInt32(Character("a").asciiValue!), "MacOSKeyCodes: neither CapsLock nor Shift on 'A' -> 'a'")

    let mods = SquirrelKeycode.osxModifiersToRime(modifiers: [.capsLock, .shift, .control, .option, .command])
    let expectedMods = kLockMask.rawValue | kShiftMask.rawValue | kControlMask.rawValue | kAltMask.rawValue | kSuperMask.rawValue
    expect(mods == expectedMods, "MacOSKeyCodes: osxModifiersToRime maps all 5 modifiers")

    expect(SquirrelKeycode.modifierKeycode(for: .shift, eventKeyCode: UInt16(kVK_RightShift)) == UInt32(XK_Shift_R),
           "MacOSKeyCodes: RightShift -> XK_Shift_R")
    expect(SquirrelKeycode.modifierKeycode(for: .shift, eventKeyCode: 0) == UInt32(XK_Shift_L),
           "MacOSKeyCodes: remote-desktop keyCode 0 Shift -> XK_Shift_L")
    expect(SquirrelKeycode.modifierKeycode(for: .control, eventKeyCode: UInt16(kVK_RightControl)) == UInt32(XK_Control_R),
           "MacOSKeyCodes: RightControl -> XK_Control_R")
    expect(SquirrelKeycode.modifierKeycode(for: .option, eventKeyCode: UInt16(kVK_RightOption)) == UInt32(XK_Alt_R),
           "MacOSKeyCodes: RightOption -> XK_Alt_R")
    expect(SquirrelKeycode.modifierKeycode(for: .command, eventKeyCode: UInt16(kVK_RightCommand)) == UInt32(XK_Super_R),
           "MacOSKeyCodes: RightCommand -> XK_Super_R")
    expect(SquirrelKeycode.modifierKeycode(for: .capsLock, eventKeyCode: 0) == UInt32(XK_Caps_Lock),
           "MacOSKeyCodes: CapsLock -> XK_Caps_Lock")

    expect(SquirrelKeycode.osxKeycodeToRime(keycode: UInt16(kVK_JIS_Yen), keychar: nil, shift: false, caps: false) == UInt32(XK_yen),
           "MacOSKeyCodes: JIS Yen")
    expect(SquirrelKeycode.osxKeycodeToRime(keycode: UInt16(kVK_JIS_Underscore), keychar: nil, shift: false, caps: false) == UInt32(XK_underscore),
           "MacOSKeyCodes: JIS Underscore")
    expect(SquirrelKeycode.osxKeycodeToRime(keycode: UInt16(kVK_JIS_KeypadComma), keychar: nil, shift: false, caps: false) == UInt32(XK_comma),
           "MacOSKeyCodes: JIS KeypadComma")
    expect(SquirrelKeycode.osxKeycodeToRime(keycode: UInt16(kVK_JIS_Eisu), keychar: nil, shift: false, caps: false) == UInt32(XK_Eisu_Shift),
           "MacOSKeyCodes: JIS Eisu")
    expect(SquirrelKeycode.osxKeycodeToRime(keycode: UInt16(kVK_JIS_Kana), keychar: nil, shift: false, caps: false) == UInt32(XK_Kana_Shift),
           "MacOSKeyCodes: JIS Kana")
  }

  // --- 2. All 5 DataSizeable structs ---
  do {
    let ctx = RimeContext_stdbool.rimeStructInit()
    let traits = RimeTraits.rimeStructInit()
    let commit = RimeCommit.rimeStructInit()
    let status = RimeStatus_stdbool.rimeStructInit()
    let mod = RimeModule.rimeStructInit()
    expect(ctx.data_size == Int32(MemoryLayout<RimeContext_stdbool>.size - MemoryLayout<Int32>.size), "DataSizeable: RimeContext_stdbool.data_size")
    expect(traits.data_size == Int32(MemoryLayout<RimeTraits>.size - MemoryLayout<Int32>.size), "DataSizeable: RimeTraits.data_size")
    expect(commit.data_size == Int32(MemoryLayout<RimeCommit>.size - MemoryLayout<Int32>.size), "DataSizeable: RimeCommit.data_size")
    expect(status.data_size == Int32(MemoryLayout<RimeStatus_stdbool>.size - MemoryLayout<Int32>.size), "DataSizeable: RimeStatus_stdbool.data_size")
    expect(mod.data_size == Int32(MemoryLayout<RimeModule>.size - MemoryLayout<Int32>.size), "DataSizeable: RimeModule.data_size")
  }

  // --- 3. ReservedProperty query-string parsing (#, spaces, UTF-8) ---
  do {
    let parsed = try? ReservedPropertyValue.parse("value=0,2&color=#0069DC&tag=a#b")
    expect(parsed?.fields["color"] == "#0069DC", "ReservedProperty: '#' preserved in query value")
    expect(parsed?.fields["tag"] == "a#b", "ReservedProperty: second '#' preserved")
    let idxs = try? parsed?.indices()
    expect(idxs == Set([0, 2]), "ReservedProperty: indices parsed from query string")

    let spaceHash = try? ReservedPropertyValue.parse("value=0, 2&color=#0069DC&note=中文 提示")
    expect(spaceHash?.fields["value"] == "0, 2", "ReservedProperty: space preserved in query value")
    expect(spaceHash?.fields["color"] == "#0069DC", "ReservedProperty: '#' preserved alongside spaces without double-encoding")
    expect(spaceHash?.fields["note"] == "中文 提示", "ReservedProperty: UTF-8 and spaces preserved")
    expect((try? spaceHash?.indices()) == Set([0, 2]), "ReservedProperty: indices parsed from space-containing query string")

    let bare = try? ReservedPropertyValue.parse("1, 4")
    expect((try? bare?.indices()) == Set([1, 4]), "ReservedProperty: bare comma list parsed")

    var threwEmpty = false
    do { _ = try ReservedPropertyValue.parse("") } catch .emptyInput { threwEmpty = true } catch {}
    expect(threwEmpty, "ReservedProperty: empty input throws .emptyInput")
  }

  // --- 4. Initialize isolated Rime for SquirrelConfig, ReservedProperty empty-clearing, safeIndex & inlineCandidate ---
  let rimeAPI = rime_get_api_stdbool().pointee
  var traits = RimeTraits.rimeStructInit()
  traits.setCString(SquirrelApp.appDir.appendingPathComponent("Contents/SharedSupport").path, to: \.shared_data_dir)
  traits.setCString(SquirrelApp.userDir.path, to: \.user_data_dir)
  traits.setCString(SquirrelApp.logDir.path, to: \.log_dir)
  traits.setCString("SquirrelTest", to: \.distribution_code_name)
  traits.setCString("SquirrelTest", to: \.distribution_name)
  traits.setCString("1.0", to: \.distribution_version)
  traits.setCString("rime.squirrel.test", to: \.app_name)
  rimeAPI.setup(&traits)
  rimeAPI.initialize(nil)
  defer { rimeAPI.finalize() }

  // SquirrelConfig tests
  do {
    let base = SquirrelConfig()
    expect(base.openBaseConfig(), "SquirrelConfig: openBaseConfig succeeds on isolated squirrel.yaml")
    expect(base.getBool("style/horizontal") == true, "SquirrelConfig: typed getBool")
    expect(base.getDouble("style/corner_radius") == 7.5, "SquirrelConfig: typed getDouble")
    expect(base.getString("style/font_face") == "PingFang SC-Regular", "SquirrelConfig: typed getString")
    expect(base.getString("style/nonexistent_key") == nil && base.getString("style/nonexistent_key") == nil,
           "SquirrelConfig: negative string cache returns nil consistently")
    expect(base.getBool("style/nonexistent_bool") == nil && base.getBool("style/nonexistent_bool") == nil,
           "SquirrelConfig: negative bool cache returns nil consistently")

    let cSRGB = base.getColor("style/back_color", inSpace: .sRGB)
    let cP3 = base.getColor("style/back_color", inSpace: .displayP3)
    expect(cSRGB != nil && cP3 != nil && cSRGB?.colorSpace == .sRGB && cP3?.colorSpace == .displayP3,
           "SquirrelConfig: colorSpace-keyed cache distinguishes sRGB vs displayP3")

    let appOpts = base.getAppOptions("com.apple.Terminal")
    expect(appOpts["no_inline"] == true && appOpts["vim_mode"] == false, "SquirrelConfig: getAppOptions cached read")

    // getStringList: normal, missing, empty, cached, overlay fallback, close()
    expect(base.getStringList("test_lists/normal") == ["alpha", "beta", "gamma"],
           "SquirrelConfig: getStringList reads YAML string list")
    expect(base.getStringList("test_lists/normal") == ["alpha", "beta", "gamma"],
           "SquirrelConfig: getStringList cached second read matches")
    expect(base.getStringList("test_lists/missing").isEmpty && base.getStringList("test_lists/missing").isEmpty,
           "SquirrelConfig: getStringList missing key returns [] and caches")
    expect(base.getStringList("test_lists/empty").isEmpty && base.getStringList("test_lists/empty").isEmpty,
           "SquirrelConfig: getStringList empty list returns [] and caches")

    let overlay = SquirrelConfig()
    expect(overlay.open(schemaID: "test_overlay", baseConfig: base), "SquirrelConfig: open overlay schema")
    expect(overlay.getDouble("style/corner_radius") == 9.0, "SquirrelConfig: overlay overrides double")
    expect(overlay.getString("style/font_face") == "PingFang SC-Regular", "SquirrelConfig: overlay falls back to base string")
    expect(overlay.getStringList("test_lists/normal") == ["alpha", "beta", "gamma"],
           "SquirrelConfig: getStringList falls back to baseConfig when absent locally")
    expect(overlay.getStringList("test_lists/empty").isEmpty,
           "SquirrelConfig: getStringList handles local empty list")
    expect(overlay.getColor("style/back_color", inSpace: .sRGB) == nil,
           "SquirrelConfig: malformed overlay color does NOT fall through to baseConfig")
    expect(overlay.getColor("style/candidate_text_color", inSpace: .sRGB) != nil,
           "SquirrelConfig: valid overlay color parses cleanly")

    overlay.close()
    expect(!overlay.isOpen, "SquirrelConfig: close() sets isOpen=false")
    expect(overlay.getDouble("style/corner_radius") == nil && overlay.getString("style/font_face") == nil &&
           overlay.getColor("style/candidate_text_color", inSpace: .sRGB) == nil &&
           overlay.getAppOptions("com.apple.Terminal").isEmpty && overlay.getStringList("test_lists/normal").isEmpty,
           "SquirrelConfig: closed config returns nil/empty and clears caches")

    // SlashCommandConfig & AutoSwitchSettings loading: defaults, bad timeout, enable:false, conflicts
    let defSlash = SlashCommandConfig.load(from: base)
    let defAuto = AutoSwitchSettings.load(from: base)
    expect(!defSlash.enabled && defSlash.triggerAfterSpace && defSlash.triggerAfterPunct && defSlash.triggerAt && defSlash.idleTimeout == 15,
           "SlashCommandConfig: defaults when section absent (triggerAt=true)")
    expect(!defAuto.enabled && !defAuto.verifyBounce && defAuto.launcherApps.isEmpty && defAuto.passthroughApps.isEmpty && defAuto.chineseApps.isEmpty &&
           defAuto.asciiID == "com.apple.keylayout.ABC" && defAuto.chineseID == "im.rime.inputmethod.Squirrel.Hans",
           "AutoSwitchSettings: defaults when section absent")

    let onCfg = SquirrelConfig()
    expect(onCfg.open(schemaID: "test_policy_on", baseConfig: nil), "Config: open test_policy_on")
    let onSlash = SlashCommandConfig.load(from: onCfg)
    var onWarnings = [String]()
    let onAuto = AutoSwitchSettings.load(from: onCfg) { onWarnings.append($0) }
    expect(onSlash.enabled && !onSlash.triggerAfterSpace && onSlash.triggerAfterPunct && onSlash.triggerAt && onSlash.idleTimeout == 22,
           "SlashCommandConfig: parses explicit enable/trigger/timeout values and defaults trigger_at=true")
    expect(onAuto.enabled && onAuto.verifyBounce && onAuto.asciiID == "com.apple.keylayout.US" &&
           onAuto.launcherApps == ["com.apple.Spotlight"] &&
           onAuto.passthroughApps == ["com.apple.Spotlight", "com.apple.Terminal", "org.blenderfoundation.blender"] &&
           onAuto.chineseApps == ["com.tencent.xinWeChat", "com.apple.Notes"] && onWarnings.isEmpty,
           "AutoSwitchSettings: parses enabled lists and verify_bounce without warnings")
    onCfg.close()

    let offCfg = SquirrelConfig()
    expect(offCfg.open(schemaID: "test_policy_off", baseConfig: nil), "Config: open test_policy_off")
    let offSlash = SlashCommandConfig.load(from: offCfg)
    let offAuto = AutoSwitchSettings.load(from: offCfg)
    expect(!offSlash.enabled && !offSlash.triggerAt && offSlash.idleTimeout == 15,
           "SlashCommandConfig: parses explicit trigger_at=false and negative idle_timeout falls back to 15")
    expect(!offAuto.enabled && !offAuto.verifyBounce && offAuto.launcherApps.isEmpty && offAuto.passthroughApps.isEmpty && offAuto.chineseApps.isEmpty,
           "AutoSwitchSettings: enable=false yields empty app sets")
    offCfg.close()

    let conflictCfg = SquirrelConfig()
    expect(conflictCfg.open(schemaID: "test_policy_conflict", baseConfig: nil), "Config: open test_policy_conflict")
    let zeroTimeoutSlash = SlashCommandConfig.load(from: conflictCfg)
    var conflictWarnings = [String]()
    let conflictAuto = AutoSwitchSettings.load(from: conflictCfg) { conflictWarnings.append($0) }
    expect(zeroTimeoutSlash.enabled && zeroTimeoutSlash.idleTimeout == 15,
           "SlashCommandConfig: zero idle_timeout falls back to 15")
    expect(!conflictAuto.verifyBounce && conflictAuto.passthroughApps == ["com.apple.Spotlight", "com.apple.Terminal"] &&
           conflictAuto.chineseApps == ["com.tencent.xinWeChat"] && conflictWarnings.count == 2,
           "AutoSwitchSettings: passthrough wins over chinese_apps on conflict, verifyBounce defaults false (\(conflictWarnings.count))")
    conflictCfg.close()

    // AddressBarApps & caps_toggle config loading: defaults, explicit, conflict with passthrough, chinese_apps coexistence
    expect(defAuto.capsToggle && defAuto.addressBarApps.isEmpty,
           "AutoSwitchSettings: capsToggle defaults true and addressBarApps defaults empty")
    expect(onAuto.capsToggle && onAuto.addressBarApps.isEmpty,
           "AutoSwitchSettings: enabled config defaults capsToggle=true and addressBarApps=[]")
    expect(offAuto.addressBarApps.isEmpty,
           "AutoSwitchSettings: enable=false yields empty addressBarApps")
    let addrCapsCfg = SquirrelConfig()
    expect(addrCapsCfg.open(schemaID: "test_policy_addr_caps", baseConfig: nil), "Config: open test_policy_addr_caps")
    var addrCapsWarnings = [String]()
    let addrCapsAuto = AutoSwitchSettings.load(from: addrCapsCfg) { addrCapsWarnings.append($0) }
    expect(addrCapsAuto.enabled && !addrCapsAuto.capsToggle &&
           addrCapsAuto.addressBarApps == ["com.google.Chrome"] &&
           addrCapsAuto.chineseApps == ["com.google.Chrome", "com.tencent.xinWeChat"] &&
           addrCapsWarnings.count == 2,
           "AutoSwitchSettings: explicit caps_toggle=false, passthrough wins over address_bar_apps with warnings, chinese_apps coexists (\(addrCapsWarnings.count))")
    addrCapsCfg.close()

    base.close()
  }

  // AppKit setup for UI & controller tests
  let app = NSApplication.shared
  app.setActivationPolicy(.prohibited)
  let delegate = SquirrelApplicationDelegate()
  app.delegate = delegate
  let panel = SquirrelPanel(position: NSRect(x: 120.3, y: 400.7, width: 1.5, height: 18.4))
  delegate.panel = panel

  // --- 5. SquirrelPanel weak inputController + ReservedProperty empty clearing + moveCaret/safeIndex + inlineCandidate ---
  do {
    weak var weakController: SquirrelInputController?
    autoreleasepool {
      let ctrl = SquirrelInputController(server: nil, delegate: nil, client: nil)!
      weakController = ctrl
      panel.inputController = ctrl
      expect(panel.inputController === ctrl, "SquirrelPanel: assigns inputController")

      // Read live session id (uintptr_t) created by ctrl
      let sid = (Mirror(reflecting: ctrl).children.first { $0.label == "session" }?.value as? RimeSessionId) ?? 0
      expect(sid != 0 && rimeAPI.find_session(sid), "SquirrelInputController: active Rime session created")

      // ReservedProperty staging, _refresh_ui, consecutive keystroke isolation & empty clearing
      _ = rimeAPI.simulate_key_sequence(sid, "ni")
      try? ctrl.handleReservedProperty(key: "_comment_highlight", value: "0,2", for: sid)
      try? ctrl.handleReservedProperty(key: "_refresh_ui", value: "1", for: sid)
      expect(ctrl.specialCommentIndices[.commentHighlight] == Set([0, 2]),
             "ReservedProperty: _refresh_ui applies staged _comment_highlight indices")

      // Consecutive keystroke setting only _comment_warning must NOT leak stale _comment_highlight
      try? ctrl.handleReservedProperty(key: "_comment_warning", value: "1", for: sid)
      let movedBack = ctrl.moveCaret(forward: true)
      expect(ctrl.specialCommentIndices[.commentWarning] == Set([1]) &&
             ctrl.specialCommentIndices[.commentHighlight] == nil,
             "ReservedProperty: consecutive keystroke replaces stale reserved comments without leak")

      try? ctrl.handleReservedProperty(key: "_comment_warning", value: "", for: sid)
      try? ctrl.handleReservedProperty(key: "_refresh_ui", value: "1", for: sid)
      expect(ctrl.specialCommentIndices[.commentWarning] == nil,
             "ReservedProperty: empty value clears _comment_warning indices")

      // safeIndex / moveCaret UTF-8 boundary check (exercise moveCaret + real SquirrelInputController.safeIndex)
      let movedFwd = ctrl.moveCaret(forward: false)
      expect(movedBack && movedFwd, "SquirrelInputController: moveCaret/safeIndex handles caret movement cleanly")

      let utf8Str = "中a文"
      expect(SquirrelInputController.safeIndex(in: utf8Str, utf8Offset: 1) == utf8Str.startIndex,
             "safeIndex: mid-UTF8 byte 1 clamps to char boundary 0")
      expect(SquirrelInputController.safeIndex(in: utf8Str, utf8Offset: 2) == utf8Str.startIndex,
             "safeIndex: mid-UTF8 byte 2 clamps to char boundary 0")
      expect(SquirrelInputController.safeIndex(in: utf8Str, utf8Offset: 3) == utf8Str.index(after: utf8Str.startIndex),
             "safeIndex: exact UTF-8 byte 3 lands on 'a'")
      expect(SquirrelInputController.safeIndex(in: utf8Str, utf8Offset: -5) == utf8Str.startIndex,
             "safeIndex: negative offset clamps to startIndex")
      expect(SquirrelInputController.safeIndex(in: utf8Str, utf8Offset: 99) == utf8Str.endIndex,
             "safeIndex: out-of-bounds offset clamps to endIndex")

      // inlineCandidate check via theme & panel
      let cfg = SquirrelConfig()
      _ = cfg.openBaseConfig()
      let t = SquirrelTheme()
      t.load(config: cfg, dark: false)
      expect(!t.inlineCandidate && !panel.inlineCandidate, "inlineCandidate: defaults false on standard theme")
      cfg.close()
    }
    expect(weakController == nil && panel.inputController == nil,
           "SquirrelPanel: weak inputController releases cleanly with zero retain cycle")
  }

  // --- 6. SquirrelPanel status message state & integral frame ---
  do {
    expect(!panel.hasPendingStatusMessage && !panel.isShowingStatusMessage,
           "SquirrelPanel: initial status message flags false")
    panel.updateStatus(long: "中文", short: "中")
    expect(panel.hasPendingStatusMessage, "SquirrelPanel: updateStatus sets hasPendingStatusMessage=true")
    panel.update(preedit: "", selRange: .empty, caretPos: 0, candidates: [], comments: [], labels: [], highlighted: 0, page: 0, lastPage: true, update: true)
    expect(!panel.hasPendingStatusMessage && panel.isShowingStatusMessage,
           "SquirrelPanel: empty update shows status toast (isShowingStatusMessage=true)")
    panel.hide()
    expect(!panel.isShowingStatusMessage, "SquirrelPanel: hide() clears isShowingStatusMessage")

    // Integral frame check with fractional cursor position
    panel.position = NSRect(x: 210.35, y: 420.65, width: 1.5, height: 18.4)
    panel.update(
      preedit: "", selRange: .empty, caretPos: 0,
      candidates: ["中国", "种过", "中过", "中果", "种果"],
      comments: ["", "", "", "", ""],
      labels: ["1", "2", "3", "4", "5"],
      highlighted: 0, page: 0, lastPage: false, update: true
    )
    let f = panel.frame
    expect(f.origin.x == floor(f.origin.x) && f.origin.y == floor(f.origin.y) &&
           f.size.width == ceil(f.size.width) && f.size.height == ceil(f.size.height),
           "SquirrelPanel: frame is integral (\(f))")
    panel.hide()
  }

  // --- 7. SquirrelView wantsUpdateLayer, zero backing bitmap, Retina contentsScale, O(1) contentRect, click(at:), outerInset==0 & dynamic native colors ---
  do {
    let view = SquirrelView(frame: NSRect(x: 0, y: 0, width: 280, height: 28))
    expect(view.wantsUpdateLayer, "SquirrelView: wantsUpdateLayer == true")
    expect(view.contentRect == .zero, "SquirrelView: empty contentRect == .zero")
    let (emptyIdx, emptyPre, emptyPage) = view.click(at: NSPoint(x: 500, y: 500))
    expect(emptyIdx == nil && emptyPre == nil && emptyPage == nil,
           "SquirrelView: click(at:) handles empty/out-of-bounds NSNotFound safely")

    // Configure flush macOS-style theme (hilitedCornerRadius == 0 -> outerInset == 0)
    let flushTheme = SquirrelTheme()
    let flushCfg = SquirrelConfig()
    _ = flushCfg.openBaseConfig()
    flushTheme.load(config: flushCfg, dark: false)
    flushCfg.close()
    expect(abs(flushTheme.borderLineWidth - 0.5) < 0.001,
           "SquirrelTheme: style/border_line_width overrides negative border_height (\(flushTheme.borderLineWidth))")
    expect(flushTheme.lineSeparator.string == "   " && flushTheme.linearSeparatorWidth > 0,
           "SquirrelTheme: style/linear_separator loads custom 3-space separator (width=\(String(format: "%.1f", flushTheme.linearSeparatorWidth)))")
    // Default theme has native=true and hilitedCornerRadius=0; test flush geometry & dynamic native resolution!
    view.lightTheme = flushTheme
    view.darkTheme = flushTheme

    let text = NSMutableAttributedString(string: "1  中国   2  种过   3  中过", attributes: flushTheme.attrs)
    view.textView.textStorage?.setAttributedString(text)
    view.textContainer.size = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    view.textLayoutManager.ensureLayout(for: view.textLayoutManager.documentRange)

    let r0 = NSRange(location: 0, length: 5)
    let r1 = NSRange(location: 8, length: 5)
    let r2 = NSRange(location: 16, length: 5)
    view.drawView(candidateRanges: [r0, r1, r2], hilightedIndex: 0, preeditRange: .empty, highlightedPreeditRange: .empty, canPageUp: false, canPageDown: false)

    let cRect = view.contentRect
    let usage = view.textLayoutManager.usageBoundsForTextContainer
    expect(cRect.width > 0 && abs(cRect.width - (usage.maxX - min(0, usage.minX))) < 0.01,
           "SquirrelView: O(1) contentRect matches TextKit usageBoundsForTextContainer")

    let naturalW = ceil(cRect.width + flushTheme.edgeInset.width * 2)
    let naturalH = ceil(cRect.height + flushTheme.edgeInset.height * 2)
    let win = NSWindow(contentRect: NSRect(x: 100, y: 100, width: naturalW, height: naturalH), styleMask: .borderless, backing: .buffered, defer: false)
    win.contentView = view
    view.frame = NSRect(x: 0, y: 0, width: naturalW, height: naturalH)

    // Light appearance dynamic native color check
    win.appearance = NSAppearance(named: .aqua)
    view.updateLayer()

    expect(view.layer?.contents == nil, "SquirrelView: zero backing bitmap (layer.contents == nil)")
    let expectedScale = win.backingScaleFactor
    let viewMirror = Mirror(reflecting: view)
    func reflectLayer(_ name: String) -> CAShapeLayer? {
      viewMirror.children.first { $0.label == name }?.value as? CAShapeLayer
    }
    let panelLayer = reflectLayer("panelLayer")
    let highlightedLayer = reflectLayer("highlightedLayer")
    let borderLayer = reflectLayer("borderLayer")
    expect(panelLayer != nil && panelLayer?.contentsScale == expectedScale,
           "SquirrelView: CAShapeLayer contentsScale matches window scale (\(expectedScale)x)")

    // borderLayer visibility, stroke width, and z-order strictly above highlightedLayer
    let panelSublayers = panelLayer?.sublayers ?? []
    let hiSubIdx = highlightedLayer.flatMap { hl in panelSublayers.firstIndex { $0 === hl } }
    let borderSubIdx = borderLayer.flatMap { bl in panelSublayers.firstIndex { $0 === bl } }
    expect(borderLayer != nil && !(borderLayer?.isHidden ?? true) && borderLayer?.path != nil &&
           abs((borderLayer?.lineWidth ?? 0) - flushTheme.borderLineWidth * 2) < 0.01,
           "SquirrelView: borderLayer renders 2x borderLineWidth (\(borderLayer?.lineWidth ?? 0)) when style/border_line_width > 0")
    expect(hiSubIdx != nil && borderSubIdx != nil && borderSubIdx! > hiSubIdx!,
           "SquirrelView: borderLayer renders above highlightedLayer (z \(borderSubIdx ?? -1) > \(hiSubIdx ?? -1))")

    // outerInset == 0 check: highlightedLayer path fills full vertical height (0..bounds.height)
    if let hBox = highlightedLayer?.path?.boundingBoxOfPath {
      expect(abs(hBox.minY - 0.0) < 0.5 && abs(hBox.maxY - view.bounds.height) < 0.5,
             "SquirrelView: outerInset == 0 fills full flush height (\(hBox.minY)..\(hBox.maxY) vs 0..\(view.bounds.height))")
    } else {
      expect(false, "SquirrelView: highlightedLayer path missing")
    }

    func luminance(_ cgColor: CGColor?) -> CGFloat {
      guard let cgColor, let ns = NSColor(cgColor: cgColor)?.usingColorSpace(.sRGB) else { return -1 }
      return 0.2126 * ns.redComponent + 0.7152 * ns.greenComponent + 0.0722 * ns.blueComponent
    }
    let lightLum = luminance(panelLayer?.fillColor)

    // Dark appearance dynamic native color check
    win.appearance = NSAppearance(named: .darkAqua)
    view.updateLayer()
    let darkLum = luminance(panelLayer?.fillColor)

    expect(lightLum > 0.90 && darkLum >= 0 && darkLum < 0.25,
           String(format: "SquirrelView: dynamic native color resolves Light (lum=%.3f) & Dark (lum=%.3f)", lightLum, darkLum))

    // Valid hit test inside candidate 0 and out-of-bounds
    let (hitIdx, _, _) = view.click(at: NSPoint(x: flushTheme.edgeInset.width + 8, y: view.bounds.midY))
    expect(hitIdx == 0, "SquirrelView: click(at:) hits candidate 0")
    let (missIdx, _, _) = view.click(at: NSPoint(x: -50, y: -50))
    expect(missIdx == nil, "SquirrelView: click(at:) outside bounds returns nil")

    // highlightedPreedit outerInset == 0 when hilitedCornerRadius == 0
    flushTheme.highlightedPreeditColor = NSColor.selectedContentBackgroundColor
    let preeditAndCands = NSMutableAttributedString(string: "zhong\n1  中   2  重", attributes: flushTheme.attrs)
    view.textView.textStorage?.setAttributedString(preeditAndCands)
    view.textLayoutManager.ensureLayout(for: view.textLayoutManager.documentRange)
    view.drawView(
      candidateRanges: [NSRange(location: 6, length: 4), NSRange(location: 13, length: 4)],
      hilightedIndex: 0,
      preeditRange: NSRange(location: 0, length: 5),
      highlightedPreeditRange: NSRange(location: 0, length: 5),
      canPageUp: false,
      canPageDown: false
    )
    let pRect = view.contentRect
    let pW = ceil(pRect.width + flushTheme.edgeInset.width * 2)
    let pH = ceil(pRect.height + flushTheme.edgeInset.height * 2)
    view.frame = NSRect(x: 0, y: 0, width: pW, height: pH)
    view.updateLayer()
    let highlightedPreeditLayer = reflectLayer("highlightedPreeditLayer")
    if let hpBox = highlightedPreeditLayer?.path?.boundingBoxOfPath {
      expect(abs(hpBox.minY - 0.0) < 0.5 && abs(hpBox.minX - 0.0) < 0.5,
             "SquirrelView: highlightedPreedit outerInset == 0 flushes to origin (\(hpBox.minX),\(hpBox.minY))")
    } else {
      expect(false, "SquirrelView: highlightedPreeditLayer path missing")
    }
  }

  // --- 8. REAL SquirrelPanel.load() + panel.update() with macos_light (28pt height, synchronous show() displayIfNeeded, click(at:), resize) ---
  do {
    let realPanel = SquirrelPanel(position: NSRect(x: 200, y: 400, width: 1, height: 18))
    let panelMirror = Mirror(reflecting: realPanel)
    let realBack = panelMirror.children.first { $0.label == "back" }?.value as? NSView
    let realView = panelMirror.children.first { $0.label == "view" }?.value as? SquirrelView
    expect(realBack?.isHidden == true, "SquirrelPanel: back NSVisualEffectView starts hidden on init")

    let baseCfg = SquirrelConfig()
    _ = baseCfg.openBaseConfig()
    let macosCfg = SquirrelConfig()
    expect(macosCfg.open(schemaID: "test_macos_light", baseConfig: baseCfg), "SquirrelPanel: open test_macos_light schema config")
    realPanel.load(config: macosCfg, forDarkMode: false)
    realPanel.load(config: macosCfg, forDarkMode: true)
    macosCfg.close()
    baseCfg.close()

    realPanel.update(
      preedit: "", selRange: .empty, caretPos: 0,
      candidates: ["中国", "种过", "中过", "中果", "种果"],
      comments: ["", "", "", "", ""],
      labels: ["1", "2", "3", "4", "5"],
      highlighted: 0, page: 0, lastPage: false, update: true
    )
    let firstFrame = realPanel.frame
    let realViewMirror = realView.map { Mirror(reflecting: $0) }
    let realPanelLayer = realViewMirror?.children.first { $0.label == "panelLayer" }?.value as? CAShapeLayer
    let firstPathBox = realPanelLayer?.path?.boundingBoxOfPath
    expect(abs(firstFrame.height - 28.0) < 0.5,
           "SquirrelPanel(macos_light): real update() height is exact 28pt (got \(firstFrame.height))")
    expect(realPanelLayer?.path != nil,
           "SquirrelPanel(macos_light): panelLayer.path populated synchronously by show() on first frame")
    expect(firstPathBox != nil && realView != nil && abs(firstPathBox!.width - realView!.bounds.width) < 1.0,
           "SquirrelPanel(macos_light): panelLayer path width matches view bounds on first frame")
    expect(realBack?.isHidden == true,
           "SquirrelPanel(macos_light): back stays hidden when translucency == false")
    let (firstHit, _, _) = realView?.click(at: NSPoint(x: 16, y: 14)) ?? (nil, nil, nil)
    expect(firstHit == 0,
           "SquirrelPanel(macos_light): view.click(at:) hits candidate 0 immediately after panel.update()")

    // Resize panel with wider candidates and verify panelLayer width & hit path update synchronously without bypassing show()
    realPanel.update(
      preedit: "", selRange: .empty, caretPos: 0,
      candidates: ["大语言模型推理优化引擎", "虚拟制作实时渲染管线", "虚幻引擎动态全局光照"],
      comments: ["", "", ""],
      labels: ["1", "2", "3"],
      highlighted: 0, page: 0, lastPage: true, update: true
    )
    let resizedFrame = realPanel.frame
    let resizedPathBox = realPanelLayer?.path?.boundingBoxOfPath
    expect(resizedFrame.width > firstFrame.width + 50 && abs(resizedFrame.height - 28.0) < 0.5,
           "SquirrelPanel(macos_light): resized frame grows horizontally while keeping 28pt height (\(firstFrame.width) -> \(resizedFrame.width))")
    expect(resizedPathBox != nil && realView != nil && abs(resizedPathBox!.width - realView!.bounds.width) < 1.0 &&
           resizedPathBox!.width > (firstPathBox?.width ?? 0) + 50,
           "SquirrelPanel(macos_light): panelLayer path width updates synchronously on resize")
    let (resizedHit, _, _) = realView?.click(at: NSPoint(x: (realView?.bounds.width ?? 0) - 24, y: 14)) ?? (nil, nil, nil)
    expect(resizedHit == 2,
           "SquirrelPanel(macos_light): view.click(at:) hits candidate 2 immediately after resize")

    // Verify linear wrapping of long email/hyphenated candidates (forced multi-line even on wide external displays)
    // never orphans a label or splits an email mid-token
    let emailCandidates = [
      "alpha.one@example.com",
      "beta.two@example.org",
      "gamma-three@example.net",
      "delta-four@example.com",
      "epsilon.five@example.io",
      "zeta-six@example.com",
      "eta.seven@example.org",
      "theta-eight@example.net"
    ]
    realPanel.update(
      preedit: "", selRange: .empty, caretPos: 0,
      candidates: emailCandidates,
      comments: Array(repeating: "", count: emailCandidates.count),
      labels: ["1", "2", "3", "4", "5", "6", "7", "8"],
      highlighted: 3, page: 0, lastPage: true, update: true
    )
    if let rv = realView {
      var lineRanges: [NSRange] = []
      let lm = rv.textLayoutManager
      lm.enumerateTextLayoutFragments(from: lm.documentRange.location, options: [.ensuresLayout]) { frag in
        let fragOff = lm.offset(from: lm.documentRange.location, to: frag.rangeInElement.location)
        for lf in frag.textLineFragments {
          lineRanges.append(NSRange(location: fragOff + lf.characterRange.location, length: lf.characterRange.length))
        }
        return true
      }
      var allIntact = rv.candidateRanges.count == emailCandidates.count
      for candRange in rv.candidateRanges {
        let onSingleLine = lineRanges.contains { lr in
          candRange.location >= lr.location && NSMaxRange(candRange) <= NSMaxRange(lr)
        }
        if !onSingleLine { allIntact = false }
      }
      expect(lineRanges.count >= 2 && allIntact,
             "SquirrelPanel(macos_light): linear wrap forces multi-line and keeps all 8 email candidates (label+body) intact on single lines (lines=\(lineRanges.count))")
    }

    // Verify >32-char spaced candidate still glues its label to the candidate's first character on wrap (no orphaned label)
    let longSpacedCandidates = [
      "alpha.one@example.com",
      "beta.two@example.org",
      "gamma-three@example.net",
      "delta-four@example.com",
      "epsilon.five@example.io",
      "one two three four five six seven eight nine ten eleven twelve thirteen fourteen"
    ]
    realPanel.update(
      preedit: "", selRange: .empty, caretPos: 0,
      candidates: longSpacedCandidates,
      comments: Array(repeating: "", count: longSpacedCandidates.count),
      labels: ["1", "2", "3", "4", "5", "6"],
      highlighted: 0, page: 0, lastPage: true, update: true
    )
    if let rv = realView, rv.candidateRanges.count == longSpacedCandidates.count {
      let fullText = (rv.textView.textContentStorage?.attributedString?.string ?? "") as NSString
      let lastCandRange = rv.candidateRanges[5]
      let lastCandPrefix = NSRange(location: lastCandRange.location, length: min(lastCandRange.length, 4)) // "6  o"
      let lm = rv.textLayoutManager
      var lineCount = 0
      var labelGlued = false
      lm.enumerateTextLayoutFragments(from: lm.documentRange.location, options: [.ensuresLayout]) { frag in
        let fragOff = lm.offset(from: lm.documentRange.location, to: frag.rangeInElement.location)
        for lf in frag.textLineFragments {
          lineCount += 1
          let lr = NSRange(location: fragOff + lf.characterRange.location, length: lf.characterRange.length)
          if lastCandPrefix.location >= lr.location && NSMaxRange(lastCandPrefix) <= NSMaxRange(lr) {
            labelGlued = true
          }
        }
        return true
      }
      expect(lineCount >= 2 && labelGlued && fullText.substring(with: lastCandPrefix).hasPrefix("6"),
             "SquirrelPanel(macos_light): >32-char spaced candidate wraps (lines=\(lineCount)) while keeping label glued to candidate start (no orphan)")
    }
    realPanel.hide()
  }

  // --- 9. hasUpdateFeed gate, menu(), activateServer/deactivateServer full modifier sync/reset, app_options reset, hasSchemaStyleOverride & syncCustomDictsBackup ---
  do {
    final class MockTextInputClient: NSObject, IMKTextInput {
      let bundleID: String
      init(bundleID: String) { self.bundleID = bundleID }
      func insertText(_ string: Any!, replacementRange: NSRange) {}
      func setMarkedText(_ string: Any!, selectionRange: NSRange, replacementRange: NSRange) {}
      func selectedRange() -> NSRange { NSRange(location: 0, length: 0) }
      func markedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
      func attributedSubstring(from range: NSRange) -> NSAttributedString! { nil }
      func length() -> Int { 0 }
      func characterIndex(for point: NSPoint, tracking mappingMode: IMKLocationToOffsetMappingMode, inMarkedRange: UnsafeMutablePointer<ObjCBool>!) -> Int { 0 }
      func attributes(forCharacterIndex index: Int, lineHeightRectangle lineRect: UnsafeMutablePointer<NSRect>!) -> [AnyHashable: Any]! {
        lineRect?.pointee = NSRect(x: 200, y: 400, width: 1, height: 18)
        return [:]
      }
      func validAttributesForMarkedText() -> [Any]! { [] }
      func overrideKeyboard(withKeyboardNamed keyboardUniqueName: String!) {}
      func selectMode(_ modeIdentifier: String!) {}
      func supportsUnicode() -> Bool { true }
      func bundleIdentifier() -> String! { bundleID }
      func windowLevel() -> CGWindowLevel { 0 }
      func supportsProperty(_ property: TSMDocumentPropertyTag) -> Bool { false }
      func uniqueClientIdentifierString() -> String! { bundleID }
      func string(from range: NSRange, actualRange: NSRangePointer!) -> String! { "" }
      func firstRect(forCharacterRange aRange: NSRange, actualRange: NSRangePointer!) -> NSRect { .zero }
    }

    // hasUpdateFeed == false hides Check for Updates menu item
    expect(!delegate.hasUpdateFeed, "SquirrelApplicationDelegate: hasUpdateFeed == false when SUFeedURL absent")
    delegate.checkForUpdates()
    delegate.loadSettings()

    let ctrl = SquirrelInputController(server: nil, delegate: nil, client: nil)!
    let menu = ctrl.menu()!
    let hasUpdateMenuItem = menu.items.contains { $0.action == #selector(SquirrelInputController.checkForUpdates) }
    expect(!hasUpdateMenuItem && menu.items.count == 5,
           "SquirrelInputController: menu() hides Check for Updates when hasUpdateFeed == false (items=\(menu.items.count))")

    // Full 5-modifier mapping + activateServer sync + deactivateServer reset
    let allCG: CGEventFlags = [.maskAlphaShift, .maskShift, .maskControl, .maskAlternate, .maskCommand]
    let mappedAll = SquirrelInputController.modifierFlags(from: allCG)
    expect(mappedAll == [.capsLock, .shift, .control, .option, .command],
           "SquirrelInputController: modifierFlags(from:) maps all 5 hardware modifiers")
    expect(SquirrelInputController.modifierFlags(from: []) == [],
           "SquirrelInputController: modifierFlags(from:) maps empty flags to []")

    func readLastModifiers(_ c: SquirrelInputController) -> NSEvent.ModifierFlags {
      (Mirror(reflecting: c).children.first { $0.label == "lastModifiers" }?.value as? NSEvent.ModifierFlags) ?? []
    }
    let hwExpected = SquirrelInputController.modifierFlags(from: CGEventSource.flagsState(.combinedSessionState))
    ctrl.activateServer(nil)
    expect(readLastModifiers(ctrl) == hwExpected,
           "SquirrelInputController: activateServer syncs all 5 modifier flags from hardware state")
    if let fakeModsEvent = NSEvent.keyEvent(
      with: .flagsChanged, location: .zero, modifierFlags: [.shift, .control, .option, .command],
      timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(kVK_Shift)
    ) {
      _ = ctrl.handle(fakeModsEvent, client: nil)
      expect(readLastModifiers(ctrl) == [.shift, .control, .option, .command],
             "SquirrelInputController: flagsChanged records modifier state prior to deactivateServer")
    }
    ctrl.deactivateServer(nil)
    expect(readLastModifiers(ctrl) == [],
           "SquirrelInputController: deactivateServer resets lastModifiers to []")
    ctrl.activateServer(nil)
    expect(readLastModifiers(ctrl) == hwExpected,
           "SquirrelInputController: re-activateServer re-syncs hardware modifiers cleanly")

    // app_options reset on app switch without clobbering unrelated session options
    let sid = (Mirror(reflecting: ctrl).children.first { $0.label == "session" }?.value as? RimeSessionId) ?? 0
    let clientTerm = MockTextInputClient(bundleID: "com.apple.Terminal")
    let clientMacVim = MockTextInputClient(bundleID: "org.vim.MacVim")
    let clientChrome = MockTextInputClient(bundleID: "com.google.Chrome")
    let clientNotes = MockTextInputClient(bundleID: "com.apple.Notes")

    rimeAPI.set_option(sid, "ascii_punct", true)
    ctrl.activateServer(clientTerm)
    expect(rimeAPI.get_option(sid, "no_inline") == true && rimeAPI.get_option(sid, "vim_mode") == false &&
           rimeAPI.get_option(sid, "soft_cursor") == true && rimeAPI.get_option(sid, "ascii_punct") == true,
           "app_options: com.apple.Terminal sets no_inline=true, soft_cursor=true without touching ascii_punct")

    ctrl.deactivateServer(clientTerm)
    ctrl.activateServer(clientMacVim)
    expect(rimeAPI.get_option(sid, "no_inline") == true && rimeAPI.get_option(sid, "vim_mode") == true &&
           rimeAPI.get_option(sid, "ascii_punct") == true,
           "app_options: switching Terminal -> MacVim keeps no_inline=true and sets vim_mode=true")

    ctrl.deactivateServer(clientMacVim)
    ctrl.activateServer(clientChrome)
    expect(rimeAPI.get_option(sid, "no_inline") == false && rimeAPI.get_option(sid, "vim_mode") == false &&
           rimeAPI.get_option(sid, "inline") == true && rimeAPI.get_option(sid, "soft_cursor") == false &&
           rimeAPI.get_option(sid, "ascii_punct") == true,
           "app_options: switching MacVim -> Chrome resets no_inline/vim_mode and applies inline=true")

    ctrl.deactivateServer(clientChrome)
    ctrl.activateServer(clientNotes)
    expect(rimeAPI.get_option(sid, "no_inline") == false && rimeAPI.get_option(sid, "vim_mode") == false &&
           rimeAPI.get_option(sid, "inline") == false && rimeAPI.get_option(sid, "soft_cursor") == false &&
           rimeAPI.get_option(sid, "ascii_punct") == true,
           "app_options: switching Chrome -> Notes (no app_options) resets inline=false while preserving ascii_punct")
    ctrl.deactivateServer(clientNotes)

    // hasSchemaStyleOverride: skip redundant theme rebuild when schema lacks style:, rebuild on overlay and restore on return
    let panelView = Mirror(reflecting: panel).children.first { $0.label == "view" }?.value as? SquirrelView
    let themeBefore = panelView?.lightTheme
    delegate.loadSettings(for: "rime_ice")
    expect(panelView?.lightTheme === themeBefore,
           "hasSchemaStyleOverride: schema without style: skips redundant SquirrelTheme rebuild")
    delegate.loadSettings(for: "test_overlay")
    expect(panelView?.lightTheme !== themeBefore && panelView?.lightTheme.cornerRadius == 9.0,
           "hasSchemaStyleOverride: schema with style: applies overlay SquirrelTheme")
    delegate.loadSettings(for: "rime_ice")
    expect(panelView?.lightTheme.cornerRadius == 7.5,
           "hasSchemaStyleOverride: switching back to non-style schema restores base SquirrelTheme")

    // parseSyncDir + syncCustomDictsBackup isolated unit test
    let sampleYAML = """
    # sync_dir: "/ignored/comment"
    installation_id: "test-id"
    sync_dir: "/tmp/我的云端硬盘/RimeSync"
    """
    expect(SquirrelApplicationDelegate.parseSyncDir(fromInstallationYAML: sampleYAML) == "/tmp/我的云端硬盘/RimeSync",
           "syncCustomDictsBackup: parseSyncDir parses quoted Unicode path and skips comments")
    let fm = FileManager.default
    let tmpSyncRoot = SquirrelApp.logDir.appendingPathComponent("backup_unit_test", isDirectory: true)
    let tmpUserDir = tmpSyncRoot.appendingPathComponent("user", isDirectory: true)
    let tmpDriveDir = tmpSyncRoot.appendingPathComponent("drive", isDirectory: true)
    try? fm.createDirectory(at: tmpUserDir.appendingPathComponent("cn_dicts"), withIntermediateDirectories: true)
    try? fm.createDirectory(at: tmpUserDir.appendingPathComponent("en_dicts"), withIntermediateDirectories: true)
    try? fm.createDirectory(at: tmpDriveDir, withIntermediateDirectories: true)
    try? "sync_dir: \"\(tmpDriveDir.path)\"\n".write(to: tmpUserDir.appendingPathComponent("installation.yaml"), atomically: true, encoding: .utf8)
    let sampleDict = tmpUserDir.appendingPathComponent("cn_dicts/domain_tech_vp.dict.yaml")
    let sampleCnEn = tmpUserDir.appendingPathComponent("en_dicts/cn_en.txt")
    try? "v1".write(to: sampleDict, atomically: true, encoding: .utf8)
    try? "cn_en_v1".write(to: sampleCnEn, atomically: true, encoding: .utf8)
    let firstCopied = SquirrelApplicationDelegate.syncCustomDictsBackup(userDir: tmpUserDir)
    let secondCopied = SquirrelApplicationDelegate.syncCustomDictsBackup(userDir: tmpUserDir)
    try? "v2".write(to: sampleDict, atomically: true, encoding: .utf8)
    let thirdCopied = SquirrelApplicationDelegate.syncCustomDictsBackup(userDir: tmpUserDir)
    let backedUpText = try? String(contentsOf: tmpDriveDir.appendingPathComponent("custom_dicts_backup/cn_dicts/domain_tech_vp.dict.yaml"), encoding: .utf8)
    expect(firstCopied == 2 && secondCopied == 0 && thirdCopied == 1 && backedUpText == "v2",
           "syncCustomDictsBackup: copies missing (\(firstCopied)), skips identical (\(secondCopied)), atomically updates modified (\(thirdCopied))")
    try? fm.removeItem(at: tmpSyncRoot)
  }

  // --- 10. SlashCommandTracker state machine, AsciiPassthroughPolicy, ChineseAppSwitcher & real SquirrelInputController integration ---
  do {
    final class SlashSim {
      var tracker = SlashCommandTracker()
      var text: [Character] = []
      var now: TimeInterval = 100.0
      var mode = "native"
      var precedingQueries = 0
      var locationQueries = 0
      var queries: Int { precedingQueries + locationQueries }
      var canTriggerValue = true
      var cfg = SlashCommandConfig(enabled: true)

      func ctx() -> (SlashPrecedingContext, Int?) {
        precedingQueries += 1
        if mode == "term" { return (.locationZero, 0) }
        if mode == "na" { return (.unavailable, nil) }
        return (text.isEmpty ? .locationZero : .character(text.last!), text.count)
      }

      func loc() -> Int? {
        locationQueries += 1
        if mode == "term" { return 0 }
        if mode == "na" { return nil }
        return text.count
      }

      @discardableResult
      func key(_ code: Int, _ s: String?, _ mods: NSEvent.ModifierFlags = []) -> SlashKeyDecision {
        now += 0.2
        let d = tracker.evaluateKeyDown(
          keyCode: UInt16(code),
          characters: s,
          charactersIgnoringModifiers: s,
          modifiers: mods,
          now: now,
          config: cfg,
          canTrigger: { self.canTriggerValue },
          preceding: ctx,
          location: loc
        )
        if d == .processNormally && !mods.contains(.command) {
          if s == "/" {
            commit("/")
          } else {
            tracker.noteUnhandledKeyDown(keyCode: UInt16(code), characters: s, modifiers: mods)
          }
          if code == kVK_Delete { _ = text.popLast() }
          if let c = s?.first, c.isNumber || c == " " { text.append(c) }
          if code == kVK_Return { text = [] }
        } else if d == .passthrough && mods.isDisjoint(with: [.command, .control, .option]) {
          if code == kVK_Delete {
            _ = text.popLast()
          } else if code == kVK_Return {
            text = []
          } else if let c = s?.first, c != "\t", c != "\u{1b}",
                    ![kVK_UpArrow, kVK_DownArrow, kVK_LeftArrow, kVK_RightArrow].contains(code) {
            text.append(c)
          }
        }
        return d
      }

      func type(_ s: String) -> [SlashKeyDecision] {
        s.map { ch in
          switch ch {
          case " ": return key(kVK_Space, " ")
          case "/": return key(kVK_ANSI_Slash, "/")
          case "@": return key(kVK_ANSI_2, "@", .shift)
          default:
            let mods: NSEvent.ModifierFlags = ch.isUppercase ? .shift : []
            return key(kVK_ANSI_P, String(ch), mods)
          }
        }
      }

      func commit(_ s: String) {
        text += Array(s)
        tracker.noteCommittedText(s)
      }

      func pass(_ s: String) -> Bool {
        type(s).allSatisfy { $0 == .passthrough }
      }
    }

    for mode in ["native", "term", "na"] {
      func makeSim() -> SlashSim { let s = SlashSim(); s.mode = mode; return s }
      var s = makeSim()
      expect(s.pass("/plan "), "Slash[\(mode)]: /plan + space passthrough")
      expect(!s.tracker.isActive, "Slash[\(mode)]: exits on space")
      expect(s.pass("/x"), "Slash[\(mode)]: retriggers after space")

      s = makeSim(); s.commit("男")
      expect(!s.pass("/") && !s.tracker.isActive, "Slash[\(mode)]: 男/ does not trigger")

      s = makeSim(); _ = s.type("2026")
      expect(!s.pass("/"), "Slash[\(mode)]: 2026/ does not trigger")
      _ = s.type("12")
      expect(!s.pass("/"), "Slash[\(mode)]: 2026/12/ does not trigger")

      s = makeSim(); s.commit("请执行"); _ = s.type(" ")
      expect(s.pass("/compact"), "Slash[\(mode)]: space + /compact triggers")

      for p in ["：", "（", "，", "、", "“"] {
        s = makeSim(); s.commit("打开" + p)
        expect(s.pass("/tmp"), "Slash[\(mode)]: open punct \(p)/tmp triggers")
      }
      for p in ["）", "”", "》"] {
        s = makeSim(); s.commit("男" + p)
        expect(!s.pass("/"), "Slash[\(mode)]: closing punct \(p)/ does not trigger")
      }

      s = makeSim(); s.commit("~")
      expect(s.pass("/Library/Rime"), "Slash[\(mode)]: ~/Library/Rime triggers")
      s.key(kVK_Tab, "\t")
      expect(s.tracker.isActive, "Slash[\(mode)]: Tab keeps pathLike ~/ active")

      s = makeSim(); _ = s.pass("/pl"); s.key(kVK_Tab, "\t")
      expect(!s.tracker.isActive, "Slash[\(mode)]: Tab exits command mode")

      s = makeSim()
      expect(s.pass("/usr/lo"), "Slash[\(mode)]: /usr/lo enters pathLike")
      s.key(kVK_Tab, "\t"); s.text += Array("cal/")
      expect(s.pass("bin"), "Slash[\(mode)]: path Tab continues passthrough")

      s = makeSim(); s.commit("你好世界"); s.key(kVK_Delete, "\u{7f}")
      expect(!s.pass("/"), "Slash[\(mode)]: single backspace does not reset to start")

      s = makeSim(); s.commit("你好"); s.key(kVK_Delete, "\u{7f}"); s.key(kVK_Delete, "\u{7f}")
      expect(s.pass("/plan"), "Slash[\(mode)]: backspacing all chars restores line start")

      for k in ["c", "u"] {
        s = makeSim(); s.commit("你好"); s.key(kVK_ANSI_C, k, .control); s.text = []
        expect(s.pass("/plan"), "Slash[\(mode)]: Ctrl+\(k) resets to start")
      }

      s = makeSim(); s.commit("你好")
      s.tracker.noteModified(keyCode: UInt16(kVK_Return), characters: "\r", modifiers: .command)
      s.text = []
      expect(s.pass("/plan"), "Slash[\(mode)]: Cmd+Return resets to start")

      // Cmd+A + BackSpace / ForwardDelete / Cmd+X clear field -> resetToStart; Cmd+A + RightArrow / Cmd+C do NOT
      s = makeSim(); s.commit("你好世界")
      s.tracker.noteModified(keyCode: UInt16(kVK_ANSI_A), characters: "a", modifiers: .command)
      s.key(kVK_Delete, "\u{7f}"); s.text = []
      expect(s.pass("/plan"), "Slash[\(mode)]: Cmd+A + Delete resets to start")

      s = makeSim(); s.commit("你好世界")
      s.tracker.noteModified(keyCode: UInt16(kVK_ANSI_A), characters: "a", modifiers: .command)
      s.key(kVK_ForwardDelete, "\u{F728}"); s.text = []
      expect(s.pass("/plan"), "Slash[\(mode)]: Cmd+A + ForwardDelete resets to start")

      s = makeSim(); s.commit("你好世界")
      s.tracker.noteModified(keyCode: UInt16(kVK_ANSI_A), characters: "a", modifiers: .command)
      s.tracker.noteModified(keyCode: UInt16(kVK_ANSI_X), characters: "x", modifiers: .command)
      s.text = []
      expect(s.pass("/plan"), "Slash[\(mode)]: Cmd+A + Cmd+X resets to start")

      s = makeSim(); s.commit("你好世界")
      s.tracker.noteModified(keyCode: UInt16(kVK_ANSI_A), characters: "a", modifiers: .command)
      s.key(kVK_RightArrow, "\u{F703}")
      s.key(kVK_Delete, "\u{7f}")
      expect(!s.pass("/"), "Slash[\(mode)]: Cmd+A + RightArrow + Delete does not reset to start")

      s = makeSim(); s.commit("你好世界")
      s.tracker.noteModified(keyCode: UInt16(kVK_ANSI_A), characters: "a", modifiers: .command)
      s.tracker.noteModified(keyCode: UInt16(kVK_ANSI_C), characters: "c", modifiers: .command)
      s.key(kVK_Delete, "\u{7f}")
      expect(!s.pass("/"), "Slash[\(mode)]: Cmd+A + Cmd+C + Delete does not reset to start")

      s = makeSim(); s.commit("你好")
      s.key(kVK_Escape, "\u{1b}"); s.key(kVK_Escape, "\u{1b}"); s.text = []
      expect(s.pass("/"), "Slash[\(mode)]: double Esc resets to start")

      s = makeSim(); _ = s.pass("/ab")
      for _ in 0..<3 { s.key(kVK_Delete, "\u{7f}") }
      expect(!s.tracker.isActive && s.pass("/"), "Slash[\(mode)]: backspacing past / exits and retriggers")

      s = makeSim()
      expect(s.pass("//") && !s.tracker.isActive, "Slash[\(mode)]: // exits immediately")
      s = makeSim(); _ = s.pass("/*")
      expect(!s.tracker.isActive, "Slash[\(mode)]: /* exits immediately")

      s = makeSim(); _ = s.pass("/pl")
      s.key(kVK_DownArrow, "\u{F701}")
      expect(s.tracker.isActive, "Slash[\(mode)]: DownArrow stays active")
      s.key(kVK_Return, "\r")
      expect(!s.tracker.isActive && s.pass("/"), "Slash[\(mode)]: Return exits and resets to start")

      s = makeSim(); _ = s.pass("/pl"); s.now += 16
      expect(!s.pass("a") && !s.tracker.isActive, "Slash[\(mode)]: idle timeout exits")

      s = makeSim(); _ = s.pass("/pl"); s.key(kVK_ANSI_C, "c", .control)
      expect(!s.tracker.isActive, "Slash[\(mode)]: Ctrl+C exits active slash mode")

      s = makeSim()
      expect(s.key(kVK_ANSI_Slash, "?", .shift) == .processNormally && !s.tracker.isActive,
             "Slash[\(mode)]: Shift+/ (?) does not trigger")

      s = makeSim(); _ = s.type("ni")
      expect(s.queries == 0, "Slash[\(mode)]: normal typing performs 0 IPC queries")

      s = makeSim(); s.commit("")
      expect(s.pass("/"), "Slash[\(mode)]: empty commit does not pollute boundary")

      s = makeSim()
      expect(s.pass("/tmp/a"), "Slash[\(mode)]: /tmp/a activates pathLike")
      s.key(kVK_ANSI_Backslash, "\\")
      expect(s.pass(" b") && s.tracker.isActive, "Slash[\(mode)]: escaped space in pathLike stays active")

      // '@' passthrough tests across native / term / na
      s = makeSim()
      expect(s.pass("@src") && s.tracker.isActive && s.precedingQueries == 0,
             "At[\(mode)]: empty input @src passes through with 0 preceding queries")

      s = makeSim(); s.commit("你好")
      expect(s.pass("@src") && s.tracker.isActive && s.precedingQueries == 0,
             "At[\(mode)]: after Chinese 你好 @src passes through with 0 preceding queries")

      s = makeSim(); _ = s.type("2026")
      expect(s.pass("@") && s.tracker.isActive && s.precedingQueries == 0,
             "At[\(mode)]: after digits 2026 @ passes through with 0 preceding queries")

      s = makeSim()
      expect(s.pass("@/components/Button") && s.tracker.isActive && s.precedingQueries == 0,
             "At[\(mode)]: @/components/Button passes through without early // exit")

      s = makeSim()
      expect(s.pass("@src/my"), "At[\(mode)]: @src/my enters pathLike")
      s.key(kVK_ANSI_Backslash, "\\")
      expect(s.pass(" file") && s.tracker.isActive, "At[\(mode)]: escaped space in @ path stays active")

      s = makeSim()
      expect(s.pass("@src ") && !s.tracker.isActive, "At[\(mode)]: Space exits @ passthrough")
      expect(s.pass("//") && !s.tracker.isActive, "At[\(mode)]: trigger resets to .slash after @ exits (// exits immediately)")

      s = makeSim(); _ = s.pass("@src"); s.key(kVK_Tab, "\t")
      expect(!s.tracker.isActive, "At[\(mode)]: Tab exits @ passthrough")

      s = makeSim(); _ = s.pass("@src/"); s.key(kVK_Tab, "\t")
      expect(!s.tracker.isActive, "At[\(mode)]: Tab exits @ passthrough even after '/'")

      s = makeSim(); _ = s.pass("@src"); s.key(kVK_Return, "\r")
      expect(!s.tracker.isActive, "At[\(mode)]: Return exits @ passthrough")

      s = makeSim(); _ = s.pass("@src"); s.key(kVK_Escape, "\u{1b}")
      expect(!s.tracker.isActive, "At[\(mode)]: Esc exits @ passthrough")

      s = makeSim(); s.commit("看下"); _ = s.pass("@ab")
      for _ in 0..<3 { s.key(kVK_Delete, "\u{7f}") }
      expect(!s.tracker.isActive && !s.pass("/"),
             "At[\(mode)]: backspacing past @ exits and restores prior Chinese boundary")

      s = makeSim(); _ = s.pass("@src"); s.key(kVK_ANSI_C, "c", .control)
      expect(!s.tracker.isActive, "At[\(mode)]: Ctrl+C exits @ passthrough")

      s = makeSim(); _ = s.pass("@src"); s.now += 16
      expect(!s.pass("a") && !s.tracker.isActive, "At[\(mode)]: idle timeout exits @ passthrough")

      if mode != "native" {
        s = makeSim(); s.cfg.triggerAfterSpace = false
        _ = s.pass("@src"); s.key(kVK_Return, "\r")
        expect(!s.pass("/"), "At[\(mode)]: Return leaves space boundary (not line start), so / does not trigger when trigger_after_space=false")

        s = makeSim(); s.cfg.triggerAfterSpace = false
        _ = s.pass("@src/"); s.key(kVK_Tab, "\t")
        expect(!s.pass("/"), "At[\(mode)]: Tab leaves space boundary (not line start), so / does not trigger when trigger_after_space=false")
      }

      s = makeSim(); s.cfg.triggerAt = false
      expect(s.key(kVK_ANSI_2, "@", .shift) == .processNormally && !s.tracker.isActive && s.queries == 0,
             "At[\(mode)]: trigger_at=false does not trigger and performs 0 IPC")

      s = makeSim(); s.canTriggerValue = false
      expect(s.key(kVK_ANSI_2, "@", .shift) == .processNormally && !s.tracker.isActive && s.queries == 0,
             "At[\(mode)]: canTrigger=false does not trigger and performs 0 IPC")

      s = makeSim()
      expect(s.key(kVK_ANSI_2, "@", .option) == .processNormally && !s.tracker.isActive && s.queries == 0,
             "At[\(mode)]: Option+2 does not trigger and performs 0 IPC")
    }

    // Native caret drift detection, Chromium lag slack, trusted locationZero & shadow tail overflow
    var drift = SlashSim(); drift.commit("你好 "); _ = drift.pass("/co"); drift.text += Array("mpact ")
    expect(!drift.pass("n"), "Slash[drift]: mouse completion jump exits")
    drift = SlashSim(); drift.commit("看下"); _ = drift.pass("@src"); drift.text += Array("/SlashCommandTracker.swift ")
    expect(!drift.pass("n"), "At[drift]: mouse completion jump exits @ passthrough")
    drift = SlashSim(); drift.commit("你好 "); _ = drift.pass("/co"); drift.text = Array("你")
    expect(!drift.pass("n"), "Slash[drift]: mouse click before origin exits")
    drift = SlashSim(); drift.commit("你好 "); _ = drift.pass("/co"); drift.text = Array("你好 ")
    expect(!drift.pass("n"), "Slash[drift]: client removing slash resets after advance")

    // P2-4: slow Chromium client lags origin by 1-2 chars on '/' -> subsequent keys must NOT false-drift
    do {
      var t = SlashCommandTracker()
      let cfg = SlashCommandConfig(enabled: true)
      // At '/', real text is "你好 " (len 3) + "/", but lagged client reports origin = 2
      let d1 = t.evaluateKeyDown(keyCode: UInt16(kVK_ANSI_Slash), characters: "/", charactersIgnoringModifiers: "/",
                                 modifiers: [], now: 10.0, config: cfg, canTrigger: { true },
                                 preceding: { (.character(" "), 2) }, location: { 2 })
      // At 'p', client caught up to len 4 (= origin 2 + depth 1 + 1) -> within caretSlack (2)
      let d2 = t.evaluateKeyDown(keyCode: UInt16(kVK_ANSI_P), characters: "p", charactersIgnoringModifiers: "p",
                                 modifiers: [], now: 10.1, config: cfg, canTrigger: { true },
                                 preceding: { (.character("/"), 4) }, location: { 4 })
      // At 'l', client caught up to len 6 (= origin 2 + depth 2 + 2) -> still within caretSlack (2)
      let d3 = t.evaluateKeyDown(keyCode: UInt16(kVK_ANSI_L), characters: "l", charactersIgnoringModifiers: "l",
                                 modifiers: [], now: 10.2, config: cfg, canTrigger: { true },
                                 preceding: { (.character("p"), 6) }, location: { 6 })
      expect(d1 == .passthrough && d2 == .passthrough && d3 == .passthrough && t.isActive,
             "Slash[drift]: slow Chromium 1-2 char lag does not false-drift")
      // Jump by +3 beyond origin+depth (e.g. completion menu click) still exits
      let d4 = t.evaluateKeyDown(keyCode: UInt16(kVK_ANSI_N), characters: "n", charactersIgnoringModifiers: "n",
                                 modifiers: [], now: 10.3, config: cfg, canTrigger: { true },
                                 preceding: { (.character(" "), 8) }, location: { 8 })
      expect(d4 == .processNormally && !t.isActive,
             "Slash[drift]: jump > origin+depth+2 still exits slash mode")
    }

    // R1 & R2: settled mouse-completion drift exit, no false exits, and stale post-commit '@' origin rebase
    do {
      let cfg = SlashCommandConfig(enabled: true)
      func evalChar(_ t: inout SlashCommandTracker, _ ch: Character, now: TimeInterval, loc: Int?,
                    preceding: SlashPrecedingContext = .locationZero) -> SlashKeyDecision {
        let code: Int
        let mods: NSEvent.ModifierFlags
        switch ch {
        case "/": code = kVK_ANSI_Slash; mods = []
        case "@": code = kVK_ANSI_2; mods = .shift
        case " ": code = kVK_Space; mods = []
        default: code = kVK_ANSI_P; mods = ch.isUppercase ? .shift : []
        }
        let s = String(ch)
        return t.evaluateKeyDown(
          keyCode: UInt16(code), characters: s, charactersIgnoringModifiers: s,
          modifiers: mods, now: now, config: cfg, canTrigger: { true },
          preceding: { (preceding, loc) }, location: { loc }
        )
      }

      // R1-1..5: pause 1s after mouse completion -> exits back to Chinese
      var r1 = SlashSim(); _ = r1.pass("@"); r1.text = Array("@李 "); r1.now += 1.0
      expect(!r1.pass("n") && !r1.tracker.isActive, "R1: pause 1s after @ -> @李  exits to Chinese")

      r1 = SlashSim(); _ = r1.pass("@fo"); r1.text = Array("@foo "); r1.now += 1.0
      expect(!r1.pass("n") && !r1.tracker.isActive, "R1: pause 1s after @fo -> @foo  exits to Chinese")

      r1 = SlashSim(); _ = r1.pass("@zhang"); r1.text = Array("@张三 "); r1.now += 1.0
      expect(!r1.pass("n") && !r1.tracker.isActive, "R1: pause 1s after @zhang -> @张三  exits to Chinese")

      r1 = SlashSim(); r1.commit("看下"); _ = r1.pass("@src"); r1.text = Array("看下\u{FFFC} "); r1.now += 1.0
      expect(!r1.pass("n") && !r1.tracker.isActive, "R1: pause 1s after 看下@src -> 看下￼  exits to Chinese")

      r1 = SlashSim(); _ = r1.pass("/plan"); r1.text = Array("/plan "); r1.now += 1.0
      expect(!r1.pass("n") && !r1.tracker.isActive, "R1: pause 1s after /plan -> /plan  exits to Chinese")

      // R1 no false exits: native fast typing (0.05s) and slow typing (1s/key)
      for (label, dt) in [("fast 0.05s", 0.05), ("slow 1.0s", 1.0)] {
        for input in ["@src/foo", "/plan"] {
          var t = SlashCommandTracker()
          var now = 10.0
          var loc = 0
          var allPass = true
          for ch in input {
            let d = evalChar(&t, ch, now: now, loc: loc, preceding: loc == 0 ? .lineStart : .character("a"))
            if d != .passthrough { allPass = false }
            loc += 1
            now += dt
          }
          expect(allPass && t.isActive, "R1[no-false-exit]: native \(label) \(input) stays active")
        }
      }

      // R1 no false exits: continuous typing with lag +1 and lag +2
      for lag in [1, 2] {
        for input in ["@src", "/plan"] {
          var t = SlashCommandTracker()
          var now = 10.0
          var allPass = true
          for (idx, ch) in input.enumerated() {
            let loc = idx == 0 ? 2 : 2 + idx + lag
            let d = evalChar(&t, ch, now: now, loc: loc, preceding: .character(" "))
            if d != .passthrough { allPass = false }
            now += 0.1
          }
          expect(allPass && t.isActive, "R1[no-false-exit]: continuous lag +\(lag) \(input) stays active")
        }
      }

      // R1 no false exits: constant location 0 or constant location 2 (1s/key)
      for constLoc in [0, 2] {
        for input in ["@src", "/plan"] {
          var t = SlashCommandTracker()
          var now = 10.0
          var allPass = true
          for ch in input {
            let d = evalChar(&t, ch, now: now, loc: constLoc, preceding: .locationZero)
            if d != .passthrough { allPass = false }
            now += 1.0
          }
          expect(allPass && t.isActive, "R1[no-false-exit]: constant loc=\(constLoc) 1s/key \(input) stays active")
        }
      }

      // R1 no false exits: xterm.js where only uppercase letters advance location (@README, 1s/key)
      do {
        var t = SlashCommandTracker()
        var now = 10.0
        var loc = 0
        var allPass = true
        for ch in "@README" {
          let d = evalChar(&t, ch, now: now, loc: loc)
          if d != .passthrough { allPass = false }
          if ch.isUppercase { loc += 1 }
          now += 1.0
        }
        expect(allPass && t.isActive, "R1[no-false-exit]: xterm uppercase-only loc @README (1s/key) stays active")
      }

      // R2: stale post-commit origin too large (看下, origin=7) -> rebases on first key after '@'
      do {
        var t = SlashCommandTracker()
        t.noteCommittedText("看下")
        let d0 = evalChar(&t, "@", now: 10.0, loc: 7)
        let d1 = evalChar(&t, "s", now: 10.1, loc: 3)
        let d2 = evalChar(&t, "r", now: 10.2, loc: 4)
        let d3 = evalChar(&t, "c", now: 10.3, loc: 5)
        expect(d0 == .passthrough && d1 == .passthrough && d2 == .passthrough && d3 == .passthrough && t.isActive,
               "R2: stale high origin=7 after 看下 rebases so @src stays passthrough")
        let dClick = evalChar(&t, "n", now: 11.3, loc: 4)
        expect(dClick == .processNormally && !t.isActive,
               "R2+R1: rebased origin=2 still detects settled mouse completion 看下￼ ")
      }

      // R2: stale post-commit origin too small (帮我看下, origin=0) -> rebases on first key after '@'
      do {
        var t = SlashCommandTracker()
        t.noteCommittedText("帮我看下")
        let d0 = evalChar(&t, "@", now: 10.0, loc: 0)
        let d1 = evalChar(&t, "s", now: 10.1, loc: 5)
        let d2 = evalChar(&t, "r", now: 10.2, loc: 6)
        let d3 = evalChar(&t, "c", now: 10.3, loc: 7)
        expect(d0 == .passthrough && d1 == .passthrough && d2 == .passthrough && d3 == .passthrough && t.isActive,
               "R2: stale low origin=0 after 帮我看下 rebases so @src stays passthrough")
        let dClick = evalChar(&t, "n", now: 11.3, loc: 12)
        expect(dClick == .processNormally && !t.isActive,
               "R2+R1: rebased origin=4 still detects settled mouse completion")
      }
    }

    // P1-2: trusted locationZero after observing caret > 0 (mouse Send, empty box + Cmd+C/arrow, menu-consumed Cmd+A)
    do {
      let cfg = SlashCommandConfig(enabled: true)
      var t = SlashCommandTracker()
      t.noteCommittedText("你好")
      t.noteObservedCaretLocation(2) // native client reported caret > 0
      // Mouse clicked Send -> box is empty without any key event seen by IMK
      let dSend = t.evaluateKeyDown(keyCode: UInt16(kVK_ANSI_Slash), characters: "/", charactersIgnoringModifiers: "/",
                                    modifiers: [], now: 10.0, config: cfg, canTrigger: { true },
                                    preceding: { (.locationZero, 0) }, location: { 0 })
      expect(dSend == .passthrough && t.isActive, "Slash[P1-2]: mouse Send emptying trusted native box triggers '/'")

      // Empty box + Cmd+C or LeftArrow still triggers '/' on trusted native client
      t.resetToUnknown()
      t.noteModified(keyCode: UInt16(kVK_ANSI_C), characters: "c", modifiers: .command)
      let dCmdC = t.evaluateKeyDown(keyCode: UInt16(kVK_ANSI_Slash), characters: "/", charactersIgnoringModifiers: "/",
                                    modifiers: [], now: 11.0, config: cfg, canTrigger: { true },
                                    preceding: { (.locationZero, 0) }, location: { 0 })
      expect(dCmdC == .passthrough && t.isActive, "Slash[P1-2]: empty trusted box after Cmd+C triggers '/'")

      t.resetToUnknown()
      t.noteUnhandledKeyDown(keyCode: UInt16(kVK_LeftArrow), characters: "\u{F702}", modifiers: [])
      let dArrow = t.evaluateKeyDown(keyCode: UInt16(kVK_ANSI_Slash), characters: "/", charactersIgnoringModifiers: "/",
                                     modifiers: [], now: 12.0, config: cfg, canTrigger: { true },
                                     preceding: { (.locationZero, 0) }, location: { 0 })
      expect(dArrow == .passthrough && t.isActive, "Slash[P1-2]: empty trusted box after LeftArrow triggers '/'")

      // Mid-word 男/ on trusted native client reads .character("男") -> still does NOT trigger
      t.resetToStart()
      t.noteCommittedText("男")
      let dMid = t.evaluateKeyDown(keyCode: UInt16(kVK_ANSI_Slash), characters: "/", charactersIgnoringModifiers: "/",
                                   modifiers: [], now: 13.0, config: cfg, canTrigger: { true },
                                   preceding: { (.character("男"), 1) }, location: { 1 })
      expect(dMid == .processNormally && !t.isActive, "Slash[P1-2]: trusted native client mid-word 男/ stays Chinese")

      // Transition from native editor to draining xterm.js (caret becomes 0 after commit) revokes trust
      t.noteObservedCaretLocation(0)
      let dXterm = t.evaluateKeyDown(keyCode: UInt16(kVK_ANSI_Slash), characters: "/", charactersIgnoringModifiers: "/",
                                     modifiers: [], now: 14.0, config: cfg, canTrigger: { true },
                                     preceding: { (.locationZero, 0) }, location: { 0 })
      expect(dXterm == .processNormally && !t.isActive,
             "Slash[P1-2]: observing caret == 0 after commit revokes locationZero trust (xterm.js/Ghostty safe)")

      // Menu-consumed Cmd+A -> selectedRange(0, length>0) -> .lineStart triggers '/' even before any commit
      var fresh = SlashCommandTracker()
      fresh.noteCommittedText("你好")
      let dSel = fresh.evaluateKeyDown(keyCode: UInt16(kVK_ANSI_Slash), characters: "/", charactersIgnoringModifiers: "/",
                                       modifiers: [], now: 15.0, config: cfg, canTrigger: { true },
                                       preceding: { (.lineStart, 0) }, location: { 0 })
      expect(dSel == .passthrough && fresh.isActive,
             "Slash[P1-2]: .lineStart (location==0 with length>0 selection) triggers '/' even without prior commit")
    }

    let overflow = SlashSim(); overflow.mode = "term"
    overflow.commit(String(repeating: "字", count: 100))
    for _ in 0..<64 { overflow.key(kVK_Delete, nil) }
    expect(!overflow.pass("/"), "Slash[overflow]: >64 char commit marks tail base unknown")

    // Idle latency micro-benchmark (< 1 us/key)
    do {
      let cfg = SlashCommandConfig(enabled: true)
      var benchTracker = SlashCommandTracker()
      let iterations = 1_000_000
      let t0 = CACurrentMediaTime()
      for i in 0..<iterations {
        _ = benchTracker.evaluateKeyDown(
          keyCode: UInt16(kVK_ANSI_A), characters: "a", charactersIgnoringModifiers: "a",
          modifiers: [], now: Double(i), config: cfg,
          canTrigger: { true }, preceding: { (.unavailable, nil) }, location: { nil }
        )
      }
      let nsPerKey = (CACurrentMediaTime() - t0) / Double(iterations) * 1e9
      expect(nsPerKey < 1000.0,
             String(format: "SlashCommandTracker: idle evaluateKeyDown latency %.1f ns/key (< 1000 ns)", nsPerKey))
    }

    // AsciiPassthroughPolicy
    let launcherID = "com.apple.Spotlight"
    func makePolicy(_ initialSquirrel: Bool) -> AsciiPassthroughPolicy {
      var p = AsciiPassthroughPolicy()
      p.config = AsciiPassthroughConfig(enabled: true, apps: [launcherID, "com.apple.Terminal"])
      p.noteInputSource(isSquirrel: initialSquirrel, now: 0)
      return p
    }
    var pol = makePolicy(true)
    expect(pol.clientActivated(launcherID, now: 10), "Policy: Spotlight passthrough on open")
    expect(pol.clientActivated(launcherID, now: 10), "Policy: duplicate clientActivated is idempotent")
    expect(pol.clientActivated(launcherID, now: 12), "Policy: refocus stays passthrough")
    pol.noteInputSource(isSquirrel: false, now: 13)
    pol.noteInputSource(isSquirrel: true, now: 14)
    expect(!pol.clientActivated(launcherID, now: 14.02), "Policy: double CapsLock override (note-first)")
    expect(!pol.clientActivated(launcherID, now: 20), "Policy: override stays sticky in Spotlight")
    expect(!pol.clientActivated("com.tencent.xinWeChat", now: 21), "Policy: non-listed app returns false")
    expect(pol.clientActivated(launcherID, now: 22), "Policy: reopening Spotlight resets to passthrough")
    pol.noteInputSource(isSquirrel: false, now: 23)
    expect(!pol.clientActivated(launcherID, now: 24), "Policy: double CapsLock override (activate-first)")
    pol.noteInputSource(isSquirrel: true, now: 24.05)
    expect(!pol.clientActivated(launcherID, now: 30), "Policy: activate-first override stays sticky")

    pol = makePolicy(false)
    expect(!pol.clientActivated(launcherID, now: 5), "Policy: ABC -> Spotlight -> single CapsLock yields Chinese")
    expect(!pol.clientActivated(launcherID, now: 8), "Policy: ABC -> Spotlight override stays sticky")
    expect(!pol.clientActivated("com.tencent.xinWeChat", now: 9), "Policy: leaving Spotlight clears activeApp")
    expect(pol.clientActivated(launcherID, now: 10),
           "Policy[P1-3]: missed TIS notification self-heals after first activation so reopen gets passthrough")

    pol = makePolicy(false)
    expect(!pol.clientActivated("", now: 5), "Policy[P1-3]: empty bundleID does not falsely mark squirrelSelected")
    expect(!pol.clientActivated("com.tencent.xinWeChat", now: 6), "Policy[P1-3]: non-passthrough activation self-heals squirrelSelected")
    expect(pol.clientActivated(launcherID, now: 7), "Policy[P1-3]: Spotlight passthrough works on first open after non-passthrough self-heal")

    pol = makePolicy(false)
    _ = pol.clientActivated("com.tencent.xinWeChat", programmaticSwitch: true, now: 5)
    expect(pol.clientActivated(launcherID, now: 5.1),
           "Policy[P1-3]: programmatic activate-first self-heal preserves Spotlight passthrough within 0.3s")

    pol = makePolicy(false)
    pol.noteInputSource(isSquirrel: true, userInitiated: false, now: 5)
    expect(pol.clientActivated(launcherID, now: 5.1), "Policy: programmatic switch does not trigger override")

    pol = makePolicy(true)
    _ = pol.clientActivated("com.apple.Terminal", now: 5)
    pol.noteAppActivated("com.apple.Terminal")
    expect(pol.clientActivated("com.apple.Terminal", now: 6), "Policy: late didActivate for same app is noop")
    pol.noteInputSource(isSquirrel: false, now: 7)
    _ = pol.clientActivated("com.apple.Terminal", now: 8)
    pol.noteInputSource(isSquirrel: true, now: 8)
    pol.noteAppActivated("com.apple.finder")
    expect(pol.clientActivated("com.apple.Terminal", now: 9), "Policy: leaving Terminal clears override")

    // ChineseAppSwitcher
    final class FakeSelector: InputSourceSelecting {
      var cur = "com.apple.keylayout.ABC"
      var calls: [String] = []
      var isSecureInputEnabled = false
      var ok = true
      func currentInputSourceID() -> String? { cur }
      func selectInputSource(id: String) -> Bool {
        calls.append(id)
        if ok { cur = id }
        return ok
      }
    }
    final class FakeClock {
      var now: TimeInterval = 100.0
      var queue: [() -> Void] = []
      func add(_ delay: TimeInterval, _ work: @escaping () -> Void) { queue.append(work) }
      func tick() { let batch = queue; queue = []; batch.forEach { $0() } }
    }
    func makeSwitcher(verifyBounce: Bool = true) -> (FakeSelector, FakeClock, ChineseAppSwitcher, () -> [String]) {
      let sel = FakeSelector()
      let clk = FakeClock()
      var logs: [String] = []
      let sw = ChineseAppSwitcher(selector: sel, schedule: clk.add, now: { clk.now }, log: { logs.append($0) })
      sw.apps = ["com.tencent.xinWeChat"]
      sw.verifyBounce = verifyBounce
      return (sel, clk, sw, { logs })
    }
    let hansID = "im.rime.inputmethod.Squirrel.Hans"
    let abcID = "com.apple.keylayout.ABC"
    let wxID = "com.tencent.xinWeChat"

    // P1-1: default verifyBounce == false verifies at 250ms and logs diagnostic without ABC bounce
    var (sel, clk, sw, logMessages) = makeSwitcher(verifyBounce: false)
    sw.appActivated(wxID)
    expect(sel.calls == [hansID] && sw.isSwitching && clk.queue.count == 1,
           "ChineseAppSwitcher[P1-1]: default verifyBounce=false schedules 250ms verify without bouncing")
    sw.squirrelClientActivated(wxID); clk.tick()
    expect(sel.calls == [hansID] && !sw.isSwitching && logMessages().isEmpty,
           "ChineseAppSwitcher[P1-1]: verified activation under verifyBounce=false logs nothing")
    expect(sw.isProgrammaticSwitch(at: 100.2) && !sw.isProgrammaticSwitch(at: 100.6),
           "ChineseAppSwitcher: isProgrammaticSwitch covers async inputSourceChanged race window")
    sw.noteSwitchedAwayFromSquirrel()
    expect(!sw.isProgrammaticSwitch(at: 100.2),
           "ChineseAppSwitcher: noteSwitchedAwayFromSquirrel clears window on manual switch away")

    (sel, clk, sw, logMessages) = makeSwitcher(verifyBounce: false)
    sw.appActivated(wxID); clk.tick()
    expect(sel.calls == [hansID] && !sw.isSwitching && clk.queue.isEmpty &&
           logMessages().count == 1 && logMessages()[0].contains("no text field is focused"),
           "ChineseAppSwitcher[P1-1]: unverified activation under verifyBounce=false logs notice with 0 ABC bounces")

    (sel, clk, sw, logMessages) = makeSwitcher(verifyBounce: false)
    sw.appActivated(wxID); sw.noteSwitchedAwayFromSquirrel(); clk.tick()
    expect(sel.calls == [hansID] && !sw.isSwitching && logMessages().isEmpty,
           "ChineseAppSwitcher[P1-1]: manual switch away before 250ms cancels pending verify with 0 logs")

    // Opt-in verifyBounce == true: verify / bounce / retry / cancel semantics
    (sel, clk, sw, logMessages) = makeSwitcher(verifyBounce: true)
    sw.appActivated(wxID)
    expect(sel.calls == [hansID], "ChineseAppSwitcher: selects Squirrel on activation")
    sw.squirrelClientActivated(wxID); clk.tick()
    expect(sel.calls == [hansID] && !sw.isSwitching && sw.isProgrammaticSwitch(at: 100.1),
           "ChineseAppSwitcher: verified activation skips bounce while preserving recent programmatic switch window")

    (sel, clk, sw, logMessages) = makeSwitcher()
    sw.appActivated(wxID); clk.tick(); clk.tick()
    sw.squirrelClientActivated(wxID); clk.tick()
    expect(sel.calls == [hansID, abcID, hansID] && logMessages().isEmpty,
           "ChineseAppSwitcher: bounces once via ABC and succeeds on verify")

    (sel, clk, sw, logMessages) = makeSwitcher()
    sw.appActivated(wxID); clk.tick(); clk.tick(); clk.tick(); clk.tick()
    expect(sel.calls == [hansID, abcID, hansID] && logMessages().count == 1 &&
           logMessages()[0].contains("after retry") && !sw.isSwitching && clk.queue.isEmpty,
           "ChineseAppSwitcher: logs once and stops after 1 failed retry")

    (sel, clk, sw, logMessages) = makeSwitcher()
    sw.appActivated(wxID); sel.cur = abcID; clk.tick()
    expect(sel.calls == [hansID], "ChineseAppSwitcher: respects manual switch back to ABC")

    (sel, clk, sw, logMessages) = makeSwitcher()
    sw.appActivated(wxID); clk.tick(); sw.appActivated("com.apple.finder"); clk.tick()
    expect(sel.cur == hansID && sel.calls == [hansID, abcID, hansID],
           "ChineseAppSwitcher: leaving mid-bounce restores Squirrel once")

    (sel, clk, sw, logMessages) = makeSwitcher()
    sw.appActivated(wxID); sw.squirrelClientActivated(wxID); sel.cur = abcID; sw.appActivated(wxID)
    expect(sel.calls == [hansID], "ChineseAppSwitcher: deduplicates repeated activation of same app")

    (sel, clk, sw, logMessages) = makeSwitcher()
    sel.isSecureInputEnabled = true; sw.appActivated(wxID)
    expect(sel.calls.isEmpty, "ChineseAppSwitcher: skips switching during secure password input")

    (sel, clk, sw, logMessages) = makeSwitcher()
    sel.cur = hansID; sw.appActivated(wxID)
    expect(sel.calls.isEmpty, "ChineseAppSwitcher: no-op when already on Squirrel")

    (sel, clk, sw, logMessages) = makeSwitcher()
    sel.ok = false; sw.appActivated(wxID)
    expect(clk.queue.isEmpty, "ChineseAppSwitcher: schedules no verify timer if select fails")

    // Real SquirrelInputController + RecordingClient integration tests
    final class RecordingClient: NSObject, IMKTextInput {
      let bundleID: String
      var buffer: String = ""
      var selectedRangeOverride: NSRange?
      var selectedRangeQueries = 0
      var substringQueries = 0
      var insertedTexts: [String] = []
      init(bundleID: String) { self.bundleID = bundleID }
      func insertText(_ string: Any!, replacementRange: NSRange) {
        let s: String
        if let str = string as? String { s = str }
        else if let attr = string as? NSAttributedString { s = attr.string }
        else { s = "" }
        insertedTexts.append(s)
        buffer += s
      }
      func setMarkedText(_ string: Any!, selectionRange: NSRange, replacementRange: NSRange) {}
      func selectedRange() -> NSRange {
        selectedRangeQueries += 1
        if let override = selectedRangeOverride {
          return override
        }
        return NSRange(location: (buffer as NSString).length, length: 0)
      }
      func markedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
      func attributedSubstring(from range: NSRange) -> NSAttributedString! {
        substringQueries += 1
        let ns = buffer as NSString
        guard range.location != NSNotFound, range.location >= 0, range.location + range.length <= ns.length else { return nil }
        return NSAttributedString(string: ns.substring(with: range))
      }
      func length() -> Int { (buffer as NSString).length }
      func characterIndex(for point: NSPoint, tracking mappingMode: IMKLocationToOffsetMappingMode, inMarkedRange: UnsafeMutablePointer<ObjCBool>!) -> Int { 0 }
      func attributes(forCharacterIndex index: Int, lineHeightRectangle lineRect: UnsafeMutablePointer<NSRect>!) -> [AnyHashable: Any]! {
        lineRect?.pointee = NSRect(x: 200, y: 400, width: 1, height: 18)
        return [:]
      }
      func validAttributesForMarkedText() -> [Any]! { [] }
      func overrideKeyboard(withKeyboardNamed keyboardUniqueName: String!) {}
      func selectMode(_ modeIdentifier: String!) {}
      func supportsUnicode() -> Bool { true }
      func bundleIdentifier() -> String! { bundleID }
      func windowLevel() -> CGWindowLevel { 0 }
      func supportsProperty(_ property: TSMDocumentPropertyTag) -> Bool { false }
      func uniqueClientIdentifierString() -> String! { bundleID }
      func string(from range: NSRange, actualRange: NSRangePointer!) -> String! { "" }
      func firstRect(forCharacterRange aRange: NSRange, actualRange: NSRangePointer!) -> NSRect { .zero }
    }

    func makeKeyDown(_ chars: String, keyCode: Int, modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
        windowNumber: 0, context: nil, characters: chars, charactersIgnoringModifiers: chars,
        isARepeat: false, keyCode: UInt16(keyCode)
      )!
    }

    delegate.slashCommandConfig = SlashCommandConfig(enabled: true, triggerAfterSpace: true, triggerAfterPunct: true, idleTimeout: 15)
    delegate.launcherApps = ["com.apple.Spotlight"]
    delegate.asciiPassthroughPolicy = AsciiPassthroughPolicy()
    delegate.asciiPassthroughPolicy.config = AsciiPassthroughConfig(
      enabled: true, apps: ["com.apple.Spotlight", "com.apple.Terminal"]
    )
    delegate.asciiPassthroughPolicy.noteInputSource(isSquirrel: true, userInitiated: false, now: 0)

    let ctrl = SquirrelInputController(server: nil, delegate: nil, client: nil)!
    let spotlightClient = RecordingClient(bundleID: "com.apple.Spotlight")
    ctrl.activateServer(spotlightClient)
    let spotlightHandled = ctrl.handle(makeKeyDown("a", keyCode: kVK_ANSI_A), client: spotlightClient)
    expect(!spotlightHandled && spotlightClient.selectedRangeQueries == 0 && spotlightClient.insertedTexts.isEmpty,
           "SquirrelInputController: Spotlight passthrough returns false with 0 IPC and 0 Rime commits")

    // Ignored apps (Spotlight, Dock, SecurityAgent, Squirrel itself) must not disturb passthrough state
    delegate.handleAppActivated(bundleID: "com.apple.Spotlight")
    delegate.handleAppActivated(bundleID: "com.apple.dock")
    delegate.handleAppActivated(bundleID: "com.apple.SecurityAgent")
    delegate.handleAppActivated(bundleID: "im.rime.inputmethod.Squirrel")
    expect(!ctrl.handle(makeKeyDown("b", keyCode: kVK_ANSI_B), client: spotlightClient),
           "SquirrelApplicationDelegate: ignored system/launcher apps preserve Spotlight passthrough")

    // Reloading settings with auto_switch disabled refreshes active controller immediately
    delegate.loadSettings()
    expect(ctrl.handle(makeKeyDown("n", keyCode: kVK_ANSI_N), client: spotlightClient),
           "SquirrelApplicationDelegate: loadSettings() refreshes active controller direct-ASCII state")
    ctrl.deactivateServer(spotlightClient)

    // Re-enable Slash + passthrough for real controller Slash tests
    delegate.slashCommandConfig = SlashCommandConfig(enabled: true, triggerAfterSpace: true, triggerAfterPunct: true, idleTimeout: 15)
    delegate.asciiPassthroughPolicy.config = AsciiPassthroughConfig(enabled: true, apps: ["com.apple.Spotlight"])

    let notesClient = RecordingClient(bundleID: "com.apple.Notes")
    ctrl.activateServer(notesClient)

    // Normal non-slash typing performs 0 cursor IPC queries
    _ = ctrl.handle(makeKeyDown("n", keyCode: kVK_ANSI_N), client: notesClient)
    _ = ctrl.handle(makeKeyDown("i", keyCode: kVK_ANSI_I), client: notesClient)
    expect(notesClient.selectedRangeQueries == 0 && notesClient.substringQueries == 0,
           "SquirrelInputController: normal Chinese typing performs 0 cursor IPC queries")
    // Commit via space, then deactivate and verify reset
    _ = ctrl.handle(makeKeyDown(" ", keyCode: kVK_Space), client: notesClient)
    ctrl.deactivateServer(notesClient)
    let isDirectAfterDeact = (Mirror(reflecting: ctrl).children.first { $0.label == "isDirectAsciiClient" }?.value as? Bool) ?? true
    expect(!isDirectAfterDeact, "SquirrelInputController: deactivateServer clears isDirectAsciiClient")

    // Fresh activation + empty commitComposition must NOT pollute slash boundary; /plan passes through and exits on Space
    let slashClient = RecordingClient(bundleID: "com.apple.Notes")
    ctrl.activateServer(slashClient)
    ctrl.commitComposition(slashClient)
    let hSlash = ctrl.handle(makeKeyDown("/", keyCode: kVK_ANSI_Slash), client: slashClient)
    if !hSlash { slashClient.buffer += "/" }
    let hP = ctrl.handle(makeKeyDown("p", keyCode: kVK_ANSI_P), client: slashClient)
    if !hP { slashClient.buffer += "p" }
    let hSpace = ctrl.handle(makeKeyDown(" ", keyCode: kVK_Space), client: slashClient)
    if !hSpace { slashClient.buffer += " " }
    let hAfterSpace = ctrl.handle(makeKeyDown("n", keyCode: kVK_ANSI_N), client: slashClient)
    expect(!hSlash && !hP && !hSpace && hAfterSpace,
           "SquirrelInputController: /p<Space> passes through then returns to Chinese on 'n'")
    ctrl.deactivateServer(slashClient)

    // Real controller '@' passthrough: '@' and 's' return false (0 preceding substring queries), Space returns false, then 'n' returns true
    let atClient = RecordingClient(bundleID: "com.apple.Notes")
    ctrl.activateServer(atClient)
    let hAt = ctrl.handle(makeKeyDown("@", keyCode: kVK_ANSI_2, modifiers: .shift), client: atClient)
    if !hAt { atClient.buffer += "@" }
    let atSubQueries = atClient.substringQueries
    let hAtS = ctrl.handle(makeKeyDown("s", keyCode: kVK_ANSI_S), client: atClient)
    if !hAtS { atClient.buffer += "s" }
    let hAtSpace = ctrl.handle(makeKeyDown(" ", keyCode: kVK_Space), client: atClient)
    if !hAtSpace { atClient.buffer += " " }
    let hAtAfterSpace = ctrl.handle(makeKeyDown("n", keyCode: kVK_ANSI_N), client: atClient)
    expect(!hAt && !hAtS && !hAtSpace && hAtAfterSpace && atSubQueries == 0,
           "SquirrelInputController: @s<Space> passes through (0 substring IPC) then returns to Chinese on 'n'")
    ctrl.deactivateServer(atClient)

    // Real controller active preedit + '@': typing 'f' then '@' hands '@' to librime email recognizer (returns true)
    let emailClient = RecordingClient(bundleID: "com.apple.Notes")
    ctrl.activateServer(emailClient)
    let hEmailF = ctrl.handle(makeKeyDown("f", keyCode: kVK_ANSI_F), client: emailClient)
    let hEmailAt = ctrl.handle(makeKeyDown("@", keyCode: kVK_ANSI_2, modifiers: .shift), client: emailClient)
    expect(hEmailF && hEmailAt && emailClient.selectedRangeQueries == 0 && emailClient.substringQueries == 0,
           "SquirrelInputController: composing 'f' then '@' hands '@' to librime email rule with 0 cursor IPC")
    ctrl.deactivateServer(emailClient)

    // After committing Chinese text '男', typing '/' is handled by librime (not slash passthrough)
    let midWordClient = RecordingClient(bundleID: "com.apple.Notes")
    ctrl.activateServer(midWordClient)
    midWordClient.buffer = "男"
    let hMidSlash = ctrl.handle(makeKeyDown("/", keyCode: kVK_ANSI_Slash), client: midWordClient)
    let hAfterMid = ctrl.handle(makeKeyDown("n", keyCode: kVK_ANSI_N), client: midWordClient)
    expect(hMidSlash && hAfterMid,
           "SquirrelInputController: mid-word 男/ stays in Chinese mode")
    ctrl.deactivateServer(midWordClient)

    // Deactivating while slash mode is active cleanly resets slashTracker
    let resetClient = RecordingClient(bundleID: "com.apple.Notes")
    ctrl.activateServer(resetClient)
    _ = ctrl.handle(makeKeyDown("/", keyCode: kVK_ANSI_Slash), client: resetClient)
    ctrl.deactivateServer(resetClient)
    ctrl.activateServer(resetClient)
    let hAfterDeactReset = ctrl.handle(makeKeyDown("n", keyCode: kVK_ANSI_N), client: resetClient)
    expect(hAfterDeactReset,
           "SquirrelInputController: deactivateServer resets active slash state")
    ctrl.deactivateServer(resetClient)

    // Dead-session activateServer (e.g. immediately after --reload) still updates currentApp & isDirectAsciiClient
    let deadSessionClient = RecordingClient(bundleID: "com.apple.Spotlight")
    let prevSid = (Mirror(reflecting: ctrl).children.first { $0.label == "session" }?.value as? RimeSessionId) ?? 0
    if prevSid != 0 {
      _ = rimeAPI.destroy_session(prevSid)
    }
    ctrl.activateServer(deadSessionClient)
    let deadCurrentApp = (Mirror(reflecting: ctrl).children.first { $0.label == "currentApp" }?.value as? String) ?? ""
    let deadIsDirect = (Mirror(reflecting: ctrl).children.first { $0.label == "isDirectAsciiClient" }?.value as? Bool) ?? false
    let deadHandled = ctrl.handle(makeKeyDown("a", keyCode: kVK_ANSI_A), client: deadSessionClient)
    expect(deadCurrentApp == "com.apple.Spotlight" && deadIsDirect && !deadHandled,
           "SquirrelInputController: dead-session activateServer updates currentApp and isDirectAsciiClient before first keystroke")
    ctrl.deactivateServer(deadSessionClient)

    // P1-2 end-to-end controller test: async post-commit caret probe enables mouse-Send & menu-Cmd+A '/' trigger
    let sendClient = RecordingClient(bundleID: "com.apple.Notes")
    ctrl.activateServer(sendClient)
    _ = ctrl.handle(makeKeyDown("n", keyCode: kVK_ANSI_N), client: sendClient)
    _ = ctrl.handle(makeKeyDown("i", keyCode: kVK_ANSI_I), client: sendClient)
    expect(sendClient.selectedRangeQueries == 0,
           "SquirrelInputController[P1-2]: normal preedit keys still perform 0 caret queries")
    _ = ctrl.handle(makeKeyDown(" ", keyCode: kVK_Space), client: sendClient)
    // Drain main queue so async post-commit caret trust probe observes buffer length > 0
    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    sendClient.buffer = "" // Simulate clicking mouse Send button (IMK sees no key event)
    let hSlashAfterMouseSend = ctrl.handle(makeKeyDown("/", keyCode: kVK_ANSI_Slash), client: sendClient)
    expect(!hSlashAfterMouseSend,
           "SquirrelInputController[P1-2]: '/' triggers after mouse Send clears native box")
    ctrl.deactivateServer(sendClient)

    // Menu-consumed Cmd+A (selectedRange = (0, 4)) -> direct '/' triggers without prior commit
    let menuSelectClient = RecordingClient(bundleID: "com.apple.Notes")
    ctrl.activateServer(menuSelectClient)
    menuSelectClient.buffer = "你好世界"
    menuSelectClient.selectedRangeOverride = NSRange(location: 0, length: 4)
    let hSlashOnSelAll = ctrl.handle(makeKeyDown("/", keyCode: kVK_ANSI_Slash), client: menuSelectClient)
    expect(!hSlashOnSelAll,
           "SquirrelInputController[P1-2]: direct '/' with selectedRange(0,4) triggers even if menu ate Cmd+A")
    ctrl.deactivateServer(menuSelectClient)

    // P2-7 end-to-end delegate.handleInputSourceChanged -> asciiPassthroughPolicy & chineseAppSwitcher chain
    do {
      delegate.asciiPassthroughPolicy = AsciiPassthroughPolicy()
      delegate.asciiPassthroughPolicy.config = AsciiPassthroughConfig(
        enabled: true, apps: ["com.apple.Spotlight"]
      )
      // Simulate manual ABC -> Squirrel switch on delegate: Spotlight within 0.3s stays Chinese (override)
      let tBase = CACurrentMediaTime()
      delegate.handleInputSourceChanged(isSquirrel: false, now: tBase - 1.0)
      delegate.handleInputSourceChanged(isSquirrel: true, now: tBase)
      let manualSpotlight = delegate.asciiPassthroughPolicy.clientActivated("com.apple.Spotlight", now: tBase + 0.05)
      expect(!manualSpotlight,
             "Delegate[P2-7]: handleInputSourceChanged manual switch sets 0.3s Spotlight override")
      // Switching to another app and reopening after 0.3s restores Spotlight passthrough
      _ = delegate.asciiPassthroughPolicy.clientActivated("com.tencent.xinWeChat", now: tBase + 0.4)
      let laterSpotlight = delegate.asciiPassthroughPolicy.clientActivated("com.apple.Spotlight", now: tBase + 0.5)
      expect(laterSpotlight,
             "Delegate[P2-7]: Spotlight passthrough restores cleanly after leaving and >0.3s elapsed")
    }

    // --- 11. AddressBarDetector, AddressBarPolicy, AsciiPassthroughPolicy.lastActivationWasManual, CapsToggler & End-to-End Integration ---
    do {
      // 11a. AddressBarDetector.isBrowserUI
      expect(!AddressBarDetector.isBrowserUI(attributes: nil),
             "AddressBarDetector: nil attributes is not browser UI")
      expect(AddressBarDetector.isBrowserUI(attributes: []),
             "AddressBarDetector: empty attributes is browser UI")
      expect(AddressBarDetector.isBrowserUI(attributes: ["NSDictationHiliteMarkedText"]),
             "AddressBarDetector: AppKit-appended 1 attribute without NSMarkedClauseSegment is browser UI")
      expect(!AddressBarDetector.isBrowserUI(attributes: ["NSUnderline", "NSUnderlineColor", "NSMarkedClauseSegment", "NSBackgroundColor"]),
             "AddressBarDetector: 4-item webpage attributes with NSMarkedClauseSegment is not browser UI")
      expect(!AddressBarDetector.isBrowserUI(attributes: ["NSFont", "NSMarkedClauseSegmentAttributeName", "IMKTextPlaceholder"]),
             "AddressBarDetector: Chrome 9-item webpage attributes with NSMarkedClauseSegmentAttributeName is not browser UI")

      // 11b. AddressBarDetector coordinate conversion & isValidCaret
      let convPrimary = AddressBarDetector.cocoaRectToCG(NSRect(x: 410, y: 1329, width: 1, height: 17), primaryScreenHeight: 1440)
      expect(convPrimary == CGRect(x: 410, y: 94, width: 1, height: 17),
             "AddressBarDetector: cocoaRectToCG converts primary screen rect accurately")
      let convSecondary = AddressBarDetector.cocoaRectToCG(NSRect(x: -1190, y: 1059, width: 1, height: 17), primaryScreenHeight: 1440)
      expect(convSecondary == CGRect(x: -1190, y: 364, width: 1, height: 17),
             "AddressBarDetector: cocoaRectToCG converts secondary negative-X screen rect accurately")
      expect(!AddressBarDetector.isValidCaret(.zero) && !AddressBarDetector.isValidCaret(.null) &&
             !AddressBarDetector.isValidCaret(CGRect(x: 100, y: 50, width: 1, height: 0)),
             "AddressBarDetector: rejects zero/null/zero-height caret rects")
      expect(AddressBarDetector.isValidCaret(CGRect(x: 350, y: 94, width: 0, height: 17)),
             "AddressBarDetector: accepts zero-width positive-height insertion caret")

      // 11c. AddressBarDetector.isToolbarCaret geometry matrix
      let screensCG = [CGRect(x: 0, y: 0, width: 2560, height: 1440), CGRect(x: -1600, y: 319, width: 1600, height: 900)]
      let mainWin = WindowSnapshot(bounds: CGRect(x: 100, y: 80, width: 1100, height: 740))
      expect(AddressBarDetector.isToolbarCaret(caret: CGRect(x: 410, y: 94, width: 1, height: 17), windows: [mainWin], screens: screensCG),
             "AddressBarDetector: normal vertical-tabs address bar (22.5pt) is toolbar caret")
      expect(AddressBarDetector.isToolbarCaret(caret: CGRect(x: 410, y: 132, width: 0, height: 17), windows: [mainWin], screens: screensCG),
             "AddressBarDetector: normal horizontal-tabs zero-width address bar (60.5pt) is toolbar caret")
      expect(!AddressBarDetector.isToolbarCaret(caret: CGRect(x: 410, y: 180, width: 1, height: 17), windows: [mainWin], screens: screensCG),
             "AddressBarDetector: caret below 85pt in normal window is rejected")
      let findBarWin = WindowSnapshot(bounds: CGRect(x: 553, y: 112, width: 403, height: 84))
      expect(!AddressBarDetector.isToolbarCaret(caret: CGRect(x: 585, y: 138, width: 1, height: 15), windows: [findBarWin, mainWin], screens: screensCG),
             "AddressBarDetector: Chrome Find bar (403x84) is rejected even though 65.5pt < 85pt")
      let bookmarkBubble = WindowSnapshot(bounds: CGRect(x: 780, y: 130, width: 320, height: 240))
      expect(!AddressBarDetector.isToolbarCaret(caret: CGRect(x: 840, y: 185, width: 1, height: 16), windows: [bookmarkBubble, mainWin], screens: screensCG),
             "AddressBarDetector: Bookmark bubble (320x240) measures against parent browser window (>85pt) and is rejected")
      let narrowDropdown = WindowSnapshot(bounds: CGRect(x: 407, y: 265, width: 355, height: 458))
      let frontWin = WindowSnapshot(bounds: CGRect(x: 200, y: 280, width: 800, height: 470))
      let backBigWin = WindowSnapshot(bounds: CGRect(x: 100, y: 80, width: 1300, height: 820))
      expect(AddressBarDetector.isToolbarCaret(caret: CGRect(x: 466, y: 294, width: 1, height: 17), windows: [frontWin, backBigWin], screens: screensCG),
             "AddressBarDetector: overlapping front Chrome window uses frontmost window (not larger back window)")
      expect(AddressBarDetector.isToolbarCaret(caret: CGRect(x: 466, y: 294, width: 1, height: 17), windows: [narrowDropdown, frontWin, backBigWin], screens: screensCG),
             "AddressBarDetector: Omnibox dropdown (355x458) on 800pt window preserves address bar detection")
      let wideDropdown = WindowSnapshot(bounds: CGRect(x: 307, y: 65, width: 655, height: 458))
      expect(AddressBarDetector.isToolbarCaret(caret: CGRect(x: 366, y: 94, width: 1, height: 17), windows: [wideDropdown, mainWin], screens: screensCG),
             "AddressBarDetector: wide Omnibox dropdown (655x458) preserves address bar detection")
      let fsTooltip = WindowSnapshot(bounds: CGRect(x: 1125, y: 45, width: 310, height: 50), layer: 999)
      let fsToolbar = WindowSnapshot(bounds: CGRect(x: 0, y: 0, width: 2560, height: 81))
      let fsContainer = WindowSnapshot(bounds: CGRect(x: 0, y: 0, width: 2560, height: 153))
      let fsContent = WindowSnapshot(bounds: CGRect(x: 0, y: 81, width: 2560, height: 1359))
      expect(AddressBarDetector.isToolbarCaret(caret: CGRect(x: 158, y: 14, width: 1, height: 17), windows: [fsTooltip, fsToolbar, fsContainer, fsContent], screens: screensCG),
             "AddressBarDetector: fullscreen address bar inside (0,0,2560,81) overlay toolbar is detected")
      expect(AddressBarDetector.isToolbarCaret(caret: CGRect(x: 158, y: 95, width: 1, height: 17), windows: [fsContainer, fsContent], screens: screensCG),
             "AddressBarDetector: fullscreen address bar shifted down by menu bar (103.5pt < 130pt) is detected")
      expect(!AddressBarDetector.isToolbarCaret(caret: CGRect(x: 158, y: 135, width: 1, height: 17), windows: [fsContainer, fsContent], screens: screensCG),
             "AddressBarDetector: fullscreen caret below 130pt is rejected")
      let fsFindBar = WindowSnapshot(bounds: CGRect(x: 1913, y: 32, width: 403, height: 84))
      expect(!AddressBarDetector.isToolbarCaret(caret: CGRect(x: 1945, y: 58, width: 1, height: 15), windows: [fsTooltip, fsFindBar, fsToolbar, fsContainer, fsContent], screens: screensCG),
             "AddressBarDetector: fullscreen Find bar (403x84) is rejected")
      let maximizedNormal = WindowSnapshot(bounds: CGRect(x: 0, y: 25, width: 2560, height: 1415))
      expect(!AddressBarDetector.isToolbarCaret(caret: CGRect(x: 200, y: 120, width: 1, height: 17), windows: [maximizedNormal], screens: screensCG),
             "AddressBarDetector: maximized non-fullscreen window below menu bar keeps 85pt limit (not 130pt)")
      let secWin = WindowSnapshot(bounds: CGRect(x: -1500, y: 350, width: 1200, height: 700))
      let secFind = WindowSnapshot(bounds: CGRect(x: -947, y: 382, width: 403, height: 84))
      expect(AddressBarDetector.isToolbarCaret(caret: CGRect(x: -1190, y: 364, width: 1, height: 17), windows: [secWin, mainWin], screens: screensCG),
             "AddressBarDetector: secondary display negative-X address bar is detected")
      expect(!AddressBarDetector.isToolbarCaret(caret: CGRect(x: -915, y: 408, width: 1, height: 15), windows: [secFind, secWin, mainWin], screens: screensCG),
             "AddressBarDetector: secondary display negative-X Find bar is rejected")
      expect(!AddressBarDetector.isToolbarCaret(caret: .zero, windows: [mainWin], screens: screensCG) &&
             !AddressBarDetector.isToolbarCaret(caret: CGRect(x: 410, y: 94, width: 1, height: 17), windows: [], screens: screensCG) &&
             !AddressBarDetector.isToolbarCaret(caret: CGRect(x: 410, y: 94, width: 1, height: 17), windows: [WindowSnapshot(bounds: mainWin.bounds, layer: 0, alpha: 0)], screens: screensCG) &&
             !AddressBarDetector.isToolbarCaret(caret: CGRect(x: 410, y: 94, width: 1, height: 17), windows: [WindowSnapshot(bounds: mainWin.bounds, layer: 3, alpha: 1)], screens: screensCG),
             "AddressBarDetector: empty rect, no windows, zero-alpha, and non-layer-0 windows return false")

      // 11d. AsciiPassthroughPolicy.lastActivationWasManual (manual vs programmatic coexistence)
      var manualPol = AsciiPassthroughPolicy()
      manualPol.config = AsciiPassthroughConfig(enabled: true, apps: ["com.apple.Spotlight"])
      manualPol.noteInputSource(isSquirrel: false, now: 0)
      _ = manualPol.clientActivated("com.google.Chrome", programmaticSwitch: true, now: 5)
      expect(!manualPol.lastActivationWasManual,
             "AsciiPassthroughPolicy: programmatic activate-first self-heal is NOT manual for address_bar_apps")
      manualPol.noteInputSource(isSquirrel: false, now: 6)
      _ = manualPol.clientActivated("com.google.Chrome", programmaticSwitch: false, now: 7)
      expect(manualPol.lastActivationWasManual,
             "AsciiPassthroughPolicy: user activate-first switch IS manual for address_bar_apps")
      manualPol.noteInputSource(isSquirrel: false, now: 8)
      manualPol.noteInputSource(isSquirrel: true, userInitiated: true, now: 9)
      _ = manualPol.clientActivated("com.google.Chrome", programmaticSwitch: false, now: 9.1)
      expect(manualPol.lastActivationWasManual,
             "AsciiPassthroughPolicy: note-first within 0.3s switchWindow IS manual")
      _ = manualPol.clientActivated("com.google.Chrome", programmaticSwitch: false, now: 10.0)
      expect(!manualPol.lastActivationWasManual,
             "AsciiPassthroughPolicy: activation after 0.3s switchWindow is NOT manual")

      // 11e. AddressBarPolicy state machine
      var abPol = AddressBarPolicy()
      abPol.enabled = true
      abPol.apps = ["com.google.Chrome"]
      abPol.clientActivated(bundleID: "com.google.Chrome", manualSwitch: false, now: 10.0)
      expect(abPol.resolve(isAddressBar: true), "AddressBarPolicy: fresh address bar activation yields passthrough")
      // Webpage manual switch override must not leak into address bar
      abPol.clientActivated(bundleID: "com.google.Chrome", manualSwitch: true, now: 11.0)
      expect(!abPol.resolve(isAddressBar: false), "AddressBarPolicy: webpage returns false and clears override")
      abPol.clientDeactivated(now: 11.1)
      abPol.clientActivated(bundleID: "com.google.Chrome", manualSwitch: false, now: 11.2)
      expect(abPol.resolve(isAddressBar: true), "AddressBarPolicy: webpage override did not leak into address bar")
      // Manual override in address bar: 0.4s deactivate preserves, 0.6s clears, duplicate activate preserves, tentative indeterminate preserves
      abPol.clientActivated(bundleID: "com.google.Chrome", manualSwitch: true, now: 20.0)
      expect(!abPol.resolve(outcome: .indeterminate, isFinal: false), "AddressBarPolicy: tentative indeterminate returns false")
      expect(abPol.overridden, "AddressBarPolicy: tentative indeterminate preserves manual override")
      expect(!abPol.resolve(isAddressBar: true), "AddressBarPolicy: manual override keeps address bar Chinese")
      // Duplicate clientActivated after 2s WITHOUT deactivate must NOT clear override
      abPol.clientActivated(bundleID: "com.google.Chrome", manualSwitch: false, now: 22.0)
      expect(!abPol.resolve(isAddressBar: true), "AddressBarPolicy: duplicate activation without deactivate retains override")
      // Double clientDeactivated is idempotent (second call at 22.4 must not refresh 22.1 timestamp)
      abPol.clientDeactivated(now: 22.1)
      abPol.clientDeactivated(now: 22.4)
      abPol.clientActivated(bundleID: "com.google.Chrome", manualSwitch: false, now: 22.5)
      expect(!abPol.resolve(isAddressBar: true), "AddressBarPolicy: 0.4s after deactivate retains override")
      abPol.clientDeactivated(now: 23.0)
      abPol.clientDeactivated(now: 23.5) // idempotent, original timestamp remains 23.0
      abPol.clientActivated(bundleID: "com.google.Chrome", manualSwitch: false, now: 23.65)
      expect(abPol.resolve(isAddressBar: true), "AddressBarPolicy: >0.5s from first deactivate clears override (double deactivate idempotent)")
      // App switch clears override
      abPol.clientActivated(bundleID: "com.google.Chrome", manualSwitch: true, now: 30.0)
      abPol.appActivated("com.apple.Notes")
      abPol.clientActivated(bundleID: "com.google.Chrome", manualSwitch: false, now: 30.1)
      expect(abPol.resolve(isAddressBar: true), "AddressBarPolicy: switching app clears override")

      // 11f. CapsToggler unit matrix across Spotlight, Terminal, and Chrome Address Bar
      func makeToggler() -> (FakeSelector, FakeClock, CapsToggler, () -> [String]) {
        let sel = FakeSelector()
        let clk = FakeClock()
        var logs = [String]()
        let tog = CapsToggler(selector: sel, schedule: clk.add, now: { clk.now }, log: { logs.append($0) })
        tog.enabled = true
        return (sel, clk, tog, { logs })
      }
      for testApp in ["com.apple.Spotlight", "com.apple.Terminal", "com.google.Chrome"] {
        let (ts, tc, tog, tlogs) = makeToggler()
        // 1st Caps Lock (deactivate before ABC notice) -> triggers after 50ms -> selects Squirrel -> client activates -> succeeds
        ts.cur = hansID
        tog.notePassthrough(bundleID: testApp, active: true, now: 10.0)
        tog.noteDeactivated(now: 10.05)
        ts.cur = abcID
        tog.inputSourceChangedAway(now: 10.06, isChineseAppSwitching: false)
        // Duplicate ABC notification during 50ms window must NOT cancel
        tog.inputSourceChangedAway(now: 10.07, isChineseAppSwitching: false)
        expect(ts.calls.isEmpty && tog.isActiveOrPending,
               "CapsToggler[\(testApp)]: waits 50ms teardown delay and ignores duplicate ABC notice")
        tc.tick() // fires 50ms selectDelay -> selects Squirrel
        expect(ts.calls == [hansID], "CapsToggler[\(testApp)]: selects Squirrel after delay")
        tog.noteClientActivated()
        // Override is active now (controller reports active: false) -> 2nd Caps Lock stays ABC!
        tog.notePassthrough(bundleID: testApp, active: false, now: 10.12)
        tc.tick() // stale retry timer is no-op
        ts.cur = abcID
        tog.inputSourceChangedAway(now: 11.0, isChineseAppSwitching: false)
        tc.tick()
        expect(ts.calls == [hansID] && !tog.isActiveOrPending && tlogs().isEmpty,
               "CapsToggler[\(testApp)]: 2nd Caps Lock after override stays in ABC")
        // 3rd Caps Lock (ABC -> Squirrel manual) keeps active=false, leaving & re-entering restores active=true
        tog.appActivated("com.apple.Notes")
        tog.notePassthrough(bundleID: testApp, active: true, now: 12.0)
        // Deactivate AFTER ABC notice also triggers
        ts.cur = abcID
        tog.inputSourceChangedAway(now: 12.1, isChineseAppSwitching: false)
        tog.noteDeactivated(now: 12.11) // must NOT cancel scheduled toggle
        tc.tick()
        expect(ts.calls == [hansID, hansID],
               "CapsToggler[\(testApp)]: deactivate after ABC notice still triggers cleanly")
        tog.noteClientActivated()
      }

      // CapsToggler negative guards
      do {
        // Deactivated > 0.3s
        var (ts, tc, tog, _) = makeToggler()
        tog.notePassthrough(bundleID: "com.apple.Terminal", active: true, now: 10.0)
        tog.noteDeactivated(now: 10.0)
        ts.cur = abcID
        tog.inputSourceChangedAway(now: 10.35, isChineseAppSwitching: false)
        tc.tick()
        expect(ts.calls.isEmpty, "CapsToggler: does not trigger when deactivated > 0.3s ago")

        // Secure input, non-asciiID target, disabled, chineseAppSwitcher.isSwitching
        (ts, tc, tog, _) = makeToggler()
        tog.notePassthrough(bundleID: "com.apple.Terminal", active: true, now: 10.0)
        ts.cur = abcID; ts.isSecureInputEnabled = true
        tog.inputSourceChangedAway(now: 10.05, isChineseAppSwitching: false)
        tc.tick()
        expect(ts.calls.isEmpty, "CapsToggler: skips during secure input")

        ts.isSecureInputEnabled = false; ts.cur = "com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese"
        tog.inputSourceChangedAway(now: 10.06, isChineseAppSwitching: false)
        tc.tick()
        expect(ts.calls.isEmpty, "CapsToggler: skips when target is not asciiID")

        ts.cur = abcID; tog.enabled = false
        tog.inputSourceChangedAway(now: 10.07, isChineseAppSwitching: false)
        tc.tick()
        expect(ts.calls.isEmpty, "CapsToggler: skips when caps_toggle / auto_switch disabled")

        tog.enabled = true
        tog.inputSourceChangedAway(now: 10.08, isChineseAppSwitching: true)
        tc.tick()
        expect(ts.calls.isEmpty, "CapsToggler: skips while chineseAppSwitcher is switching")

        // User switches to a third layout during 50ms selectDelay -> cancels!
        (ts, tc, tog, _) = makeToggler()
        tog.notePassthrough(bundleID: "com.apple.Terminal", active: true, now: 10.0)
        ts.cur = abcID
        tog.inputSourceChangedAway(now: 10.05, isChineseAppSwitching: false)
        ts.cur = "com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese"
        tog.inputSourceChangedAway(now: 10.07, isChineseAppSwitching: false)
        tc.tick()
        expect(ts.calls.isEmpty && !tog.isActiveOrPending,
               "CapsToggler: cancels scheduled toggle if user switches to non-ASCII source during 50ms window")

        // 80ms retry bounce succeeds & ignores bounce notifications/activations
        (ts, tc, tog, _) = makeToggler()
        tog.notePassthrough(bundleID: "com.google.Chrome", active: true, now: 10.0)
        ts.cur = abcID
        tog.inputSourceChangedAway(now: 10.05, isChineseAppSwitching: false)
        tc.tick() // 50ms -> selects Squirrel (1st try)
        expect(ts.calls == [hansID], "CapsToggler: 1st try selects Squirrel")
        tc.tick() // 80ms -> no activate -> bounces ABC
        expect(ts.calls == [hansID, abcID], "CapsToggler: 80ms no activate bounces to ABC")
        // Stale activate & ABC notification during bounce must be ignored
        tog.noteClientActivated()
        tog.inputSourceChangedAway(now: 10.14, isChineseAppSwitching: false)
        tc.tick() // 50ms -> 2nd try selects Squirrel
        expect(ts.calls == [hansID, abcID, hansID], "CapsToggler: retry selects Squirrel after bounce")
        tog.noteClientActivated()
        tc.tick() // 250ms verify is now no-op
        expect(ts.calls == [hansID, abcID, hansID] && !tog.isActiveOrPending,
               "CapsToggler: retry activation succeeds cleanly with no revert")

        // 250ms after retry still no activation -> reverts to ABC and logs once (no loop)
        let (ts2, tc2, tog2, tlogs2) = makeToggler()
        tog2.notePassthrough(bundleID: "com.apple.Spotlight", active: true, now: 10.0)
        ts2.cur = abcID
        tog2.inputSourceChangedAway(now: 10.05, isChineseAppSwitching: false)
        tc2.tick() // 50ms -> Squirrel
        tc2.tick() // 80ms -> ABC bounce
        tc2.tick() // 50ms -> Squirrel retry
        tc2.tick() // 250ms -> revert to ABC!
        expect(ts2.calls == [hansID, abcID, hansID, abcID] && tlogs2().count == 1 && !tog2.isActiveOrPending,
               "CapsToggler: reverts to ABC and logs notice if no activation within 250ms after retry")
        // Revert notification does not re-trigger
        tog2.inputSourceChangedAway(now: 10.5, isChineseAppSwitching: false)
        tc2.tick()
        expect(ts2.calls == [hansID, abcID, hansID, abcID],
               "CapsToggler: revert to ABC does not re-trigger loop")

        // Switching app or user switching away during verify cancels without reverting
        let (ts3, tc3, tog3, tlogs3) = makeToggler()
        tog3.notePassthrough(bundleID: "com.apple.Terminal", active: true, now: 10.0)
        ts3.cur = abcID
        tog3.inputSourceChangedAway(now: 10.05, isChineseAppSwitching: false)
        tc3.tick() // 50ms -> Squirrel
        tog3.appActivated("com.apple.Notes")
        tc3.tick(); tc3.tick()
        expect(ts3.calls == [hansID] && tlogs3().isEmpty,
               "CapsToggler: switching app cancels pending verify without reverting")

        let (ts4, tc4, tog4, tlogs4) = makeToggler()
        tog4.notePassthrough(bundleID: "com.apple.Terminal", active: true, now: 10.0)
        ts4.cur = abcID
        tog4.inputSourceChangedAway(now: 10.05, isChineseAppSwitching: false)
        tc4.tick() // 50ms -> Squirrel
        ts4.cur = abcID
        tog4.inputSourceChangedAway(now: 10.08, isChineseAppSwitching: false)
        tc4.tick(); tc4.tick()
        expect(ts4.calls == [hansID] && tlogs4().isEmpty,
               "CapsToggler: user switching away during verify cancels cleanly")

        // Out-of-order deactivate from older controller ignored; reload/cancel kills pending callbacks
        let (ts5, tc5, tog5, _) = makeToggler()
        let ownerA = ObjectIdentifier(NSObject())
        let ownerB = ObjectIdentifier(NSObject())
        tog5.notePassthrough(bundleID: "com.apple.Spotlight", active: true, owner: ownerA, now: 10.0)
        tog5.notePassthrough(bundleID: "com.apple.Notes", active: false, owner: ownerB, now: 10.05)
        tog5.noteDeactivated(owner: ownerA, now: 10.06)
        ts5.cur = abcID
        tog5.inputSourceChangedAway(now: 10.07, isChineseAppSwitching: false)
        tc5.tick()
        expect(ts5.calls.isEmpty,
               "CapsToggler: Spotlight close -> Notes activate (active:false) + late Spotlight deactivate does not trigger in Notes")

        let (ts6, tc6, tog6, _) = makeToggler()
        tog6.notePassthrough(bundleID: "com.apple.Terminal", active: true, now: 10.0)
        ts6.cur = abcID
        tog6.inputSourceChangedAway(now: 10.05, isChineseAppSwitching: false)
        tog6.cancel() // simulates reload / terminate
        tc6.tick()
        expect(ts6.calls.isEmpty, "CapsToggler: cancel() invalidates queued callbacks")

        // Rapid manual switch back to Squirrel during 50ms .scheduled window cancels pending toggle
        let (ts7, tc7, tog7, _) = makeToggler()
        tog7.notePassthrough(bundleID: "com.apple.Terminal", active: true, now: 10.0)
        ts7.cur = abcID
        tog7.inputSourceChangedAway(now: 10.05, isChineseAppSwitching: false)
        tog7.noteClientActivated()
        ts7.cur = abcID
        tc7.tick()
        expect(ts7.calls.isEmpty && !tog7.isActiveOrPending,
               "CapsToggler: noteClientActivated() during 50ms .scheduled window cancels stale toggle")
      }

      // 11g. Real SquirrelApplicationDelegate + SquirrelInputController + Mock Client end-to-end integration
      final class ChromeMockClient: NSObject, IMKTextInput {
        let bundleID: String
        var validAttrs: [Any]? = ["NSDictationHiliteMarkedText"]
        var caretCocoa = NSRect(x: 410, y: 1329, width: 1, height: 17)
        var validAttrsQueries = 0
        var caretQueries = 0
        var insertedTexts: [String] = []
        init(bundleID: String) { self.bundleID = bundleID }
        func insertText(_ string: Any!, replacementRange: NSRange) {
          if let s = string as? String { insertedTexts.append(s) }
          else if let a = string as? NSAttributedString { insertedTexts.append(a.string) }
        }
        func setMarkedText(_ string: Any!, selectionRange: NSRange, replacementRange: NSRange) {}
        func selectedRange() -> NSRange { NSRange(location: 0, length: 0) }
        func markedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
        func attributedSubstring(from range: NSRange) -> NSAttributedString! { nil }
        func length() -> Int { 0 }
        func characterIndex(for point: NSPoint, tracking mappingMode: IMKLocationToOffsetMappingMode, inMarkedRange: UnsafeMutablePointer<ObjCBool>!) -> Int { 0 }
        func attributes(forCharacterIndex index: Int, lineHeightRectangle lineRect: UnsafeMutablePointer<NSRect>!) -> [AnyHashable: Any]! {
          caretQueries += 1
          lineRect?.pointee = caretCocoa
          return [:]
        }
        func validAttributesForMarkedText() -> [Any]! {
          validAttrsQueries += 1
          return validAttrs
        }
        func overrideKeyboard(withKeyboardNamed keyboardUniqueName: String!) {}
        func selectMode(_ modeIdentifier: String!) {}
        func supportsUnicode() -> Bool { true }
        func bundleIdentifier() -> String! { bundleID }
        func windowLevel() -> CGWindowLevel { 0 }
        func supportsProperty(_ property: TSMDocumentPropertyTag) -> Bool { false }
        func uniqueClientIdentifierString() -> String! { bundleID }
        func string(from range: NSRange, actualRange: NSRangePointer!) -> String! { "" }
        func firstRect(forCharacterRange aRange: NSRange, actualRange: NSRangePointer!) -> NSRect { .zero }
      }

      let savedToggler = delegate.capsToggler
      let mockSel = FakeSelector()
      let mockClk = FakeClock()
      let mockToggler = CapsToggler(selector: mockSel, schedule: mockClk.add, now: { mockClk.now }, log: { _ in })
      mockToggler.enabled = true
      delegate.capsToggler = mockToggler
      delegate.launcherApps = ["com.apple.Spotlight"]
      delegate.asciiPassthroughPolicy = AsciiPassthroughPolicy()
      delegate.asciiPassthroughPolicy.config = AsciiPassthroughConfig(
        enabled: true, apps: ["com.apple.Spotlight", "com.apple.Terminal"]
      )
      delegate.asciiPassthroughPolicy.noteInputSource(isSquirrel: true, userInitiated: false, now: 0)
      delegate.addressBarPolicy = AddressBarPolicy()
      delegate.addressBarPolicy.enabled = true
      delegate.addressBarPolicy.apps = ["com.google.Chrome"]

      let e2eCtrl = SquirrelInputController(server: nil, delegate: nil, client: nil)!
      let chromeWin = WindowSnapshot(bounds: CGRect(x: 100, y: 80, width: 1100, height: 740))
      let chromeFindWin = WindowSnapshot(bounds: CGRect(x: 553, y: 112, width: 403, height: 84))
      var mockWindows = [chromeWin]
      var mockWindowQueries = 0
      var mockFrontApp: (bundleID: String?, pid: pid_t) = ("com.google.Chrome", 4242)
      e2eCtrl.addressBarProbeDelay = 0.015
      e2eCtrl.frontmostAppProvider = { mockFrontApp }
      e2eCtrl.windowListProvider = { _ in
        mockWindowQueries += 1
        return mockWindows
      }
      e2eCtrl.screenGeometryProvider = { (1440, [CGRect(x: 0, y: 0, width: 2560, height: 1440)]) }

      // (1) Chrome Address Bar: first key returns false (English), <= 2 probes, 0 probes on subsequent keys
      let addrClient = ChromeMockClient(bundleID: "com.google.Chrome")
      e2eCtrl.activateServer(addrClient)
      RunLoop.main.run(until: Date().addingTimeInterval(0.03)) // 15ms async probe runs (probe #1)
      let hAddrG = e2eCtrl.handle(makeKeyDown("g", keyCode: kVK_ANSI_G), client: addrClient) // probe #2 (first key)
      let hAddrI = e2eCtrl.handle(makeKeyDown("i", keyCode: kVK_ANSI_I), client: addrClient) // 0 probes
      let hAddrT = e2eCtrl.handle(makeKeyDown("t", keyCode: kVK_ANSI_T), client: addrClient) // 0 probes
      expect(!hAddrG && !hAddrI && !hAddrT && e2eCtrl.addressBarProbeCount == 2 && addrClient.validAttrsQueries == 2,
             "E2E[Chrome AddressBar]: passes through English with <= 2 probes and 0 IPC on subsequent keys (\(e2eCtrl.addressBarProbeCount))")

      // (2) Full single-Caps-Lock chain in Chrome Address Bar: ABC -> CapsToggler -> Squirrel -> Chinese!
      mockSel.cur = abcID
      delegate.handleInputSourceChanged(isSquirrel: false, now: CACurrentMediaTime())
      expect(mockToggler.isActiveOrPending, "E2E[Chrome AddressBar]: CapsToggler arms on single Caps Lock")
      mockClk.tick() // 50ms selectDelay -> selects Squirrel
      expect(mockSel.calls == [hansID], "E2E[Chrome AddressBar]: CapsToggler selects Squirrel")
      delegate.handleInputSourceChanged(isSquirrel: true, now: CACurrentMediaTime())
      e2eCtrl.activateServer(addrClient)
      let hAddrZh = e2eCtrl.handle(makeKeyDown("n", keyCode: kVK_ANSI_N), client: addrClient)
      expect(hAddrZh && !mockToggler.isActiveOrPending,
             "E2E[Chrome AddressBar]: single Caps Lock switches address bar to Chinese (handled=true)")
      _ = e2eCtrl.handle(makeKeyDown("\u{1b}", keyCode: kVK_Escape), client: addrClient)
      e2eCtrl.deactivateServer(addrClient)

      // Advance past the 0.3s manual-switch window before subsequent independent scenarios
      let tSettled = CACurrentMediaTime()
      delegate.handleInputSourceChanged(isSquirrel: false, now: tSettled - 2.0)
      delegate.handleInputSourceChanged(isSquirrel: true, now: tSettled - 1.0)

      // (3) Chrome Webpage: first key returns true (Chinese), 0 window-list IPC (stopped at NSMarkedClauseSegment)
      mockWindowQueries = 0
      let webClient = ChromeMockClient(bundleID: "com.google.Chrome")
      webClient.validAttrs = ["NSFont", "NSMarkedClauseSegmentAttributeName"]
      e2eCtrl.activateServer(webClient)
      let hWebN = e2eCtrl.handle(makeKeyDown("n", keyCode: kVK_ANSI_N), client: webClient)
      RunLoop.main.run(until: Date().addingTimeInterval(0.03)) // async probe skipped because first key already probed!
      expect(hWebN && e2eCtrl.addressBarProbeCount == 1 && mockWindowQueries == 0,
             "E2E[Chrome Webpage]: first key handled as Chinese, skips window-list IPC and skips redundant async probe")
      _ = e2eCtrl.handle(makeKeyDown("\u{1b}", keyCode: kVK_Escape), client: webClient)
      e2eCtrl.deactivateServer(webClient)

      // (3b) Frontmost app mismatch fails safe to Chinese (not passthrough)
      mockFrontApp = ("com.apple.Notes", 9999)
      let mismatchClient = ChromeMockClient(bundleID: "com.google.Chrome")
      e2eCtrl.activateServer(mismatchClient)
      let hMismatch = e2eCtrl.handle(makeKeyDown("n", keyCode: kVK_ANSI_N), client: mismatchClient)
      expect(hMismatch, "E2E[Chrome Mismatch]: frontmost app mismatch fails safe to Chinese")
      _ = e2eCtrl.handle(makeKeyDown("\u{1b}", keyCode: kVK_Escape), client: mismatchClient)
      e2eCtrl.deactivateServer(mismatchClient)
      mockFrontApp = ("com.google.Chrome", 4242)

      // (4) Cmd+F directly from Address Bar (same BridgedContentView, no activateServer) -> Find bar gets Chinese, Cmd+L returns English!
      let sharedUIClient = ChromeMockClient(bundleID: "com.google.Chrome")
      e2eCtrl.activateServer(sharedUIClient)
      let hBeforeCmdF = e2eCtrl.handle(makeKeyDown("g", keyCode: kVK_ANSI_G), client: sharedUIClient)
      let hCmdF = e2eCtrl.handle(makeKeyDown("f", keyCode: kVK_ANSI_F, modifiers: .command), client: sharedUIClient)
      // Chrome opens Find bar without firing activateServer
      mockWindows = [chromeFindWin, chromeWin]
      sharedUIClient.caretCocoa = NSRect(x: 585, y: 1287, width: 1, height: 15)
      let hInFindBar = e2eCtrl.handle(makeKeyDown("n", keyCode: kVK_ANSI_N), client: sharedUIClient)
      _ = e2eCtrl.handle(makeKeyDown("\u{1b}", keyCode: kVK_Escape), client: sharedUIClient)
      let hCmdL = e2eCtrl.handle(makeKeyDown("l", keyCode: kVK_ANSI_L, modifiers: .command), client: sharedUIClient)
      mockWindows = [chromeWin]
      sharedUIClient.caretCocoa = NSRect(x: 410, y: 1329, width: 1, height: 17)
      let hBackAddr = e2eCtrl.handle(makeKeyDown("g", keyCode: kVK_ANSI_G), client: sharedUIClient)
      expect(!hBeforeCmdF && !hCmdF && hInFindBar && !hCmdL && !hBackAddr,
             "E2E[Chrome Cmd+F/Cmd+L]: Find bar from address bar gets Chinese and Cmd+L returns English without activateServer")
      e2eCtrl.deactivateServer(sharedUIClient)

      // (4b) Menu-eaten Cmd+F / Cmd+L (performKeyEquivalent eats keyDown; IMK only sees Command flagsChanged!)
      let menuShortcutClient = ChromeMockClient(bundleID: "com.google.Chrome")
      e2eCtrl.activateServer(menuShortcutClient)
      let hMenuBefore = e2eCtrl.handle(makeKeyDown("g", keyCode: kVK_ANSI_G), client: menuShortcutClient)
      let cmdDownEv = NSEvent.keyEvent(
        with: .flagsChanged, location: .zero, modifierFlags: .command, timestamp: 0,
        windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
        isARepeat: false, keyCode: UInt16(kVK_Command)
      )!
      let cmdUpEv = NSEvent.keyEvent(
        with: .flagsChanged, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
        isARepeat: false, keyCode: UInt16(kVK_Command)
      )!
      _ = e2eCtrl.handle(cmdDownEv, client: menuShortcutClient)
      _ = e2eCtrl.handle(cmdUpEv, client: menuShortcutClient)
      // Chrome menu ate Cmd+F and opened Find bar without activateServer or keyDown
      mockWindows = [chromeFindWin, chromeWin]
      menuShortcutClient.caretCocoa = NSRect(x: 585, y: 1287, width: 1, height: 15)
      let hMenuFind = e2eCtrl.handle(makeKeyDown("n", keyCode: kVK_ANSI_N), client: menuShortcutClient)
      _ = e2eCtrl.handle(makeKeyDown("\u{1b}", keyCode: kVK_Escape), client: menuShortcutClient)
      _ = e2eCtrl.handle(cmdDownEv, client: menuShortcutClient)
      _ = e2eCtrl.handle(cmdUpEv, client: menuShortcutClient)
      // Chrome menu ate Cmd+L and returned to Address Bar
      mockWindows = [chromeWin]
      menuShortcutClient.caretCocoa = NSRect(x: 410, y: 1329, width: 1, height: 17)
      let hMenuBack = e2eCtrl.handle(makeKeyDown("g", keyCode: kVK_ANSI_G), client: menuShortcutClient)
      expect(!hMenuBefore && hMenuFind && !hMenuBack,
             "E2E[Chrome Menu-Eaten Cmd+F/Cmd+L]: Command flagsChanged re-arms probing so Find bar gets Chinese and Cmd+L returns English")
      e2eCtrl.deactivateServer(menuShortcutClient)

      // (4c) Tapping Command mid-composition in Chrome webpage does NOT trigger synchronous re-probe
      let midCompClient = ChromeMockClient(bundleID: "com.google.Chrome")
      midCompClient.validAttrs = ["NSFont", "NSMarkedClauseSegmentAttributeName"]
      e2eCtrl.activateServer(midCompClient)
      _ = e2eCtrl.handle(makeKeyDown("n", keyCode: kVK_ANSI_N), client: midCompClient) // probe #1, preedit="n"
      let probesBeforeCmd = e2eCtrl.addressBarProbeCount
      _ = e2eCtrl.handle(cmdDownEv, client: midCompClient)
      _ = e2eCtrl.handle(cmdUpEv, client: midCompClient)
      _ = e2eCtrl.handle(makeKeyDown("i", keyCode: kVK_ANSI_I), client: midCompClient) // preedit="ni"
      expect(e2eCtrl.addressBarProbeCount == probesBeforeCmd,
             "E2E[Chrome Mid-Composition Cmd]: tapping Command during active preedit skips re-probe")
      _ = e2eCtrl.handle(makeKeyDown("\u{1b}", keyCode: kVK_Escape), client: midCompClient)
      e2eCtrl.deactivateServer(midCompClient)

      // (5) First key with non-focus Command shortcut (Cmd+C) probes AND passes through
      let cmdCClient = ChromeMockClient(bundleID: "com.google.Chrome")
      e2eCtrl.activateServer(cmdCClient)
      let hCmdC = e2eCtrl.handle(makeKeyDown("c", keyCode: kVK_ANSI_C, modifiers: .command), client: cmdCClient)
      expect(!hCmdC && e2eCtrl.addressBarProbeCount == 1,
             "E2E[Chrome Cmd+C]: first-key Command shortcut probes once and passes through")
      e2eCtrl.deactivateServer(cmdCClient)

      // (6) Non-listed app (Notes) performs 0 address-bar probes; stale Chrome async probe cannot overwrite Notes activation!
      let staleAddrClient = ChromeMockClient(bundleID: "com.google.Chrome")
      let notesNoProbe = ChromeMockClient(bundleID: "com.apple.Notes")
      e2eCtrl.activateServer(staleAddrClient) // schedules 15ms async probe for Chrome
      e2eCtrl.activateServer(notesNoProbe)    // immediately switches to Notes before 15ms fires
      RunLoop.main.run(until: Date().addingTimeInterval(0.03))
      let hNotesN = e2eCtrl.handle(makeKeyDown("n", keyCode: kVK_ANSI_N), client: notesNoProbe)
      expect(hNotesN && notesNoProbe.validAttrsQueries == 0 && e2eCtrl.addressBarProbeCount == 0,
             "E2E[Stale Probe / Non-listed App]: stale Chrome async probe ignored; Notes runs 0 probes")
      _ = e2eCtrl.handle(makeKeyDown("\u{1b}", keyCode: kVK_Escape), client: notesNoProbe)
      e2eCtrl.deactivateServer(notesNoProbe)

      // (7) Full single-Caps-Lock chain in Spotlight and Terminal on real delegate + controller
      for passthroughApp in ["com.apple.Spotlight", "com.apple.Terminal"] {
        mockSel.calls.removeAll()
        mockSel.cur = hansID
        let tLoop = CACurrentMediaTime()
        delegate.handleInputSourceChanged(isSquirrel: false, now: tLoop - 2.0)
        delegate.handleInputSourceChanged(isSquirrel: true, now: tLoop - 1.0)
        let ptClient = ChromeMockClient(bundleID: passthroughApp)
        e2eCtrl.activateServer(ptClient)
        let hEn = e2eCtrl.handle(makeKeyDown("a", keyCode: kVK_ANSI_A), client: ptClient)
        mockSel.cur = abcID
        delegate.handleInputSourceChanged(isSquirrel: false, now: CACurrentMediaTime())
        mockClk.tick() // 50ms -> Squirrel
        delegate.handleInputSourceChanged(isSquirrel: true, now: CACurrentMediaTime())
        e2eCtrl.activateServer(ptClient)
        let hZh = e2eCtrl.handle(makeKeyDown("n", keyCode: kVK_ANSI_N), client: ptClient)
        _ = e2eCtrl.handle(makeKeyDown("\u{1b}", keyCode: kVK_Escape), client: ptClient)
        e2eCtrl.deactivateServer(ptClient)
        expect(!hEn && mockSel.calls == [hansID] && hZh,
               "E2E[\(passthroughApp)]: passthrough English -> single Caps Lock -> Chinese works end-to-end")
      }

      // (8) loadSettings() resets addressBarPolicy and cancels capsToggler
      delegate.loadSettings()
      expect(!delegate.addressBarPolicy.enabled && delegate.addressBarPolicy.apps.isEmpty &&
             !delegate.capsToggler.enabled && !delegate.capsToggler.isActiveOrPending,
             "Delegate: loadSettings() resets addressBarPolicy and capsToggler when absent from base config")
      delegate.capsToggler = savedToggler
    }

    delegate.loadSettings()
  }

  print("SWIFT_UNIT_SUMMARY passed=\(passed) failed=\(failed)")
  exit(failed == 0 ? 0 : 1)
}

@main
struct SquirrelTestRunner {
  static func main() {
    runAllTests()
  }
}
SWIFT

  local sdk_path
  sdk_path="$(xcrun --show-sdk-path)"
  local swift_sources=()
  while IFS= read -r f; do
    [[ "$(basename "$f")" == "Main.swift" ]] && continue
    swift_sources+=("$f")
  done < <(find "$REPO_ROOT/sources" -maxdepth 1 -name '*.swift' | sort)

  if ! swiftc \
    -swift-version 5 \
    -enable-bare-slash-regex \
    -module-name SquirrelTest \
    -target arm64-apple-macosx15.0 \
    -sdk "$sdk_path" \
    -import-objc-header "$REPO_ROOT/sources/Squirrel-Bridging-Header.h" \
    -I "$REPO_ROOT/librime/src" \
    -I "$REPO_ROOT/librime/include" \
    -F "$REPO_ROOT/Frameworks" \
    -L "$INSTALL_APP/Contents/Frameworks" \
    -lrime.1 \
    -framework Cocoa \
    -framework InputMethodKit \
    -framework Carbon \
    -framework QuartzCore \
    -framework UserNotifications \
    -framework Sparkle \
    -Xlinker -rpath -Xlinker "$INSTALL_APP/Contents/Frameworks" \
    -o "$swift_test_bin" \
    "${swift_sources[@]}" \
    "$swift_test_src"; then
    fail "Failed to compile Swift unit test runner"
    return
  fi

  if TEST_RIME_USER_DIR="$test_rime_dir" \
     TEST_INSTALL_APP="$INSTALL_APP" \
     TEST_RIME_LOG_DIR="$test_log_dir" \
     "$swift_test_bin"; then
    pass "Swift Core + UI unit test suite passed"
  else
    fail "Swift Core + UI unit test suite reported failures"
  fi
}

# ---------------------------------------------------------------------------
# Section 3: Rime Typing, Octagram, Domain Terms & Latency/RSS Benchmark
# ---------------------------------------------------------------------------
run_rime_typing_and_bench() {
  section "3. Rime Typing, Octagram Grammar, Domain Terms & Latency/RSS Benchmark"

  # Build an isolated read-only-linked user_data_dir so live *.userdb (rime_ice.userdb, melt_eng.userdb) are never locked or polluted.
  local iso_user="$TMP_WORK/rime_user"
  local bench_log="$TMP_WORK/rime_bench_log"
  mkdir -p "$iso_user" "$bench_log"

  local entry base
  for entry in "$RIME_USER_DIR"/*; do
    [[ -e "$entry" ]] || continue
    base="$(basename "$entry")"
    case "$base" in
      *.userdb|*.userdb.*|user.yaml|installation.yaml|sync|.DS_Store) continue ;;
      *) ln -s "$entry" "$iso_user/$base" ;;
    esac
  done
  cat > "$iso_user/user.yaml" <<'YAML'
var:
  previously_selected_schema: rime_ice
YAML

  local c_src="$TMP_WORK/rime_suite.c"
  local c_bin="$TMP_WORK/rime_suite"

  cat > "$c_src" <<'CEOF'
#include <mach/mach.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>

#include <rime_api.h>
#include <rime/key_table.h>

static RimeApi *api = NULL;
static int g_pass = 0;
static int g_fail = 0;

static double now_us(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC_RAW, &ts);
  return (double)ts.tv_sec * 1e6 + (double)ts.tv_nsec / 1e3;
}

static int cmp_double(const void *a, const void *b) {
  double da = *(const double *)a;
  double db = *(const double *)b;
  return (da > db) - (da < db);
}

static void reset_session(RimeSessionId sid) {
  api->clear_composition(sid);
  api->set_option(sid, "ascii_mode", False);
  api->set_option(sid, "ascii_punct", False);
  api->set_option(sid, "traditionalization", False);
  api->set_option(sid, "full_shape", False);
}

static void consume_commit(RimeSessionId sid, char *out, size_t cap) {
  RIME_STRUCT(RimeCommit, commit);
  if (api->get_commit(sid, &commit)) {
    if (commit.text) {
      size_t cur = strlen(out);
      size_t add = strlen(commit.text);
      if (cur + add < cap) memcpy(out + cur, commit.text, add + 1);
    }
    api->free_commit(&commit);
  }
}

static void type_ascii_string(RimeSessionId sid, const char *seq, int mask, char *committed, size_t cap) {
  committed[0] = '\0';
  for (const unsigned char *p = (const unsigned char *)seq; *p; ++p) {
    int ch = *p;
    Bool handled = api->process_key(sid, ch, mask);
    consume_commit(sid, committed, cap);
    if (!handled && ch >= 0x20 && ch <= 0x7e) {
      size_t cur = strlen(committed);
      if (cur + 1 < cap) {
        committed[cur] = (char)ch;
        committed[cur + 1] = '\0';
      }
    }
  }
}

static void type_and_space(RimeSessionId sid, const char *seq, char *committed, size_t cap) {
  committed[0] = '\0';
  for (const unsigned char *p = (const unsigned char *)seq; *p; ++p) {
    int ch = *p;
    Bool handled = api->process_key(sid, ch, 0);
    consume_commit(sid, committed, cap);
    if (!handled && ch >= 0x20 && ch <= 0x7e) {
      size_t cur = strlen(committed);
      if (cur + 1 < cap) {
        committed[cur] = (char)ch;
        committed[cur + 1] = '\0';
      }
    }
  }
  if (api->process_key(sid, XK_space, 0)) {
    consume_commit(sid, committed, cap);
  }
}

static void get_top1_and_preedit(RimeSessionId sid, const char *seq, char *top1, size_t top1_cap,
                                 char *preedit, size_t pre_cap, char candidates[][128], int *cand_count, int max_cands) {
  reset_session(sid);
  top1[0] = '\0';
  preedit[0] = '\0';
  *cand_count = 0;
  for (const unsigned char *p = (const unsigned char *)seq; *p; ++p) {
    api->process_key(sid, *p, 0);
  }
  RIME_STRUCT(RimeContext, ctx);
  if (api->get_context(sid, &ctx)) {
    if (ctx.composition.preedit) {
      strncpy(preedit, ctx.composition.preedit, pre_cap - 1);
      preedit[pre_cap - 1] = '\0';
    }
    if (ctx.menu.num_candidates > 0 && ctx.menu.candidates) {
      strncpy(top1, ctx.menu.candidates[0].text, top1_cap - 1);
      top1[top1_cap - 1] = '\0';
      int n = ctx.menu.num_candidates < max_cands ? ctx.menu.num_candidates : max_cands;
      for (int i = 0; i < n; ++i) {
        strncpy(candidates[i], ctx.menu.candidates[i].text, 127);
        candidates[i][127] = '\0';
      }
      *cand_count = n;
    }
    api->free_context(&ctx);
  }
  api->clear_composition(sid);
}

static void check_top1(RimeSessionId sid, const char *input, const char *expected, const char *label) {
  char top1[256], pre[256], cands[10][128];
  int n = 0;
  get_top1_and_preedit(sid, input, top1, sizeof(top1), pre, sizeof(pre), cands, &n, 10);
  if (strcmp(top1, expected) == 0) {
    g_pass++;
  } else {
    g_fail++;
    fprintf(stderr, "  [FAIL] %s: input='%s' expected='%s' got='%s'\n", label, input, expected, top1);
  }
}

static void check_in_topN(RimeSessionId sid, const char *input, const char *expected, int max_rank, const char *label) {
  char top1[256], pre[256], cands[10][128];
  int n = 0;
  get_top1_and_preedit(sid, input, top1, sizeof(top1), pre, sizeof(pre), cands, &n, max_rank < 10 ? max_rank : 10);
  bool found = false;
  for (int i = 0; i < n; ++i) {
    if (strcmp(cands[i], expected) == 0) {
      found = true;
      break;
    }
  }
  if (found) {
    g_pass++;
  } else {
    g_fail++;
    fprintf(stderr, "  [FAIL] %s: input='%s' expected '%s' in top %d, got top1='%s'\n", label, input, expected, max_rank, top1);
  }
}

static void check_rank(RimeSessionId sid, const char *input, int rank_1based, const char *expected, const char *label) {
  char top1[256], pre[256], cands[10][128];
  int n = 0;
  get_top1_and_preedit(sid, input, top1, sizeof(top1), pre, sizeof(pre), cands, &n, 10);
  if (rank_1based >= 1 && rank_1based <= n && strcmp(cands[rank_1based - 1], expected) == 0) {
    g_pass++;
  } else {
    g_fail++;
    const char *got = (rank_1based >= 1 && rank_1based <= n) ? cands[rank_1based - 1] : "(out-of-range)";
    fprintf(stderr, "  [FAIL] %s: input='%s' rank #%d expected='%s' got='%s'\n", label, input, rank_1based, expected, got);
  }
}

static void check_not_in_topN(RimeSessionId sid, const char *input, const char *unexpected, int max_rank, const char *label) {
  char top1[256], pre[256], cands[10][128];
  int n = 0;
  get_top1_and_preedit(sid, input, top1, sizeof(top1), pre, sizeof(pre), cands, &n, max_rank < 10 ? max_rank : 10);
  bool found = false;
  for (int i = 0; i < n; ++i) {
    if (strcmp(cands[i], unexpected) == 0) {
      found = true;
      break;
    }
  }
  if (!found) {
    g_pass++;
  } else {
    g_fail++;
    fprintf(stderr, "  [FAIL] %s: input='%s' did not expect '%s' in top %d\n", label, input, unexpected, max_rank);
  }
}

typedef struct {
  char text[128];
  char code[64];
  int weight;
} PersonalPhraseRow;

static int cmp_personal_row(const void *a, const void *b) {
  const PersonalPhraseRow *pa = (const PersonalPhraseRow *)a;
  const PersonalPhraseRow *pb = (const PersonalPhraseRow *)b;
  if (pa->weight != pb->weight) return (pb->weight > pa->weight) ? 1 : -1;
  return strcmp(pa->text, pb->text);
}

static int collect_all_pages(RimeSessionId sid, const char *code, char out[][128], int max_out) {
  reset_session(sid);
  for (const unsigned char *p = (const unsigned char *)code; *p; ++p) {
    api->process_key(sid, *p, 0);
  }
  int total = 0;
  for (int page = 0; page < 10; ++page) {
    RIME_STRUCT(RimeContext, ctx);
    if (!api->get_context(sid, &ctx)) break;
    int n = ctx.menu.num_candidates;
    for (int i = 0; i < n && total < max_out; ++i) {
      strncpy(out[total], ctx.menu.candidates[i].text, 127);
      out[total][127] = '\0';
      total++;
    }
    Bool last = ctx.menu.is_last_page;
    api->free_context(&ctx);
    if (last || n == 0) break;
    if (!api->process_key(sid, '=', 0)) break;
  }
  api->clear_composition(sid);
  return total;
}

static void run_personal_phrases_tests(RimeSessionId sid, const char *user_dir) {
  int pp_start = g_pass + g_fail;
  int pp_fail0 = g_fail;

  char path[1024];
  snprintf(path, sizeof(path), "%s/personal_phrases.txt", user_dir);
  FILE *fp = fopen(path, "r");
  if (!fp) {
    g_fail++;
    fprintf(stderr, "  [FAIL] personal_phrases: missing %s\n", path);
    return;
  }

  PersonalPhraseRow rows[128];
  int nrows = 0;
  char codes[32][64];
  int ncodes = 0;
  bool cap_overflow = false;
  char line[512];
  while (fgets(line, sizeof(line), fp)) {
    size_t len = strlen(line);
    while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r' || line[len - 1] == ' ' || line[len - 1] == '\t')) {
      line[--len] = '\0';
    }
    if (len == 0 || line[0] == '#') continue;
    char *t1 = strchr(line, '\t');
    if (!t1) continue;
    *t1 = '\0';
    char *code_str = t1 + 1;
    char *t2 = strchr(code_str, '\t');
    int weight = 0;
    if (t2) {
      *t2 = '\0';
      weight = atoi(t2 + 1);
    }
    while (*code_str == ' ' || *code_str == '\t') code_str++;
    size_t clen = strlen(code_str);
    while (clen > 0 && (code_str[clen - 1] == ' ' || code_str[clen - 1] == '\t')) code_str[--clen] = '\0';
    if (line[0] == '\0' || code_str[0] == '\0') continue;
    if (nrows >= 128) { cap_overflow = true; break; }
    strncpy(rows[nrows].text, line, sizeof(rows[nrows].text) - 1);
    rows[nrows].text[sizeof(rows[nrows].text) - 1] = '\0';
    strncpy(rows[nrows].code, code_str, sizeof(rows[nrows].code) - 1);
    rows[nrows].code[sizeof(rows[nrows].code) - 1] = '\0';
    rows[nrows].weight = weight;
    nrows++;

    bool seen = false;
    for (int c = 0; c < ncodes; ++c) {
      if (strcmp(codes[c], code_str) == 0) { seen = true; break; }
    }
    if (!seen) {
      if (ncodes >= 32) { cap_overflow = true; break; }
      strncpy(codes[ncodes], code_str, 63);
      codes[ncodes][63] = '\0';
      ncodes++;
    }
  }
  fclose(fp);
  if (cap_overflow) {
    g_fail++;
    fprintf(stderr, "  [FAIL] personal_phrases: exceeded test harness capacity (128 rows / 32 codes)\n");
    return;
  }

  bool has_vv = false;
  char vv_top1[128] = {0};
  for (int c = 0; c < ncodes; ++c) {
    PersonalPhraseRow group[64];
    int ng = 0;
    bool group_overflow = false;
    for (int i = 0; i < nrows; ++i) {
      if (strcmp(rows[i].code, codes[c]) == 0) {
        if (ng >= 64) { group_overflow = true; break; }
        group[ng++] = rows[i];
      }
    }
    if (group_overflow) {
      g_fail++;
      fprintf(stderr, "  [FAIL] personal/%s: exceeded per-code group capacity (64)\n", codes[c]);
      continue;
    }
    qsort(group, (size_t)ng, sizeof(PersonalPhraseRow), cmp_personal_row);
    if (strcmp(codes[c], "vv") == 0 && ng > 0) {
      has_vv = true;
      strncpy(vv_top1, group[0].text, sizeof(vv_top1) - 1);
    }

    char got[64][128];
    int ngot = collect_all_pages(sid, codes[c], got, 64);
    bool exact_vv_prefix = (strncmp(codes[c], "vv", 2) == 0);
    if (exact_vv_prefix) {
      if (ngot == ng) {
        g_pass++;
      } else {
        g_fail++;
        fprintf(stderr, "  [FAIL] personal/%s count: expected=%d got=%d\n", codes[c], ng, ngot);
      }
    }
    for (int i = 0; i < ng; ++i) {
      if (i < ngot && strcmp(got[i], group[i].text) == 0) {
        g_pass++;
      } else {
        g_fail++;
        fprintf(stderr, "  [FAIL] personal/%s rank #%d mismatch (got_count=%d)\n", codes[c], i + 1, ngot);
      }
    }

    // Spacebar commits top-1 entry cleanly
    reset_session(sid);
    char committed[256];
    type_and_space(sid, codes[c], committed, sizeof(committed));
    if (strcmp(committed, group[0].text) == 0) {
      g_pass++;
    } else {
      g_fail++;
      fprintf(stderr, "  [FAIL] personal/%s space-commit mismatch\n", codes[c]);
    }

    // For multi-entry 'vv', also verify numeric select ('2' -> rank #2) and Page-2 select ('=' + '1' -> rank #6)
    if (strcmp(codes[c], "vv") == 0 && ng >= 2) {
      reset_session(sid);
      char sel2[256] = {0};
      type_ascii_string(sid, "vv2", 0, sel2, sizeof(sel2));
      if (strcmp(sel2, group[1].text) == 0) {
        g_pass++;
      } else {
        g_fail++;
        fprintf(stderr, "  [FAIL] personal/vv select #2 mismatch\n");
      }
      api->clear_composition(sid);
    }
    if (strcmp(codes[c], "vv") == 0 && ng >= 6) {
      reset_session(sid);
      char sel6[256] = {0};
      type_ascii_string(sid, "vv=1", 0, sel6, sizeof(sel6));
      if (strcmp(sel6, group[5].text) == 0) {
        g_pass++;
      } else {
        g_fail++;
        fprintf(stderr, "  [FAIL] personal/vv page-2 select #1 (rank #6) mismatch\n");
      }
      api->clear_composition(sid);
    }
  }

  if (has_vv) {
    g_pass++;
    // Verify enable_completion: false (single 'v' must not surface vv entries) and no-hijack on yx/gm
    check_not_in_topN(sid, "v", vv_top1, 5, "personal/no-completion-v");
    check_not_in_topN(sid, "yx", vv_top1, 5, "personal/no-hijack-yx");
    check_not_in_topN(sid, "gm", vv_top1, 5, "personal/no-hijack-gm");
  } else {
    g_fail++;
    fprintf(stderr, "  [FAIL] personal_phrases: expected at least one 'vv' entry\n");
  }

  // Everyday English/Chinese/acronym words stay completely unaffected
  check_top1(sid, "vpn", "VPN", "personal/no-hijack-vpn");
  check_top1(sid, "vp", "VP", "personal/no-hijack-vp");
  check_top1(sid, "vllm", "vLLM", "personal/no-hijack-vllm");
  check_top1(sid, "email", "email", "personal/no-hijack-email");
  check_top1(sid, "gmail", "购买了", "personal/no-hijack-gmail-zh");
  check_in_topN(sid, "gmail", "Gmail", 5, "personal/no-hijack-gmail-en");
  check_top1(sid, "youxiang", "邮箱", "personal/no-hijack-youxiang");

  printf("  [INFO] Personal phrases suite: %d/%d passed\n",
         (g_pass + g_fail - pp_start) - (g_fail - pp_fail0), (g_pass + g_fail - pp_start));
}

static void check_commit_top1(RimeSessionId sid, const char *seq, const char *expected, const char *label) {
  reset_session(sid);
  char out[256] = {0};
  type_and_space(sid, seq, out, sizeof(out));
  if (strcmp(out, expected) == 0) {
    g_pass++;
  } else {
    g_fail++;
    fprintf(stderr, "  [FAIL] %s: seq='%s' expected commit='%s' got='%s'\n", label, seq, expected, out);
  }
  api->clear_composition(sid);
}

static void check_preedit(RimeSessionId sid, const char *input, const char *expected, const char *label) {
  char top1[256], pre[256], cands[10][128];
  int n = 0;
  get_top1_and_preedit(sid, input, top1, sizeof(top1), pre, sizeof(pre), cands, &n, 5);
  if (strcmp(pre, expected) == 0) {
    g_pass++;
  } else {
    g_fail++;
    fprintf(stderr, "  [FAIL] %s: input='%s' expected preedit='%s' got='%s'\n", label, input, expected, pre);
  }
}

static void check_commit(RimeSessionId sid, const char *seq, const char *expected, const char *label) {
  reset_session(sid);
  char out[512];
  type_ascii_string(sid, seq, 0, out, sizeof(out));
  // Flush any remaining recognizer/composition with Return if still composing
  RIME_STRUCT(RimeContext, ctx);
  bool composing = false;
  if (api->get_context(sid, &ctx)) {
    composing = ctx.composition.length > 0;
    api->free_context(&ctx);
  }
  if (composing) {
    api->process_key(sid, XK_Return, 0);
    consume_commit(sid, out, sizeof(out));
  }
  if (strcmp(out, expected) == 0) {
    g_pass++;
  } else {
    g_fail++;
    fprintf(stderr, "  [FAIL] %s: seq='%s' expected='%s' got='%s'\n", label, seq, expected, out);
  }
  api->clear_composition(sid);
}

static void run_bench_group(RimeSessionId sid, const char *name, const char **inputs, int count, int repeats) {
  size_t cap = 4096;
  double *samples = malloc(cap * sizeof(double));
  size_t n = 0;
  double sum = 0.0, max_v = 0.0;

  for (int r = 0; r < repeats; ++r) {
    for (int i = 0; i < count; ++i) {
      reset_session(sid);
      for (const unsigned char *p = (const unsigned char *)inputs[i]; *p; ++p) {
        double t0 = now_us();
        api->process_key(sid, *p, 0);
        double dt = now_us() - t0;
        if (n == cap) {
          cap *= 2;
          samples = realloc(samples, cap * sizeof(double));
        }
        samples[n++] = dt;
        sum += dt;
        if (dt > max_v) max_v = dt;
      }
      api->clear_composition(sid);
    }
  }
  qsort(samples, n, sizeof(double), cmp_double);
  double p50 = samples[n / 2];
  double p95 = samples[(size_t)((double)(n - 1) * 0.95)];
  double avg = sum / (double)n;
  printf("  [BENCH] %-18s (%4zu keys): avg %7.1f us | p50 %7.1f us | p95 %7.1f us | max %7.1f us\n",
         name, n, avg, p50, p95, max_v);
  free(samples);
}

int main(int argc, char **argv) {
  if (argc != 4) {
    fprintf(stderr, "Usage: %s <shared_dir> <user_dir> <log_dir>\n", argv[0]);
    return 2;
  }
  const char *shared_dir = argv[1];
  const char *user_dir = argv[2];
  const char *log_dir = argv[3];

  api = rime_get_api();
  RIME_STRUCT(RimeTraits, traits);
  traits.shared_data_dir = shared_dir;
  traits.user_data_dir = user_dir;
  traits.log_dir = log_dir;
  traits.distribution_code_name = "SquirrelBench";
  traits.distribution_name = "SquirrelBench";
  traits.distribution_version = "1.1.2";
  traits.app_name = "rime.bench";

  api->setup(&traits);

  // Cold initialize timing
  double t_cold0 = now_us();
  api->initialize(NULL);
  double cold_ms = (now_us() - t_cold0) / 1000.0;
  api->finalize();

  // Warm initialize timing (5 iterations)
  double warm_sum = 0.0, warm_min = 1e9, warm_max = 0.0;
  for (int i = 0; i < 5; ++i) {
    double t0 = now_us();
    api->initialize(NULL);
    double ms = (now_us() - t0) / 1000.0;
    warm_sum += ms;
    if (ms < warm_min) warm_min = ms;
    if (ms > warm_max) warm_max = ms;
    if (i < 4) api->finalize();
  }
  printf("  [BENCH] initialize(): cold %.2f ms | warm avg %.2f ms (%.2f..%.2f ms)\n",
         cold_ms, warm_sum / 5.0, warm_min, warm_max);

  RimeSessionId sid = api->create_session();
  if (!sid) {
    fprintf(stderr, "  [FAIL] Failed to create Rime session\n");
    api->finalize();
    return 1;
  }
  api->select_schema(sid, "rime_ice");

  // --- A. Base Regression Assertions ---
  int base_start = g_pass + g_fail;
  int base_fail0 = g_fail;
  check_top1(sid, "bzhan", "B站", "base");
  check_top1(sid, "txu", "T恤", "base");
  check_top1(sid, "xguang", "X光", "base");
  check_top1(sid, "qbi", "Q币", "base");
  check_top1(sid, "ai", "爱", "base/no-hijack");
  check_top1(sid, "lu", "路", "base/no-hijack");
  check_top1(sid, "rug", "如果", "base");
  check_top1(sid, "ok", "ok", "base");
  check_top1(sid, "url", "URL", "base");
  check_top1(sid, "vscode", "VSCode", "base");

  check_commit(sid, "Hello", "Hello", "base/verbatim");
  check_commit(sid, "Apple", "Apple", "base/verbatim");
  check_commit(sid, "README", "README", "base/verbatim");
  check_commit(sid, "CLI", "CLI", "base/verbatim");

  check_preedit(sid, "nv", "nü", "base/preedit");
  check_preedit(sid, "lv", "lü", "base/preedit");
  check_preedit(sid, "nue", "nüe", "base/preedit");
  check_preedit(sid, "lue", "lüe", "base/preedit");

  check_commit(sid, "123@qq.com", "123@qq.com", "base/email-digit");
  check_commit(sid, "foo@qq.com", "foo@qq.com", "base/email");
  check_commit(sid, "foo_bar", "foo_bar", "base/underscore-id");
  check_commit(sid, "_", "——", "base/underscore-punct");

  // Slash recognizer path removed (handled by Squirrel SlashCommandTracker):
  // verify mid-word Chinese slash, date slash, direct '/', and '~/Library'
  {
    reset_session(sid);
    char out[256] = {0}, buf[128] = {0};
    type_and_space(sid, "nan", buf, sizeof(buf));
    strcat(out, buf);
    type_ascii_string(sid, "/", 0, buf, sizeof(buf));
    strcat(out, buf);
    type_and_space(sid, "nv", buf, sizeof(buf));
    strcat(out, buf);
    if (strcmp(out, "难/女") == 0) g_pass++;
    else { g_fail++; fprintf(stderr, "  [FAIL] base/slash-nan-nv: got '%s'\n", out); }
  }
  {
    reset_session(sid);
    char out[256] = {0}, buf[128] = {0};
    type_and_space(sid, "kai", buf, sizeof(buf));
    strcat(out, buf);
    type_ascii_string(sid, "/", 0, buf, sizeof(buf));
    strcat(out, buf);
    type_and_space(sid, "guan", buf, sizeof(buf));
    strcat(out, buf);
    if (strcmp(out, "开/关") == 0) g_pass++;
    else { g_fail++; fprintf(stderr, "  [FAIL] base/slash-kai-guan: got '%s'\n", out); }
  }
  {
    reset_session(sid);
    char out[256] = {0};
    type_ascii_string(sid, "2026/12/01", 0, out, sizeof(out));
    RIME_STRUCT(RimeContext, ctx);
    int pending = -1;
    if (api->get_context(sid, &ctx)) { pending = ctx.composition.length; api->free_context(&ctx); }
    if (pending == 0 && strcmp(out, "2026/12/01") == 0) g_pass++;
    else { g_fail++; fprintf(stderr, "  [FAIL] base/slash-date: pending=%d got='%s'\n", pending, out); }
  }
  {
    reset_session(sid);
    char out[64] = {0};
    type_ascii_string(sid, "/", 0, out, sizeof(out));
    RIME_STRUCT(RimeContext, ctx);
    int pending = -1;
    if (api->get_context(sid, &ctx)) { pending = ctx.composition.length; api->free_context(&ctx); }
    if (pending == 0 && strcmp(out, "/") == 0) g_pass++;
    else { g_fail++; fprintf(stderr, "  [FAIL] base/slash-direct: pending=%d got='%s'\n", pending, out); }
  }
  check_commit_top1(sid, "~/Library", "~/Library", "base/slash-tilde-home");

  // Context punctuation: 我买了3,你呢 -> 我买了3，你呢 ; 3.14 ; 12:30
  {
    reset_session(sid);
    char out[256] = {0}, buf[128] = {0};
    type_and_space(sid, "womaile", buf, sizeof(buf));
    strcat(out, buf);
    type_ascii_string(sid, "3,", 0, buf, sizeof(buf));
    strcat(out, buf);
    type_and_space(sid, "nine", buf, sizeof(buf));
    strcat(out, buf);
    if (strcmp(out, "我买了3，你呢") == 0) g_pass++;
    else { g_fail++; fprintf(stderr, "  [FAIL] base/digit-comma: got '%s'\n", out); }
  }
  check_commit(sid, "3.14", "3.14", "base/digit-dot");
  check_commit(sid, "12:30", "12:30", "base/digit-colon");

  // Page-1 '-' vs Page-2 '-'
  {
    reset_session(sid);
    for (const char *p = "shi"; *p; ++p) api->process_key(sid, *p, 0);
    // On page 0, '-' should NOT page up
    int page_before = -1, page_after_eq = -1, page_after_minus = -1;
    RIME_STRUCT(RimeContext, ctx);
    if (api->get_context(sid, &ctx)) { page_before = ctx.menu.page_no; api->free_context(&ctx); }
    api->process_key(sid, '=', 0);
    if (api->get_context(sid, &ctx)) { page_after_eq = ctx.menu.page_no; api->free_context(&ctx); }
    api->process_key(sid, '-', 0);
    if (api->get_context(sid, &ctx)) { page_after_minus = ctx.menu.page_no; api->free_context(&ctx); }
    if (page_before == 0 && page_after_eq == 1 && page_after_minus == 0) g_pass++;
    else { g_fail++; fprintf(stderr, "  [FAIL] base/paging: %d -> %d -> %d\n", page_before, page_after_eq, page_after_minus); }

    // On page 0 while composing "shi", '-' must NOT page up; it commits top-1 candidate + '-'
    reset_session(sid);
    char dash_out[64] = {0};
    type_ascii_string(sid, "shi", 0, dash_out, sizeof(dash_out));
    int page_on_zero = -1;
    if (api->get_context(sid, &ctx)) { page_on_zero = ctx.menu.page_no; api->free_context(&ctx); }
    char after_dash[64] = {0};
    type_ascii_string(sid, "-", 0, after_dash, sizeof(after_dash));
    if (page_on_zero == 0 && strcmp(after_dash, "是-") == 0) g_pass++;
    else { g_fail++; fprintf(stderr, "  [FAIL] base/page1-minus: page=%d got='%s'\n", page_on_zero, after_dash); }
  }

  // CapsLock DNA & CapsLock+Shift a (good_old_caps_lock: true)
  {
    reset_session(sid);
    char dna_out[64];
    type_ascii_string(sid, "DNA", kLockMask, dna_out, sizeof(dna_out));
    if (strcmp(dna_out, "DNA") == 0) g_pass++;
    else { g_fail++; fprintf(stderr, "  [FAIL] base/capslock-DNA: got '%s'\n", dna_out); }

    reset_session(sid);
    char a_out[64];
    type_ascii_string(sid, "a", kLockMask | kShiftMask, a_out, sizeof(a_out));
    if (strcmp(a_out, "a") == 0) g_pass++;
    else { g_fail++; fprintf(stderr, "  [FAIL] base/capslock-shift-a: got '%s'\n", a_out); }
  }

  // ascii_punct state label (".,")
  {
    reset_session(sid);
    RimeStringSlice sl = api->get_state_label_abbreviated(sid, "ascii_punct", True, False);
    if (sl.str && sl.length == 2 && strncmp(sl.str, ".,", 2) == 0) g_pass++;
    else { g_fail++; fprintf(stderr, "  [FAIL] base/ascii_punct-label: got '%.*s'\n", (int)sl.length, sl.str ? sl.str : ""); }
  }

  // full_shape=true Chinese punctuation mappings for ,.?!()[]"' (zero missing punctuation mapping warnings)
  {
    const struct { char key; const char *expected; bool is_menu_cand; } fs_cases[] = {
      { ',', "，", false },
      { '.', "。", false },
      { '?', "？", false },
      { '!', "！", false },
      { '(', "（", false },
      { ')', "）", false },
      { '[', "「", true },
      { ']', "」", true },
      { '"', "“", false },
      { '\'', "‘", false },
    };
    for (size_t i = 0; i < sizeof(fs_cases) / sizeof(fs_cases[0]); ++i) {
      reset_session(sid);
      api->set_option(sid, "full_shape", True);
      char out[64] = {0};
      api->process_key(sid, (unsigned char)fs_cases[i].key, 0);
      consume_commit(sid, out, sizeof(out));
      if (fs_cases[i].is_menu_cand && out[0] == '\0') {
        RIME_STRUCT(RimeContext, ctx);
        if (api->get_context(sid, &ctx)) {
          if (ctx.menu.num_candidates > 0 && ctx.menu.candidates) {
            strncpy(out, ctx.menu.candidates[0].text, sizeof(out) - 1);
          }
          api->free_context(&ctx);
        }
      }
      if (strcmp(out, fs_cases[i].expected) == 0) g_pass++;
      else { g_fail++; fprintf(stderr, "  [FAIL] base/full_shape-'%c': expected='%s' got='%s'\n", fs_cases[i].key, fs_cases[i].expected, out); }
      api->clear_composition(sid);
    }
  }
  printf("  [INFO] Base typing suite: %d/%d passed\n",
         (g_pass + g_fail - base_start) - (g_fail - base_fail0), (g_pass + g_fail - base_start));

  // --- B. AI / Virtual Production / Unreal Engine / IT Domain Assertions ---
  // Start a fresh session so prior commit_history from Base commit tests cannot bias octagram contextual_suggestions.
  api->destroy_session(sid);
  sid = api->create_session();
  api->select_schema(sid, "rime_ice");
  int dom_start = g_pass + g_fail;
  int dom_fail0 = g_fail;
  // Chinese technical domain phrases (cn_dicts/domain_tech_vp.dict.yaml)
  check_top1(sid, "dayuyanmoxing", "大语言模型", "domain/AI");
  check_top1(sid, "duomotai", "多模态", "domain/AI");
  check_top1(sid, "zhinengti", "智能体", "domain/AI");
  check_top1(sid, "tishicigongcheng", "提示词工程", "domain/AI");
  check_top1(sid, "xiangliangshujuku", "向量数据库", "domain/AI");
  check_top1(sid, "jiansuozengqiangshengcheng", "检索增强生成", "domain/AI");
  check_top1(sid, "xunizhizuo", "虚拟制作", "domain/VP");
  check_top1(sid, "limianping", "立面屏", "domain/VP");
  check_top1(sid, "suoxiangxinhao", "锁相信号", "domain/VP");
  check_top1(sid, "lvmukouxiang", "绿幕抠像", "domain/VP");
  check_top1(sid, "neishizhui", "内视锥", "domain/VP");
  check_top1(sid, "moerwen", "摩尔纹", "domain/VP");
  check_top1(sid, "jingtoubiaoding", "镜头标定", "domain/VP");
  check_top1(sid, "gaosipojian", "高斯泼溅", "domain/VP");
  check_top1(sid, "xuhuanyinqing", "虚幻引擎", "domain/UE");
  check_top1(sid, "caizhishili", "材质实例", "domain/UE");
  check_top1(sid, "dongtaiquanjuguangzhao", "动态全局光照", "domain/UE");
  check_top1(sid, "xuniyinyingtietu", "虚拟阴影贴图", "domain/UE");
  check_top1(sid, "dingxuqi", "定序器", "domain/UE");
  check_top1(sid, "dianyingxuanranduilie", "电影渲染队列", "domain/UE");
  check_top1(sid, "shijiefenqu", "世界分区", "domain/UE");
  check_top1(sid, "guangxianzhuizong", "光线追踪", "domain/UE");
  check_top1(sid, "paishengshujuhuancun", "派生数据缓存", "domain/UE");
  check_top1(sid, "weifuwu", "微服务", "domain/IT");
  check_top1(sid, "rongqibianpai", "容器编排", "domain/IT");
  check_top1(sid, "huancunxuebeng", "缓存雪崩", "domain/IT");
  check_top1(sid, "midengxing", "幂等性", "domain/IT");
  check_top1(sid, "huidufabu", "灰度发布", "domain/IT");
  check_top1(sid, "keguancexing", "可观测性", "domain/IT");
  check_top1(sid, "neicunxielou", "内存泄漏", "domain/IT");
  check_top1(sid, "lingkaobei", "零拷贝", "domain/IT");
  // Chinese AIGC brands & creative workflow terms (cn_dicts/domain_tech_vp.dict.yaml)
  check_top1(sid, "jimeng", "即梦", "domain/AIGC-CN");
  check_top1(sid, "keling", "可灵", "domain/AIGC-CN");
  check_top1(sid, "hailuo", "海螺", "domain/AIGC-CN");
  check_top1(sid, "hailuoshipin", "海螺视频", "domain/AIGC-CN");
  check_top1(sid, "zhipuqingying", "智谱清影", "domain/AIGC-CN");
  check_top1(sid, "tongyiwanxiang", "通义万相", "domain/AIGC-CN");
  check_top1(sid, "shenduqiusuo", "深度求索", "domain/AIGC-CN");
  check_top1(sid, "shouweizhen", "首尾帧", "domain/AIGC-CN");
  check_top1(sid, "wenshengshipin", "文生视频", "domain/AIGC-CN");
  check_top1(sid, "tushengshipin", "图生视频", "domain/AIGC-CN");
  check_top1(sid, "jubuchonghui", "局部重绘", "domain/AIGC-CN");
  check_top1(sid, "gaoqingfangda", "高清放大", "domain/AIGC-CN");
  check_top1(sid, "jueseyizhixing", "角色一致性", "domain/AIGC-CN");
  check_top1(sid, "yunjingkongzhi", "运镜控制", "domain/AIGC-CN");
  // Polyphones & newly added CN domain terms (cn_dicts/domain_tech_vp.dict.yaml)
  check_top1(sid, "jiamaquxian", "伽马曲线", "domain/CN-polyphone");
  check_top1(sid, "gamaquxian", "伽马曲线", "domain/CN-polyphone");
  check_top1(sid, "jiaowaixuhua", "焦外虚化", "domain/CN-new");
  check_top1(sid, "tiaoseshi", "调色师", "domain/CN-new");
  check_top1(sid, "hechengshi", "合成师", "domain/CN-new");
  check_top1(sid, "xingliuhuabu", "星流画布", "domain/CN-new");
  check_top1(sid, "huipian", "灰片", "domain/CN-new");
  check_top1(sid, "kouxiang", "抠像", "domain/CN-new");

  // English technical domain terms (en_dicts/en_domain.dict.yaml / melt_eng)
  check_top1(sid, "langchain", "LangChain", "domain/en-AI");
  check_top1(sid, "deepseek", "DeepSeek", "domain/en-AI");
  check_top1(sid, "anthropic", "Anthropic", "domain/en-AI");
  check_top1(sid, "comfyui", "ComfyUI", "domain/en-AI");
  check_top1(sid, "magnific", "Magnific", "domain/en-AIGC");
  check_top1(sid, "higgsfield", "Higgsfield", "domain/en-AIGC");
  check_top1(sid, "freepik", "Freepik", "domain/en-AIGC");
  check_top1(sid, "krea", "Krea", "domain/en-AIGC");
  check_top1(sid, "recraft", "Recraft", "domain/en-AIGC");
  check_top1(sid, "ideogram", "Ideogram", "domain/en-AIGC");
  check_top1(sid, "civitai", "Civitai", "domain/en-AIGC");
  check_top1(sid, "dreamina", "Dreamina", "domain/en-AIGC");
  check_top1(sid, "seedream", "Seedream", "domain/en-AIGC");
  check_top1(sid, "vidu", "Vidu", "domain/en-AIGC");
  check_top1(sid, "pixverse", "PixVerse", "domain/en-AIGC");
  check_top1(sid, "heygen", "HeyGen", "domain/en-AIGC");
  check_top1(sid, "meshy", "Meshy", "domain/en-AIGC");
  check_top1(sid, "tripo", "Tripo", "domain/en-AIGC");
  check_top1(sid, "rodin", "Rodin", "domain/en-AIGC");
  check_top1(sid, "topaz", "Topaz", "domain/en-AIGC");
  check_top1(sid, "brompton", "Brompton", "domain/en-VP");
  check_top1(sid, "optitrack", "OptiTrack", "domain/en-VP");
  check_top1(sid, "blackmagic", "Blackmagic", "domain/en-VP");
  check_top1(sid, "genlock", "Genlock", "domain/en-VP");
  check_top1(sid, "davinci", "DaVinci", "domain/en-VP");
  check_top1(sid, "houdini", "Houdini", "domain/en-VP");
  check_top1(sid, "metahuman", "MetaHuman", "domain/en-UE");
  check_top1(sid, "datasmith", "Datasmith", "domain/en-UE");
  check_top1(sid, "megascans", "Megascans", "domain/en-UE");
  check_top1(sid, "kubernetes", "Kubernetes", "domain/en-IT");
  check_top1(sid, "clickhouse", "ClickHouse", "domain/en-IT");
  check_top1(sid, "ghostty", "Ghostty", "domain/en-IT");
  check_top1(sid, "antigravity", "Antigravity", "domain/en-IT");
  check_top1(sid, "opentelemetry", "OpenTelemetry", "domain/en-IT");
  check_in_topN(sid, "transformer", "Transformer", 5, "domain/en-AI-top5");
  check_in_topN(sid, "nanite", "Nanite", 5, "domain/en-UE-top5");
  // Brand spellings & en_ext fidelity
  check_top1(sid, "ffmpeg", "FFmpeg", "domain/brand");
  check_top1(sid, "eslint", "ESLint", "domain/brand");
  check_top1(sid, "nextjs", "Next.js", "domain/brand");
  check_top1(sid, "nodejs", "Node.js", "domain/brand");
  check_top1(sid, "threejs", "Three.js", "domain/brand");
  check_top1(sid, "librime", "librime", "domain/brand");
  check_top1(sid, "openwebui", "Open WebUI", "domain/brand");
  check_top1(sid, "claudecode", "Claude Code", "domain/brand");
  check_top1(sid, "llama", "LLaMA", "domain/brand");
  check_top1(sid, "sqlx", "SQLx", "domain/brand");
  check_top1(sid, "eza", "eza", "domain/brand");
  check_top1(sid, "httpie", "HTTPie", "domain/brand");
  check_top1(sid, "izotope", "iZotope", "domain/brand");
  check_top1(sid, "flyio", "Fly.io", "domain/brand");
  check_top1(sid, "frameio", "Frame.io", "domain/brand");
  check_top1(sid, "veedio", "Veed.io", "domain/brand");
  check_top1(sid, "boltnew", "Bolt.new", "domain/brand");
  check_top1(sid, "babylonjs", "Babylon.js", "domain/brand");
  check_top1(sid, "nvim", "nvim", "domain/brand-case");
  check_top1(sid, "pnpm", "pnpm", "domain/brand-case");
  check_top1(sid, "tmux", "tmux", "domain/brand-case");
  check_top1(sid, "uv", "UV", "domain/brand-case");
  // Generic English lowercase protection
  check_top1(sid, "skills", "skills", "domain/generic-lower");
  check_top1(sid, "attention", "attention", "domain/generic-lower");
  check_top1(sid, "together", "together", "domain/generic-lower");
  check_top1(sid, "weights", "weights", "domain/generic-lower");
  check_top1(sid, "benchmark", "benchmark", "domain/generic-lower");
  check_top1(sid, "render", "render", "domain/generic-lower");
  check_top1(sid, "bridge", "bridge", "domain/generic-lower");
  check_top1(sid, "gin", "gin", "domain/generic-lower");
  check_top1(sid, "roe", "roe", "domain/generic-lower");
  // Capitalized tool defaults
  check_top1(sid, "linear", "Linear", "domain/tool-cap");
  check_top1(sid, "cursor", "Cursor", "domain/tool-cap");
  check_top1(sid, "blender", "Blender", "domain/tool-cap");
  check_top1(sid, "docker", "Docker", "domain/tool-cap");
  check_top1(sid, "rust", "Rust", "domain/tool-cap");
  check_top1(sid, "swift", "Swift", "domain/tool-cap");
  check_top1(sid, "vite", "Vite", "domain/tool-cap");
  check_top1(sid, "synthesia", "Synthesia", "domain/tool-cap");
  // Newly added English domain terms (en_domain.dict.yaml)
  check_top1(sid, "gaussiansplatting", "GaussianSplatting", "domain/en-new");
  check_top1(sid, "agentsdk", "AgentSDK", "domain/en-new");
  check_top1(sid, "llamacpp", "LlamaCpp", "domain/en-new");
  check_top1(sid, "gstreamer", "GStreamer", "domain/en-new");
  check_top1(sid, "sonyvenice", "SonyVenice", "domain/en-new");
  check_top1(sid, "leitz", "Leitz", "domain/en-new");
  check_top1(sid, "angenieux", "Angenieux", "domain/en-new");
  check_top1(sid, "wecom", "WeCom", "domain/en-new");

  // English prefix completion (melt_eng/enable_completion: true)
  check_top1(sid, "gith", "GitHub", "domain/en-completion");
  check_top1(sid, "kuber", "Kubernetes", "domain/en-completion");
  check_top1(sid, "metah", "MetaHuman", "domain/en-completion");
  check_top1(sid, "antigr", "Antigravity", "domain/en-completion");
  check_top1(sid, "davinc", "DaVinci", "domain/en-completion");
  check_top1(sid, "deepse", "DeepSeek", "domain/en-completion");
  check_top1(sid, "opentele", "OpenTelemetry", "domain/en-completion");
  check_top1(sid, "higgs", "Higgsfield", "domain/en-completion-AIGC");
  check_top1(sid, "freep", "Freepik", "domain/en-completion-AIGC");
  check_top1(sid, "dreami", "Dreamina", "domain/en-completion-AIGC");
  check_top1(sid, "seedr", "Seedream", "domain/en-completion-AIGC");
  check_in_topN(sid, "magni", "Magnific", 5, "domain/en-completion-AIGC-top5");
  check_top1(sid, "pixv", "脾虚", "no-hijack/en-completion-AIGC");
  check_in_topN(sid, "pixv", "PixVerse", 5, "domain/en-completion-AIGC-top5");
  check_in_topN(sid, "transfo", "Transformer", 5, "domain/en-completion-top5");
  check_top1(sid, "langch", "浪潮", "no-hijack/en-completion");
  check_in_topN(sid, "langch", "LangChain", 5, "domain/en-completion-top5");
  check_in_topN(sid, "sequenc", "Sequencer", 5, "domain/en-completion-top5");

  // Mixed CN-EN terms (en_dicts/cn_en.txt)
  check_top1(sid, "aimoxing", "AI模型", "domain/cn_en");
  check_top1(sid, "aishengtu", "AI生图", "domain/cn_en-AIGC");
  check_top1(sid, "aiduanju", "AI短剧", "domain/cn_en-AIGC");
  check_top1(sid, "aimanju", "AI漫剧", "domain/cn_en-AIGC");
  check_top1(sid, "jimengai", "即梦AI", "domain/cn_en-AIGC");
  check_top1(sid, "kelingai", "可灵AI", "domain/cn_en-AIGC");
  check_top1(sid, "hailuoai", "海螺AI", "domain/cn_en-AIGC");
  check_top1(sid, "comfyuigongzuoliu", "ComfyUI工作流", "domain/cn_en-AIGC");
  check_top1(sid, "higgsfieldyunjing", "Higgsfield运镜", "domain/cn_en-AIGC");
  check_top1(sid, "magnificfangda", "Magnific放大", "domain/cn_en-AIGC");
  check_top1(sid, "mcpxieyi", "MCP协议", "domain/cn_en");
  check_top1(sid, "ragjiansuo", "RAG检索", "domain/cn_en");
  check_top1(sid, "gpuxiancun", "GPU显存", "domain/cn_en");
  check_top1(sid, "ueyinqing", "UE引擎", "domain/cn_en");
  check_top1(sid, "ledping", "LED屏", "domain/cn_en");
  check_top1(sid, "ledqiang", "LED墙", "domain/cn_en");
  check_top1(sid, "usdguanxian", "USD管线", "domain/cn_en");
  check_top1(sid, "exrxulie", "EXR序列", "domain/cn_en");
  check_top1(sid, "luttiaose", "LUT调色", "domain/cn_en");
  check_top1(sid, "hdrshuchu", "HDR输出", "domain/cn_en");
  check_top1(sid, "apijiekou", "API接口", "domain/cn_en");
  check_top1(sid, "apimiyue", "API密钥", "domain/cn_en-polyphone");
  check_top1(sid, "sshmiyue", "SSH密钥", "domain/cn_en-polyphone");
  check_top1(sid, "sqlchaxun", "SQL查询", "domain/cn_en");
  check_top1(sid, "dockerrongqi", "Docker容器", "domain/cn_en");

  // Clash-free short acronyms & shadowed tech terms (custom_phrase.txt + melt_eng)
  check_top1(sid, "cpu", "CPU", "domain/acronym");
  check_top1(sid, "gpu", "GPU", "domain/acronym");
  check_top1(sid, "rag", "RAG", "domain/acronym");
  check_top1(sid, "vllm", "vLLM", "domain/acronym");
  check_top1(sid, "lora", "LoRA", "domain/acronym");
  check_top1(sid, "rlhf", "RLHF", "domain/acronym");
  check_top1(sid, "led", "LED", "domain/acronym");
  check_top1(sid, "usd", "USD", "domain/acronym");
  check_top1(sid, "exr", "EXR", "domain/acronym");
  check_top1(sid, "lut", "LUT", "domain/acronym");
  check_top1(sid, "icvfx", "ICVFX", "domain/acronym");
  check_top1(sid, "ocio", "OCIO", "domain/acronym");
  check_top1(sid, "aces", "ACES", "domain/acronym");
  check_top1(sid, "ue", "UE", "domain/acronym");
  check_top1(sid, "hlod", "HLOD", "domain/acronym");
  check_top1(sid, "vsm", "VSM", "domain/acronym");
  check_top1(sid, "mrq", "MRQ", "domain/acronym");
  check_top1(sid, "pcg", "PCG", "domain/acronym");
  check_top1(sid, "vcam", "VCam", "domain/acronym");
  check_top1(sid, "ndisplay", "nDisplay", "domain/acronym");
  check_top1(sid, "livelink", "LiveLink", "domain/acronym");
  check_top1(sid, "grpc", "gRPC", "domain/acronym");
  check_top1(sid, "docker", "Docker", "domain/acronym");
  check_top1(sid, "sglang", "SGLang", "domain/custom-new");
  check_top1(sid, "flux", "Flux", "domain/custom-new");
  check_top1(sid, "coze", "Coze", "domain/custom-new");
  check_top1(sid, "helm", "Helm", "domain/custom-new");
  check_top1(sid, "gptq", "GPTQ", "domain/custom-new");
  check_top1(sid, "tmap", "TMap", "domain/custom-new");
  check_top1(sid, "glsl", "GLSL", "domain/custom-new");
  check_top1(sid, "fsdp", "FSDP", "domain/custom-new");
  check_top1(sid, "hdri", "HDRI", "domain/custom-new");
  check_top1(sid, "rlaif", "RLAIF", "domain/custom-new");
  check_top1(sid, "wandb", "WandB", "domain/custom-new");
  check_top1(sid, "luma", "Luma", "domain/custom-new");
  check_top1(sid, "clip", "CLIP", "domain/custom-new");
  check_top1(sid, "nats", "NATS", "domain/custom-new");
  check_top1(sid, "saml", "SAML", "domain/custom-new");
  check_top1(sid, "ssao", "SSAO", "domain/custom-new");
  check_top1(sid, "gtao", "GTAO", "domain/custom-new");
  check_top1(sid, "atem", "ATEM", "domain/custom-new");
  check_top1(sid, "mypy", "MyPy", "domain/custom-new");
  check_top1(sid, "sdxl", "SDXL", "domain/custom-new");
  check_top1(sid, "dlss", "DLSS", "domain/custom-new");
  check_top1(sid, "hsv", "HSV", "domain/custom-kept");
  check_top1(sid, "hs", "还是", "no-hijack/hsv-guard");

  // High-frequency Chinese syllables & initials must NEVER be hijacked
  check_top1(sid, "ai", "爱", "no-hijack");
  check_top1(sid, "lu", "路", "no-hijack");
  check_top1(sid, "de", "的", "no-hijack");
  check_top1(sid, "he", "和", "no-hijack");
  check_top1(sid, "ma", "吗", "no-hijack");
  check_top1(sid, "hdr", "很多人", "no-hijack");
  check_top1(sid, "sql", "失去了", "no-hijack");
  check_top1(sid, "ssh", "事实", "no-hijack");
  check_top1(sid, "sdk", "速度快", "no-hijack");
  check_top1(sid, "dcc", "多层次", "no-hijack");
  check_top1(sid, "cg", "成功", "no-hijack");
  check_top1(sid, "mrg", "没人敢", "no-hijack");
  check_top1(sid, "mini", "迷你", "no-hijack");
  check_top1(sid, "cuda", "粗大", "no-hijack");
  check_in_topN(sid, "cuda", "CUDA", 5, "no-hijack/cuda-top5");
  // 11 restored high-frequency Chinese 简拼 words (demoted from custom_phrase.txt)
  check_top1(sid, "bug", "不过", "no-hijack/restored");
  check_top1(sid, "cli", "处理", "no-hijack/restored");
  check_top1(sid, "jit", "集团", "no-hijack/restored");
  check_top1(sid, "ndi", "年底", "no-hijack/restored");
  check_top1(sid, "dit", "地图", "no-hijack/restored");
  check_top1(sid, "pip", "批评", "no-hijack/restored");
  check_top1(sid, "nat", "那天", "no-hijack/restored");
  check_top1(sid, "sdi", "上帝", "no-hijack/restored");
  check_top1(sid, "dpo", "打破", "no-hijack/restored");
  check_top1(sid, "ppo", "婆婆", "no-hijack/restored");
  check_top1(sid, "sla", "沙拉", "no-hijack/restored");
  // AIGC brand homophone no-hijack guards
  check_top1(sid, "qingying", "轻盈", "no-hijack/AIGC-homophone");
  check_in_topN(sid, "qingying", "清影", 5, "no-hijack/AIGC-qingying-top5");
  check_top1(sid, "jianying", "坚硬", "no-hijack/AIGC-homophone");
  check_in_topN(sid, "jianying", "剪映", 5, "no-hijack/AIGC-jianying-top5");
  check_top1(sid, "shengshu", "生疏", "no-hijack/AIGC-homophone");
  check_top1(sid, "miaohua", "描画", "no-hijack/AIGC-homophone");
  check_in_topN(sid, "miaohua", "秒画", 5, "no-hijack/AIGC-miaohua-top5");
  check_top1(sid, "falai", "发来", "no-hijack/AIGC-homophone");
  check_in_topN(sid, "falai", "FalAI", 5, "no-hijack/AIGC-falai-top5");
  check_top1(sid, "hunyuan", "浑圆", "no-hijack/homophone-hunyuan");
  check_in_topN(sid, "hunyuan", "混元", 5, "no-hijack/hunyuan-top5");
  check_top1(sid, "wanxiang", "万象", "no-hijack/homophone-wanxiang");
  check_in_topN(sid, "wanxiang", "万相", 5, "no-hijack/wanxiang-top5");
  check_top1(sid, "kongjing", "孔径", "no-hijack/homophone-kongjing");
  check_in_topN(sid, "kongjing", "空镜", 5, "no-hijack/kongjing-top5");
  check_top1(sid, "buzhen", "不振", "no-hijack/homophone-buzhen");
  check_in_topN(sid, "buzhen", "补帧", 5, "no-hijack/buzhen-top5");
  printf("  [INFO] Domain & no-hijack suite: %d/%d passed\n",
         (g_pass + g_fail - dom_start) - (g_fail - dom_fail0), (g_pass + g_fail - dom_start));

  // --- B2. Personal Phrases (personal_phrases.txt, dynamic & privacy-safe) ---
  run_personal_phrases_tests(sid, user_dir);

  // --- C. Long-Sentence Octagram Grammar Accuracy Tests (wanxiang-lts-zh-hans.gram) ---
  api->destroy_session(sid);
  sid = api->create_session();
  api->select_schema(sid, "rime_ice");
  int gram_start = g_pass + g_fail;
  int gram_fail0 = g_fail;
  check_top1(sid, "zhuzailiwu", "住在里屋", "octagram/ctx1");
  check_top1(sid, "niquzhaoguoshiba", "你去找过是吧", "octagram/ctx2");
  check_top1(sid, "jintianwanshangwomenyiqiquchihuoguoba", "今天晚上我们一起去吃火锅吧", "octagram/long1");
  check_top1(sid, "zaixunizhizuoxianchangbixubaozhengsuoxiangxinhaoyuzhentongbu", "在虚拟制作现场必须保证锁相信号与帧同步", "octagram/long2");
  check_top1(sid, "womenxuyaoyouhuaxuhuanyinqingzhongdedongtaiquanjuguangzhao", "我们需要优化虚幻引擎中的动态全局光照", "octagram/long3");
  check_top1(sid, "dayuyanmoxingdechangshangxiawentuilishouziyanchizhengzaijiangdi", "大语言模型的长上下文推理首字延迟正在降低", "octagram/long4");
  check_top1(sid, "woxiangzaizhoumoqukanyichangdianyingranhouqushudianmaijibenshu", "我想在周末去看一场电影然后去书店买几本书", "octagram/long5");
  check_top1(sid, "xianzaideyuyanmoxingduichangwenbendelijienengliyuelaiyueqiang", "现在的语言模型对长文本的理解能力越来越强", "octagram/long6");
  check_top1(sid, "zhecihuidufabumeiyouchuxianrenheyichangbaojing", "这次灰度发布没有出现任何异常报警", "octagram/long7");
  printf("  [INFO] Octagram long-sentence suite: %d/%d passed\n",
         (g_pass + g_fail - gram_start) - (g_fail - gram_fail0), (g_pass + g_fail - gram_start));

  // --- D. Latency & RSS Benchmarks ---
  const char *normal_zh[] = {
    "zhongguo", "renmin", "shijie", "fazhan", "keji", "chengxu", "shurufa", "meiyou", "wenti", "xuyao",
    "gongzuo", "shijian", "difang", "pengyou", "xihuan", "kaishi", "jieshu", "xianzai", "yiqian", "yihou"
  };
  const char *short_initials[] = {
    "zg", "rm", "sj", "fz", "kj", "cx", "srf", "my", "wt", "xy", "gz", "sj", "df", "py", "xh"
  };
  const char *pure_en[] = {
    "hello", "world", "apple", "swift", "metal", "docker", "python", "github", "vscode", "system",
    "config", "render", "shader", "camera", "memory", "thread", "stream", "socket", "binary", "kernel"
  };
  const char *mixed_zh_en[] = {
    "bzhan", "txu", "xguang", "qbi", "aimoxing", "ledping", "gpuxiancun", "apijiekou", "mcpxieyi", "usdguanxian"
  };
  const char *domain_terms[] = {
    "dayuyanmoxing", "zhinengti", "tishicigongcheng", "xunizhizuo", "xuniyingpeng",
    "xuhuanyinqing", "guangxianzhuizong", "rongqibianpai", "fuzaijunheng", "keguancexing",
    "transformer", "deepseek", "metahuman", "sequencer", "kubernetes"
  };
  const char *long_sentences[] = {
    "ruguoniyudaorenhewentikeyisuishilianxiwomen",
    "tashuomingtianhuiqubeijingcanjiayigehuiyi",
    "womenxuyaoyouhuashurufadexiangyingsuduhezhunquelv",
    "zhegefangankeyixianzhutigaoxitongdexingnenghewendingxing",
    "zaixunizhizuoliuxiangmushishixuanranfeichangzhongyao"
  };
  const char *worst_case_long[] = {
    "womendexiangmuzhengzaijinxingzuizhongceshiheyouhua",
    "shishixuanranheguangxianzhuizongzaixuhuanyinqingzhongfeichangguan",
    "zheshiyigefeichangchangdezhongwenpinyinjuziyongyuceshijixianyanchi"
  };

  run_bench_group(sid, "normal_zh", normal_zh, 20, 15);
  run_bench_group(sid, "short_initials", short_initials, 15, 20);
  run_bench_group(sid, "pure_en", pure_en, 20, 8);
  run_bench_group(sid, "mixed_zh_en", mixed_zh_en, 10, 10);
  run_bench_group(sid, "domain_terms", domain_terms, 15, 6);
  run_bench_group(sid, "long_sentences", long_sentences, 5, 4);
  run_bench_group(sid, "worst_case_long", worst_case_long, 3, 3);

  struct rusage ru;
  getrusage(RUSAGE_SELF, &ru);
  task_vm_info_data_t vm_info;
  mach_msg_type_number_t vm_count = TASK_VM_INFO_COUNT;
  double phys_mb = -1.0;
  if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm_info, &vm_count) == KERN_SUCCESS) {
    phys_mb = (double)vm_info.phys_footprint / (1024.0 * 1024.0);
  }
  printf("  [BENCH] Max RSS (incl. mmap): %.2f MB | Private phys_footprint: %.2f MB\n",
         (double)ru.ru_maxrss / (1024.0 * 1024.0), phys_mb);

  // --- E. Isolated melt_eng User-Dict Learning Regression (runs after benchmarks to avoid biasing D) ---
  api->destroy_session(sid);
  sid = api->create_session();
  api->select_schema(sid, "rime_ice");
  int learn_start = g_pass + g_fail;
  int learn_fail0 = g_fail;

  // Baseline before any English commits in isolated melt_eng.userdb
  check_rank(sid, "anti", 1, "anti", "melt-learn/before-anti-1");
  check_not_in_topN(sid, "anti", "Antigravity", 5, "melt-learn/before-anti-not-top5");
  check_rank(sid, "antig", 1, "安提瓜", "melt-learn/before-antig-1");
  check_rank(sid, "antig", 5, "Antigravity", "melt-learn/before-antig-5");
  check_rank(sid, "kube", 1, "Kube", "melt-learn/before-kube-1");
  check_rank(sid, "kube", 4, "Kubernetes", "melt-learn/before-kube-4");
  check_rank(sid, "deep", 1, "deep", "melt-learn/before-deep-1");
  check_not_in_topN(sid, "deep", "DeepSeek", 5, "melt-learn/before-deep-not-top5");
  check_rank(sid, "meta", 1, "Meta", "melt-learn/before-meta-1");
  check_not_in_topN(sid, "meta", "MetaHuman", 5, "melt-learn/before-meta-not-top5");
  check_rank(sid, "magni", 1, "magnify", "melt-learn/before-magni-1");
  check_rank(sid, "magni", 2, "Magnific", "melt-learn/before-magni-2");

  // Commit capitalized English words once each into isolated melt_eng.userdb
  check_commit_top1(sid, "antigravity", "Antigravity", "melt-learn/commit-Antigravity");
  check_commit_top1(sid, "kuber", "Kubernetes", "melt-learn/commit-Kubernetes");
  check_commit_top1(sid, "deepseek", "DeepSeek", "melt-learn/commit-DeepSeek");
  check_commit_top1(sid, "metah", "MetaHuman", "melt-learn/commit-MetaHuman");
  check_commit_top1(sid, "magnific", "Magnific", "melt-learn/commit-Magnific");

  // Immediate recall after 1x commit + zero Chinese hijack on 3-letter 'ant'
  check_rank(sid, "ant", 1, "案头", "melt-learn/no-hijack-ant");
  check_rank(sid, "anti", 1, "anti", "melt-learn/after-anti-1");
  check_rank(sid, "anti", 2, "Antigravity", "melt-learn/after-anti-2");
  check_rank(sid, "antig", 1, "安提瓜", "melt-learn/after-antig-1");
  check_rank(sid, "antig", 2, "Antigravity", "melt-learn/after-antig-2");
  check_rank(sid, "antigr", 1, "Antigravity", "melt-learn/after-antigr-1");
  check_rank(sid, "kube", 1, "Kube", "melt-learn/after-kube-1");
  check_rank(sid, "kube", 2, "Kubernetes", "melt-learn/after-kube-2");
  check_rank(sid, "kuber", 1, "Kubernetes", "melt-learn/after-kuber-1");
  check_rank(sid, "deep", 1, "deep", "melt-learn/after-deep-1");
  check_rank(sid, "deep", 2, "DeepSeek", "melt-learn/after-deep-2");
  check_rank(sid, "deeps", 1, "DeepSeek", "melt-learn/after-deeps-1");
  check_rank(sid, "meta", 1, "Meta", "melt-learn/after-meta-1");
  check_rank(sid, "meta", 3, "MetaHuman", "melt-learn/after-meta-3");
  check_rank(sid, "metah", 1, "MetaHuman", "melt-learn/after-metah-1");
  check_rank(sid, "magni", 1, "Magnific", "melt-learn/after-magni-1");

  // Verify persistence across finalize() + initialize(NULL)
  api->destroy_session(sid);
  api->finalize();
  api->initialize(NULL);
  sid = api->create_session();
  api->select_schema(sid, "rime_ice");
  check_rank(sid, "anti", 2, "Antigravity", "melt-learn/persist-anti-2");
  check_rank(sid, "antig", 2, "Antigravity", "melt-learn/persist-antig-2");
  check_rank(sid, "kube", 2, "Kubernetes", "melt-learn/persist-kube-2");
  check_rank(sid, "deep", 2, "DeepSeek", "melt-learn/persist-deep-2");
  check_rank(sid, "meta", 3, "MetaHuman", "melt-learn/persist-meta-3");
  check_rank(sid, "magni", 1, "Magnific", "melt-learn/persist-magni-1");

  // 1-3 char learning guard (disable_user_dict_for_patterns: ["^.{1,3}$"]):
  // 10x commits of ComfyUI / Higgsfield / Antigravity must NOT hijack 2-3 char codes co / hig / ant
  for (int rep = 0; rep < 10; ++rep) {
    check_commit_top1(sid, "comfyui", "ComfyUI", "melt-learn/guard-commit-ComfyUI");
    check_commit_top1(sid, "higgsfield", "Higgsfield", "melt-learn/guard-commit-Higgsfield");
    check_commit_top1(sid, "antigravity", "Antigravity", "melt-learn/guard-commit-Antigravity");
  }
  check_rank(sid, "co", 1, "cod", "melt-learn/guard-co-1");
  check_not_in_topN(sid, "co", "ComfyUI", 5, "melt-learn/guard-co-no-ComfyUI");
  check_rank(sid, "hig", 1, "high", "melt-learn/guard-hig-1");
  check_not_in_topN(sid, "hig", "Higgsfield", 5, "melt-learn/guard-hig-no-Higgsfield");
  check_rank(sid, "ant", 1, "案头", "melt-learn/guard-ant-1");
  check_not_in_topN(sid, "ant", "Antigravity", 5, "melt-learn/guard-ant-no-Antigravity");
  // 4+ char learning still works
  check_rank(sid, "comfy", 1, "ComfyUI", "melt-learn/guard-comfy-4plus");
  check_rank(sid, "higgs", 1, "Higgsfield", "melt-learn/guard-higgs-4plus");
  check_rank(sid, "anti", 2, "Antigravity", "melt-learn/guard-anti-4plus");

  // Control+Shift+BackSpace (delete_candidate) removes learned Magnific from melt_eng.userdb and persists
  {
    reset_session(sid);
    for (const char *p = "magni"; *p; ++p) api->process_key(sid, *p, 0);
    Bool del_handled = api->process_key(sid, XK_BackSpace, kControlMask | kShiftMask);
    if (del_handled) g_pass++;
    else { g_fail++; fprintf(stderr, "  [FAIL] melt-learn/delete_candidate: Ctrl+Shift+BackSpace not handled\n"); }
    api->clear_composition(sid);
    check_rank(sid, "magni", 1, "magnify", "melt-learn/after-delete-magni-1");
    check_rank(sid, "magni", 2, "Magnific", "melt-learn/after-delete-magni-2");

    // Verify deletion persists across finalize() + initialize(NULL)
    api->destroy_session(sid);
    api->finalize();
    api->initialize(NULL);
    sid = api->create_session();
    api->select_schema(sid, "rime_ice");
    check_rank(sid, "magni", 1, "magnify", "melt-learn/persist-delete-magni-1");
    check_rank(sid, "magni", 2, "Magnific", "melt-learn/persist-delete-magni-2");
  }
  printf("  [INFO] melt_eng learning suite: %d/%d passed\n",
         (g_pass + g_fail - learn_start) - (g_fail - learn_fail0), (g_pass + g_fail - learn_start));

  // --- F. Switcher save_options & New-Session Reset (traditionalization=0, full_shape=0, ascii_punct persisted) ---
  {
    int sw_start = g_pass + g_fail;
    int sw_fail0 = g_fail;
    api->destroy_session(sid);
    sid = api->create_session();
    api->select_schema(sid, "rime_ice");
    const int sw_keys[] = { '3', '4', '5' };
    for (int i = 0; i < 3; ++i) {
      api->process_key(sid, XK_F4, 0);
      api->process_key(sid, sw_keys[i], 0);
    }
    if (api->get_option(sid, "ascii_punct") && api->get_option(sid, "traditionalization") && api->get_option(sid, "full_shape")) g_pass++;
    else { g_fail++; fprintf(stderr, "  [FAIL] switcher/toggle-on: ap=%d tr=%d fs=%d\n", api->get_option(sid, "ascii_punct"), api->get_option(sid, "traditionalization"), api->get_option(sid, "full_shape")); }

    api->destroy_session(sid);
    sid = api->create_session();
    api->select_schema(sid, "rime_ice");
    if (api->get_option(sid, "ascii_punct") && !api->get_option(sid, "traditionalization") && !api->get_option(sid, "full_shape")) g_pass++;
    else { g_fail++; fprintf(stderr, "  [FAIL] switcher/new-session: ap=%d tr=%d fs=%d\n", api->get_option(sid, "ascii_punct"), api->get_option(sid, "traditionalization"), api->get_option(sid, "full_shape")); }

    api->destroy_session(sid);
    api->finalize();
    api->initialize(NULL);
    sid = api->create_session();
    api->select_schema(sid, "rime_ice");
    if (api->get_option(sid, "ascii_punct") && !api->get_option(sid, "traditionalization") && !api->get_option(sid, "full_shape")) g_pass++;
    else { g_fail++; fprintf(stderr, "  [FAIL] switcher/restart-persist: ap=%d tr=%d fs=%d\n", api->get_option(sid, "ascii_punct"), api->get_option(sid, "traditionalization"), api->get_option(sid, "full_shape")); }
    printf("  [INFO] Switcher save_options/reset suite: %d/%d passed\n",
           (g_pass + g_fail - sw_start) - (g_fail - sw_fail0), (g_pass + g_fail - sw_start));
  }

  api->destroy_session(sid);
  api->finalize();

  printf("RIME_SUITE_SUMMARY passed=%d failed=%d\n", g_pass, g_fail);
  return g_fail == 0 ? 0 : 1;
}
CEOF

  if ! clang -O2 -arch arm64 \
    -I"$REPO_ROOT/librime/src" \
    -I"$REPO_ROOT/librime/include" \
    -L"$INSTALL_APP/Contents/Frameworks" \
    -lrime.1 \
    -Wl,-rpath,"$INSTALL_APP/Contents/Frameworks" \
    -o "$c_bin" \
    "$c_src"; then
    fail "Failed to compile C Rime test/benchmark harness"
    return
  fi

  local bench_stderr="$bench_log/rime.bench.stderr"
  if "$c_bin" "$INSTALL_APP/Contents/SharedSupport" "$iso_user" "$bench_log" 2>"$bench_stderr"; then
    pass "Rime typing, domain, octagram, melt_eng learning & benchmark suite passed"
  else
    cat "$bench_stderr" >&2
    fail "Rime typing/domain/octagram/learning suite reported failures"
  fi

  if [[ -d "$iso_user/melt_eng.userdb" && ! -L "$iso_user/melt_eng.userdb" ]]; then
    pass "Isolated melt_eng.userdb created in temp dir (live ~/Library/Rime/melt_eng.userdb untouched)"
  else
    fail "Expected isolated non-symlink melt_eng.userdb in $iso_user"
  fi

  # Verify octagram plugin + grammar model actually loaded (librime writes plugin load to rime.bench.INFO;
  # librime-octagram.dylib has its own glog instance writing grammar_module/octagram/gram_db lines to stderr).
  local info_log="$bench_log/rime.bench.INFO"
  if [[ -f "$info_log" ]]; then
    if grep -q "loaded plugin: octagram" "$info_log" && grep -q "registering components from module 'grammar'" "$bench_stderr"; then
      pass "librime-octagram plugin loaded (rime.bench.INFO) and registered module 'grammar'"
    else
      fail "librime-octagram plugin/module 'grammar' not found in $info_log / $bench_stderr"
    fi
    if grep -q "use grammar: wanxiang-lts-zh-hans" "$bench_stderr" && grep -q "loading gram db:" "$bench_stderr"; then
      local gram_line
      gram_line="$(grep -m 1 "found double array image of size" "$bench_stderr" || grep -m 1 "loading gram db:" "$bench_stderr" || true)"
      pass "Octagram grammar model wanxiang-lts-zh-hans loaded ($gram_line)"
    else
      fail "Octagram grammar model wanxiang-lts-zh-hans did NOT load (check $bench_stderr)"
    fi
    if grep -qE "failed to load grammar database|error opening gram db" "$info_log" "$bench_stderr"; then
      fail "Grammar database load error detected in rime.bench logs"
    else
      pass "Zero grammar load errors in rime.bench logs"
    fi
    if grep -q "missing punctuation mapping" "$info_log" "$bench_stderr"; then
      fail "Detected 'missing punctuation mapping' warning in rime.bench logs"
    else
      pass "Zero 'missing punctuation mapping' warnings in rime.bench logs"
    fi
    if grep -qE "Error opening db 'personal_phrases'|invalid (metadata|entry).*personal_phrases" "$info_log" "$bench_stderr"; then
      fail "Detected personal_phrases load/parse warning in rime.bench logs"
    else
      pass "Zero personal_phrases load/parse warnings in rime.bench logs"
    fi
  else
    fail "Missing benchmark log: $info_log"
  fi
}

# ---------------------------------------------------------------------------
# Section 4: Google Drive Sync Verification
# ---------------------------------------------------------------------------
run_sync_checks() {
  section "4. Google Drive Sync Verification"

  local inst_yaml="$RIME_USER_DIR/installation.yaml"
  if [[ ! -f "$inst_yaml" ]]; then
    fail "Missing $inst_yaml"
    return
  fi

  local sync_dir install_id
  sync_dir="$(python3 -c '
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r"^\s*sync_dir\s*:\s*[\"\x27]?([^\"\x27\n#]+?)[\"\x27]?\s*$", text, re.M)
print(m.group(1).strip() if m else "")
' "$inst_yaml")"
  install_id="$(python3 -c '
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r"^\s*installation_id\s*:\s*[\"\x27]?([^\"\x27\n#]+?)[\"\x27]?\s*$", text, re.M)
print(m.group(1).strip() if m else "")
' "$inst_yaml")"

  if [[ "$sync_dir" == *"GoogleDrive-lanbipu@gmail.com"* && "$sync_dir" == *"/RimeSync" ]]; then
    pass "installation.yaml sync_dir points to Google Drive RimeSync ($sync_dir)"
  else
    fail "installation.yaml sync_dir unexpected: '$sync_dir'"
    return
  fi

  if [[ -d "$sync_dir" ]]; then
    pass "Google Drive RimeSync directory exists"
  else
    fail "Google Drive RimeSync directory does not exist: $sync_dir"
    return
  fi

  local probe="$sync_dir/.squirrel_sync_write_probe.$$"
  if ( : > "$probe" ) 2>/dev/null; then
    rm -f "$probe"
    pass "Google Drive RimeSync directory is writable"
  else
    fail "Google Drive RimeSync directory is NOT writable: $sync_dir"
  fi

  # Verify Squirrel --sync itself refreshes custom_dicts_backup/ when Squirrel is running
  local backup_root="$sync_dir/custom_dicts_backup"
  local uid
  uid="$(id -u)"
  if pgrep -u "$uid" -x Squirrel >/dev/null 2>&1; then
    local test_rel="en_dicts/cn_en.txt"
    local live_src="$RIME_USER_DIR/$test_rel"
    local live_dst="$backup_root/$test_rel"
    local saved_copy="$TMP_WORK/cn_en.txt.saved"
    if [[ -f "$live_dst" ]]; then
      cp -f "$live_dst" "$saved_copy"
      rm -f "$live_dst"
    fi
    "$INSTALL_APP/Contents/MacOS/Squirrel" --sync
    local waited=0 refreshed=false
    while ((waited < 50)); do
      if [[ -f "$live_dst" ]] && cmp -s "$live_src" "$live_dst"; then
        refreshed=true
        break
      fi
      sleep 0.1
      waited=$((waited + 1))
    done
    if [[ "$refreshed" == true ]]; then
      pass "Live Squirrel --sync refreshed custom_dicts_backup/$test_rel byte-for-byte"
    else
      if [[ -f "$saved_copy" && ! -f "$live_dst" ]]; then
        cp -f "$saved_copy" "$live_dst"
      fi
      fail "Live Squirrel --sync did not refresh custom_dicts_backup/$test_rel within 5s"
    fi
  else
    fail "Live Squirrel process not running; cannot verify Squirrel --sync live refresh"
  fi

  # Verify RimeSync/<installation_id>/ top-level config/phrase files match ~/Library/Rime/ byte-for-byte
  # (Poll briefly in case the live Squirrel --sync maintenance thread above is still flushing files.)
  if [[ -n "$install_id" && -d "$sync_dir/$install_id" ]]; then
    local sync_cfg cfg_ok=false cfg_checked=0 wait_cfg=0
    while ((wait_cfg < 30)); do
      cfg_ok=true
      cfg_checked=0
      for sync_cfg in default.custom.yaml rime_ice.schema.yaml custom_phrase.txt personal_phrases.txt squirrel.custom.yaml; do
        local src="$RIME_USER_DIR/$sync_cfg"
        local dst="$sync_dir/$install_id/$sync_cfg"
        if [[ -f "$src" && -f "$dst" ]] && cmp -s "$src" "$dst"; then
          cfg_checked=$((cfg_checked + 1))
        else
          cfg_ok=false
        fi
      done
      [[ "$cfg_ok" == true ]] && break
      sleep 0.1
      wait_cfg=$((wait_cfg + 1))
    done
    if [[ "$cfg_ok" == true ]]; then
      pass "RimeSync/$install_id/ matches all $cfg_checked top-level config/phrase files byte-for-byte"
    else
      for sync_cfg in default.custom.yaml rime_ice.schema.yaml custom_phrase.txt personal_phrases.txt squirrel.custom.yaml; do
        local src="$RIME_USER_DIR/$sync_cfg"
        local dst="$sync_dir/$install_id/$sync_cfg"
        if ! { [[ -f "$src" && -f "$dst" ]] && cmp -s "$src" "$dst"; }; then
          fail "RimeSync/$install_id/$sync_cfg missing or differs from ~/Library/Rime/$sync_cfg"
        fi
      done
    fi
  else
    fail "RimeSync installation directory missing (install_id='$install_id')"
  fi

  local rel backup_ok=true backup_checked=0
  for rel in \
    "cn_dicts/domain_tech_vp.dict.yaml" \
    "en_dicts/en_domain.dict.yaml" \
    "en_dicts/en_ext.dict.yaml" \
    "en_dicts/en.dict.yaml" \
    "en_dicts/cn_en.txt"; do
    local src="$RIME_USER_DIR/$rel"
    local dst="$backup_root/$rel"
    if [[ -f "$src" && -f "$dst" ]] && cmp -s "$src" "$dst"; then
      backup_checked=$((backup_checked + 1))
    else
      fail "custom_dicts_backup out of sync or missing: $rel"
      backup_ok=false
    fi
  done
  if [[ "$backup_ok" == true ]]; then
    pass "Google Drive custom_dicts_backup matches all $backup_checked custom dict files"
  fi
}

main() {
  local target="${1:-all}"
  case "$target" in
    all)
      run_bundle_checks
      run_swift_unit_tests
      run_rime_typing_and_bench
      run_sync_checks
      ;;
    --only)
      local section_name="${2:-}"
      case "$section_name" in
        bundle) run_bundle_checks ;;
        swift) run_swift_unit_tests ;;
        rime) run_rime_typing_and_bench ;;
        sync) run_sync_checks ;;
        *)
          echo "Usage: $0 [--only bundle|swift|rime|sync]" >&2
          exit 2
          ;;
      esac
      ;;
    -h|--help)
      echo "Usage: $0 [--only bundle|swift|rime|sync]"
      exit 0
      ;;
    *)
      echo "Usage: $0 [--only bundle|swift|rime|sync]" >&2
      exit 2
      ;;
  esac

  printf '\n========================================\n'
  printf 'TOTAL: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
  printf '========================================\n'
  ((FAIL_COUNT == 0))
}

main "$@"
