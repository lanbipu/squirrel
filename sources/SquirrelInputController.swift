//
//  SquirrelInputController.swift
//  Squirrel
//
//  Created by Leo Liu on 5/7/24.
//

import InputMethodKit
import QuartzCore

final class SquirrelInputController: IMKInputController {
  private static let keyRollOver = 50
  private static var unknownAppCnt: UInt = 0

  private weak var client: IMKTextInput?
  private weak var lastClientObject: AnyObject?
  private let rimeAPI: RimeApi_stdbool = rime_get_api_stdbool().pointee
  private var preedit: String = ""
  private var selRange: NSRange = NSRange(location: 0, length: 0)
  private var caretPos: Int = 0
  private var lastModifiers: NSEvent.ModifierFlags = .init()
  private var session: RimeSessionId = 0
  private var schemaId: String = ""
  private var inlinePreedit = false
  private var inlineCandidate = false
  private var syncedLinear: Bool?
  private var syncedVertical: Bool?
  private var syncedSoftCursor: Bool?
  private var appliedAppOptionDefaults: [String: Bool] = [:]
  private var chordKeyCodes: [UInt32] = .init(repeating: 0, count: SquirrelInputController.keyRollOver)
  private var chordModifiers: [UInt32] = .init(repeating: 0, count: SquirrelInputController.keyRollOver)
  private var chordKeyCount: Int = 0
  private var chordTimer: Timer?
  private var chordDuration: TimeInterval = 0
  private var currentApp: String = ""
  private var slashTracker = SlashCommandTracker()
  private var isDirectAsciiClient = false
  private var isServerActive = false
  private var clientActivationGeneration: UInt64 = 0
  private var addressBarProbeGeneration: UInt64 = 0
  private var addressBarFirstKeyProbed = false
  private var pendingCommandShortcutReprobe = false
  private(set) var addressBarProbeCount = 0
  var addressBarProbeDelay: TimeInterval = 0.05
  var frontmostAppProvider: () -> (bundleID: String?, pid: pid_t) = {
    let app = NSWorkspace.shared.frontmostApplication
    return (app?.bundleIdentifier, app?.processIdentifier ?? 0)
  }
  var windowListProvider: (pid_t) -> [WindowSnapshot] = AddressBarDetector.fetchWindows(forPID:)
  var screenGeometryProvider: () -> (primaryHeight: CGFloat, screens: [CGRect]) = AddressBarDetector.currentScreensCG
  private var notificationObservers: [NSObjectProtocol] = []
  private var pendingReservedComments: [ReservedPropertyKey: Set<Int>?] = [:]

  func refreshDirectAsciiState() {
    let delegate = NSApp.squirrelAppDelegate
    addressBarFirstKeyProbed = false
    pendingCommandShortcutReprobe = false
    addressBarProbeCount = 0
    addressBarProbeGeneration &+= 1
    let passthrough = delegate.clientActivated(bundleID: currentApp)
    setDirectAsciiClient(passthrough, notifyToggler: true)
    if !delegate.slashCommandConfig.enabled {
      slashTracker.resetToStart()
    }
    if !passthrough && delegate.addressBarPolicy.applies(to: currentApp) {
      scheduleAddressBarProbe(delay: addressBarProbeDelay)
    }
  }

  // swiftlint:disable:next cyclomatic_complexity
  override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
    guard let event = event else { return false }
    let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    let changes = lastModifiers.symmetricDifference(modifiers)

    // Return true to consume the key event; return false to pass it to the client app.
    var handled = false

    if let senderClient = sender as? IMKTextInput {
      self.client = senderClient
    }

    if session == 0 || !rimeAPI.find_session(session) {
      createSession()
      if session == 0 {
        return false
      }
      isServerActive = true
      clientActivationGeneration &+= 1
      slashTracker.resetClientSession()
      refreshDirectAsciiState()
    }

    syncClientAppIfNeeded()

    if let panel = NSApp.squirrelAppDelegate.panel, panel.inputController !== self {
      panel.inputController = self
    }

    switch event.type {
    case .flagsChanged:
      if lastModifiers == modifiers {
        handled = true
        break
      }
      let rimeModifiers: UInt32 = SquirrelKeycode.osxModifiersToRime(modifiers: modifiers)
      let eventKeyCode = event.keyCode
      var sentKey = false
      var anyHandled = false

      if changes.contains(.capsLock) {
        // Rime expects XK_Caps_Lock before the lock mask changes; NSFlagsChanged has already applied it.
        if processKey(UInt32(XK_Caps_Lock), modifiers: rimeModifiers ^ kLockMask.rawValue) {
          anyHandled = true
        }
        sentKey = true
      }

      // Process releases first because some modifier releases arrive with the next keydown.
      var buffer = [(keycode: UInt32, modifier: UInt32)]()
      for flag in [NSEvent.ModifierFlags.shift, .control, .option, .command] where changes.contains(flag) {
        guard let rimeKeycode = SquirrelKeycode.modifierKeycode(for: flag, eventKeyCode: eventKeyCode) else { continue }
        if modifiers.contains(flag) {
          buffer.append((keycode: rimeKeycode, modifier: rimeModifiers))
        } else {
          buffer.insert((keycode: rimeKeycode, modifier: rimeModifiers | kReleaseMask.rawValue), at: 0)
        }
      }
      for (keycode, modifier) in buffer {
        if processKey(keycode, modifiers: modifier) {
          anyHandled = true
        }
        sentKey = true
      }

      lastModifiers = modifiers
      if changes.contains(.command) {
        let delegate = NSApp.squirrelAppDelegate
        if delegate.addressBarPolicy.applies(to: currentApp) {
          if modifiers.contains(.command) {
            if preedit.isEmpty {
              pendingCommandShortcutReprobe = true
            }
          } else if pendingCommandShortcutReprobe {
            // Command was pressed and released without a keyDown reaching IMK (menu-bar
            // performKeyEquivalent such as Cmd+F / Cmd+L / Cmd+T in Chrome). Re-arm probing
            // because BridgedContentView keeps the same IMK client across Address Bar <-> Find Bar.
            pendingCommandShortcutReprobe = false
            if preedit.isEmpty {
              addressBarFirstKeyProbed = false
              scheduleAddressBarProbe(delay: max(addressBarProbeDelay, 0.08))
            }
          }
        } else {
          pendingCommandShortcutReprobe = false
        }
      }
      let rimeRelevantChanges = changes.intersection([.capsLock, .shift, .control, .option, .command])
      if sentKey && (anyHandled || rimeRelevantChanges != [.command]) {
        rimeUpdate()
      }

    case .keyDown:
      let delegate = NSApp.squirrelAppDelegate
      let isAddressBarApp = delegate.addressBarPolicy.applies(to: currentApp)
      let isFocusCommand = isAddressBarApp && modifiers.contains(.command) && Self.isFocusChangingCommand(event, modifiers: modifiers)
      if modifiers.contains(.command) {
        pendingCommandShortcutReprobe = false
      } else if pendingCommandShortcutReprobe {
        pendingCommandShortcutReprobe = false
        if isAddressBarApp && preedit.isEmpty {
          addressBarFirstKeyProbed = false
        }
      }
      if isAddressBarApp && !isFocusCommand && !addressBarFirstKeyProbed && preedit.isEmpty {
        addressBarFirstKeyProbed = true
        applyAddressBarProbe(isFinal: true)
      }
      if isFocusCommand {
        addressBarFirstKeyProbed = false
        scheduleAddressBarProbe(delay: max(addressBarProbeDelay, 0.08))
      }
      if isDirectAsciiClient {
        break
      }
      let slashConfig = delegate.slashCommandConfig
      // Let client apps handle Command shortcuts.
      if modifiers.contains(.command) {
        if slashConfig.enabled {
          slashTracker.noteModified(
            keyCode: event.keyCode,
            characters: event.charactersIgnoringModifiers,
            modifiers: modifiers
          )
        }
        break
      }
      if slashConfig.enabled {
        let decision = slashTracker.evaluateKeyDown(
          keyCode: event.keyCode,
          characters: event.characters,
          charactersIgnoringModifiers: event.charactersIgnoringModifiers,
          modifiers: modifiers,
          now: CACurrentMediaTime(),
          config: slashConfig,
          canTrigger: { self.preedit.isEmpty && !self.rimeAPI.get_option(self.session, "ascii_mode") },
          preceding: { self.querySlashContext() },
          location: { self.queryCaretLocation() }
        )
        if decision == .passthrough {
          break
        }
      }

      let keyCode = event.keyCode
      var keyChars = event.charactersIgnoringModifiers
      let capitalModifiers = modifiers.isSubset(of: [.shift, .capsLock])
      if let code = keyChars?.first,
         (capitalModifiers && !code.isLetter) || (!capitalModifiers && !code.isASCII) {
        keyChars = event.characters
      }
      let rimeKeycode = SquirrelKeycode.osxKeycodeToRime(keycode: keyCode, keychar: keyChars?.first,
                                                         shift: modifiers.contains(.shift),
                                                         caps: modifiers.contains(.capsLock))
      if rimeKeycode != 0 && rimeKeycode != UInt32(XK_VoidSymbol) {
        let rimeModifiers = SquirrelKeycode.osxModifiersToRime(modifiers: modifiers)
        handled = processKey(rimeKeycode, modifiers: rimeModifiers)
        let panel = NSApp.squirrelAppDelegate.panel
        let isIdleUnhandled = !handled && preedit.isEmpty &&
          !(panel?.isVisible ?? false) &&
          !(panel?.hasPendingStatusMessage ?? false) &&
          pendingReservedComments.isEmpty
        if !isIdleUnhandled {
          rimeUpdate()
        }
      }
      if slashConfig.enabled && !handled && preedit.isEmpty {
        slashTracker.noteUnhandledKeyDown(
          keyCode: keyCode,
          characters: modifiers.isDisjoint(with: [.control, .option]) ? event.characters : event.charactersIgnoringModifiers,
          modifiers: modifiers
        )
      }

    default:
      break
    }

    return handled
  }

  func selectCandidate(_ index: Int) -> Bool {
    let success = rimeAPI.select_candidate_on_current_page(session, index)
    if success {
      rimeUpdate()
    }
    return success
  }

  // swiftlint:disable:next identifier_name
  func page(up: Bool) -> Bool {
    var handled = false
    handled = rimeAPI.change_page(session, up)
    if handled {
      rimeUpdate()
    }
    return handled
  }

  func moveCaret(forward: Bool) -> Bool {
    guard session != 0 && rimeAPI.find_session(session) else { return false }
    let currentCaretPos = Int(rimeAPI.get_caret_pos(session))
    guard let input = rimeAPI.get_input(session) else { return false }
    let inputStr = String(cString: input)
    let currentIndex = Self.safeIndex(in: inputStr, utf8Offset: currentCaretPos)
    let newIndex: String.Index
    if forward {
      guard currentIndex > inputStr.startIndex else { return false }
      newIndex = inputStr.index(before: currentIndex)
    } else {
      guard currentIndex < inputStr.endIndex else { return false }
      newIndex = inputStr.index(after: currentIndex)
    }
    let newCaretPos = inputStr.utf8.distance(from: inputStr.startIndex, to: newIndex)
    rimeAPI.set_caret_pos(session, newCaretPos)
    rimeUpdate()
    return true
  }

  static func safeIndex(in string: String, utf8Offset: Int) -> String.Index {
    let clampedOffset = max(0, utf8Offset)
    var idx = string.utf8.index(string.utf8.startIndex, offsetBy: clampedOffset, limitedBy: string.utf8.endIndex) ?? string.utf8.endIndex
    while idx > string.startIndex && String.Index(idx, within: string) == nil {
      idx = string.utf8.index(before: idx)
    }
    return String.Index(idx, within: string) ?? string.startIndex
  }

  static func modifierFlags(from cgFlags: CGEventFlags) -> NSEvent.ModifierFlags {
    var flags: NSEvent.ModifierFlags = []
    if cgFlags.contains(.maskAlphaShift) { flags.insert(.capsLock) }
    if cgFlags.contains(.maskShift) { flags.insert(.shift) }
    if cgFlags.contains(.maskControl) { flags.insert(.control) }
    if cgFlags.contains(.maskAlternate) { flags.insert(.option) }
    if cgFlags.contains(.maskCommand) { flags.insert(.command) }
    return flags
  }

  override func recognizedEvents(_ sender: Any!) -> Int {
    return Int(NSEvent.EventTypeMask.Element(arrayLiteral: .keyDown, .flagsChanged).rawValue)
  }

  override func activateServer(_ sender: Any!) {
    self.client ?= sender as? IMKTextInput
    var keyboardLayout = NSApp.squirrelAppDelegate.config?.getString("keyboard_layout") ?? ""
    if keyboardLayout == "last" || keyboardLayout == "" {
      keyboardLayout = ""
    } else if keyboardLayout == "default" {
      keyboardLayout = "com.apple.keylayout.ABC"
    } else if !keyboardLayout.hasPrefix("com.apple.keylayout.") {
      keyboardLayout = "com.apple.keylayout.\(keyboardLayout)"
    }
    if keyboardLayout != "" {
      client?.overrideKeyboard(withKeyboardNamed: keyboardLayout)
    }
    // Activation delivers no flagsChanged event, and NSEvent.modifierFlags
    // only reflects this process's own event stream, so lastModifiers may
    // disagree with the actual hardware modifier state by now. Seed all 5
    // modifiers from the session-wide hardware state so subsequent transitions
    // neither drop real presses/releases nor emit phantom ones.
    lastModifiers = Self.modifierFlags(from: CGEventSource.flagsState(.combinedSessionState))
    syncClientAppIfNeeded(refreshDirectAscii: false)
    preedit = ""
    selRange = NSRange(location: 0, length: 0)
    caretPos = 0
    NSApp.squirrelAppDelegate.panel?.inputController = self
    if NSApp.squirrelAppDelegate.showStatusIcon && session != 0 && rimeAPI.find_session(session) {
      let state = rimeAPI.get_option(session, "ascii_mode")
      let label = rimeAPI.get_state_label_abbreviated(session, "ascii_mode", state, true).asString
      NSApp.squirrelAppDelegate.updateStatusIcon(asciiMode: state, schemaLabel: label)
    }
    isServerActive = true
    clientActivationGeneration &+= 1
    slashTracker.resetClientSession()
    refreshDirectAsciiState()
  }

  override init!(server: IMKServer!, delegate: Any!, client: Any!) {
    self.client = client as? IMKTextInput
    super.init(server: server, delegate: delegate, client: client)
    createSession()

    notificationObservers.append(
      NotificationCenter.default.addObserver(
        forName: .init("SquirrelSetASCIIModeNotification"),
        object: nil,
        queue: nil
      ) { [weak self] notification in
        self?.handleASCIIModeToggle(notification)
      }
    )

    notificationObservers.append(
      NotificationCenter.default.addObserver(
        forName: .init("SquirrelReportASCIIModeNotification"),
        object: nil,
        queue: nil
      ) { [weak self] notification in
        self?.reportASCIIMode(notification)
      }
    )
  }

  override func deactivateServer(_ sender: Any!) {
    let wasActive = isServerActive
    isServerActive = false
    if wasActive {
      let now = CACurrentMediaTime()
      let delegate = NSApp.squirrelAppDelegate
      delegate.capsToggler.noteDeactivated(owner: ObjectIdentifier(self), now: now)
      if delegate.addressBarPolicy.applies(to: currentApp) {
        delegate.addressBarPolicy.clientDeactivated(now: now)
      }
    }
    clearChord()
    hidePalettes()
    commitComposition(sender)
    clientActivationGeneration &+= 1
    addressBarProbeGeneration &+= 1
    addressBarFirstKeyProbed = false
    pendingCommandShortcutReprobe = false
    slashTracker.resetClientSession()
    setDirectAsciiClient(false, notifyToggler: false)
    if let panel = NSApp.squirrelAppDelegate.panel, panel.inputController === self {
      panel.inputController = nil
    }
    client = nil
    lastClientObject = nil
    lastModifiers = []
    specialCommentIndices = [:]
    pendingReservedComments.removeAll()
  }

  override func hidePalettes() {
    NSApp.squirrelAppDelegate.panel?.hide()
    super.hidePalettes()
  }

  override func commitComposition(_ sender: Any!) {
    self.client ?= sender as? IMKTextInput
    if session != 0 && rimeAPI.find_session(session) {
      if let input = rimeAPI.get_input(session) {
        let inputStr = String(cString: input)
        if !inputStr.isEmpty {
          commit(string: inputStr)
          rimeAPI.clear_composition(session)
          return
        }
      }
    }
    if !preedit.isEmpty {
      commit(string: "")
    }
  }

  override func menu() -> NSMenu! {
    let deploy = NSMenuItem(title: NSLocalizedString("Deploy", comment: "Menu item"), action: #selector(deploy), keyEquivalent: "`")
    deploy.target = self
    deploy.keyEquivalentModifierMask = [.control, .option]
    let sync = NSMenuItem(title: NSLocalizedString("Sync user data", comment: "Menu item"), action: #selector(syncUserData), keyEquivalent: "")
    sync.target = self
    let logDir = NSMenuItem(title: NSLocalizedString("Logs...", comment: "Menu item"), action: #selector(openLogFolder), keyEquivalent: "")
    logDir.target = self
    let setting = NSMenuItem(title: NSLocalizedString("Settings...", comment: "Menu item"), action: #selector(openRimeFolder), keyEquivalent: "")
    setting.target = self
    let wiki = NSMenuItem(title: NSLocalizedString("Rime Wiki...", comment: "Menu item"), action: #selector(openWiki), keyEquivalent: "")
    wiki.target = self

    let menu = NSMenu()
    menu.addItem(deploy)
    menu.addItem(sync)
    menu.addItem(logDir)
    menu.addItem(setting)
    menu.addItem(wiki)
    if NSApp.squirrelAppDelegate.hasUpdateFeed {
      let update = NSMenuItem(title: NSLocalizedString("Check for updates...", comment: "Menu item"), action: #selector(checkForUpdates), keyEquivalent: "")
      update.target = self
      menu.addItem(update)
    }

    return menu
  }

  @objc func deploy() {
    NSApp.squirrelAppDelegate.deploy()
  }

  @objc func syncUserData() {
    NSApp.squirrelAppDelegate.syncUserData()
  }

  @objc func openLogFolder() {
    NSApp.squirrelAppDelegate.openLogFolder()
  }

  @objc func openRimeFolder() {
    NSApp.squirrelAppDelegate.openRimeFolder()
  }

  @objc func checkForUpdates() {
    NSApp.squirrelAppDelegate.checkForUpdates()
  }

  @objc func openWiki() {
    NSApp.squirrelAppDelegate.openWiki()
  }

  private(set) var specialCommentIndices: [ReservedPropertyKey: Set<Int>] = [:]

  func handleReservedProperty(key rawKey: String, value rawValue: String, for sessionId: RimeSessionId) throws(ReservedPropertyError) {
    guard session == sessionId, session != 0, rimeAPI.find_session(session) else { return }
    guard let key = ReservedPropertyKey(rawValue: rawKey) else { throw .unknownInput(rawKey) }
    switch key {
    case .refreshUI:
      rimeUpdate(clearReservedComments: false)
    case .commentHighlight, .commentWarning:
      if rawValue.isEmpty {
        pendingReservedComments.updateValue(nil, forKey: key)
      } else {
        let parsed = try ReservedPropertyValue.parse(rawValue)
        let indices = try parsed.indices()
        if indices.isEmpty {
          pendingReservedComments.updateValue(nil, forKey: key)
        } else {
          pendingReservedComments.updateValue(indices, forKey: key)
        }
      }
    }
  }

  deinit {
    for observer in notificationObservers {
      NotificationCenter.default.removeObserver(observer)
    }
    destroySession()
  }
}

private extension SquirrelInputController {

  func onChordTimer(_: Timer) {
    var processedKeys = false
    if chordKeyCount > 0 && session != 0 && rimeAPI.find_session(session) {
      // Chord typing releases are synthesized after the configured timeout.
      for i in 0..<chordKeyCount {
        let handled = rimeAPI.process_key(session, Int32(chordKeyCodes[i]), Int32(chordModifiers[i] | kReleaseMask.rawValue))
        if handled {
          processedKeys = true
        }
      }
    }
    clearChord()
    if processedKeys {
      rimeUpdate()
    }
  }

  func updateChord(keycode: UInt32, modifiers: UInt32) {
    for i in 0..<chordKeyCount where chordKeyCodes[i] == keycode {
      return
    }
    if chordKeyCount >= Self.keyRollOver {
      return
    }
    chordKeyCodes[chordKeyCount] = keycode
    chordModifiers[chordKeyCount] = modifiers
    chordKeyCount += 1
    if let timer = chordTimer, timer.isValid {
      timer.invalidate()
    }
    chordDuration = 0.1
    if let duration = NSApp.squirrelAppDelegate.config?.getDouble("chord_duration"), duration > 0 {
      chordDuration = duration
    }
    chordTimer = Timer.scheduledTimer(withTimeInterval: chordDuration, repeats: false) { [weak self] timer in
      self?.onChordTimer(timer)
    }
  }

  func clearChord() {
    chordKeyCount = 0
    if let timer = chordTimer {
      if timer.isValid {
        timer.invalidate()
      }
      chordTimer = nil
    }
  }

  func createSession() {
    let app: String
    if let bundleID = client?.bundleIdentifier() {
      app = bundleID
      lastClientObject = client as AnyObject?
    } else {
      SquirrelInputController.unknownAppCnt &+= 1
      app = "UnknownApp\(SquirrelInputController.unknownAppCnt)"
      lastClientObject = nil
    }
    print("createSession: \(app)")
    currentApp = app
    session = rimeAPI.create_session()
    schemaId = ""
    syncedLinear = nil
    syncedVertical = nil
    syncedSoftCursor = nil
    appliedAppOptionDefaults.removeAll()
    specialCommentIndices = [:]
    pendingReservedComments.removeAll()

    if session != 0 {
      updateAppOptions()
    }
  }

  func syncClientAppIfNeeded(refreshDirectAscii: Bool = true) {
    let currentClientObject = self.client as AnyObject?
    if currentClientObject !== lastClientObject || currentApp.isEmpty {
      lastClientObject = currentClientObject
      if let app = self.client?.bundleIdentifier(), currentApp != app {
        currentApp = app
        if session != 0 && rimeAPI.find_session(session) {
          updateAppOptions()
        }
        if refreshDirectAscii {
          isServerActive = true
          clientActivationGeneration &+= 1
          slashTracker.resetClientSession()
          refreshDirectAsciiState()
        }
      }
    }
  }

  func setDirectAsciiClient(_ active: Bool, notifyToggler: Bool = true) {
    isDirectAsciiClient = active
    if notifyToggler {
      NSApp.squirrelAppDelegate.capsToggler.notePassthrough(
        bundleID: currentApp,
        active: active,
        owner: ObjectIdentifier(self),
        now: CACurrentMediaTime()
      )
    }
  }

  static func isFocusChangingCommand(_ event: NSEvent, modifiers: NSEvent.ModifierFlags) -> Bool {
    guard let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
    if modifiers.contains(.shift) {
      return key == "a" || key == "n" || key == "t"
    }
    return key == "f" || key == "g" || key == "l" || key == "t" || key == "k" || key == "d" || key == "n"
  }

  func scheduleAddressBarProbe(delay: TimeInterval) {
    addressBarProbeGeneration &+= 1
    let probeGen = addressBarProbeGeneration
    let activationGen = clientActivationGeneration
    let expectedApp = currentApp
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
      guard let self,
            self.clientActivationGeneration == activationGen,
            self.addressBarProbeGeneration == probeGen,
            self.currentApp == expectedApp,
            !self.addressBarFirstKeyProbed,
            self.preedit.isEmpty else {
        return
      }
      self.applyAddressBarProbe(isFinal: false)
    }
  }

  func applyAddressBarProbe(isFinal: Bool) {
    let delegate = NSApp.squirrelAppDelegate
    guard delegate.addressBarPolicy.applies(to: currentApp) else { return }
    addressBarProbeCount += 1
    let outcome = probeAddressBarOutcome()
    let shouldPassthrough = delegate.addressBarPolicy.resolve(outcome: outcome, isFinal: isFinal)
    setDirectAsciiClient(shouldPassthrough, notifyToggler: true)
  }

  func probeAddressBarOutcome() -> AddressBarProbeOutcome {
    guard let client = client else { return .indeterminate }
    guard let rawAttrs = client.validAttributesForMarkedText() else {
      return .indeterminate
    }
    let attrNames = rawAttrs.map { String(describing: $0) }
    guard AddressBarDetector.isBrowserUI(attributes: attrNames) else {
      return .notAddressBar
    }

    var caretCocoa = NSRect.zero
    _ = client.attributes(forCharacterIndex: 0, lineHeightRectangle: &caretCocoa)
    guard AddressBarDetector.isValidCaret(caretCocoa) else {
      return .indeterminate
    }

    let (frontBundleID, frontPID) = frontmostAppProvider()
    guard frontBundleID == currentApp, frontPID > 0 else {
      return .indeterminate
    }

    let (primaryHeight, screens) = screenGeometryProvider()
    let caretCG = AddressBarDetector.cocoaRectToCG(caretCocoa, primaryScreenHeight: primaryHeight)
    let windows = windowListProvider(frontPID)
    guard !windows.isEmpty else {
      return .indeterminate
    }

    return AddressBarDetector.isToolbarCaret(caret: caretCG, windows: windows, screens: screens)
      ? .addressBar
      : .notAddressBar
  }

  func queryCaretLocation() -> Int? {
    guard let client = client else { return nil }
    let range = client.selectedRange()
    guard range.location != NSNotFound, range.location >= 0 else { return nil }
    return range.location
  }

  func querySlashContext() -> (SlashPrecedingContext, Int?) {
    guard let client = client else { return (.unavailable, nil) }
    let range = client.selectedRange()
    guard range.location != NSNotFound, range.location >= 0 else { return (.unavailable, nil) }
    if range.location == 0 {
      return (range.length > 0 ? .lineStart : .locationZero, 0)
    }
    let prevRange = NSRange(location: range.location - 1, length: 1)
    if let str = client.attributedSubstring(from: prevRange)?.string, let ch = str.last {
      return (.character(ch), range.location)
    }
    return (.unavailable, range.location)
  }

  // Sample selectedRange once asynchronously after a commit so native clients that report
  // real caret offsets (> 0) earn trust for location == 0 (mouse Send / empty box), while
  // bogus-zero terminals and draining xterm.js helper textareas stay on the shadow tail.
  func scheduleCaretTrustProbe(forCommittedText text: String) {
    guard NSApp.squirrelAppDelegate.slashCommandConfig.enabled,
          !isDirectAsciiClient,
          !text.isEmpty,
          !text.allSatisfy(\.isNewline) else {
      return
    }
    let gen = clientActivationGeneration
    DispatchQueue.main.async { [weak self] in
      guard let self, self.clientActivationGeneration == gen, self.preedit.isEmpty else { return }
      self.slashTracker.noteObservedCaretLocation(self.queryCaretLocation())
    }
  }

  func updateAppOptions() {
    guard !currentApp.isEmpty, session != 0 else { return }
    let appOptions = NSApp.squirrelAppDelegate.config?.getAppOptions(currentApp) ?? [:]

    // Restore any previously overridden app-option keys not present for the new app.
    for (key, previousValue) in appliedAppOptionDefaults where appOptions[key] == nil {
      if rimeAPI.get_option(session, key) != previousValue {
        print("reset app option: \(key) = \(previousValue)")
        rimeAPI.set_option(session, key, previousValue)
      }
      appliedAppOptionDefaults.removeValue(forKey: key)
    }

    for (key, value) in appOptions {
      if appliedAppOptionDefaults[key] == nil {
        appliedAppOptionDefaults[key] = rimeAPI.get_option(session, key)
      }
      if rimeAPI.get_option(session, key) != value {
        print("set app option: \(key) = \(value)")
        rimeAPI.set_option(session, key, value)
      }
    }
    if let reportBundleID = NSApp.squirrelAppDelegate.config?.getBool("unsafe/report_bundleid"), reportBundleID {
      currentApp.withCString { name in
        rimeAPI.set_property(session, "client_app", name)
      }
    }
    updateInlineOptions()
  }

  func updateInlineOptions() {
    guard session != 0, let panel = NSApp.squirrelAppDelegate.panel else { return }
    let noInline = rimeAPI.get_option(session, "no_inline")
    inlinePreedit = (panel.inlinePreedit && !noInline) || rimeAPI.get_option(session, "inline")
    inlineCandidate = panel.inlineCandidate && !noInline
    let softCursor = !inlinePreedit
    if syncedSoftCursor != softCursor {
      syncedSoftCursor = softCursor
      rimeAPI.set_option(session, "soft_cursor", softCursor)
    }
  }

  func syncLayoutOptions() {
    guard session != 0, let panel = NSApp.squirrelAppDelegate.panel else { return }
    let linear = panel.linear
    if syncedLinear != linear {
      syncedLinear = linear
      rimeAPI.set_option(session, "_linear", linear)
    }
    let vertical = panel.vertical
    if syncedVertical != vertical {
      syncedVertical = vertical
      rimeAPI.set_option(session, "_vertical", vertical)
    }
  }

  func syncSchemaIfNeeded() {
    var newSchemaId: String?
    withUnsafeTemporaryAllocation(of: CChar.self, capacity: 256) { buffer in
      guard let base = buffer.baseAddress else { return }
      base[0] = 0
      base[buffer.count - 1] = 0
      guard rimeAPI.get_current_schema(session, base, buffer.count - 1) else { return }
      base[buffer.count - 1] = 0
      if !schemaId.isEmpty && schemaId.withCString({ strcmp($0, base) == 0 }) {
        return
      }
      newSchemaId = String(cString: base)
    }
    if let newSchemaId {
      schemaId = newSchemaId
      NSApp.squirrelAppDelegate.loadSettings(for: schemaId)
      updateInlineOptions()
      syncLayoutOptions()
    }
  }

  func destroySession() {
    if session != 0 {
      _ = rimeAPI.destroy_session(session)
      session = 0
    }
    clearChord()
  }

  func processKey(_ rimeKeycode: UInt32, modifiers rimeModifiers: UInt32) -> Bool {
    syncLayoutOptions()

    let handled = rimeAPI.process_key(session, Int32(rimeKeycode), Int32(rimeModifiers))

    if !handled {
      let isVimBackInCommandMode = rimeKeycode == XK_Escape || ((rimeModifiers & kControlMask.rawValue != 0) && (rimeKeycode == XK_c || rimeKeycode == XK_C || rimeKeycode == XK_bracketleft))
      if isVimBackInCommandMode && rimeAPI.get_option(session, "vim_mode") &&
          !rimeAPI.get_option(session, "ascii_mode") {
        rimeAPI.set_option(session, "ascii_mode", true)
      }
    } else {
      let isChordingKey = switch Int32(rimeKeycode) {
      case XK_space...XK_asciitilde, XK_Control_L, XK_Control_R, XK_Alt_L, XK_Alt_R, XK_Shift_L, XK_Shift_R:
        true
      default:
        false
      }
      if isChordingKey && rimeAPI.get_option(session, "_chord_typing") {
        updateChord(keycode: rimeKeycode, modifiers: rimeModifiers)
      } else if (rimeModifiers & kReleaseMask.rawValue) == 0 {
        clearChord()
      }
    }

    return handled
  }

  func rimeConsumeCommittedText() {
    var commitText = RimeCommit.rimeStructInit()
    if rimeAPI.get_commit(session, &commitText) {
      if let text = commitText.text {
        commit(string: String(cString: text))
      }
      _ = rimeAPI.free_commit(&commitText)
    }
  }

  // Preserve reserved comment marks when librime requests a UI-only refresh.
  // swiftlint:disable:next cyclomatic_complexity
  func rimeUpdate(clearReservedComments: Bool = true) {
    if clearReservedComments {
      specialCommentIndices = [:]
    }
    if !pendingReservedComments.isEmpty {
      for (key, value) in pendingReservedComments {
        if let indices = value {
          specialCommentIndices[key] = indices
        } else {
          specialCommentIndices.removeValue(forKey: key)
        }
      }
      pendingReservedComments.removeAll()
    }
    rimeConsumeCommittedText()
    syncSchemaIfNeeded()

    var ctx = RimeContext_stdbool.rimeStructInit()
    if rimeAPI.get_context(session, &ctx) {
      let preedit = ctx.composition.preedit.map({ String(cString: $0) }) ?? ""

      let start = Self.safeIndex(in: preedit, utf8Offset: Int(ctx.composition.sel_start))
      let end = max(start, Self.safeIndex(in: preedit, utf8Offset: Int(ctx.composition.sel_end)))
      let caretPos = Self.safeIndex(in: preedit, utf8Offset: Int(ctx.composition.cursor_pos))

      if inlineCandidate {
        var candidatePreview = ctx.commit_text_preview.map { String(cString: $0) } ?? ""
        let endOfPreviewUTF16 = candidatePreview.utf16.count
        if inlinePreedit {
          // 左移光標後的情形：
          // preedit:             ^已選某些字[xiang zuo yi dong]|guangbiao$
          // commit_text_preview: ^已選某些字向左移動$
          // candidate_preview:   ^已選某些字[向左移動]|guangbiao$
          // 繼續翻頁至指定更短字詞的情形：
          // preedit:             ^已選某些字[xiang zuo]yidong|guangbiao$
          // commit_text_preview: ^已選某些字向左yidong$
          // candidate_preview:   ^已選某些字[向左]yidong|guangbiao$
          // 光標移至當前段落最左端的情形：
          // preedit:             ^已選某些字|[xiang zuo yi dong guang biao]$
          // commit_text_preview: ^已選某些字向左移動光標$
          // candidate_preview:   ^已選某些字|[向左移動光標]$
          // 討論：
          // preedit 與 commit_text_preview 中“已選某些字”部分一致
          // 因此，選中範圍即正在翻譯的碼段“向左移動”中，兩者的 start 值一致
          // 光標位置的範圍是 start ..= endOfPreviewUTF16
          if caretPos >= end && caretPos < preedit.endIndex {
            // 從 preedit 截取光標後未翻譯的編碼“guangbiao”
            candidatePreview += preedit[caretPos...]
          }
        } else {
          // 翻頁至指定更短字詞的情形：
          // preedit:             ^已選某些字[xiang zuo]yidong|guangbiao$
          // commit_text_preview: ^已選某些字向左yidongguangbiao$
          // candidate_preview:   ^已選某些字[向左???]|$
          // 光標移至當前段落最左端，繼續翻頁至指定更短字詞的情形：
          // preedit:             ^已選某些字|[xiang zuo]yidongguangbiao$
          // commit_text_preview: ^已選某些字向左yidongguangbiao$
          // candidate_preview:   ^已選某些字|[向左]???$
          // FIXME: add librime APIs to support preview candidate without remaining code.
        }
        // preedit can contain additional prompt text before start:
        // ^(prompt)[selection]$
        let previewStart = Self.safeIndex(in: candidatePreview, utf8Offset: Int(ctx.composition.sel_start))
        let previewStartUTF16 = previewStart.utf16Offset(in: candidatePreview)
        let previewCaretUTF16: Int
        if caretPos <= start {
          previewCaretUTF16 = Self.safeIndex(in: candidatePreview, utf8Offset: Int(ctx.composition.cursor_pos)).utf16Offset(in: candidatePreview)
        } else {
          previewCaretUTF16 = endOfPreviewUTF16
        }
        show(preedit: candidatePreview,
             selRange: NSRange(location: previewStartUTF16,
                               length: candidatePreview.utf16.count - previewStartUTF16),
             caretPos: previewCaretUTF16)
      } else {
        if inlinePreedit {
          show(preedit: preedit, selRange: NSRange(location: start.utf16Offset(in: preedit), length: preedit.utf16.distance(from: start, to: end)), caretPos: caretPos.utf16Offset(in: preedit))
        } else {
          // Use a full-width space placeholder to prevent iTerm2 from echoing raw preedit;
          // half-width placeholders make the Chinese composition baseline unstable.
          show(preedit: preedit.isEmpty ? "" : "　", selRange: NSRange(location: 0, length: 0), caretPos: 0)
        }
      }

      let numCandidates = max(0, Int(ctx.menu.num_candidates))
      var candidates = [String]()
      var comments = [String]()
      for i in 0..<numCandidates {
        let candidate = ctx.menu.candidates[i]
        candidates.append(candidate.text.map { String(cString: $0) } ?? "")
        comments.append(candidate.comment.map { String(cString: $0) } ?? "")
      }
      var labels = [String]()
      // swiftlint:disable identifier_name
      if let select_labels = ctx.select_labels {
        let pageSize = max(0, Int(ctx.menu.page_size))
        for i in 0..<pageSize {
          labels.append(select_labels[i].map { String(cString: $0) } ?? "")
        }
      } else if let select_keys = ctx.menu.select_keys {
        labels = String(cString: select_keys).map { String($0) }
      }
      // swiftlint:enable identifier_name
      let page = Int(ctx.menu.page_no)
      let lastPage = ctx.menu.is_last_page

      let selRange = NSRange(location: start.utf16Offset(in: preedit), length: preedit.utf16.distance(from: start, to: end))
      showPanel(preedit: inlinePreedit ? "" : preedit, selRange: selRange, caretPos: caretPos.utf16Offset(in: preedit),
                candidates: candidates, comments: comments, labels: labels, highlighted: Int(ctx.menu.highlighted_candidate_index),
                page: page, lastPage: lastPage)
      _ = rimeAPI.free_context(&ctx)
    } else {
      hidePalettes()
    }
  }

  func commit(string: String) {
    guard let client = client else { return }

    // Direct commits such as full-width punctuation do not necessarily have an
    // active marked-text phase. Some NSTextInputClient implementations require
    // one before accepting insertText.
    if preedit.isEmpty && !string.isEmpty &&
        session != 0 && rimeAPI.get_option(session, "force_marked_text_for_direct_commit") {
      let markedText = NSMutableAttributedString(string: string)
      client.setMarkedText(
        markedText,
        selectionRange: NSRange(location: markedText.length, length: 0),
        replacementRange: .empty
      )
    }

    client.insertText(string, replacementRange: .empty)
    slashTracker.noteCommittedText(string)
    scheduleCaretTrustProbe(forCommittedText: string)
    preedit = ""
    selRange = NSRange(location: 0, length: 0)
    caretPos = 0
    hidePalettes()
  }

  func show(preedit: String, selRange: NSRange, caretPos: Int) {
    guard let client = client else { return }
    let preeditLength = preedit.utf16.count
    let clampedCaret = min(max(0, caretPos), preeditLength)
    let start = selRange.location == NSNotFound ? 0 : min(max(0, selRange.location), preeditLength)
    let clampedSelLength = selRange.location == NSNotFound ? 0 : min(max(0, selRange.length), preeditLength - start)
    let clampedSelRange = NSRange(location: start, length: clampedSelLength)

    if self.preedit == preedit && self.caretPos == clampedCaret && self.selRange == clampedSelRange {
      return
    }

    self.preedit = preedit
    self.caretPos = clampedCaret
    self.selRange = clampedSelRange

    let attrString = NSMutableAttributedString(string: preedit)
    if start > 0 {
      let convertedRange = NSRange(location: 0, length: start)
      if let attrs = mark(forStyle: kTSMHiliteConvertedText, at: convertedRange) as? [NSAttributedString.Key: Any] {
        attrString.setAttributes(attrs, range: convertedRange)
      }
    }
    let remainingRange = NSRange(location: start, length: preeditLength - start)
    if let attrs = mark(forStyle: kTSMHiliteSelectedRawText, at: remainingRange) as? [NSAttributedString.Key: Any] {
      attrString.setAttributes(attrs, range: remainingRange)
    }
    client.setMarkedText(attrString, selectionRange: NSRange(location: clampedCaret, length: 0), replacementRange: .empty)
  }

  // swiftlint:disable:next function_parameter_count
  func showPanel(preedit: String, selRange: NSRange, caretPos: Int, candidates: [String], comments: [String], labels: [String], highlighted: Int, page: Int, lastPage: Bool) {
    guard let panel = NSApp.squirrelAppDelegate.panel else { return }
    if candidates.isEmpty && preedit.isEmpty && !panel.hasPendingStatusMessage {
      if panel.isVisible && !panel.isShowingStatusMessage {
        panel.hide()
      }
      return
    }
    guard let client = client else { return }
    var inputPos = NSRect()
    client.attributes(forCharacterIndex: 0, lineHeightRectangle: &inputPos)
    panel.position = inputPos
    panel.inputController = self
    panel.update(preedit: preedit, selRange: selRange, caretPos: caretPos, candidates: candidates, comments: comments, labels: labels,
                 highlighted: highlighted, page: page, lastPage: lastPage, update: true)
  }

  private func handleASCIIModeToggle(_ notification: Notification) {
    guard client != nil else { return }
    guard let enableASCII = notification.object as? Bool else { return }
    guard session != 0 && rimeAPI.find_session(session) else { return }

    rimeAPI.set_option(session, "ascii_mode", enableASCII)
    rimeUpdate()
  }

  private func reportASCIIMode(_: Notification) {
    guard client != nil else { return }
    guard session != 0 && rimeAPI.find_session(session) else { return }

    let isASCIIMode = rimeAPI.get_option(session, "ascii_mode")
    let status = isASCIIMode ? "ascii" : "nascii"

    DistributedNotificationCenter.default().postNotificationName(
      .init("SquirrelASCIIModeResponse"),
      object: status,
      userInfo: nil,
      deliverImmediately: true
    )
  }

}
