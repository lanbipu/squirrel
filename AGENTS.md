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
  - Loads `slashCommandConfig` and `AutoSwitchSettings` (incl. `address_bar_apps` and `caps_toggle`) in `loadSettings()` (resetting to disabled defaults first, cancelling `chineseAppSwitcher` / `capsToggler`, and refreshing `panel?.inputController?.refreshDirectAsciiState()`), observes `NSWorkspace.didActivateApplicationNotification` (ignoring Squirrel, `launcher_apps`, and system overlays `loginwindow`/`dock`/`systemuiserver`/`controlcenter`/`notificationcenterui`/`SecurityAgent`) forwarding to `asciiPassthroughPolicy`, `addressBarPolicy`, `capsToggler`, and `chineseAppSwitcher`, seeds `asciiPassthroughPolicy` and asynchronously warms up filtered TIS lookup + `CGWindowListCopyWindowInfo` (on `.utility` queue when `addressBarApps` is non-empty) once on launch, checks `deploy_config_file("squirrel.yaml", "config_version")` on every `startRime` (so cold starts after external `rime_deployer --build` automatically recompile `build/squirrel.yaml` in ~2 ms), updates policy in `handleInputSourceChanged(_:)` in strict order (`noteSwitchedAwayFromSquirrel` -> `noteInputSource` -> `capsToggler.inputSourceChangedAway` -> status item -> `finalizeStrandedComposition()`), notifies `capsToggler` + `addressBarPolicy` in `clientActivated(bundleID:)`, and cancels `chineseAppSwitcher` & `capsToggler` in `deploy()` / `applicationWillTerminate(_:)`.
- **`sources/SquirrelInputController.swift`**:
  - Masks `modifierFlags` with `.deviceIndependentFlagsMask`; syncs all 5 hardware modifier flags (`.capsLock`, `.shift`, `.control`, `.option`, `.command`) from `CGEventSource.flagsState(.combinedSessionState)` in `activateServer(_:)` and resets `lastModifiers = []` in `deactivateServer(_:)`.
  - Caches `lastClientObject` to avoid repeated `bundleIdentifier()` IPC per keystroke; tracks `appliedAppOptionDefaults` so switching away from an app with `app_options` cleanly restores prior values without clobbering unrelated session options; keeps `panel.inputController` synchronized.
  - Translates per-flag modifier keycodes via `SquirrelKeycode.modifierKeycode(for:eventKeyCode:)` (fixes remote-desktop `keyCode == 0` and right-side modifiers); tracks `anyHandled` in `.flagsChanged` so unhandled pure Command transitions skip redundant `rimeUpdate()` while Command-bound schemas still refresh UI; skips redundant `rimeUpdate()` on idle unhandled `.keyDown` events (never applied to `.flagsChanged`).
  - Fixes UTF-8 boundary safety in `moveCaret` and `rimeUpdate` via `internal static func safeIndex(in:utf8Offset:)`.
  - Deduplicates `syncedLinear`, `syncedVertical`, and `syncedSoftCursor` (eliminating duplicate `updated option: soft_cursor` per new session); uses zero-heap `withUnsafeTemporaryAllocation` for `get_current_schema`; hides *Check for updates...* in `menu()` when `!hasUpdateFeed`; detaches `notificationObservers` in `deinit`.
  - Stages incoming reserved comment updates in `pendingReservedComments` applied cleanly inside `rimeUpdate()` (supporting empty-value clearing without leaking stale highlights across consecutive keystrokes); guards `if panel.isVisible && !panel.isShowingStatusMessage { panel.hide() }` so modifier release never dismisses active status toasts.
  - Integrates `isDirectAsciiClient` passthrough (unconditionally reporting `capsToggler.notePassthrough(owner:bundleID:active:now:)` via `setDirectAsciiClient(_:notifyToggler:)` while `deactivateServer` calls `noteDeactivated` + `addressBarPolicy.clientDeactivated` idempotently before clearing the local flag silently; `syncClientAppIfNeeded` always refreshes `currentApp` on `activateServer` even if a Rime session was finalized by `--reload`, guarding only `updateAppOptions()` on live sessions; `refreshDirectAsciiState()` runs on `activateServer`, session recreate, client app change, and config reload), Chromium `address_bar_apps` probing (50 ms async probe + synchronous first-key authoritative probe, `<= 2` probes per activation, `0` IPC on subsequent keys and non-listed apps, plus `.flagsChanged` Command-release / focus-shortcut re-arming so menu-eaten `Cmd+F` ↔ `Cmd+L` inside Chrome's shared `BridgedContentView` immediately re-resolves Address Bar vs Find Bar), and `SlashCommandTracker` (zero-IPC normal typing, preceding-char/caret query only on `/` / `@` or while active, `noteCommittedText` + async post-commit `selectedRange()` probe with `clientActivationGeneration` guard so native clients that report `location > 0` earn `location == 0` trust after mouse Send / empty box while bogus-zero terminals & draining xterm.js stay on the shadow tail, `noteModified` on Command shortcuts, and `noteUnhandledKeyDown` on idle unhandled keys).
- **`sources/SlashCommandTracker.swift`**:
  - Value-type `/` command, Unix path, and `@` reference passthrough state machine (`trigger_at` defaults `true` while master `enable` defaults `false`, sharing `activate(trigger:origin:pathLike:now:)` and resetting `trigger = .slash` in `deactivate()`).
  - For `/`: 64-entry boundary-class shadow tail (never stores raw user characters), native/terminal bogus `(0,0)`/unavailable handling, dynamic `trustsLocationZero` via post-commit caret observation + `.lineStart` (`location == 0 && length > 0`), opening punctuation boundaries, `Cmd+A` + `Delete`/`ForwardDelete`/`Cmd+X` clear-field detection, path-like `Tab` preservation (`~/` or second `/`), `//`/`/*` comment immediate exit (`trigger == .slash` only), caret-drift detection with `caretSlack = 2` during continuous typing (`<= 0.3s`) plus `caretExact` settled (`> 0.3s`) exact-caret verification (exits on mouse-clicked completions such as `/plan ` / `@foo ` / `@张三 ` / `看下￼ ` without false-exiting constant-location or xterm.js clients), escaped-space preservation, and lazy `CACurrentMediaTime()` idle timeout (zero timers, zero permissions).
  - For `@`: triggers in any app at any position when preedit is empty and not in `ascii_mode` (allows Shift for `Shift+2`, rejects Cmd/Ctrl/Opt, skips preceding-character lookup and queries caret location once for drift tracking, with 1-shot first-key `origin` rebase when `!settled` to handle stale post-commit carets); `@/` does not trigger `//`/`/*` early exit; `Tab` and `Return` always exit to `.space` boundary (`resetToUnknown()` + `push(.space)`) even after `/` so selecting a file/mention completion returns cleanly to Chinese without falsely marking line start; composing emails (`foo@qq.com`) stay on librime's `email` recognizer.
- **`sources/AppInputPolicy.swift`**:
  - `AutoSwitchSettings` loader (passthrough-wins conflict resolution against both `chinese_apps` and `address_bar_apps`, `address_bar_apps` allowed to coexist with `chinese_apps`, `caps_toggle` defaulting `true`, `verify_bounce` defaulting `false`, `os.Logger` diagnostics under `im.rime.inputmethod.Squirrel` / `policy`).
  - `AsciiPassthroughPolicy` (direct-ASCII passthrough for `launcher_apps ∪ ascii_apps` with 0.3 s switch-window manual override detection, `clientActivated` self-healing of `squirrelSelected` if a TIS notification is missed, and `lastActivationWasManual` computed for all apps including `address_bar_apps` with programmatic self-heal excluded).
  - `AddressBarDetector` & `AddressBarPolicy` (zero-permission Chrome address bar detection via `validAttributesForMarkedText()` excluding `NSMarkedClauseSegment` + top-left CG screen coordinate comparison using primary display height, frontmost `width >= 480` layer-0 window, `width < 480 && height < 120` Find bar exclusion across normal/multi-display/fullscreen, per-screen fullscreen check with `85 pt` normal / `130 pt` fullscreen toolbar thresholds, zero-width positive-height caret support, `.addressBar`/`.notAddressBar`/`.indeterminate` outcome separation so tentative probes never clear manual overrides, idempotent deactivation timestamps, and 0.5 s override grace window).
  - `CapsToggler` (shared across Chrome address bar, Spotlight, and `ascii_apps`: converts a single Caps Lock press from direct-ASCII passthrough into Chinese mode via a 50 ms TIS teardown delay before re-selecting `chineseID`, ignoring duplicate ABC notifications during the delay, with 1× automatic 80 ms ABC bounce retry if IMK misses activation and a 250 ms final safety revert to `asciiID` + OSLog notice if activation still fails; owner-tagged `noteDeactivated` with 0.3 s grace window).
  - `TISInputSourceSelector` (fresh filtered `kTISPropertyInputSourceID` lookup + one-time async warmup, zero stale TIS refs), and `ChineseAppSwitcher` (switches to `Squirrel.Hans` on `chinese_apps` activation while respecting `IsSecureEventInputEnabled()`, always verifies IMK activation after 250 ms and logs an OSLog diagnostic notice without bouncing by default — noting non-text views also trigger the notice — with opt-in `auto_switch/verify_bounce: true` enabling 1× 50 ms ABC bounce recovery, plus 0.5 s programmatic-switch window cleared via `noteSwitchedAwayFromSquirrel()` on manual switch-away).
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
  - Replaces untyped `[String: Any]` cache with typed caches (`boolCache`, `doubleCache`, `stringCache`, `stringListCache`, `colorCache`, `appOptionsCache`) supporting negative (`nil`/empty) caching, plus `getStringList(_:)` iterating via `config_begin_list`/`config_next`/`config_end` directly without polluting `stringCache`.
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
  - Skips NFC normalization (`precomposedStringWithCanonicalMapping`) on ASCII strings via `normalizedNFC`, prefers `NSScreen.main` when `position == .zero` in `currentScreen()`, clamps `selRange`, tracks `pressedIndex`, rounds/ceils `panelRect` to integral coordinates, guards `orderOut`, and prevents linear-layout line breaks inside non-whitespace candidates up to 32 UTF-16 units (emails/URLs/identifiers) while gluing `[label]` to the first character of longer spaced candidates so multi-line wrapping never orphans a candidate number.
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
  - `recognizer/patterns/path` removed from `default.custom.yaml` (delegated to Squirrel's `SlashCommandTracker`, fixing mid-word Chinese `难/女`/`开/关` and date `2026/12/01` while enabling live `/` command menus and `~/Library/Rime` passthrough).
- **Native Slash & App Input Policy (`squirrel.custom.yaml`)**:
  - `slash_command`: `enable: true`, `trigger_after_space: true`, `trigger_after_punct: true`, `trigger_at: true`, `idle_timeout: 15` (`recognizer/patterns/email` stays enabled in `default.custom.yaml` for composing emails such as `foo@qq.com`).
  - `auto_switch`: `enable: true`, `caps_toggle: true`, `launcher_apps: [com.apple.Spotlight]`, `ascii_apps: [com.apple.Terminal, org.blenderfoundation.blender]`, `address_bar_apps: [com.google.Chrome]`, `chinese_apps: [com.tencent.xinWeChat, com.tencent.qq, com.apple.Notes, com.anthropic.claudefordesktop, com.openai.codex, com.linear, com.culturedcode.ThingsMac, ru.keepcoder.Telegram, notion.id]` (Chrome address bar defaults to English passthrough while webpages and `Cmd+F` Find bar stay Chinese; pressing Caps Lock once during direct-ASCII passthrough in Chrome address bar, Spotlight, Terminal, or Blender switches directly to Chinese in ~62 ms p50; manual Caps Lock to ABC persists while staying inside an app and resets on leaving and returning; Ghostty intentionally excluded so `/` commands work seamlessly in Chinese mode; zero `ascii_mode: true`).
- **Language Model (`librime-octagram`)**: `wanxiang-lts-zh-hans.gram` (`373 MB`, mmap read-only) enabled in `rime_ice.schema.yaml` (`collocation_max_length: 8`, `collocation_min_length: 2`, `collocation_penalty: -16`, `non_collocation_penalty: -6`, `weak_collocation_penalty: -100`, `rear_penalty: -20`; `translator`: `contextual_suggestions: true`, `max_homophones: 7`; unused `max_homographs` removed).
  - *Live verification note*: `rime.squirrel.INFO` logs `loaded plugin: octagram`, while `librime-octagram.dylib`'s separate uninitialized glog writes `use grammar:` / `gram_db.cc` lines to stderr (`/dev/null` under `launchd`). Verify live `.gram` mmap on a running `Squirrel` process (after typing) with `lsof -p <pid> | grep -E 'wanxiang-lts-zh-hans\.gram|librime-octagram'` and `vmmap -summary <pid>`.
- **Dictionaries** (`rime_ice.table.bin` = `16.88 MB`, `melt_eng.prism.bin` = `930 KB`; unused `cn_dicts/ext.dict.yaml` deleted):
  - Base `rime_ice` simplified dictionaries (`cn_dicts/{8105,base,others}.dict.yaml`)
  - `cn_dicts/domain_tech_vp.dict.yaml`: **1,069** curated Chinese terms across AI, AIGC (Chinese brands like `即梦`/`可灵`/`智谱清影`/`通义万相`/`海螺视频` & creative/video/audio/VFX workflows including `焦外虚化`/`调色师`/`合成师`/`星流画布`/`灰片`/`抠像`, polyphone `伽马曲线`), Virtual Production, Unreal Engine, and IT (homophone-guarded so everyday words like `轻盈`/`坚硬`/`生疏`/`描画`/`浑圆`/`万象`/`孔径`/`不振` are never hijacked)
  - `melt_eng` (`enable_completion: true`, `enable_user_dict: true`, `disable_user_dict_for_patterns: ["^.{1,3}$"]`) + `en_dicts/{en_domain,en_ext,en}.dict.yaml`: **1,318** custom English technical & AIGC tool/platform terms in `en_domain.dict.yaml` (zero digit codes, 100% pure lowercase `[a-z]+`, **1,318/1,318** reachable in `melt_eng`, accurate brand spellings like `FFmpeg`/`ESLint`/`Next.js`/`Node.js`/`Three.js`/`SQLx`/`eza`/`HTTPie`/`iZotope`/`Fly.io`/`Frame.io`/`Veed.io`/`Bolt.new`/`Babylon.js`, generic everyday English words protected in lowercase, capitalized software/tool defaults like `Linear`/`Cursor`/`Blender`/`Docker`/`Rust`/`Swift`). Single-syllable entries with stripped-alnum length `>=4` across all three `en_dicts/*.dict.yaml` files normalize column-2 codes to stripped lowercase (preserving column-1 display casing) so `TableTranslator::Memorize()` writes lowercase keys into `melt_eng.userdb` matching `UserDictionary::LookupWords()` case-sensitive lowercase prefix scans, while `disable_user_dict_for_patterns: ["^.{1,3}$"]` prevents 1–3 char hijacks (`co`/`hig`/`ant`).
  - `en_dicts/cn_en.txt`: mixed CN-EN terms (**1,208** total, incl. `API密钥`/`SSH密钥`; letter-only codes)
  - `custom_phrase.txt`: **107** strictly clash-free acronyms and Chinese-shadowed tech terms (43 redundant entries removed so `>=4`-char English terms learn naturally via `melt_eng.userdb`; 22 shadowed terms added incl. `SGLang`, `Flux`, `Coze`, `Helm`, `GPTQ`, `TMap`, `GLSL`, `FSDP`, `HDRI`, `RLAIF`, `WandB`, `Luma`, `CLIP`, `NATS`, `SAML`, `SSAO`, `GTAO`, `ATEM`, `MyPy`, `SQLx`, `SDXL`, `DLSS`; `Mac`/`Git`/`REST`/`RAW`/`HSV` retained)
  - `personal_phrases.txt` (`table_translator@personal_phrases`, `db_class: stabledb`, `enable_completion: false`, `enable_sentence: false`, `initial_quality: 98`): isolated personal quick-input snippets (zero personal data committed to git), using clash-free `vv` / `vv*` codes (`vv` lists all saved emails by descending weight across pages; `vvg`/`vvp`/`vvq` provide single-page provider shortcuts; future snippets use `vvt`/`vva`/`vvl` templates), keeping single `v`, `vpn`/`vp`/`vllm`, and everyday `email`/`gmail`/`youxiang` 100% unhijacked
- **Input Switching**: `good_old_caps_lock: true`, `Shift_L`/`Shift_R: noop` (pairs with macOS native Caps Lock `ABC <-> Squirrel`), **zero `ascii_mode: true` in `app_options`** (only 8 client compatibility entries for Terminal, iTerm2, Alacritty, MacVim, Emacs, Chrome, Edge, Telegram).
- **Cloud Sync**: `installation.yaml` preserves `installation_id: "9332b661-fa88-4cc6-b68a-0727e379fb7c"` and sets `sync_dir: "/Users/lan/Library/CloudStorage/GoogleDrive-lanbipu@gmail.com/我的云端硬盘/RimeSync"`. Both `Squirrel --sync` (via `SquirrelApplicationDelegate.syncUserData()`) and `scripts/build-deploy-local.sh` mirror the 5 custom/modified dict files (`cn_dicts/domain_tech_vp.dict.yaml`, `en_dicts/en_domain.dict.yaml`, `en_dicts/en_ext.dict.yaml`, `en_dicts/en.dict.yaml`, `en_dicts/cn_en.txt`) atomically to `$sync_dir/custom_dicts_backup/`, while `rimeAPI.sync_user_data()` syncs top-level configs, `custom_phrase.txt`, `personal_phrases.txt`, and `*.userdb.txt` snapshots (`rime_ice.userdb.txt` & `melt_eng.userdb.txt`) into `$sync_dir/9332b661-fa88-4cc6-b68a-0727e379fb7c/` (excluding `.gram`).
- **Windows `lanPC` Mirror (Weasel)**: This `~/Library/Rime/` stack (schemas, dicts, `personal_phrases.txt`, `wanxiang-lts-zh-hans.gram`, and userdb snapshots) is mirrored to Windows `lanPC`, which runs a self-built Weasel fork (`personal-fast-windows`, `librime 1.18.0`, `macos_light`/`macos_dark` style) that reproduces this repo's `slash_command` / `auto_switch` frontend features (see §8). After editing local Rime dicts or configs, run `sh /Users/lan/Documents/vibecoding/IT/IT-specialist/configs/lanpc/rime/sync.sh` (append `--with-userdb` to merge Mac userdb snapshots) to deploy and verify on `lanPC`; it converts `slash_command` and `auto_switch` from `squirrel.custom.yaml` into `weasel.custom.yaml` via `app-map.tsv` (bundle ID -> exe name).

### New-Mac Restore Checklist
1. Install Apple Command Line Tools and clone this repository on branch `personal-fast-macos`.
2. Populate `~/Library/Rime/` with:
   - Upstream `rime_ice` base dictionaries (`cn_dicts/{8105,base,others}.dict.yaml`)
   - Octagram language model (`wanxiang-lts-zh-hans.gram`, `373 MB`)
   - Top-level configs & phrases from Google Drive `RimeSync/9332b661-fa88-4cc6-b68a-0727e379fb7c/` (`installation.yaml`, `default.custom.yaml`, `rime_ice.schema.yaml`, `rime_ice.dict.yaml`, `melt_eng.schema.yaml`, `melt_eng.dict.yaml`, `squirrel.custom.yaml`, `custom_phrase.txt`, `personal_phrases.txt`)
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
9. **Recompiling `build/squirrel.yaml` after `squirrel.custom.yaml` edits**:
   - `startRime` automatically checks `deploy_config_file("squirrel.yaml", "config_version")` on cold start (~2 ms when changed, < 1 ms unchanged), so redeploying via `./scripts/build-deploy-local.sh` picks up `squirrel.custom.yaml` automatically on next launch; for live edits without restarting, run `"$HOME/Library/Input Methods/Squirrel.app/Contents/MacOS/Squirrel" --reload`.
10. **Known Limitations & Rollback for `slash_command` / `auto_switch`**:
    - Accepted tradeoffs: menu bar keeps `ㄓ` during direct-ASCII passthrough; pressing Caps Lock once during passthrough in Chrome address bar, Spotlight, Terminal, or Blender switches directly to Chinese (typically ~62 ms p50, or ~150 ms if 1× bounce retry runs; rare IMK activation misses revert safely to ABC after 250 ms so one extra press works); manually clicking ABC in the menu bar during direct-ASCII passthrough also bounces back to Chinese once (clicking a second time stays in ABC); pressing `Cmd+T` immediately after manually switching the Chrome address bar to Chinese may keep Chinese until focus leaves the address bar; letters typed during the ~60 ms Caps Lock transition arrive as English; typing `@中文名` in WeChat/QQ/Notion requires pressing `Esc` first to exit `@` passthrough (which may close the mention picker on some clients) or using arrow keys; `123@qq.com` inserts directly so a trailing Space inserts a real space.
    - Diagnostics: policy notices/warnings log via `os.Logger` (`/usr/bin/log show --predicate 'subsystem == "im.rime.inputmethod.Squirrel"'`). By default `chinese_apps` always runs a 250 ms IMK verification check and logs a notice if no IMK activation occurred (expected on non-text views like Things/Linear lists); opt in to `auto_switch/verify_bounce: true` in `squirrel.custom.yaml` to retry once via ABC.
    - Known limitations: moving the cursor via mouse inside terminals is invisible to IMK (press `Return`, `Ctrl+C`, or `Ctrl+U` to re-sync line start); pasted text bypasses the shadow tail on clients where preceding-character lookup fails; switching to Squirrel within 0.3 s before opening Spotlight counts as manual override.
    - Single-feature disable & rollback:
      - Disable single-Caps-Lock toggle only (restore two Caps Lock presses): set `auto_switch/caps_toggle: false` in `squirrel.custom.yaml`, then `--reload`.
      - Disable Chrome address bar English passthrough only: set `auto_switch/address_bar_apps: []` in `squirrel.custom.yaml`, then `--reload`.
      - Disable `@` passthrough only: set `slash_command/trigger_at: false` in `squirrel.custom.yaml`, then `--reload` (restores full librime `email` recognizer behavior).
      - Disable Slash (and `@`) only: set `slash_command/enable: false` in `squirrel.custom.yaml` **AND** restore `path: "^/\\S*$"` under `recognizer/patterns:` in `default.custom.yaml`, then `--reload`.
      - Disable auto-switch only: set `auto_switch/enable: false` in `squirrel.custom.yaml` (or empty `chinese_apps: []` only), then `--reload`.
      - Full rollback: restore both YAMLs (including `path`), revert code/scripts to `6e6faf0`, redeploy, `--reload`, and `--sync`.

---

## 7. Measured Verification Baseline

Measured on macOS 15.8.3 (`arm64`) against deployed `~/Library/Input Methods/Squirrel.app` with `librime-octagram.dylib` + `wanxiang-lts-zh-hans.gram` + `melt_eng/enable_completion: true` + `melt_eng/enable_user_dict: true` + `disable_user_dict_for_patterns: ["^.{1,3}$"]` + `personal_phrases` + `slash_command` + `auto_switch` via `./scripts/test-local.sh` (**42 / 42** checks passed, `0` failed):

| Metric / Suite | Measured Result |
| --- | --- |
| Deployed `Squirrel.app` size | **20 MB** (`Frameworks/` `5.5 MB`, thin `arm64` `Sparkle.framework` `1.9 MB`, `librime-octagram.dylib` `300 KB`, `MacOS/` `892 KB`) |
| Live Deployed `Squirrel` Process | Cold-start auto-compiles `build/squirrel.yaml` in ~2 ms, `librime-octagram.dylib` + `wanxiang-lts-zh-hans.gram` loaded, `vmmap` `phys_footprint` **13.4 MB** cold / **18.3 MB** warmed (peak `18.4 MB`), idle CPU **0.0%**, `0` WARNING/ERROR in `rime.squirrel.INFO` |
| Bundle & Signature Checks | `codesign --verify --deep --strict` valid, **10 / 10** Mach-O binaries strictly `arm64` (incl. all 5 Sparkle binaries), single LaunchServices registration, `LSMinimumSystemVersion=15.0`, `TISIconIsTemplate=true`, `SUFeedURL`/`SUEnableInstallerLauncherService`/`SUPublicEDKey` absent, `pinyin.pdf` absent, `SUEnableAutomaticChecks=false`, `melt_eng/enable_user_dict=true`, `personal_phrases/user_dict=personal_phrases`, 6/6 `.lproj/*.strings` valid |
| Live Icon Split (`TextInputMenuUI` + `KeyboardLayouts`) | Menu bar **`ㄓ`** (`IoU=0.881`, `812 px`), Cursor pill **`拼`** (`IoU=1.000`, `248 px` vs SCIM `260 px`) |
| Swift Core + UI Unit Tests | **487 / 487 PASS** (`0` failures; incl. `SquirrelConfig.getStringList`, `SlashCommandConfig` incl. `trigger_at`, `AutoSwitchSettings` incl. `caps_toggle`/`address_bar_apps` conflict & `chinese_apps` coexistence, `AddressBarDetector` multi-display/fullscreen/Find-bar/bookmark-bubble/dropdown/overlapping-windows/zero-width-caret, `AddressBarPolicy` override/0.5 s grace/duplicate-activate/tentative-indeterminate/idempotent-deactivate, `CapsToggler` 3-app 50 ms delay + 80 ms retry + 250 ms revert/cancel/owner-tag matrix, full `SlashCommandTracker` `/` + `@`, `AsciiPassthroughPolicy` incl. `lastActivationWasManual` & missed-TIS self-healing, `ChineseAppSwitcher`, real delegate + `SquirrelInputController` E2E Chrome address bar/webpage/Find bar/menu-eaten `Cmd+F`↔`Cmd+L`/mid-composition `Cmd`/single Caps Lock/0-IPC/stale-probe/reload, `SquirrelPanel` 28pt `macos_light` + multi-line email/label-glue linear wrap, `hasUpdateFeed`/`menu()`, 5-modifier sync/reset, `app_options` reset, `hasSchemaStyleOverride`, `syncCustomDictsBackup`) |
| Live Chrome Address Bar & Single-Caps-Lock Verification | Chrome functional matrix **10 / 10 PASS** (webpage Chinese, `Cmd+L`/`Cmd+T`/secondary-display/fullscreen/incognito address bar English + autocomplete, direct `Cmd+F`↔`Cmd+L` Chinese/English); 20-cycle live `EN -> 1×Caps->ZH -> 2×Caps->ABC -> 3×Caps->ZH`: Terminal **20/20**, Spotlight **20/20** (window stayed open 20/20), Blender **20/20**, Chrome address bar **17/20** (`en=20/20`, `abc=20/20`, `zh2=20/20`; 3 IMK misses safely reverted to ABC at 250 ms); Step 0 activation latency from ABC notice: 1st-try p50 **61–102 ms** (`dtFromSelect` **5–19 ms**), retry recovery **~145–156 ms** |
| Rime Typing + Domain + Personal Phrases + Brand/Case + Octagram + `melt_eng` Learning/Guard/Delete + Switcher | **445 / 445 PASS** (`0` failures: 45 base/full-shape/slash + 268 domain/brand/generic/tool/polyphone/no-hijack + 37 dynamic `personal_phrases.txt` pagination/rank-#2/page-2-select/commit/no-hijack + 9 octagram long sentences + 83 `melt_eng` learning/1–3 char guard/`Control+Shift+BackSpace` delete/persistence + 3 switcher `save_options`/reset; `0` `missing punctuation mapping` or `personal_phrases` warnings) |
| `initialize()` Latency | Cold **4.30 ms** · Warm avg **0.18 ms** (`0.13..0.32 ms`) |
| Isolated Harness Memory Footprint | Private `phys_footprint`: **6.25 MB** (Max RSS incl. mmap'd `373 MB` `.gram`: `277.31 MB`) |
| `normal_zh` (1,845 keys) | avg **26.4 µs** · p50 **16.1 µs** · p95 **78.8 µs** · max **361.0 µs** (pure librime C harness; varies ~26–45 µs with macOS CPU P-state) |
| `short_initials` (620 keys) | avg **37.1 µs** · p50 **28.9 µs** · p95 **69.5 µs** · max **94.0 µs** |
| `pure_en` (920 keys) | avg **128.5 µs** · p50 **48.6 µs** · p95 **450.6 µs** · max **1.11 ms** |
| `mixed_zh_en` (700 keys) | avg **83.5 µs** · p50 **32.6 µs** · p95 **380.0 µs** · max **487.1 µs** |
| `domain_terms` (1,044 keys) | avg **86.9 µs** · p50 **32.4 µs** · p95 **405.5 µs** · max **773.3 µs** |
| `long_sentences` (964 keys) | avg **506.8 µs** · p50 **253.4 µs** · p95 **1.87 ms** · max **3.25 ms** |
| `worst_case_long` (543 keys) | avg **927.0 µs** · p50 **287.3 µs** · p95 **3.36 ms** · max **4.38 ms** |
| Google Drive Sync (`Squirrel --sync` + `custom_dicts_backup/`) | Verified live `Squirrel --sync` refreshes `custom_dicts_backup/en_dicts/cn_en.txt` byte-for-byte, `RimeSync/9332b661-fa88-4cc6-b68a-0727e379fb7c/` matches 5/5 top-level config/phrase files (incl. `personal_phrases.txt`) byte-for-byte + 5/5 `custom_dicts_backup/` parity |

---

## 8. Windows (Weasel) Parity

Every frontend feature of this customization is reproduced on Windows `lanPC` by a Weasel fork. [WINDOWS_PARITY.md](WINDOWS_PARITY.md) is the manifest: one row per feature with its macOS source files, the squirrel commit the Windows side has been ported through, the Weasel implementation files, and the intentional platform differences.

- **Fork**: `/Users/lan/Documents/vibecoding/IT/weasel`, branch `personal-fast-windows`. Pure logic lives in header-only C++ ports of the Swift state machines (`include/parity/SlashCommandTracker.h`, `include/parity/AppInputPolicy.h`, tested by `test/TestParity/TestParity.cpp` on both clang++ and MSVC); platform wiring lives in `WeaselTSF/Passthrough.cpp` (client, in-process) and `RimeWithWeasel/Parity.cpp` (server).
- **Switching model**: Weasel stays the active input method. Tapping `Ctrl+Shift` toggles a direct-English passthrough that returns early in the TSF key sink with zero named-pipe IPC; Caps Lock stays a plain caps lock; `ascii_mode` is never used. A single `Ctrl+Shift` during passthrough is the counterpart of the macOS single-Caps-Lock toggle.
- **Commands** (run inside the fork): `scripts/test-core.sh` (Mac clang++ unit tests), `scripts/build-deploy-lanpc.sh [--build-only] [--installer]` (sync sources to `lanPC`, MSBuild, MSVC unit tests, deploy), `scripts/test-lanpc.sh` (SendInput-driven live matrix in the interactive session).

**Rule**: after changing any macOS source file listed in `WINDOWS_PARITY.md`, or adding a new frontend feature, do all of the following before calling the work done:

1. Run `./scripts/check-windows-parity.sh`; it lists every manifest row with commits newer than its ported-through commit and exits non-zero.
2. Port the change in the fork and add the matching C++ cases to `test/TestParity/TestParity.cpp` (mirror the Swift test names).
3. Run `scripts/build-deploy-lanpc.sh` and `scripts/test-lanpc.sh` in the fork; run the IT-specialist `sync.sh` if any Rime or `squirrel.custom.yaml` key changed.
4. Update the ported-through commit of the affected rows in `WINDOWS_PARITY.md` (add a row for a new feature; if a change is macOS-only, bump the commit and say so in the commit message) until `./scripts/check-windows-parity.sh` exits 0.
