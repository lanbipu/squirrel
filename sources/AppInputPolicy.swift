//
//  AppInputPolicy.swift
//  Squirrel
//

import AppKit
import Carbon
import CoreGraphics
import Foundation
import QuartzCore
import os

private let policyLogger = Logger(subsystem: "im.rime.inputmethod.Squirrel", category: "policy")

struct AutoSwitchSettings: Equatable {
  static let defaultAsciiID = "com.apple.keylayout.ABC"
  static let defaultChineseID = "im.rime.inputmethod.Squirrel.Hans"

  var enabled = false
  var verifyBounce = false
  var capsToggle = true
  var asciiID = AutoSwitchSettings.defaultAsciiID
  var chineseID = AutoSwitchSettings.defaultChineseID
  var launcherApps: Set<String> = []
  var passthroughApps: Set<String> = []
  var chineseApps: Set<String> = []
  var addressBarApps: Set<String> = []

  static func load(
    from config: SquirrelConfig,
    warn: (String) -> Void = { policyLogger.warning("\($0, privacy: .public)") }
  ) -> AutoSwitchSettings {
    var settings = AutoSwitchSettings()
    guard config.getBool("auto_switch/enable") ?? false else {
      return settings
    }
    settings.enabled = true
    settings.verifyBounce = config.getBool("auto_switch/verify_bounce") ?? false
    settings.capsToggle = config.getBool("auto_switch/caps_toggle") ?? true
    if let ascii = config.getString("auto_switch/ascii_input_source")?.trimmingCharacters(in: .whitespacesAndNewlines),
       !ascii.isEmpty {
      settings.asciiID = ascii
    }
    if let chinese = config.getString("auto_switch/chinese_input_source")?.trimmingCharacters(in: .whitespacesAndNewlines),
       !chinese.isEmpty {
      settings.chineseID = chinese
    }

    let launchers = Self.normalizedSet(config.getStringList("auto_switch/launcher_apps"))
    let asciiApps = Self.normalizedSet(config.getStringList("auto_switch/ascii_apps"))
    var chineseApps = Self.normalizedSet(config.getStringList("auto_switch/chinese_apps"))
    var addressBarApps = Self.normalizedSet(config.getStringList("auto_switch/address_bar_apps"))

    let passthrough = launchers.union(asciiApps)
    let chineseConflicts = chineseApps.intersection(passthrough).sorted()
    if !chineseConflicts.isEmpty {
      chineseApps.subtract(passthrough)
      for app in chineseConflicts {
        warn("auto_switch: '\(app)' appears in both passthrough (launcher_apps/ascii_apps) and chinese_apps; passthrough takes precedence")
      }
    }

    let addressBarConflicts = addressBarApps.intersection(passthrough).sorted()
    if !addressBarConflicts.isEmpty {
      addressBarApps.subtract(passthrough)
      for app in addressBarConflicts {
        warn("auto_switch: '\(app)' appears in both passthrough (launcher_apps/ascii_apps) and address_bar_apps; passthrough takes precedence")
      }
    }

    settings.launcherApps = launchers
    settings.passthroughApps = passthrough
    settings.chineseApps = chineseApps
    settings.addressBarApps = addressBarApps
    return settings
  }

  private static func normalizedSet(_ items: [String]) -> Set<String> {
    var set = Set<String>()
    for item in items {
      let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty {
        set.insert(trimmed)
      }
    }
    return set
  }
}

struct AsciiPassthroughConfig: Equatable {
  var enabled = false
  var apps: Set<String> = []
}

struct AsciiPassthroughPolicy {
  static let switchWindow: TimeInterval = 0.3
  var config = AsciiPassthroughConfig()
  private var activeApp: String?
  private var overridden = false
  private var squirrelSelected = false
  private var selectedSince: TimeInterval = -.infinity
  private(set) var lastActivationWasManual = false

  mutating func noteInputSource(isSquirrel: Bool, userInitiated: Bool = true, now: TimeInterval) {
    guard isSquirrel != squirrelSelected else { return }
    squirrelSelected = isSquirrel
    if isSquirrel {
      selectedSince = userInitiated ? now : -.infinity
    }
  }

  mutating func noteAppActivated(_ bundleID: String?) {
    if bundleID != activeApp {
      activeApp = nil
      overridden = false
    }
  }

  mutating func clientActivated(_ bundleID: String, programmaticSwitch: Bool = false, now: TimeInterval) -> Bool {
    guard !bundleID.isEmpty else {
      activeApp = nil
      overridden = false
      lastActivationWasManual = false
      return false
    }
    // Receiving an IMK client activation proves Squirrel is currently selected;
    // self-heal squirrelSelected in case a distributed TIS notification was missed.
    let wasSelected = squirrelSelected
    if !squirrelSelected {
      squirrelSelected = true
      selectedSince = programmaticSwitch ? -.infinity : now
    }
    let manual = (!wasSelected && !programmaticSwitch) || (now - selectedSince < Self.switchWindow)
    lastActivationWasManual = manual
    guard config.enabled, config.apps.contains(bundleID) else {
      activeApp = nil
      overridden = false
      return false
    }
    if activeApp != bundleID {
      activeApp = bundleID
      overridden = false
    }
    if manual {
      overridden = true
    }
    return !overridden
  }
}

struct WindowSnapshot: Equatable {
  let bounds: CGRect
  let layer: Int
  let alpha: CGFloat

  init(bounds: CGRect, layer: Int = 0, alpha: CGFloat = 1.0) {
    self.bounds = bounds
    self.layer = layer
    self.alpha = alpha
  }
}

enum AddressBarProbeOutcome: Equatable {
  case addressBar
  case notAddressBar
  case indeterminate
}

enum AddressBarDetector {
  static let markedClauseSegmentSubstring = "NSMarkedClauseSegment"
  static let normalToolbarMaxOffset: CGFloat = 85
  static let fullscreenToolbarMaxOffset: CGFloat = 130
  static let minBrowserWindowWidth: CGFloat = 480
  static let smallPopupMaxWidth: CGFloat = 480
  static let smallPopupMaxHeight: CGFloat = 120
  static let screenMatchTolerance: CGFloat = 2

  static func isBrowserUI(attributes: [String]?) -> Bool {
    guard let attributes else { return false }
    return !attributes.contains { $0.contains(markedClauseSegmentSubstring) }
  }

  static func cocoaRectToCG(_ cocoaRect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
    CGRect(
      x: cocoaRect.origin.x,
      y: primaryScreenHeight - cocoaRect.maxY,
      width: cocoaRect.width,
      height: cocoaRect.height
    )
  }

  static func isValidCaret(_ caret: CGRect) -> Bool {
    guard !caret.isNull, !caret.isInfinite else { return false }
    if caret.origin == .zero && caret.size == .zero {
      return false
    }
    return caret.height > 0 && caret.width >= 0
  }

  /// Expects top-left CG screen coordinates for caret, windows (front-to-back Z-order), and screens.
  static func isToolbarCaret(
    caret: CGRect,
    windows: [WindowSnapshot],
    screens: [CGRect] = []
  ) -> Bool {
    guard isValidCaret(caret) else { return false }
    let midPoint = CGPoint(x: caret.midX, y: caret.midY)
    let containing = windows.filter { $0.layer == 0 && $0.alpha > 0 && $0.bounds.contains(midPoint) }
    guard !containing.isEmpty else { return false }

    // Exclude small overlay bars (e.g. Chrome Find bar ~403x84) in normal, multi-display, and fullscreen modes.
    if containing.contains(where: {
      $0.bounds.width < smallPopupMaxWidth && $0.bounds.height < smallPopupMaxHeight
    }) {
      return false
    }

    // Use frontmost full-width browser window (or fullscreen toolbar overlay) so overlapping
    // Chrome windows measure relative to the front window and narrower bubbles (e.g. Bookmark
    // bubble ~320x240 or Omnibox dropdown ~355x458) measure against their parent browser window.
    guard let host = containing.first(where: { $0.bounds.width >= minBrowserWindowWidth }) else {
      return false
    }

    let isFullscreen = screens.contains { screen in
      abs(host.bounds.minX - screen.minX) <= screenMatchTolerance &&
        abs(host.bounds.width - screen.width) <= screenMatchTolerance &&
        abs(host.bounds.minY - screen.minY) <= screenMatchTolerance
    }
    let offset = midPoint.y - host.bounds.minY
    let maxOffset = isFullscreen ? fullscreenToolbarMaxOffset : normalToolbarMaxOffset
    return offset >= 0 && offset < maxOffset
  }

  static func currentScreensCG() -> (primaryHeight: CGFloat, screens: [CGRect]) {
    let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
    let screens = NSScreen.screens.map { screen in
      cocoaRectToCG(screen.frame, primaryScreenHeight: primaryHeight)
    }
    return (primaryHeight, screens)
  }

  static func fetchWindows(forPID targetPID: pid_t) -> [WindowSnapshot] {
    guard targetPID > 0,
          let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
          ) as? [[String: Any]] else {
      return []
    }
    var result: [WindowSnapshot] = []
    for entry in list {
      guard let ownerPID = entry[kCGWindowOwnerPID as String] as? pid_t,
            ownerPID == targetPID else {
        continue
      }
      let layer = entry[kCGWindowLayer as String] as? Int ?? -1
      let alpha = CGFloat(entry[kCGWindowAlpha as String] as? Double ?? 0)
      guard let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
            let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
            bounds.width > 0, bounds.height > 0 else {
        continue
      }
      result.append(WindowSnapshot(bounds: bounds, layer: layer, alpha: alpha))
    }
    return result
  }

  static func warmUpWindowList() {
    _ = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
  }
}

struct AddressBarPolicy {
  static let overrideGraceWindow: TimeInterval = 0.5

  var enabled = false
  var apps: Set<String> = []
  private var activeApp: String?
  private(set) var overridden = false
  private(set) var resolved: Bool?
  private var lastDeactivated: TimeInterval?

  func applies(to bundleID: String) -> Bool {
    enabled && apps.contains(bundleID)
  }

  mutating func clientActivated(bundleID: String, manualSwitch: Bool, now: TimeInterval) {
    guard applies(to: bundleID) else {
      reset()
      return
    }
    if activeApp != bundleID {
      activeApp = bundleID
      overridden = false
      lastDeactivated = nil
    }
    if let deactivated = lastDeactivated {
      if now - deactivated > Self.overrideGraceWindow {
        overridden = false
      }
      lastDeactivated = nil
    }
    if manualSwitch {
      overridden = true
    }
    resolved = nil
  }

  mutating func resolve(outcome: AddressBarProbeOutcome, isFinal: Bool = true) -> Bool {
    switch outcome {
    case .addressBar:
      resolved = true
      return !overridden
    case .notAddressBar:
      overridden = false
      resolved = false
      return false
    case .indeterminate:
      if isFinal {
        resolved = false
      }
      return false
    }
  }

  mutating func resolve(isAddressBar: Bool) -> Bool {
    resolve(outcome: isAddressBar ? .addressBar : .notAddressBar, isFinal: true)
  }

  mutating func clientDeactivated(now: TimeInterval) {
    guard activeApp != nil else { return }
    if lastDeactivated == nil {
      lastDeactivated = now
    }
  }

  mutating func appActivated(_ bundleID: String?) {
    if bundleID != activeApp {
      reset()
    }
  }

  mutating func reset() {
    activeApp = nil
    overridden = false
    resolved = nil
    lastDeactivated = nil
  }
}

protocol InputSourceSelecting: AnyObject {
  func currentInputSourceID() -> String?
  func selectInputSource(id: String) -> Bool
  var isSecureInputEnabled: Bool { get }
}

final class TISInputSourceSelector: InputSourceSelecting {
  func currentInputSourceID() -> String? {
    SquirrelInstaller.currentInputSourceID()
  }

  var isSecureInputEnabled: Bool {
    IsSecureEventInputEnabled()
  }

  func selectInputSource(id: String) -> Bool {
    let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
    guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource] else {
      return false
    }
    for source in list {
      guard Self.boolProperty(source, kTISPropertyInputSourceIsEnabled),
            Self.boolProperty(source, kTISPropertyInputSourceIsSelectCapable) else {
        continue
      }
      return TISSelectInputSource(source) == noErr
    }
    return false
  }

  // Filtered lookup takes ~21 ms cold and ~0.09 ms warm; pre-warm once after launch without caching stale refs.
  func warmUp(id: String) {
    let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
    _ = TISCreateInputSourceList(filter, false)?.takeRetainedValue()
  }

  private static func boolProperty(_ source: TISInputSource, _ key: CFString) -> Bool {
    guard let ref = TISGetInputSourceProperty(source, key) else { return false }
    return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(ref).takeUnretainedValue())
  }
}

/// Converts a single Caps Lock press (Squirrel -> ABC) during direct-ASCII passthrough into
/// an immediate switch to Chinese mode (Squirrel with manual override).
/// Uses a 50ms teardown delay before re-selecting Squirrel, 1x automatic ABC bounce retry if
/// IMK does not activate within 80ms, and a 250ms safety revert to ABC if activation still fails.
final class CapsToggler {
  static let deactivateGraceWindow: TimeInterval = 0.3
  static let selectDelay: TimeInterval = 0.05
  static let retryDelay: TimeInterval = 0.08
  static let verifyDelay: TimeInterval = 0.25

  private struct PassthroughState {
    let owner: ObjectIdentifier?
    let bundleID: String
    var deactivatedAt: TimeInterval?
  }

  private enum TogglePhase {
    case idle
    case scheduled(bundleID: String)
    case verifying(bundleID: String, canRetry: Bool, bouncing: Bool)
  }

  var enabled = false
  var asciiID = AutoSwitchSettings.defaultAsciiID
  var chineseID = AutoSwitchSettings.defaultChineseID

  private let selector: InputSourceSelecting
  private let schedule: (TimeInterval, @escaping () -> Void) -> Void
  private let now: () -> TimeInterval
  private let log: (String) -> Void
  private var passthrough: PassthroughState?
  private var phase: TogglePhase = .idle
  private var generation = 0

  var isActiveOrPending: Bool {
    if case .idle = phase { return false }
    return true
  }

  init(
    selector: InputSourceSelecting,
    schedule: @escaping (TimeInterval, @escaping () -> Void) -> Void = { delay, work in
      if delay <= 0 {
        DispatchQueue.main.async(execute: work)
      } else {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
      }
    },
    now: @escaping () -> TimeInterval = CACurrentMediaTime,
    log: @escaping (String) -> Void = { policyLogger.notice("\($0, privacy: .public)") }
  ) {
    self.selector = selector
    self.schedule = schedule
    self.now = now
    self.log = log
  }

  func notePassthrough(
    bundleID: String,
    active: Bool,
    owner: ObjectIdentifier? = nil,
    now: TimeInterval
  ) {
    _ = now
    if active && !bundleID.isEmpty {
      passthrough = PassthroughState(owner: owner, bundleID: bundleID, deactivatedAt: nil)
    } else {
      passthrough = nil
    }
  }

  func noteDeactivated(owner: ObjectIdentifier? = nil, now: TimeInterval) {
    guard var state = passthrough else { return }
    if let owner, let existingOwner = state.owner, owner != existingOwner {
      return
    }
    if state.deactivatedAt == nil {
      state.deactivatedAt = now
      passthrough = state
    }
  }

  func noteClientActivated() {
    switch phase {
    case .scheduled:
      cancelToggle()
    case .verifying(_, _, let bouncing) where !bouncing:
      cancelToggle()
    default:
      break
    }
  }

  func appActivated(_ bundleID: String?) {
    if bundleID != passthrough?.bundleID {
      passthrough = nil
    }
    switch phase {
    case .idle:
      break
    case .scheduled(let target), .verifying(let target, _, _):
      if bundleID != target {
        cancelToggle()
      }
    }
  }

  func inputSourceChangedAway(now: TimeInterval, isChineseAppSwitching: Bool) {
    switch phase {
    case .verifying(_, _, let bouncing):
      if bouncing {
        return
      }
      cancelToggle()
      return
    case .scheduled:
      if selector.currentInputSourceID() != asciiID {
        cancelToggle()
      }
      return
    case .idle:
      break
    }

    guard enabled,
          !isChineseAppSwitching,
          let state = passthrough,
          selector.currentInputSourceID() == asciiID,
          !selector.isSecureInputEnabled else {
      return
    }
    if let deactivatedAt = state.deactivatedAt,
       now - deactivatedAt > Self.deactivateGraceWindow {
      passthrough = nil
      return
    }

    // Consume passthrough so each direct-ASCII session triggers at most once.
    passthrough = nil
    generation += 1
    let token = generation
    let targetBundleID = state.bundleID
    phase = .scheduled(bundleID: targetBundleID)

    schedule(Self.selectDelay) { [weak self] in
      guard let self,
            token == self.generation,
            case .scheduled(let expected) = self.phase,
            expected == targetBundleID else {
        return
      }
      guard self.selector.currentInputSourceID() == self.asciiID,
            !self.selector.isSecureInputEnabled else {
        self.cancelToggle()
        return
      }
      self.performSelect(bundleID: targetBundleID, token: token, canRetry: true)
    }
  }

  func cancel() {
    passthrough = nil
    cancelToggle()
  }

  private func cancelToggle() {
    generation += 1
    phase = .idle
  }

  private var isSquirrelSelected: Bool {
    selector.currentInputSourceID()?.hasPrefix(ChineseAppSwitcher.squirrelPrefix) ?? false
  }

  private func performSelect(bundleID: String, token: Int, canRetry: Bool) {
    phase = .verifying(bundleID: bundleID, canRetry: canRetry, bouncing: false)
    guard selector.selectInputSource(id: chineseID) else {
      cancelToggle()
      return
    }
    guard token == generation else { return }

    if canRetry {
      schedule(Self.retryDelay) { [weak self] in
        guard let self,
              token == self.generation,
              case .verifying(let expected, true, false) = self.phase,
              expected == bundleID else {
          return
        }
        guard self.isSquirrelSelected, !self.selector.isSecureInputEnabled else {
          self.cancelToggle()
          return
        }
        self.phase = .verifying(bundleID: bundleID, canRetry: false, bouncing: true)
        guard self.selector.selectInputSource(id: self.asciiID) else {
          self.cancelToggle()
          return
        }
        guard token == self.generation else { return }
        self.schedule(Self.selectDelay) { [weak self] in
          guard let self,
                token == self.generation,
                case .verifying(let expected2, false, true) = self.phase,
                expected2 == bundleID else {
            return
          }
          guard self.selector.currentInputSourceID() == self.asciiID,
                !self.selector.isSecureInputEnabled else {
            self.cancelToggle()
            return
          }
          self.performSelect(bundleID: bundleID, token: token, canRetry: false)
        }
      }
    } else {
      schedule(Self.verifyDelay) { [weak self] in
        guard let self,
              token == self.generation,
              case .verifying(let expected, false, false) = self.phase,
              expected == bundleID else {
          return
        }
        let shouldRevert = self.isSquirrelSelected && !self.selector.isSecureInputEnabled
        self.cancelToggle()
        if shouldRevert {
          _ = self.selector.selectInputSource(id: self.asciiID)
          self.log("caps_toggle: no IMK activation within 250ms for \(bundleID); reverted to \(self.asciiID)")
        }
      }
    }
  }
}

/// Handles chinese_apps only: switches to Squirrel, always verifies IMK activation after 250ms
/// for diagnostics, and optionally retries once via ABC when verifyBounce is enabled.
final class ChineseAppSwitcher {
  static let verifyDelay: TimeInterval = 0.25
  static let bounceDelay: TimeInterval = 0.05
  static let programmaticSwitchWindow: TimeInterval = 0.5
  static let squirrelPrefix = "im.rime.inputmethod.Squirrel"

  var apps: Set<String> = []
  var verifyBounce = false
  var chineseID = AutoSwitchSettings.defaultChineseID
  var asciiID = AutoSwitchSettings.defaultAsciiID

  private let selector: InputSourceSelecting
  private let schedule: (TimeInterval, @escaping () -> Void) -> Void
  private let now: () -> TimeInterval
  private let log: (String) -> Void
  private var generation = 0
  private var lastApp: String?
  private var pendingApp: String?
  private var bouncing = false
  private var lastSelectTime: TimeInterval = -.infinity

  var isSwitching: Bool {
    pendingApp != nil
  }

  func isProgrammaticSwitch(at time: TimeInterval) -> Bool {
    isSwitching || (time - lastSelectTime < Self.programmaticSwitchWindow)
  }

  func noteSwitchedAwayFromSquirrel() {
    guard !bouncing else { return }
    if pendingApp != nil {
      cancel()
    }
    lastSelectTime = -.infinity
  }

  init(
    selector: InputSourceSelecting,
    schedule: @escaping (TimeInterval, @escaping () -> Void) -> Void = { delay, work in
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    },
    now: @escaping () -> TimeInterval = CACurrentMediaTime,
    log: @escaping (String) -> Void = { policyLogger.notice("\($0, privacy: .public)") }
  ) {
    self.selector = selector
    self.schedule = schedule
    self.now = now
    self.log = log
  }

  func appActivated(_ bundleID: String) {
    guard bundleID != lastApp else { return }
    lastApp = bundleID
    cancel()
    guard apps.contains(bundleID), !selector.isSecureInputEnabled, !isSquirrelSelected else { return }
    guard selector.selectInputSource(id: chineseID) else { return }
    lastSelectTime = now()
    pendingApp = bundleID
    scheduleVerify(canBounce: verifyBounce, didRetry: false)
  }

  func squirrelClientActivated(_ bundleID: String) {
    if !bouncing && bundleID == pendingApp {
      cancel()
    }
  }

  func cancel() {
    if bouncing && pendingApp != nil && selector.currentInputSourceID() == asciiID {
      if selector.selectInputSource(id: chineseID) {
        lastSelectTime = now()
      }
    }
    generation += 1
    pendingApp = nil
    bouncing = false
  }

  private var isSquirrelSelected: Bool {
    selector.currentInputSourceID()?.hasPrefix(Self.squirrelPrefix) ?? false
  }

  private func scheduleVerify(canBounce: Bool, didRetry: Bool) {
    let token = generation
    schedule(Self.verifyDelay) { [weak self] in
      guard let self, token == self.generation, let app = self.pendingApp else { return }
      // Stop if the user already switched away or entered a password field.
      guard self.isSquirrelSelected, !self.selector.isSecureInputEnabled else {
        self.cancel()
        return
      }
      guard canBounce else {
        if didRetry {
          self.log("chinese_apps: no IMK activation after retry for \(app) (expected if no text field is focused)")
        } else {
          self.log("chinese_apps: no IMK activation within 250ms for \(app) (expected if no text field is focused; set auto_switch/verify_bounce: true to retry via ABC)")
        }
        self.cancel()
        return
      }
      guard self.selector.selectInputSource(id: self.asciiID) else {
        self.cancel()
        return
      }
      self.bouncing = true
      self.schedule(Self.bounceDelay) { [weak self] in
        guard let self, token == self.generation else { return }
        self.bouncing = false
        guard self.selector.selectInputSource(id: self.chineseID) else {
          self.cancel()
          return
        }
        self.lastSelectTime = self.now()
        self.scheduleVerify(canBounce: false, didRetry: true)
      }
    }
  }
}
