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
# rime_deployer --build, and Google Drive custom_dicts_backup/ sync:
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
  - Calls `rimeAPI.finalize()` cleanly after `--build`; warns on `stderr` for `--reload` and `--sync` if no other running `Squirrel` instance is found via `NSRunningApplication.runningApplications(withBundleIdentifier:)`.
  - Runs `problematicLaunchDetected()` **before** creating `IMKServer`/`NSApplication`, keeps `(server, delegate)` alive via `withExtendedLifetime`, and shuts down Rime via `delegate.shutdownRime()`.
- **`sources/SquirrelApplicationDelegate.swift`**:
  - Moves `setupRime()`, `startRime(fullCheck: false)`, and `loadSettings()` into `applicationWillFinishLaunching`, sets `UNUserNotificationCenter.current().delegate = self`, and fixes notification authorization/delivery race.
  - Adds `hasUpdateFeed` gate checking non-empty `SUFeedURL` in `Info.plist`: skips instantiating `updateController` (`lazy var`) in `applicationDidFinishLaunching`, early-returns in `checkForUpdates()`, and skips Sparkle notification actions when disabled.
  - Hides the candidate panel (`panel?.hide()`) at the start of both `deploy()` and `syncUserData()`, and mirrors the 5 custom/modified dict files atomically to `<sync_dir>/custom_dicts_backup/` inside `syncUserData()` on a serial utility queue (skipping byte-identical files and handling unmounted cloud drives safely).
  - Adds `hasSchemaStyleOverride` tracking alongside `loadedSchemaID` deduplication so schemas without a `style:` section (such as `rime_ice`) skip redundant `SquirrelTheme` rebuilds and font re-decoding on first keystroke, while restoring base settings when leaving a schema with `style:` overrides.
  - Keeps `NSWorkspace.willPowerOffNotification` synchronous (`queue: nil`) during logout/shutdown and dispatches `distributedObservers` on `queue: .main`.
  - Adds idempotent `shutdownRime()` (`isRimeRunning` guard), `isRimeRunning`-guarded `cleanup_all_sessions()` in `applicationShouldTerminate`, proper removal of `workspaceObservers` and `distributedObservers`, `clearLaunchRecord()` on clean exit, and zero-alloc main-thread fast path in `updateStatusIcon` gated by `showStatusIcon`.
- **`sources/SquirrelInputController.swift`**:
  - Masks `modifierFlags` with `.deviceIndependentFlagsMask`; syncs all 5 hardware modifier flags (`.capsLock`, `.shift`, `.control`, `.option`, `.command`) from `CGEventSource.flagsState(.combinedSessionState)` in `activateServer(_:)` and resets `lastModifiers = []` in `deactivateServer(_:)`.
  - Caches `lastClientObject` to avoid repeated `bundleIdentifier()` IPC per keystroke; tracks `appliedAppOptionDefaults` so switching away from an app with `app_options` cleanly restores prior values without clobbering unrelated session options; keeps `panel.inputController` synchronized.
  - Translates per-flag modifier keycodes via `SquirrelKeycode.modifierKeycode(for:eventKeyCode:)` (fixes remote-desktop `keyCode == 0` and right-side modifiers); tracks `anyHandled` in `.flagsChanged` so unhandled pure Command transitions skip redundant `rimeUpdate()` while Command-bound schemas still refresh UI; skips redundant `rimeUpdate()` on idle unhandled `.keyDown` events (never applied to `.flagsChanged`).
  - Fixes UTF-8 boundary safety in `moveCaret` and `rimeUpdate` via `internal static func safeIndex(in:utf8Offset:)`.
  - Deduplicates `syncedLinear`, `syncedVertical`, and `syncedSoftCursor` (eliminating duplicate `updated option: soft_cursor` per new session); uses zero-heap `withUnsafeTemporaryAllocation` for `get_current_schema`; hides *Check for updates...* in `menu()` when `!hasUpdateFeed`; detaches `notificationObservers` in `deinit`.
  - Stages incoming reserved comment updates in `pendingReservedComments` applied cleanly inside `rimeUpdate()` (supporting empty-value clearing without leaking stale highlights across consecutive keystrokes); guards `if panel.isVisible && !panel.isShowingStatusMessage { panel.hide() }` so modifier release never dismisses active status toasts.
- **`sources/MacOSKeyCodes.swift`**:
  - Fixes symmetric CapsLock + Shift case mapping (`keychar.isUppercase && (shift == caps)` -> lowercase).
  - Replaces `modifierKeycodes`/`inferModifierKeycode` with `modifierKeycode(for:eventKeyCode:)`.
- **`sources/BridgingFunctions.swift`**:
  - Eliminates heap allocation/memset in `DataSizeable.rimeStructInit()` by using stack `Self()` and fixes `data_size` calculation (`MemoryLayout<Self>.size - MemoryLayout<Int32>.size`).
  - Frees prior C string before overwriting in `setCString(_:to:)`.
- **`sources/ReservedProperty.swift`**:
  - Parses query-string payloads via `URLComponents()` + `comps.query = raw`, preserving `#`, spaces, and UTF-8 without fragment truncation or `%2523` double-encoding.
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
  - Migrated from `draw(_:)` to **`wantsUpdateLayer = true` + `updateLayer()`** with persistent `CAShapeLayer` sublayers (**zero backing bitmap** allocation) and stored `managedLayers` for zero-allocation Retina `contentsScale` synchronization (`updateLayerContentsScale()`).
  - O(1) `contentRect` via TextKit 2 `usageBoundsForTextContainer`.
  - Wraps `.cgColor` resolution in `drawingAppearance.performAsCurrentDrawingAppearance` (fixing Light/Dark dynamic `native` color resolution) and refreshes `native` accent changes in `viewDidChangeEffectiveAppearance()`.
  - Sets `outerInset = 0` when `hilitedCornerRadius == 0` for both candidates and `highlightedPreedit` so selected highlights extend flush to outer edges (clipped by `panelLayerMask`), clamps/orients insets (`>= 0` + vertical axis swap) in `carveInset(rect:theme:)`, renders `borderLayer` on top, and handles `NSNotFound` safely in `click(at:)`.
- **`sources/SquirrelPanel.swift`**:
  - Changes `inputController` to `weak` (breaks retain cycle); starts `back.isHidden = true` on init so `NSVisualEffectView` is never briefly active when `translucency == false`; exposes `hasPendingStatusMessage` and `isShowingStatusMessage`.
  - Calls `view.displayIfNeeded()` synchronously **before** `orderFront(nil)` so `wantsUpdateLayer` `CAShapeLayer` paths and `backgroundHitPath` are populated on the very first frame and on resize, then conditionally runs `invalidateShadow()` (deduplicated via `ShadowSignature`) after `orderFront(nil)`.
  - Skips NFC normalization (`precomposedStringWithCanonicalMapping`) on ASCII strings via `normalizedNFC`, prefers `NSScreen.main` when `position == .zero` in `currentScreen()`, clamps `selRange`, tracks `pressedIndex`, rounds/ceils `panelRect` to integral coordinates, and guards `orderOut`.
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
- Compiled with `swiftc -O -whole-module-optimization -swift-version 5 -enable-bare-slash-regex -target arm64-apple-macosx15.0` and `LSMinimumSystemVersion=15.0`.
- Contains strictly thin `arm64` Mach-O binaries (**10 / 10**, verified via automated Mach-O sweep): `Squirrel`, `librime.1.dylib`, `rime_deployer`, `rime_dict_manager`, **`Contents/Frameworks/rime-plugins/librime-octagram.dylib` ONLY** (excludes unused `librime-lua.dylib` and `librime-predict.dylib`), plus all 5 `Sparkle.framework` binaries (`Sparkle`, `Autoupdate`, `Updater`, `Downloader.xpc`, `Installer.xpc` thinned in staging to **1.9 MB**; repo `lib/`, `bin/`, and `Frameworks/` remain untouched universal binaries).
- Strips `Sparkle.framework/{Headers,PrivateHeaders,Modules}`, omits unused `pinyin.pdf` from `Contents/Resources/` (kept in repo `resources/`), signs inside-out via `Sparkle.framework/Versions/Current`, sets `SUEnableAutomaticChecks=false`, and **deletes `SUFeedURL`, `SUEnableInstallerLauncherService`, and `SUPublicEDKey`** from the built bundle's `Info.plist` (while keeping repo `resources/Info.plist` minimal) so update checks cannot overwrite this custom build.
- Hardened rollback-safe deploy flow: safe `TMPDIR` fallback (`getconf DARWIN_USER_TEMP_DIR` / `/tmp`), global `STAGE_DIR` `EXIT` cleanup trap, `SIGKILL` escalation if a running `Squirrel` survives `--quit`/`SIGTERM`, backup-and-rollback atomic swap (`$STAGE_DIR/Squirrel.app.bak`), and automatic Google Drive `custom_dicts_backup/` sync after `rime_deployer --build`.

### Pure C++ Rime Stack (`~/Library/Rime/`)
- **Schema**: `rime_ice` (pure C++, zero Lua, zero Emoji, `page_size: 5`, `melt_eng/enable_completion: true` + `melt_eng/enable_user_dict: true` + `disable_user_dict_for_patterns: ["^.{1,3}$"]`, and `editor/bindings: Control+Shift+BackSpace: delete_candidate`).
- **Switcher, Punctuation & Recognizer (`default.custom.yaml`)**:
  - `punctuator/full_shape` includes `punctuation:/full_shape` (full-width Chinese punctuation for `,.?!()[]"'` with zero `missing punctuation mapping` warnings).
  - `switcher/save_options` narrowed to `[ascii_punct]` so new sessions cleanly reset `traditionalization: 0` and `full_shape: 0` while persisting `ascii_punct`.
  - `recognizer/patterns/path` narrowed to `"^/\\S*$"` (handles `/tmp/test` and `~/Library/Rime` cleanly since `~` commits via `half_shape` before `/`).
- **Language Model (`librime-octagram`)**: `wanxiang-lts-zh-hans.gram` (`373 MB`, mmap read-only) enabled in `rime_ice.schema.yaml` (`collocation_max_length: 8`, `collocation_min_length: 2`, `collocation_penalty: -16`, `non_collocation_penalty: -6`, `weak_collocation_penalty: -100`, `rear_penalty: -20`; `translator`: `contextual_suggestions: true`, `max_homophones: 7`; unused `max_homographs` removed).
  - *Live verification note*: `rime.squirrel.INFO` logs `loaded plugin: octagram`, while `librime-octagram.dylib`'s separate uninitialized glog writes `use grammar:` / `gram_db.cc` lines to stderr (`/dev/null` under `launchd`). Verify live `.gram` mmap on a running `Squirrel` process (after typing) with `lsof -p <pid> | grep -E 'wanxiang-lts-zh-hans\.gram|librime-octagram'` and `vmmap -summary <pid>`.
- **Dictionaries** (`rime_ice.table.bin` = `16.88 MB`, `melt_eng.prism.bin` = `930 KB`; unused `cn_dicts/ext.dict.yaml` deleted):
  - Base `rime_ice` simplified dictionaries (`cn_dicts/{8105,base,others}.dict.yaml`)
  - `cn_dicts/domain_tech_vp.dict.yaml`: **1,069** curated Chinese terms across AI, AIGC (Chinese brands like `即梦`/`可灵`/`智谱清影`/`通义万相`/`海螺视频` & creative/video/audio/VFX workflows including `焦外虚化`/`调色师`/`合成师`/`星流画布`/`灰片`/`抠像`, polyphone `伽马曲线`), Virtual Production, Unreal Engine, and IT (homophone-guarded so everyday words like `轻盈`/`坚硬`/`生疏`/`描画`/`浑圆`/`万象`/`孔径`/`不振` are never hijacked)
  - `melt_eng` (`enable_completion: true`, `enable_user_dict: true`, `disable_user_dict_for_patterns: ["^.{1,3}$"]`) + `en_dicts/{en_domain,en_ext,en}.dict.yaml`: **1,318** custom English technical & AIGC tool/platform terms in `en_domain.dict.yaml` (zero digit codes, 100% pure lowercase `[a-z]+`, **1,318/1,318** reachable in `melt_eng`, accurate brand spellings like `FFmpeg`/`ESLint`/`Next.js`/`Node.js`/`Three.js`/`SQLx`/`eza`/`HTTPie`/`iZotope`/`Fly.io`/`Frame.io`/`Veed.io`/`Bolt.new`/`Babylon.js`, generic everyday English words protected in lowercase, capitalized software/tool defaults like `Linear`/`Cursor`/`Blender`/`Docker`/`Rust`/`Swift`). Single-syllable entries with stripped-alnum length `>=4` across all three `en_dicts/*.dict.yaml` files normalize column-2 codes to stripped lowercase (preserving column-1 display casing) so `TableTranslator::Memorize()` writes lowercase keys into `melt_eng.userdb` matching `UserDictionary::LookupWords()` case-sensitive lowercase prefix scans, while `disable_user_dict_for_patterns: ["^.{1,3}$"]` prevents 1–3 char hijacks (`co`/`hig`/`ant`).
  - `en_dicts/cn_en.txt`: mixed CN-EN terms (**1,208** total, incl. `API密钥`/`SSH密钥`; letter-only codes)
  - `custom_phrase.txt`: **107** strictly clash-free acronyms and Chinese-shadowed tech terms (43 redundant entries removed so `>=4`-char English terms learn naturally via `melt_eng.userdb`; 22 shadowed terms added incl. `SGLang`, `Flux`, `Coze`, `Helm`, `GPTQ`, `TMap`, `GLSL`, `FSDP`, `HDRI`, `RLAIF`, `WandB`, `Luma`, `CLIP`, `NATS`, `SAML`, `SSAO`, `GTAO`, `ATEM`, `MyPy`, `SQLx`, `SDXL`, `DLSS`; `Mac`/`Git`/`REST`/`RAW`/`HSV` retained)
- **Input Switching**: `good_old_caps_lock: true`, `Shift_L`/`Shift_R: noop` (pairs with macOS native Caps Lock `ABC <-> Squirrel`), **zero `ascii_mode: true` in `app_options`** (only 8 client compatibility entries for Terminal, iTerm2, Alacritty, MacVim, Emacs, Chrome, Edge, Telegram).
- **Cloud Sync**: `installation.yaml` preserves `installation_id: "9332b661-fa88-4cc6-b68a-0727e379fb7c"` and sets `sync_dir: "/Users/lan/Library/CloudStorage/GoogleDrive-lanbipu@gmail.com/我的云端硬盘/RimeSync"`. Both `Squirrel --sync` (via `SquirrelApplicationDelegate.syncUserData()`) and `scripts/build-deploy-local.sh` mirror the 5 custom/modified dict files (`cn_dicts/domain_tech_vp.dict.yaml`, `en_dicts/en_domain.dict.yaml`, `en_dicts/en_ext.dict.yaml`, `en_dicts/en.dict.yaml`, `en_dicts/cn_en.txt`) atomically to `$sync_dir/custom_dicts_backup/`, while `rimeAPI.sync_user_data()` syncs top-level configs, `custom_phrase.txt`, and `*.userdb.txt` snapshots (`rime_ice.userdb.txt` & `melt_eng.userdb.txt`) into `$sync_dir/9332b661-fa88-4cc6-b68a-0727e379fb7c/` (excluding `.gram`).

### New-Mac Restore Checklist
1. Install Apple Command Line Tools and clone this repository on branch `personal-fast-macos`.
2. Populate `~/Library/Rime/` with:
   - Upstream `rime_ice` base dictionaries (`cn_dicts/{8105,base,others}.dict.yaml`)
   - Octagram language model (`wanxiang-lts-zh-hans.gram`, `373 MB`)
   - Top-level configs & phrases from Google Drive `RimeSync/9332b661-fa88-4cc6-b68a-0727e379fb7c/` (`installation.yaml`, `default.custom.yaml`, `rime_ice.schema.yaml`, `rime_ice.dict.yaml`, `melt_eng.schema.yaml`, `melt_eng.dict.yaml`, `squirrel.custom.yaml`, `custom_phrase.txt`)
   - All 5 custom/modified dictionaries from Google Drive `RimeSync/custom_dicts_backup/` (`cn_dicts/domain_tech_vp.dict.yaml`, `en_dicts/{en_domain,en_ext,en}.dict.yaml`, `en_dicts/cn_en.txt`)
3. Run `./scripts/build-deploy-local.sh --flush-icons` to build/deploy `~/Library/Input Methods/Squirrel.app` and compile Rime tables via `rime_deployer --build`.
4. Enable **Squirrel** once in *System Settings -> Keyboard -> Input Sources* (macOS 15 `TISEnableInputSource` restriction), switch to Squirrel to launch it, and run `"$HOME/Library/Input Methods/Squirrel.app/Contents/MacOS/Squirrel" --sync` to merge `rime_ice.userdb.txt` & `melt_eng.userdb.txt` snapshots from `RimeSync`.
5. Run `./scripts/test-local.sh` to verify 100% pass across Bundle, Swift Core+UI, Rime, and Google Drive Sync suites.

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
6. **Never hijack common Chinese pinyin or initials in `custom_phrase.txt` or `cn_en.txt` (and keep `>=4`-char `en_dicts` codes lowercase)**:
   - Never bind codes like `ai` (爱), `lu` (路), `de` (的), `he` (和), `ma` (吗), `hdr` (很多人), `sql` (失去了), `ssh` (事实), `sdk` (速度快), `dcc` (多层次), `cg` (成功), `mrg` (没人敢), `mini` (迷你), `cuda` (粗大), or high-frequency 简拼 like `bug` (不过), `cli` (处理), `jit` (集团), `ndi` (年底), `dit` (地图), `pip` (批评), `nat` (那天), `sdi` (上帝), `dpo` (打破), `ppo` (婆婆), `sla` (沙拉).
   - `speller/alphabet` contains letters only (`a-zA-Z`) — never put digits in `en_dicts/en_domain.dict.yaml` or `en_dicts/cn_en.txt` codes.
   - Because `TableTranslator::Memorize()` stores raw column-2 codes while `UserDictionary::LookupWords()` scans case-sensitively on lowercase input, always keep column-2 codes of `>=4`-char `en_dicts/*.dict.yaml` entries in stripped lowercase (preserving column-1 casing) so English learning works for capitalized words.
7. **Clean `${TMPDIR}squirrel_launch.json` after rapid dev restarts**:
   - `SquirrelApplicationDelegate.problematicLaunchDetected()` writes `squirrel_launch.json` into the user temp dir to catch crash loops; both `build-deploy-local.sh` and `test-local.sh` clean it up using a safe `resolve_tmpdir` fallback (`$TMPDIR` -> `getconf DARWIN_USER_TEMP_DIR` -> `/tmp`) so dev loops never false-trigger even with `TMPDIR` unset.
8. **Keep tests isolated from user's live `*.userdb` (`rime_ice.userdb` & `melt_eng.userdb`)**:
   - `scripts/test-local.sh` runs its C/Swift harnesses against temporary `user_data_dir` directories that explicitly exclude all `*.userdb` (`rime_ice.userdb`, `melt_eng.userdb`) from symlinking, with fresh Rime sessions per section and `melt_eng` learning assertions running after benchmarks so live user databases are never locked or polluted and prior commits never bias octagram/latency benchmarks.

---

## 7. Measured Verification Baseline

Measured on macOS 15.8.3 (`arm64`) against deployed `~/Library/Input Methods/Squirrel.app` with `librime-octagram.dylib` + `wanxiang-lts-zh-hans.gram` + `melt_eng/enable_completion: true` + `melt_eng/enable_user_dict: true` + `disable_user_dict_for_patterns: ["^.{1,3}$"]` via `./scripts/test-local.sh` (**40 / 40** checks passed, `0` failed):

| Metric / Suite | Measured Result |
| --- | --- |
| Deployed `Squirrel.app` size | **20 MB** (`Frameworks/` `5.5 MB`, thin `arm64` `Sparkle.framework` `1.9 MB`, `librime-octagram.dylib` `300 KB`, `MacOS/` `892 KB`) |
| Live Deployed `Squirrel` Process | Cold-start `ABC -> Squirrel.Hans` clean, `librime-octagram.dylib` + `wanxiang-lts-zh-hans.gram` mmap'd, `vmmap` `phys_footprint` **16.2 MB**, `0` WARNING/ERROR in `rime.squirrel.INFO`, single `soft_cursor` log per session |
| Bundle & Signature Checks | `codesign --verify --deep --strict` valid, **10 / 10** Mach-O binaries strictly `arm64` (incl. all 5 Sparkle binaries), single LaunchServices registration, `LSMinimumSystemVersion=15.0`, `TISIconIsTemplate=true`, `SUFeedURL`/`SUEnableInstallerLauncherService`/`SUPublicEDKey` absent, `pinyin.pdf` absent, `SUEnableAutomaticChecks=false`, `melt_eng/enable_user_dict=true`, 6/6 `.lproj/*.strings` valid |
| Live Icon Split (`TextInputMenuUI` + `KeyboardLayouts`) | Menu bar **`ㄓ`** (`IoU=0.881`, `812 px`), Cursor pill **`拼`** (`IoU=1.000`, `248 px` vs SCIM `260 px`) |
| Swift Core + UI Unit Tests | **106 / 106 PASS** (`0` failures; incl. real `SquirrelPanel.load()`/`update()` 28pt `macos_light` synchronous `show()` + resize + hit-test, `hasUpdateFeed`/`menu()`, 5-modifier sync/reset, `app_options` reset, `hasSchemaStyleOverride`, `syncCustomDictsBackup`) |
| Rime Typing + Domain + Brand/Case + Octagram + `melt_eng` Learning/Guard/Delete + Switcher | **405 / 405 PASS** (`0` failures: 42 base/full-shape + 268 domain/brand/generic/tool/polyphone/no-hijack + 9 octagram long sentences + 83 `melt_eng` learning/1–3 char guard/`Control+Shift+BackSpace` delete/persistence + 3 switcher `save_options`/reset; `0` `missing punctuation mapping` warnings) |
| `initialize()` Latency | Cold **2.40 ms** · Warm avg **0.15 ms** (`0.14..0.16 ms`) |
| Isolated Harness Memory Footprint | Private `phys_footprint`: **10.25 MB** (Max RSS incl. mmap'd `373 MB` `.gram`: `281.38 MB`) |
| `normal_zh` (1,845 keys) | avg **25.7 µs** · p50 **15.5 µs** · p95 **74.2 µs** · max **335.0 µs** |
| `short_initials` (620 keys) | avg **36.3 µs** · p50 **27.2 µs** · p95 **73.7 µs** · max **203.3 µs** |
| `pure_en` (920 keys) | avg **125.9 µs** · p50 **46.5 µs** · p95 **440.7 µs** · max **1.15 ms** |
| `mixed_zh_en` (700 keys) | avg **83.2 µs** · p50 **32.8 µs** · p95 **382.0 µs** · max **463.5 µs** |
| `domain_terms` (1,044 keys) | avg **86.0 µs** · p50 **31.9 µs** · p95 **395.8 µs** · max **808.0 µs** |
| `long_sentences` (964 keys) | avg **506.8 µs** · p50 **258.5 µs** · p95 **1.87 ms** · max **3.20 ms** |
| `worst_case_long` (543 keys) | avg **926.6 µs** · p50 **290.1 µs** · p95 **3.34 ms** · max **4.25 ms** (~½ of a 120Hz frame) |
| Google Drive Sync (`Squirrel --sync` + `custom_dicts_backup/`) | Verified live `Squirrel --sync` refreshes `custom_dicts_backup/en_dicts/cn_en.txt` byte-for-byte, `RimeSync/9332b661-fa88-4cc6-b68a-0727e379fb7c/` matches 4/4 top-level config/phrase files byte-for-byte (11 files total incl. `rime_ice.userdb.txt` & `melt_eng.userdb.txt`, `.gram` excluded) + 5/5 `custom_dicts_backup/` parity |
