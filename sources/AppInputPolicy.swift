//
//  AppInputPolicy.swift
//  Squirrel
//

import Carbon
import Foundation
import QuartzCore
import os

private let policyLogger = Logger(subsystem: "im.rime.inputmethod.Squirrel", category: "policy")

struct AutoSwitchSettings: Equatable {
  static let defaultAsciiID = "com.apple.keylayout.ABC"
  static let defaultChineseID = "im.rime.inputmethod.Squirrel.Hans"

  var enabled = false
  var verifyBounce = false
  var asciiID = AutoSwitchSettings.defaultAsciiID
  var chineseID = AutoSwitchSettings.defaultChineseID
  var launcherApps: Set<String> = []
  var passthroughApps: Set<String> = []
  var chineseApps: Set<String> = []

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

    let passthrough = launchers.union(asciiApps)
    let conflicts = chineseApps.intersection(passthrough).sorted()
    if !conflicts.isEmpty {
      chineseApps.subtract(passthrough)
      for app in conflicts {
        warn("auto_switch: '\(app)' appears in both passthrough (launcher_apps/ascii_apps) and chinese_apps; passthrough takes precedence")
      }
    }

    settings.launcherApps = launchers
    settings.passthroughApps = passthrough
    settings.chineseApps = chineseApps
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
      return false
    }
    // Receiving an IMK client activation proves Squirrel is currently selected;
    // self-heal squirrelSelected in case a distributed TIS notification was missed.
    let wasSelected = squirrelSelected
    if !squirrelSelected {
      squirrelSelected = true
      selectedSince = programmaticSwitch ? -.infinity : now
    }
    guard config.enabled, config.apps.contains(bundleID) else {
      activeApp = nil
      overridden = false
      return false
    }
    if activeApp != bundleID {
      activeApp = bundleID
      overridden = false
    }
    if !wasSelected || now - selectedSince < Self.switchWindow {
      overridden = true
    }
    return !overridden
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
