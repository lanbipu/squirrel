//
//  SlashCommandTracker.swift
//  Squirrel
//

import AppKit
import Carbon

struct SlashCommandConfig: Equatable {
  var enabled = false
  var triggerAfterSpace = true
  var triggerAfterPunct = true
  var triggerAt = true
  var idleTimeout: TimeInterval = 15

  static func load(from config: SquirrelConfig) -> SlashCommandConfig {
    var result = SlashCommandConfig()
    result.enabled = config.getBool("slash_command/enable") ?? false
    result.triggerAfterSpace = config.getBool("slash_command/trigger_after_space") ?? true
    result.triggerAfterPunct = config.getBool("slash_command/trigger_after_punct") ?? true
    result.triggerAt = config.getBool("slash_command/trigger_at") ?? true
    if let timeout = config.getDouble("slash_command/idle_timeout"), timeout.isFinite && timeout > 0 {
      result.idleTimeout = TimeInterval(timeout)
    }
    return result
  }
}

enum SlashPrecedingContext: Equatable {
  case character(Character)  // Preceding character read from the client
  case lineStart             // Confirmed line start (e.g. location == 0 with non-empty selection)
  case locationZero          // location == 0, length == 0: empty field / line start, or terminal bogus zero
  case unavailable
}

enum SlashKeyDecision: Equatable {
  case passthrough
  case processNormally
}

struct SlashCommandTracker {
  enum CharClass: Equatable {
    case space
    case punct
    case newline
    case tilde
    case other
  }

  private enum TailBase {
    case start
    case unknown
  }

  private enum Trigger {
    case slash
    case at
  }

  private(set) var isActive = false
  private(set) var depth = 0
  private var trigger: Trigger = .slash
  private var pathLike = false
  private var lastWasBackslash = false
  private var lengthKnown = true
  private var lastActivity: TimeInterval = 0
  private var origin: Int?
  private var sawAdvance = false
  private var caretExact = false
  private var lastKeyWasEscape = false
  private var lastKeyWasSelectAll = false
  private var trustsLocationZero = false
  // Store boundary classes only (never raw user characters).
  private var tail: [CharClass] = []
  private var base: TailBase = .start

  private static let tailLimit = 64
  // Allow 1-2 chars of upper slack when slow Chromium clients lag caret updates on '/'.
  private static let caretSlack = 2
  private static let commandMask: NSEvent.ModifierFlags = [.command, .control, .option]
  private static let openPunct: Set<Character> = [
    "：", "，", "。", "；", "！", "？", "、", "（", "「", "『", "《", "【", "“", "‘",
    ":", ",", ";", "!", "?", "(", "[", "{", "=", "|"
  ]

  static func classify(_ ch: Character) -> CharClass {
    if ch.isNewline { return .newline }
    if ch.isWhitespace { return .space }
    if ch == "~" { return .tilde }
    return openPunct.contains(ch) ? .punct : .other
  }

  mutating func resetClientSession() {
    resetToStart()
    trustsLocationZero = false
  }

  mutating func noteObservedCaretLocation(_ location: Int?) {
    guard let location else {
      trustsLocationZero = false
      return
    }
    trustsLocationZero = location > 0
  }

  mutating func resetToStart() {
    deactivate()
    tail.removeAll()
    base = .start
    lastKeyWasEscape = false
    lastKeyWasSelectAll = false
  }

  mutating func resetToUnknown() {
    deactivate()
    tail.removeAll()
    base = .unknown
    lastKeyWasEscape = false
    lastKeyWasSelectAll = false
  }

  mutating func noteCommittedText(_ text: String) {
    guard !text.isEmpty else { return }
    lastKeyWasEscape = false
    lastKeyWasSelectAll = false
    if text.count > Self.tailLimit {
      tail.removeAll()
      base = .unknown
    }
    for ch in text.suffix(Self.tailLimit) {
      push(Self.classify(ch))
    }
  }

  // Called for keyDown events not consumed by librime while preedit is empty.
  mutating func noteUnhandledKeyDown(keyCode: UInt16, characters: String?, modifiers: NSEvent.ModifierFlags) {
    let wasEscape = lastKeyWasEscape
    let wasSelectAll = lastKeyWasSelectAll
    lastKeyWasEscape = false
    lastKeyWasSelectAll = false
    if modifiers.contains(.control) || modifiers.contains(.option) {
      lastKeyWasSelectAll = wasSelectAll
      noteModified(keyCode: keyCode, characters: characters, modifiers: modifiers)
      return
    }
    switch Int(keyCode) {
    case kVK_Return, kVK_ANSI_KeypadEnter:
      resetToStart()
    case kVK_Escape:
      if wasEscape {
        resetToStart()
      } else {
        lastKeyWasEscape = true
      }
    case kVK_Delete:
      if wasSelectAll {
        resetToStart()
      } else {
        pop()
      }
    case kVK_ForwardDelete:
      if wasSelectAll {
        resetToStart()
      } else {
        resetToUnknown()
      }
    case kVK_Tab:
      resetToUnknown()
    case kVK_Home:
      resetToStart()
    case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
         kVK_End, kVK_PageUp, kVK_PageDown:
      resetToUnknown()
    default:
      if let ch = characters?.first, !Self.isControlOrFunction(ch) {
        push(Self.classify(ch))
      }
    }
  }

  // Command / Control / Option shortcuts. keyCode handles Return/Delete; letters use charactersIgnoringModifiers.
  mutating func noteModified(keyCode: UInt16, characters: String?, modifiers: NSEvent.ModifierFlags) {
    let wasSelectAll = lastKeyWasSelectAll
    let key = characters?.lowercased()
    switch Int(keyCode) {
    case kVK_Return, kVK_ANSI_KeypadEnter:
      resetToStart()
    case kVK_Delete:
      if modifiers.contains(.command) || wasSelectAll {
        resetToStart()
      } else {
        resetToUnknown()
      }
    case kVK_ForwardDelete:
      if wasSelectAll {
        resetToStart()
      } else {
        resetToUnknown()
      }
    default:
      let pureCommand = modifiers.intersection([.command, .control, .option, .shift]) == [.command]
      if pureCommand, key == "a" {
        resetToUnknown()
        lastKeyWasSelectAll = true
      } else if wasSelectAll, pureCommand, key == "x" {
        resetToStart()
      } else if modifiers.contains(.control), let key, ["a", "c", "j", "u"].contains(key) {
        resetToStart()
      } else {
        resetToUnknown()
      }
    }
  }

  mutating func evaluateKeyDown(
    keyCode: UInt16,
    characters: String?,
    charactersIgnoringModifiers: String?,
    modifiers: NSEvent.ModifierFlags,
    now: TimeInterval,
    config: SlashCommandConfig,
    canTrigger: () -> Bool,
    preceding: () -> (SlashPrecedingContext, Int?),
    location: () -> Int?
  ) -> SlashKeyDecision {
    guard config.enabled else {
      deactivate()
      return .processNormally
    }
    if isActive, now - lastActivity > config.idleTimeout {
      resetToUnknown()
    }
    if isActive, hasDrifted(location(), now: now) {
      resetToUnknown()
    }
    let command = modifiers.intersection(Self.commandMask)

    guard isActive else {
      guard command.isEmpty else {
        return .processNormally
      }
      if characters == "/" {
        guard !modifiers.contains(.shift), canTrigger() else {
          return .processNormally
        }
        let (context, loc) = preceding()
        let matched = boundary(context, config)
        guard matched.hit else {
          return .processNormally
        }
        activate(trigger: .slash, origin: loc, pathLike: matched.tilde, now: now)
        return .passthrough
      }
      if characters == "@", config.triggerAt {
        guard canTrigger() else {
          return .processNormally
        }
        activate(trigger: .at, origin: location(), pathLike: false, now: now)
        return .passthrough
      }
      return .processNormally
    }

    if !command.isEmpty {
      noteModified(keyCode: keyCode, characters: charactersIgnoringModifiers, modifiers: modifiers)
      return .passthrough
    }
    lastActivity = now
    switch Int(keyCode) {
    case kVK_Return, kVK_ANSI_KeypadEnter:
      if trigger == .at {
        resetToUnknown()
        push(.space)
      } else {
        resetToStart()
      }
    case kVK_Escape:
      deactivate()
      lastKeyWasEscape = true
    case kVK_Space:
      if pathLike && lastWasBackslash {
        advance(.space)
      } else {
        push(.space)
        deactivate()
      }
    case kVK_Tab:
      if trigger == .at {
        resetToUnknown()
        push(.space)
      } else if pathLike {
        lengthKnown = false
      } else {
        resetToUnknown()
      }
    case kVK_Delete:
      pop()
      depth -= 1
      lastWasBackslash = false
      if depth <= 0 {
        if !lengthKnown {
          tail.removeAll()
          base = .unknown
        }
        deactivate()
      }
    case kVK_UpArrow, kVK_DownArrow:
      break
    case kVK_LeftArrow, kVK_RightArrow, kVK_ForwardDelete:
      lengthKnown = false
    default:
      guard let ch = characters?.first, let ascii = ch.asciiValue, (0x21...0x7e).contains(ascii) else {
        resetToUnknown()
        return .processNormally
      }
      // Exit immediately on // or /* comment openings.
      if trigger == .slash, depth == 1, !pathLike, ch == "/" || ch == "*" {
        push(.other)
        deactivate()
        return .passthrough
      }
      if ch == "/" {
        pathLike = true
      }
      advance(.other)
      lastWasBackslash = ch == "\\"
    }
    return .passthrough
  }

  private mutating func activate(trigger: Trigger, origin: Int?, pathLike: Bool, now: TimeInterval) {
    isActive = true
    depth = 1
    self.trigger = trigger
    self.pathLike = pathLike
    lastWasBackslash = false
    lengthKnown = true
    lastActivity = now
    self.origin = origin
    sawAdvance = false
    caretExact = false
    lastKeyWasEscape = false
    lastKeyWasSelectAll = false
    push(.other)
  }

  private mutating func advance(_ cls: CharClass) {
    push(cls)
    depth += 1
    lastWasBackslash = false
  }

  private mutating func deactivate() {
    isActive = false
    depth = 0
    trigger = .slash
    origin = nil
    pathLike = false
    lastWasBackslash = false
  }

  // Caret must stay within [origin, origin + depth + caretSlack] while typing continuously;
  // once settled (>0.3s), enforce exact expected caret for clients that report exact offsets.
  private mutating func hasDrifted(_ loc: Int?, now: TimeInterval) -> Bool {
    guard let loc, var origin else { return false }
    let settled = now - lastActivity > 0.3
    // R2: origin sampled right after a commit may be stale; rebase once on the first key after '@'.
    if trigger == .at, depth == 1, !settled, loc < origin || loc > origin + depth + Self.caretSlack {
      origin = loc - depth
      self.origin = origin
    }
    if loc > origin {
      sawAdvance = true
    }
    if loc < origin {
      return true
    }
    if lengthKnown {
      let expected = origin + depth
      // R1: lag slack only applies while typing continuously.
      if loc > expected + (settled ? 0 : Self.caretSlack) {
        return true
      }
      if settled && caretExact && loc != expected {
        return true
      }
      if loc == expected {
        caretExact = true
      }
    }
    return sawAdvance && loc == origin && now - lastActivity > 0.15
  }

  private func boundary(_ context: SlashPrecedingContext, _ config: SlashCommandConfig) -> (hit: Bool, tilde: Bool) {
    func test(_ cls: CharClass) -> (hit: Bool, tilde: Bool) {
      switch cls {
      case .newline: return (true, false)
      case .tilde: return (true, true)
      case .space: return (config.triggerAfterSpace, false)
      case .punct: return (config.triggerAfterPunct, false)
      case .other: return (false, false)
      }
    }
    switch context {
    case .character(let ch):
      return test(Self.classify(ch))
    case .lineStart:
      return (true, false)
    case .locationZero:
      if trustsLocationZero {
        return (true, false)
      }
    case .unavailable:
      break
    }
    if let last = tail.last {
      return test(last)
    }
    return (base == .start, false)
  }

  private mutating func push(_ cls: CharClass) {
    tail.append(cls)
    if tail.count > Self.tailLimit {
      tail.removeFirst()
      base = .unknown
    }
  }

  private mutating func pop() {
    if !tail.isEmpty {
      tail.removeLast()
    }
  }

  private static func isControlOrFunction(_ ch: Character) -> Bool {
    guard let v = ch.unicodeScalars.first?.value else { return true }
    return v < 0x20 || v == 0x7f || (0xF700...0xF8FF).contains(v)
  }
}
