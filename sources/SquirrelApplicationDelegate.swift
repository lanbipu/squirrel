//
//  SquirrelApplicationDelegate.swift
//  Squirrel
//
//  Created by Leo Liu on 5/6/24.
//

import UserNotifications
import Sparkle
import AppKit
import InputMethodKit

final class SquirrelApplicationDelegate: NSObject, NSApplicationDelegate, SPUStandardUserDriverDelegate, UNUserNotificationCenterDelegate {
  static let rimeWikiURL = URL(string: "https://github.com/rime/home/wiki")!
  static let updateNotificationIdentifier = "SquirrelUpdateNotification"
  static let notificationIdentifier = "SquirrelNotification"

  let rimeAPI: RimeApi_stdbool = rime_get_api_stdbool().pointee
  var config: SquirrelConfig?
  var panel: SquirrelPanel?
  var enableNotifications = false
  var showStatusIcon: Bool = true
  var statusItem: NSStatusItem?
  private var loadedSchemaID: String?
  private var isRimeRunning = false
  private var workspaceObservers: [NSObjectProtocol] = []
  private var distributedObservers: [NSObjectProtocol] = []
  lazy var updateController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: self)
  var supportsGentleScheduledUpdateReminders: Bool {
    true
  }

  func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
    NSApp.setActivationPolicy(.regular)
    if !state.userInitiated {
      NSApp.dockTile.badgeLabel = "1"
      let content = UNMutableNotificationContent()
      content.title = NSLocalizedString("A new update is available", comment: "Update")
      content.body = NSLocalizedString("Version [version] is now available", comment: "Update").replacingOccurrences(of: "[version]", with: update.displayVersionString)
      let request = UNNotificationRequest(identifier: Self.updateNotificationIdentifier, content: content, trigger: nil)
      UNUserNotificationCenter.current().add(request)
    }
  }

  func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
    NSApp.dockTile.badgeLabel = ""
    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.updateNotificationIdentifier])
  }

  func standardUserDriverWillFinishUpdateSession() {
    NSApp.setActivationPolicy(.accessory)
  }

  func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
    if response.notification.request.identifier == Self.updateNotificationIdentifier && response.actionIdentifier == UNNotificationDefaultActionIdentifier {
      updateController.updater.checkForUpdates()
    }

    completionHandler()
  }

  func applicationWillFinishLaunching(_ notification: Notification) {
    UNUserNotificationCenter.current().delegate = self
    panel = SquirrelPanel(position: .zero)
    addObservers()
    setupRime()
    startRime(fullCheck: false)
    loadSettings()
    print("Squirrel reporting!")
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    _ = updateController
  }

  func applicationWillTerminate(_ notification: Notification) {
    let workspaceCenter = NSWorkspace.shared.notificationCenter
    for observer in workspaceObservers {
      workspaceCenter.removeObserver(observer)
    }
    workspaceObservers.removeAll()

    let distributedCenter = DistributedNotificationCenter.default()
    for observer in distributedObservers {
      distributedCenter.removeObserver(observer)
    }
    distributedObservers.removeAll()
    distributedCenter.removeObserver(self)

    panel?.hide()
    if let item = statusItem {
      NSStatusBar.system.removeStatusItem(item)
      statusItem = nil
    }
    clearLaunchRecord()
    shutdownRime()
  }

  func updateStatusIcon(asciiMode: Bool, schemaLabel: String?) {
    guard showStatusIcon else { return }
    if Thread.isMainThread {
      applyStatusIcon(asciiMode: asciiMode, schemaLabel: schemaLabel)
    } else {
      DispatchQueue.main.async { [weak self] in
        self?.applyStatusIcon(asciiMode: asciiMode, schemaLabel: schemaLabel)
      }
    }
  }

  func deploy() {
    print("Start maintenance...")
    self.shutdownRime()
    self.startRime(fullCheck: true)
    self.loadSettings()
  }

  func shutdownRime() {
    config?.close()
    config = nil
    loadedSchemaID = nil
    guard isRimeRunning else { return }
    isRimeRunning = false
    rimeAPI.finalize()
  }

  func syncUserData() {
    print("Sync user data")
    _ = rimeAPI.sync_user_data()
  }

  func openLogFolder() {
    NSWorkspace.shared.open(SquirrelApp.logDir)
  }

  func openRimeFolder() {
    NSWorkspace.shared.open(SquirrelApp.userDir)
  }

  func checkForUpdates() {
    if updateController.updater.canCheckForUpdates {
      print("Checking for updates")
      updateController.updater.checkForUpdates()
    } else {
      print("Cannot check for updates")
    }
  }

  func openWiki() {
    NSWorkspace.shared.open(Self.rimeWikiURL)
  }

  static func showMessage(msgText: String?) {
    let center = UNUserNotificationCenter.current()
    func deliverNotification() {
      let content = UNMutableNotificationContent()
      content.title = NSLocalizedString("Squirrel", comment: "")
      if let msgText = msgText {
        content.subtitle = msgText
      }
      content.interruptionLevel = .active
      let request = UNNotificationRequest(identifier: Self.notificationIdentifier, content: content, trigger: nil)
      center.add(request) { error in
        if let error = error {
          print("User notification request error: \(error.localizedDescription)")
        }
      }
    }

    center.getNotificationSettings { settings in
      switch settings.authorizationStatus {
      case .authorized, .provisional:
        if settings.alertSetting == .enabled {
          deliverNotification()
        }
      case .notDetermined:
        center.requestAuthorization(options: [.alert, .provisional]) { granted, error in
          if let error = error {
            print("User notification authorization error: \(error.localizedDescription)")
            return
          }
          if granted {
            deliverNotification()
          }
        }
      default:
        break
      }
    }
  }

  func setupRime() {
    createDirIfNotExist(path: SquirrelApp.userDir)
    createDirIfNotExist(path: SquirrelApp.logDir)
    // Expose the log directory to librime plugins.
    setenv("RIME_LOG_DIR", SquirrelApp.logDir.path(percentEncoded: false), 1)
    // swiftlint:disable identifier_name
    let notification_handler: @convention(c) (UnsafeMutableRawPointer?, RimeSessionId, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Void = notificationHandler
    let context_object = Unmanaged.passUnretained(self).toOpaque()
    // swiftlint:enable identifier_name
    rimeAPI.set_notification_handler(notification_handler, context_object)

    var squirrelTraits = RimeTraits.rimeStructInit()
    squirrelTraits.setCString(Bundle.main.sharedSupportPath!, to: \.shared_data_dir)
    squirrelTraits.setCString(SquirrelApp.userDir.path(percentEncoded: false), to: \.user_data_dir)
    squirrelTraits.setCString(SquirrelApp.logDir.path(percentEncoded: false), to: \.log_dir)
    squirrelTraits.setCString("Squirrel", to: \.distribution_code_name)
    squirrelTraits.setCString("鼠鬚管", to: \.distribution_name)
    squirrelTraits.setCString(Bundle.main.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as! String, to: \.distribution_version)
    squirrelTraits.setCString("rime.squirrel", to: \.app_name)
    rimeAPI.setup(&squirrelTraits)
  }

  func startRime(fullCheck: Bool) {
    print("Initializing la rime...")
    rimeAPI.initialize(nil)
    isRimeRunning = true
    if rimeAPI.start_maintenance(fullCheck) {
      _ = rimeAPI.deploy_config_file("squirrel.yaml", "config_version")
    }
  }

  func loadSettings() {
    loadedSchemaID = nil
    config = SquirrelConfig()
    guard let config = config, config.openBaseConfig() else {
      refreshStatusItem()
      return
    }

    enableNotifications = config.getString("show_notifications_when") != "never"
    showStatusIcon = config.getBool("status_icon/show") ?? true
    refreshStatusItem()
    if let panel = panel {
      panel.load(config: config, forDarkMode: false)
      panel.load(config: config, forDarkMode: true)
    }
  }

  func loadSettings(for schemaID: String) {
    if schemaID.isEmpty || schemaID.first == "." || loadedSchemaID == schemaID {
      return
    }
    guard let panel = panel, let config = self.config else {
      return
    }
    let schema = SquirrelConfig()
    if schema.open(schemaID: schemaID, baseConfig: config) && schema.has(section: "style") {
      panel.load(config: schema, forDarkMode: false)
      panel.load(config: schema, forDarkMode: true)
    } else {
      panel.load(config: config, forDarkMode: false)
      panel.load(config: config, forDarkMode: true)
    }
    schema.close()
    loadedSchemaID = schemaID
  }

  // Detect repeated launches that may indicate a bad configuration loop.
  func problematicLaunchDetected() -> Bool {
    var detected = false
    let logFile = Self.launchRecordURL
    do {
      let archive = try Data(contentsOf: logFile, options: [.uncached])
      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .millisecondsSince1970
      let previousLaunch = try decoder.decode(Date.self, from: archive)
      if (-2.0...0.0).contains(previousLaunch.timeIntervalSinceNow) {
        detected = true
      }
    } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {

    } catch {
      print("Error occurred during processing launch time archive: \(error.localizedDescription)")
    }
    if !detected {
      do {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let record = try encoder.encode(Date.now)
        try record.write(to: logFile, options: .atomic)
      } catch {
        print("Error occurred during saving launch time to archive: \(error.localizedDescription)")
      }
    }
    return detected
  }

  func addObservers() {
    let center = NSWorkspace.shared.notificationCenter
    workspaceObservers.append(
      center.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: nil) { [weak self] notification in
        self?.workspaceWillPowerOff(notification)
      }
    )

    let notifCenter = DistributedNotificationCenter.default()
    distributedObservers.append(
      notifCenter.addObserver(forName: .init("SquirrelReloadNotification"), object: nil, queue: nil) { [weak self] notification in
        self?.rimeNeedsReload(notification)
      }
    )
    distributedObservers.append(
      notifCenter.addObserver(forName: .init("SquirrelSyncNotification"), object: nil, queue: nil) { [weak self] notification in
        self?.rimeNeedsSync(notification)
      }
    )
    distributedObservers.append(
      notifCenter.addObserver(forName: .init("SquirrelToggleASCIIModeNotification"), object: nil, queue: nil) { [weak self] notification in
        self?.rimeToggleASCIIMode(notification)
      }
    )
    distributedObservers.append(
      notifCenter.addObserver(forName: .init("SquirrelGetASCIIModeNotification"), object: nil, queue: nil) { [weak self] notification in
        self?.rimeGetASCIIMode(notification)
      }
    )
    // Suspension behavior matters: the default coalescing holds notifications
    // back while the process is inactive, which is exactly the state Squirrel
    // enters when the user switches away — the icon would fail to hide until
    // the next activation. Deliver immediately instead.
    notifCenter.addObserver(self, selector: #selector(inputSourceChanged(_:)),
                            name: .init(kTISNotifySelectedKeyboardInputSourceChanged as String),
                            object: nil, suspensionBehavior: .deliverImmediately)
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    print("Squirrel is quitting.")
    if isRimeRunning {
      rimeAPI.cleanup_all_sessions()
    }
    return .terminateNow
  }

}

extension RimeStringSlice {
  /// Bridge the slice's pointer + length to a Swift String, honoring `.length`.
  /// librime clips `.length` to the first Unicode character for abbreviated labels
  /// when no explicit `abbrev:` field is defined, so reading past `.length` (e.g. with
  /// `String(cString:)`) would incorrectly return the full `states:` value.
  var asString: String? {
    guard let ptr = str else { return nil }
    let data = Data(bytes: UnsafeRawPointer(ptr), count: Int(length))
    return String(data: data, encoding: .utf8)
  }
}

// swiftlint:disable:next cyclomatic_complexity
private func notificationHandler(contextObject: UnsafeMutableRawPointer?, sessionId: RimeSessionId, messageTypeC: UnsafePointer<CChar>?, messageValueC: UnsafePointer<CChar>?) {
  let delegate: SquirrelApplicationDelegate = Unmanaged<SquirrelApplicationDelegate>.fromOpaque(contextObject!).takeUnretainedValue()

  let messageType = messageTypeC.map { String(cString: $0) }
  let messageValue = messageValueC.map { String(cString: $0) }

  if messageType == "deploy" {
    switch messageValue {
    case "start":
      SquirrelApplicationDelegate.showMessage(msgText: NSLocalizedString("deploy_start", comment: ""))
    case "success":
      SquirrelApplicationDelegate.showMessage(msgText: NSLocalizedString("deploy_success", comment: ""))
    case "failure":
      SquirrelApplicationDelegate.showMessage(msgText: NSLocalizedString("deploy_failure", comment: ""))
    default:
      break
    }
    return
  } else if messageType == "option" {
    let state = messageValue?.first != "!"
    let optionName: String?
    if state {
      optionName = messageValue
    } else if let value = messageValue {
      optionName = String(value[value.index(after: value.startIndex)...])
    } else {
      optionName = nil
    }
    if let optionName = optionName {
      let needStatusIcon = optionName == "ascii_mode" && delegate.showStatusIcon
      let needNotification = delegate.enableNotifications
      if needStatusIcon || needNotification {
        optionName.withCString { name in
          let shortLabel = delegate.rimeAPI.get_state_label_abbreviated(sessionId, name, state, true).asString
          if needStatusIcon {
            delegate.updateStatusIcon(asciiMode: state, schemaLabel: shortLabel)
          }
          if needNotification {
            let longLabel = delegate.rimeAPI.get_state_label_abbreviated(sessionId, name, state, false).asString
            delegate.showStatusMessage(msgTextLong: longLabel, msgTextShort: shortLabel)
          }
        }
      }
    }
    return
  } else if messageType == "property", let messageValue = messageValue,
            let eqIndex = messageValue.firstIndex(of: "="), messageValue.first == "_" {
    let key = String(messageValue[..<eqIndex])
    let value = String(messageValue[messageValue.index(after: eqIndex)...])
    let dispatch = {
      do {
        try delegate.panel?.inputController?.handleReservedProperty(key: key, value: value, for: sessionId)
      } catch {
        print("Error processing handleReservedProperty: \(error)")
      }
    }
    if Thread.isMainThread {
      dispatch()
    } else {
      DispatchQueue.main.async(execute: dispatch)
    }
    return
  }

  if delegate.enableNotifications {
    if messageType == "schema", let messageValue = messageValue, let schemaName = try? /^[^\/]*\/(.*)$/.firstMatch(in: messageValue)?.output.1 {
      delegate.showStatusMessage(msgTextLong: String(schemaName), msgTextShort: String(schemaName))
      return
    }
  }
}

private extension SquirrelApplicationDelegate {
  static var launchRecordURL: URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("squirrel_launch.json", conformingTo: .json)
  }

  func clearLaunchRecord() {
    try? FileManager.default.removeItem(at: Self.launchRecordURL)
  }

  func showStatusMessage(msgTextLong: String?, msgTextShort: String?) {
    let long = msgTextLong ?? ""
    let short = msgTextShort ?? ""
    guard !long.isEmpty || !short.isEmpty else { return }
    if Thread.isMainThread {
      panel?.updateStatus(long: long, short: short)
    } else {
      DispatchQueue.main.async { [weak self] in
        self?.panel?.updateStatus(long: long, short: short)
      }
    }
  }

  func refreshStatusItem() {
    if showStatusIcon {
      if statusItem == nil {
        setupStatusItem()
      }
    } else if let item = statusItem {
      NSStatusBar.system.removeStatusItem(item)
      statusItem = nil
    }
  }

  func setupStatusItem() {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    if let button = item.button {
      button.font = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
      button.toolTip = NSLocalizedString("Squirrel", comment: "")
    }
    statusItem = item
    applyStatusIcon(asciiMode: false, schemaLabel: nil)
    updateStatusItemVisibility()
  }

  @objc func inputSourceChanged(_: Notification) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      let isSquirrel = (SquirrelInstaller.currentInputSourceID() ?? "").hasPrefix("im.rime.inputmethod.Squirrel")
      self.updateStatusItemVisibility(isSquirrel: isSquirrel)
      if !isSquirrel {
        self.finalizeStrandedComposition()
      }
    }
  }

  func updateStatusItemVisibility(isSquirrel: Bool? = nil) {
    guard let statusItem = statusItem else { return }
    let visible = isSquirrel ?? (SquirrelInstaller.currentInputSourceID() ?? "").hasPrefix("im.rime.inputmethod.Squirrel")
    statusItem.isVisible = visible
  }

  // macOS 26 does not call deactivateServer when the input source is switched
  // away by another process via TISSelectInputSource() (e.g. macism, Input
  // Source Pro): the pending composition is stranded and the candidate panel
  // is left orphaned on screen (#1140). The input-source-changed notification
  // is still delivered, so finalize the composition here as a fallback.
  // Switching via the menu bar calls deactivateServer first, making this a
  // no-op.
  func finalizeStrandedComposition() {
    if let inputController = panel?.inputController {
      inputController.deactivateServer(inputController.client())
    }
  }

  func applyStatusIcon(asciiMode: Bool, schemaLabel: String?) {
    guard let button = statusItem?.button else { return }
    let title = if let schemaLabel = schemaLabel, !schemaLabel.isEmpty {
      schemaLabel
    } else {
      asciiMode ? "Ａ" : "中"
    }
    if button.title != title {
      button.title = title
    }
  }

  func workspaceWillPowerOff(_: Notification) {
    print("Finalizing before logging out.")
    self.shutdownRime()
  }

  func rimeNeedsReload(_: Notification) {
    print("Reloading rime on demand.")
    self.deploy()
  }

  func rimeNeedsSync(_: Notification) {
    print("Sync rime on demand.")
    self.syncUserData()
  }

  func rimeToggleASCIIMode(_ notification: Notification) {
    guard let mode = notification.object as? String else { return }
    let enableASCII = mode == "ascii"

    if enableASCII {
      NotificationCenter.default.post(name: .init("SquirrelSetASCIIModeNotification"), object: true)
    } else {
      NotificationCenter.default.post(name: .init("SquirrelSetASCIIModeNotification"), object: false)
    }
  }

  func rimeGetASCIIMode(_: Notification) {
    NotificationCenter.default.post(name: .init("SquirrelReportASCIIModeNotification"), object: nil)
  }

  func createDirIfNotExist(path: URL) {
    let fileManager = FileManager.default
    let pathString = path.path(percentEncoded: false)
    if !fileManager.fileExists(atPath: pathString) {
      do {
        try fileManager.createDirectory(at: path, withIntermediateDirectories: true)
      } catch {
        print("Error creating user data directory: \(pathString)")
      }
    }
  }
}

extension NSApplication {
  var squirrelAppDelegate: SquirrelApplicationDelegate {
    self.delegate as! SquirrelApplicationDelegate
  }
}
