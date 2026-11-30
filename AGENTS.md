# AGENTS.md — Squirrel Local macOS Customization Guide

This repository is a personal ultra-low-latency macOS customization of [rime/squirrel](https://github.com/rime/squirrel) (`master` tracks upstream; local customization branch: `personal-fast-macos`).

## 1. Host Environment & Deployment Target

- **OS / Arch**: macOS 15.8.3 Sequoia (`24H241`), Apple Silicon (`arm64`).
- **Toolchain**: Apple Command Line Tools (`swiftc` Swift 6.1.2, `clang`, `lipo`, `codesign`, `iconutil`, `plutil`, `PlistBuddy`, `lsregister`). **Xcode.app is NOT installed** — do not invoke `xcodebuild`.
- **Installed App Path**: `~/Library/Input Methods/Squirrel.app` (user domain; **no `sudo` required**).
- **User Rime Directory**: `~/Library/Rime/` (symlinked/compiled schemas, dicts, octagram `.gram` model).
- **Google Drive Sync Directory**: `/Users/lan/Library/CloudStorage/GoogleDrive-lanbipu@gmail.com/我的云端硬盘/RimeSync` (configured via `sync_dir` in `~/Library/Rime/installation.yaml`).
- **Repository Root**: `/Users/lan/Documents/vibecoding/IT/squirrel`.
- **Architecture Companion**: See [SKILL.md](SKILL.md) for general Squirrel IMK/librime dataflow and coding conventions.

---

## 2. Everyday Commands

```bash
# Full native arm64 compile, thin bundle assembly, inside-out ad-hoc codesign,
# atomic deploy to ~/Library/Input Methods/Squirrel.app, LaunchServices registration,
# and rime_deployer --build:
./scripts/build-deploy-local.sh

# Build & verify build/arm64/Squirrel.app only (no deploy):
./scripts/build-deploy-local.sh --build-only

# Deploy AND flush macOS icon/IMK agent caches (use whenever icon/Info.plist assets change):
./scripts/build-deploy-local.sh --flush-icons

# Full regression, Swift Core+UI unit tests, live icon-split verification,
# Rime typing/domain/octagram accuracy, latency/RSS benchmark, and Google Drive sync check:
./scripts/test-local.sh

# Run a single verification section:
./scripts/test-local.sh --only bundle   # or: swift | rime | sync

# Runtime control of the deployed Squirrel.app:
"$HOME/Library/Input Methods/Squirrel.app/Contents/MacOS/Squirrel" --reload
"$HOME/Library/Input Methods/Squirrel.app/Contents/MacOS/Squirrel" --sync
"$HOME/Library/Input Methods/Squirrel.app/Contents/MacOS/Squirrel" --quit
"$HOME/Library/Input Methods/Squirrel.app/Contents/MacOS/Squirrel" --getascii
```

---

## 3. Source Code Optimizations & Fixes (vs. Upstream `rime/squirrel`)

All Swift and build customizations live in `sources/`, `resources/`, `Makefile`, and `scripts/`:

- **`sources/Main.swift`**:
  - Resolves `appDir` dynamically from `Bundle.main.bundleURL` when running inside a `.app` bundle (so user-domain `~/Library/Input Methods/Squirrel.app` registers itself instead of hardcoded `/Library/Input Methods/Squirrel.app`).
  - Calls `rimeAPI.finalize()` cleanly after `--build`.
  - Runs `problematicLaunchDetected()` **before** creating `IMKServer`/`NSApplication`, keeps `(server, delegate)` alive via `withExtendedLifetime`, and shuts down Rime via `delegate.shutdownRime()`.
- **`sources/SquirrelApplicationDelegate.swift`**:
  - Moves `setupRime()`, `startRime(fullCheck: false)`, and `loadSettings()` into `applicationWillFinishLaunching`, sets `UNUserNotificationCenter.current().delegate = self`, and fixes notification authorization/delivery race.
  - Defers `updateController` (`lazy var`) to `applicationDidFinishLaunching` so Sparkle never blocks startup.
  - Adds idempotent `shutdownRime()` (`isRimeRunning` guard), `loadedSchemaID` deduplication, proper removal of `workspaceObservers` and `distributedObservers`, `clearLaunchRecord()` on clean exit, and zero-alloc main-thread fast path in `updateStatusIcon` gated by `showStatusIcon`.
- **`sources/SquirrelInputController.swift`**:
  - Masks `modifierFlags` with `.deviceIndependentFlagsMask`; caches `lastClientObject` to avoid repeated `bundleIdentifier()` IPC per keystroke; keeps `panel.inputController` synchronized.
  - Translates per-flag modifier keycodes via `SquirrelKeycode.modifierKeycode(for:eventKeyCode:)` (fixes remote-desktop `keyCode == 0` and right-side modifiers); skips redundant `rimeUpdate()` on pure Command modifier transitions.
  - Fixes UTF-8 boundary safety in `moveCaret` via `safeIndex(in:utf8Offset:)`.
  - Caches `syncedLinear` / `syncedVertical` layout options; uses zero-heap `withUnsafeTemporaryAllocation` for `get_current_schema`; detaches `notificationObservers` in `deinit`.
  - Supports clearing reserved comment highlights on empty property values; guards `if panel.isVisible && !panel.isShowingStatusMessage { panel.hide() }` so modifier release never dismisses active status toasts.
- **`sources/MacOSKeyCodes.swift`**:
  - Fixes symmetric CapsLock + Shift case mapping (`keychar.isUppercase && (shift == caps)` -> lowercase).
  - Replaces `modifierKeycodes`/`inferModifierKeycode` with `modifierKeycode(for:eventKeyCode:)`.
- **`sources/BridgingFunctions.swift`**:
  - Eliminates heap allocation/memset in `DataSizeable.rimeStructInit()` by using stack `Self()` and fixes `data_size` calculation (`MemoryLayout<Self>.size - MemoryLayout<Int32>.size`).
  - Frees prior C string before overwriting in `setCString(_:to:)`.
- **`sources/ReservedProperty.swift`**:
  - Escapes `#` to `%23` before `URLComponents` query parsing so hex color payloads are not truncated as URL fragments.
- **`sources/InputSource.swift`**:
  - Replaces stale `lazy var inputSources` with fresh `fetchInputSources()`; replaces `unsafeBitCast` with safe `Unmanaged<CFString>` / `Unmanaged<CFBoolean>`.
  - Unconditionally calls `TISRegisterInputSource(SquirrelApp.appDir as CFURL)` with status reporting and improves `select` diagnostics.
- **`sources/SquirrelConfig.swift`**:
  - Replaces untyped `[String: Any]` cache with typed caches (`boolCache`, `doubleCache`, `stringCache`, `colorCache`, `appOptionsCache`) supporting negative (`nil`) caching.
  - Keys `colorCache` by `(option, colorSpace)` so `sRGB` and `displayP3` never cross-contaminate; ensures malformed local color strings do **not** fall through to `baseConfig`; guards all reads on `isOpen` and clears caches on `close()`.
- **`sources/SquirrelTheme.swift`**:
  - Pre-parses `candidateFormat` into `candidateFormatSegments` (eliminates regex work on every candidate draw) and caches `decodeFonts` per font string.
  - Adds optional `style/border_line_width` (enabling `0.5pt` hairline rim even with negative `border_height`) and `style/linear_separator`.
  - Upgrades `native` defaults (`nativeBackgroundColor`, `nativeBorderColor`, `selectedContentBackgroundColor`, `alternateSelectedControlTextColor`) and uses safe `usingColorSpace` in `blendColor`.
- **`sources/SquirrelView.swift`**:
  - Migrated from `draw(_:)` to **`wantsUpdateLayer = true` + `updateLayer()`** with persistent `CAShapeLayer` sublayers (**zero backing bitmap** allocation) and explicit Retina `contentsScale` synchronization (`updateLayerContentsScale()`).
  - O(1) `contentRect` via TextKit 2 `usageBoundsForTextContainer`.
  - Wraps `.cgColor` resolution in `drawingAppearance.performAsCurrentDrawingAppearance` (fixing Light/Dark dynamic `native` color resolution) and refreshes `native` accent changes in `viewDidChangeEffectiveAppearance()`.
  - Sets `outerInset = 0` when `hilitedCornerRadius == 0` so selected highlights extend flush to outer edges (clipped by `panelLayerMask`), renders `borderLayer` on top, and handles `NSNotFound` safely in `click(at:)`.
- **`sources/SquirrelPanel.swift`**:
  - Changes `inputController` to `weak` (breaks retain cycle); exposes `hasPendingStatusMessage` and `isShowingStatusMessage`.
  - Deduplicates `invalidateShadow()` via `ShadowSignature`, clamps `selRange`, tracks `pressedIndex`, rounds/ceils `panelRect` to integral coordinates, and guards `orderOut`.
- **`sources/Squirrel-Bridging-Header.h`**:
  - Imports `<rime_api.h>` alongside `<rime_api_stdbool.h>` and `<rime/key_table.h>`.
- **`Makefile`**:
  - Stages `Squirrel.app` in `mktemp -d` outside `$(DSTROOT)` and swaps atomically via `mv` in `install-debug` / `install-release`.

---

## 4. UI & Native Icon-Split Architecture

### 1:1 macOS Sequoia Candidate Window (`macos_light` / `macos_dark`)
- Configured in `~/Library/Rime/squirrel.custom.yaml`:
  - Auto-switches `macos_light` / `macos_dark` with system appearance.
  - **Exact `28pt` sleek height**: `corner_radius: 7`, `hilited_corner_radius: 0`, `border_height: -4`, `border_width: 1`, `border_line_width: 0.5`, `linear_separator: '   '`.
  - **Flush full-bleed Apple Blue highlight**: `#0069DC` (`0xDC6900`) light / `#0A64DC` (`0xDC640A`) dark with pure `#FFFFFF` text and label, clipped cleanly by `panelLayerMask` on outer corners and straight-cut on inner edges.
  - **Zero stutter**: `translucency: false`, `shadow_size: 0` (retains native macOS window drop shadow without WindowServer blur), `wantsUpdateLayer = true` (zero backing bitmap), `PingFang SC-Regular` 16pt + `.AppleSystemUIFont` 10pt.

### Native Multi-Representation TIFF Icon Split (`resources/squirrel_hans.tiff`)
- **Top macOS Menu Bar**: shows Squirrel's rounded-square **`ㄓ`** template icon (`resources/rime.pdf` geometry).
- **Floating Blue Cursor Caps Lock Pill**: shows macOS native pure white **`拼`** directly on the blue capsule with **zero outer white square** (matching `SCIM.ITABC` pixel-for-pixel).
- **How it works cleanly on macOS 15.8.3 (zero SIP/private hacks)**:
  1. Both `TextInputMenuAgent` and `CursorUIViewService` read the same `NSImage` from `tsInputModeMenuIconFileKey` (`squirrel_hans.tiff`, `TISIconIsTemplate: true`).
  2. `HIToolbox` (`TISCreateBundleImageInfoWithCallback`) only clamps `img.size` to `(16, 16)` if a bitmap rep has exact size `(16.0, 16.0)`. `squirrel_hans.tiff` stores `ㄓ` reps at `16.225pt` (`16/32/48px` @ `71/142/213 DPI`) and `拼` reps at `30×16pt` (`30×16 / 60×32 / 90×48px` @ `72/144/216 DPI`), preserving `img.size = (30, 16)`.
  3. `TextInputMenuUI` (`createAlignedImageWithIconWidth(img, 22.0)`) sees `W > 22` and draws into `16×16pt` square -> `NSImage.bestRepresentation` selects **`ㄓ`**.
  4. `KeyboardLayouts` (`KLInputSourceIconManager.indicatorImageForInputSource:`) draws at intrinsic `30×16pt` onto a `30×23pt` template image -> `NSImage.bestRepresentation` selects pure black-on-transparent **`拼`** (tinted pure white on the blue cursor pill).
- `resources/rime.pdf` (`Squirrel.Hant` + `RimeIcon.icns`) and `resources/pinyin.pdf` (pure vector `拼` glyph source) remain in `resources/`.

---

## 5. Bundle & Rime Configuration Layout

### Thin `arm64` App Bundle (`scripts/build-deploy-local.sh`)
- Compiled with `swiftc -O -whole-module-optimization -swift-version 5 -enable-bare-slash-regex -target arm64-apple-macosx15.0`.
- Contains thin `arm64` copies of `Squirrel`, `librime.1.dylib`, `rime_deployer`, `rime_dict_manager`, and **`Contents/Frameworks/rime-plugins/librime-octagram.dylib` ONLY** (excludes unused `librime-lua.dylib` and `librime-predict.dylib` for zero Lua startup cost/noise; repo `lib/` & `bin/` remain untouched universal binaries).
- Strips `Sparkle.framework/{Headers,PrivateHeaders,Modules}`, sets `SUEnableAutomaticChecks=false`, and **deletes `SUFeedURL`** in the built bundle's `Info.plist` (while keeping repo `resources/Info.plist` minimal) so update checks cannot overwrite this custom build.

### Pure C++ Rime Stack (`~/Library/Rime/`)
- **Schema**: `rime_ice` (pure C++, zero Lua, zero Emoji, `page_size: 5`).
- **Language Model (`librime-octagram`)**: `wanxiang-lts-zh-hans.gram` (`373 MB`, mmap read-only, ~`5 MB` private `phys_footprint`) enabled in `rime_ice.schema.yaml` (`collocation_max_length: 8`, `collocation_min_length: 2`, `collocation_penalty: -16`, `non_collocation_penalty: -6`, `weak_collocation_penalty: -100`, `rear_penalty: -20`; `translator`: `contextual_suggestions: true`, `max_homophones: 7`, `max_homographs: 7`).
- **Dictionaries** (`rime_ice.table.bin` = `17 MB`, `melt_eng.prism.bin` = `1.1 MB`):
  - Base `rime_ice` simplified dictionaries
  - `cn_dicts/domain_tech_vp.dict.yaml`: **761** curated Chinese terms across AI, Virtual Production, Unreal Engine, and IT
  - `melt_eng` + `en_dicts/en_domain.dict.yaml`: **721** English technical terms across AI/VP/UE/IT
  - `en_dicts/cn_en.txt`: mixed CN-EN terms (**+87** domain additions, 1,088 total; letter-only codes)
  - `custom_phrase.txt`: strictly clash-free acronyms/tokens (**+120** domain additions, 140 total: `cpu`, `gpu`, `rag`, `vllm`, `lora`, `rlhf`, `led`, `usd`, `exr`, `lut`, `icvfx`, `ocio`, `aces`, `ue`, `hlod`, `vsm`, `mrq`, `pcg`, `vcam`, `ndisplay`, `livelink`, `grpc`, `docker`, etc.)
- **Input Switching**: `good_old_caps_lock: true`, `Shift_L`/`Shift_R: noop` (pairs with macOS native Caps Lock `ABC <-> Squirrel`), **zero `ascii_mode: true` in `app_options`** (only 8 client compatibility entries for Terminal, iTerm2, Alacritty, MacVim, Emacs, Chrome, Edge, Telegram).
- **Cloud Sync**: `installation.yaml` preserves `installation_id: "9332b661-fa88-4cc6-b68a-0727e379fb7c"` and sets `sync_dir: "/Users/lan/Library/CloudStorage/GoogleDrive-lanbipu@gmail.com/我的云端硬盘/RimeSync"` (syncs 10 user config/userdb files; excludes `.gram`).

---

## 6. Critical Operational Invariants & Traps

1. **NEVER deploy with non-atomic `cp -R` directly into `~/Library/Input Methods/`**:
   - `imklaunchagent` watches `~/Library/Input Methods/`. If `cp -R` creates `Squirrel.app/` before `Contents/Info.plist` exists, `imklaunchagent` calls `CFBundleCreate` on the incomplete bundle and permanently caches `CFBundleGetIdentifier == NULL` for that URL path in process memory — causing `LaunchInputMethod() Error, status=-50` and `NO Endpoint` on every activation until `imklaunchagent` restarts.
   - **Always** deploy via `./scripts/build-deploy-local.sh`, which stages in `mktemp -d` outside `Input Methods` and swaps atomically with `mv`.
2. **Keep LaunchServices registration singular**:
   - Always unregister `build/arm64/Squirrel.app` (`lsregister -u`) and register only `~/Library/Input Methods/Squirrel.app` (`lsregister -f` + `Squirrel --register-input-source`).
3. **Flushing macOS icon caches after icon/plist changes**:
   - `CursorUIViewService` and `TextInputSwitcher` ignore `SIGTERM` and retain unlinked icon files mapped in RAM. Use `./scripts/build-deploy-local.sh --flush-icons` (sends `SIGTERM` to user-owned `TextInputMenuAgent` & `imklaunchagent`, `SIGKILL` to user-owned `CursorUIViewService` & `TextInputSwitcher`; `launchd` respawns them cleanly on demand).
4. **macOS 15 `TISEnableInputSource` limitation**:
   - macOS 15 restricts programmatic enabling of third-party input sources; on a fresh machine, enable Squirrel once in *System Settings -> Keyboard -> Input Sources*. `TISRegisterInputSource` and `TISSelectInputSource` work normally.
5. **Squirrel YAML color byte order is BGR (`0xBBGGRR` / `0xAABBGGRR`)**:
   - Example: RGB `#0069DC` is written `0xDC6900` in `squirrel.custom.yaml`.
6. **Never hijack common Chinese pinyin or initials in `custom_phrase.txt` or `cn_en.txt`**:
   - Never bind codes like `ai` (爱), `lu` (路), `de` (的), `he` (和), `ma` (吗), `hdr` (很多人), `sql` (失去了), `ssh` (事实), `sdk` (速度快), `dcc` (多层次), `cg` (成功), `mrg` (没人敢), `mini` (迷你), `cuda` (粗大).
   - `speller/alphabet` contains letters only (`a-zA-Z`) — never put digits in `en_dicts/cn_en.txt` codes.
7. **Clean `${TMPDIR}squirrel_launch.json` after rapid dev restarts**:
   - `SquirrelApplicationDelegate.problematicLaunchDetected()` writes `${TMPDIR}squirrel_launch.json` to catch crash loops; both `build-deploy-local.sh` and `test-local.sh` clean it up so dev loops never false-trigger.
8. **Keep tests isolated from user's live `rime_ice.userdb`**:
   - `scripts/test-local.sh` runs its C/Swift harnesses against temporary `user_data_dir` directories with read-only symlinks so real user frequency history is never polluted.

---

## 7. Measured Verification Baseline

Measured on macOS 15.8.3 (`arm64`) against deployed `~/Library/Input Methods/Squirrel.app` with `librime-octagram.dylib` + `wanxiang-lts-zh-hans.gram` via `./scripts/test-local.sh`:

| Metric / Suite | Measured Result |
| --- | --- |
| Deployed `Squirrel.app` size | **21 MB** (`Frameworks/` `6.6 MB`, `rime-plugins/librime-octagram.dylib` `300 KB`, `MacOS/` `872 KB`) |
| `codesign --verify --deep --strict` | Valid on disk, single LaunchServices registration, `SUFeedURL` absent, `SUEnableAutomaticChecks=false` |
| Live Icon Split (`TextInputMenuUI` + `KeyboardLayouts`) | Menu bar **`ㄓ`** (`IoU=0.881`, `812 px`), Cursor pill **`拼`** (`IoU=1.000`, `248 px` vs SCIM `260 px`) |
| Swift Core + UI Unit Tests | **67 / 67 PASS** (`0` failures) |
| Rime Typing + Domain + No-Hijack + Octagram | **144 / 144 PASS** (32 base + 103 domain/no-hijack + 9 octagram long sentences) |
| `initialize()` Latency | Cold **3.90 ms** · Warm avg **0.23 ms** (`0.20..0.31 ms`) |
| Memory Footprint | Private `phys_footprint`: **5.06 MB** (Max RSS incl. mmap'd `373 MB` `.gram`: `269.56 MB`) |
| `normal_zh` (1,845 keys) | avg **52.1 µs** · p50 **41.3 µs** · p95 **115.4 µs** · max **375.5 µs** |
| `short_initials` (620 keys) | avg **71.0 µs** · p50 **66.5 µs** · p95 **130.2 µs** · max **165.2 µs** |
| `pure_en` (920 keys) | avg **142.5 µs** · p50 **71.6 µs** · p95 **466.7 µs** · max **1.12 ms** |
| `mixed_zh_en` (700 keys) | avg **104.2 µs** · p50 **53.9 µs** · p95 **413.9 µs** · max **477.9 µs** |
| `domain_terms` (1,044 keys) | avg **105.8 µs** · p50 **55.2 µs** · p95 **390.2 µs** · max **757.4 µs** |
| `long_sentences` (964 keys) | avg **504.2 µs** · p50 **262.0 µs** · p95 **1.81 ms** · max **3.15 ms** |
| `worst_case_long` (543 keys) | avg **921.1 µs** · p50 **304.0 µs** · p95 **3.27 ms** · max **4.18 ms** (<½ of a 120Hz frame) |
| Google Drive Sync (`Squirrel --sync`) | Verified live write to `RimeSync/9332b661-fa88-4cc6-b68a-0727e379fb7c/` (10 files, `.gram` excluded) |
