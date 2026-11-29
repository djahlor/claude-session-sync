import AppKit
import Foundation
import CryptoKit
import Darwin

private enum RestartCheck {
  case ready(Set<pid_t>)
  case retryable
  case blocked
}

private struct RestartReceipt: Codable {
  let accountHash: String
  let phase: String
  var candidateHash: String?
  var preflightAttempts: Int?
  var retryNotBefore: Double?
  // True from an account switch until its one workspace check has started.
  var workspaceCheck: Bool?
  // SHA-256 of the last workspace scope a workspace check asked to restart
  // for, so a failed or unsettled restart never loops on the same workspace.
  var workspaceHash: String?

  private enum CodingKeys: String, CodingKey {
    case accountHash = "account_hash"
    case phase
    case candidateHash = "candidate_hash"
    case preflightAttempts = "preflight_attempts"
    case retryNotBefore = "retry_not_before"
    case workspaceCheck = "workspace_check"
    case workspaceHash = "workspace_hash"
  }
}

private enum Limits {
  // restart-check prints one short JSON line.
  static let restartCheckOutputBytes = 4_096
  // The CLI's budget for one check of running Claude processes: the same
  // number as PROCESS_PROBE_TIMEOUT_SECONDS in processes.py, which a test
  // compares with this line. restart-check gets that plus interpreter
  // startup before it is stopped; 10 seconds against 15 until 0.8.1 stopped
  // a slow `ps` before it could answer.
  static let processProbeSeconds = 15.0
  static let interpreterStartupSeconds = 10.0
  static let restartCheckSeconds = processProbeSeconds + interpreterStartupSeconds
  // A restart check stopped as too slow is tried again: quickly at first,
  // then every 30 seconds, before the restart is given up as needing attention.
  static let restartCheckQuickAttempts = 3
  static let restartCheckAttempts = 10
  static let restartCheckQuickRetrySeconds = 2.0
  static let restartCheckBusyRetrySeconds = 30.0
  // The helper's tests shorten these timings; nothing else sets the variables.
  static var restartCheckLimit: Double {
    testSeconds("CLAUDE_SESSION_SYNC_TEST_RESTART_CHECK_SECONDS") ?? restartCheckSeconds
  }
  static var restartCheckQuickRetry: Double {
    testSeconds("CLAUDE_SESSION_SYNC_TEST_QUICK_RETRY_SECONDS") ?? restartCheckQuickRetrySeconds
  }
  static var restartCheckBusyRetry: Double {
    testSeconds("CLAUDE_SESSION_SYNC_TEST_BUSY_RETRY_SECONDS") ?? restartCheckBusyRetrySeconds
  }
  private static func testSeconds(_ name: String) -> Double? {
    guard let text = ProcessInfo.processInfo.environment[name], let value = Double(text),
      value > 0, value < restartCheckSeconds else { return nil }
    return value
  }
  // A switch whose sync stopped because Claude opened is restarted again.
  static let reopenRetries = 2
  // How much of a sync result the status file keeps.
  static let syncOutputBytes = 65_536
  static let readChunkBytes = 4_096
}

private struct SignedOutResult {
  // The account Claude signed out of, hashed like the restart receipt.
  let accountHash: String
  let restart: Bool
  let reasons: [String]
}

private enum BrowserLoginSchedule {
  static let firstSnapshot: TimeInterval = 60
  static let afterImport: TimeInterval = 5
  static let every: TimeInterval = 900
}

private enum WorkspaceProbeSchedule {
  static let afterChange: TimeInterval = 5
  static let cooldown: TimeInterval = 30
  static var debounceLimit: TimeInterval {
    testSeconds("CLAUDE_SESSION_SYNC_TEST_WORKSPACE_DEBOUNCE_SECONDS", max: cooldown) ?? afterChange
  }
  static var cooldownLimit: TimeInterval {
    testSeconds("CLAUDE_SESSION_SYNC_TEST_WORKSPACE_COOLDOWN_SECONDS", max: cooldown) ?? cooldown
  }
  private static func testSeconds(_ name: String, max limit: TimeInterval) -> TimeInterval? {
    guard let text = ProcessInfo.processInfo.environment[name], let value = Double(text),
      value > 0, value < limit else { return nil }
    return value
  }
}

private final class ProcessCompletion {
  private let lock = NSLock()
  private var exitStatus: Int32?
  private var output: Data?
  private var handler: ((Int32, Data) -> Void)?

  init(handler: @escaping (Int32, Data) -> Void) {
    self.handler = handler
  }

  func cancel() {
    lock.lock()
    handler = nil
    lock.unlock()
  }

  func record(exitStatus: Int32) {
    resolve(exitStatus: exitStatus, output: nil)
  }

  func record(output: Data) {
    resolve(exitStatus: nil, output: output)
  }

  private func resolve(exitStatus: Int32?, output: Data?) {
    var completed: (((Int32, Data) -> Void), Int32, Data)?
    lock.lock()
    if let exitStatus = exitStatus { self.exitStatus = exitStatus }
    if let output = output { self.output = output }
    if let status = self.exitStatus, let data = self.output, let handler = handler {
      completed = (handler, status, data)
      self.handler = nil
    }
    lock.unlock()
    if let (handler, status, data) = completed { handler(status, data) }
  }
}

// A click anywhere on the status window closes it.
private final class NoticeContentView: NSView {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func hitTest(_ point: NSPoint) -> NSView? {
    frame.contains(point) ? self : nil
  }

  override func mouseDown(with event: NSEvent) {
    window?.close()
  }
}

// The small window for the moments Claude quits or reopens by itself, since
// macOS can hide notifications. Its close button, a click on it, or a few
// seconds close it. The Sync menu turns it off.
private final class StatusNotice {
  static let seconds = 8.0
  private(set) var panel: NSPanel?
  private var generation = 0

  @discardableResult
  func show(_ message: String) -> NSPanel {
    generation += 1
    let shown = generation
    panel?.close()
    let label = NSTextField(wrappingLabelWithString: message)
    label.isSelectable = false
    label.font = .systemFont(ofSize: 13)
    label.preferredMaxLayoutWidth = 292
    let height = max(label.fittingSize.height, 18) + 24
    let content = NoticeContentView(frame: NSRect(x: 0, y: 0, width: 320, height: height))
    label.frame = NSRect(x: 14, y: 12, width: 292, height: height - 24)
    content.addSubview(label)
    let panel = NSPanel(contentRect: content.frame,
      styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
      backing: .buffered, defer: false)
    panel.isReleasedWhenClosed = false
    panel.title = "Claude Session Sync"
    panel.level = .floating
    panel.hidesOnDeactivate = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.contentView = content
    panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
    panel.standardWindowButton(.zoomButton)?.isHidden = true
    if let screen = NSScreen.main {
      panel.setFrameTopLeftPoint(
        NSPoint(x: screen.visibleFrame.maxX - panel.frame.width - 16, y: screen.visibleFrame.maxY - 12))
    }
    self.panel = panel
    panel.orderFrontRegardless()
    DispatchQueue.main.asyncAfter(deadline: .now() + StatusNotice.seconds) { [weak self] in
      if self?.generation == shown { self?.close() }
    }
    return panel
  }

  func close() {
    panel?.close()
    panel = nil
  }
}

// Chats and routines sync when Claude quits, and while it is open and signed
// out: Claude reads the next account's folders when that account signs in.
// Pins, groups and browser logins sync only with Claude closed. Claude locks
// its own database while open and reloads each account's groups from its
// servers at sign-in, so a switch that needs them quits Claude once, syncs,
// copies groups from the account just left, and reopens Claude.
private final class SessionSyncWatcher: NSObject {
  private let command: [String]
  private let claudeExecutable: String
  private let statusURL: URL
  private let queue = DispatchQueue(label: "com.claude-session-sync.watcher")
  private var running = false
  private var pending = false
  private var retryDeadline: Date?
  private let accountURL: URL?
  private let profile: String?
  private let restartURL: URL
  private let restartRequestURL: URL
  // The sync tool keeps this file while a switch syncs with Claude closed.
  private let switchGuardURL: URL
  private var accountHash: String?
  private var candidateHash: String?
  private var candidateSince: Date?
  private var accountTimer: DispatchSourceTimer?
  private var restartRequested = false
  private var restartAttempt: UUID?
  private var quittingPIDs = Set<pid_t>()
  private var restartPhase = "ready"
  private var restartPending = false
  private var pendingRestartMode: String?
  private var restartMode: String?
  // The try a restart that waited for a running sync goes on from.
  private var pendingRestartAttempt = 1
  // Restarts asked for again because Claude opened during the switch's sync.
  private var reopenRetries = 0
  private var lastFailureKey: String?
  // Whether Claude was signed in at the last check. A sign-out while it runs
  // starts a sync of every folder but the account just left.
  private var signedIn: Bool?
  private var signedOutRunning = false
  // Claude quits seen, so a signed-out sync that a quit interrupted is dropped.
  private var quitCount = 0
  // What the last signed-out sync left for the switch that follows it.
  private var signedOutResult: SignedOutResult?
  // A switch waits for this check before it decides on the restart.
  private var groupsChecking = false
  // A switch owes one check for a Claude that moves to another workspace of
  // the new account. Saved with the receipt, so a relaunched helper neither
  // loses the check nor runs it twice.
  private var workspaceCheckPending = false
  private var workspaceCheckRunning = false
  private var attemptedWorkspaceHash: String?
  private let sidebarDatabaseURL: URL?
  private var sidebarDatabaseStamp: Date?
  private var workspaceProbeDue: Date?
  private var nextWorkspaceProbe = Date.distantPast
  private var statusItem: NSStatusItem?
  private let notice = StatusNotice()
  // Present when the status window is turned off in the Sync menu.
  private let noticeOffURL: URL
  private var lastMessage = ""
  private var menuMessage = ""
  // The built-in browser loses its site logins on every account change. A
  // copy saved while it is healthy is what the switch puts back.
  private let importsURL: URL?
  private var importsStamp: Date?
  private var snapshotDue: Date?
  private var nextPeriodicSnapshot = Date().addingTimeInterval(BrowserLoginSchedule.firstSnapshot)
  private var snapshotRunning = false

  init(command: [String], claudeExecutable: String, statusURL: URL,
       accountURL: URL?, profile: String?) {
    self.command = command
    self.claudeExecutable = URL(fileURLWithPath: claudeExecutable).standardizedFileURL.path
    self.statusURL = statusURL
    self.accountURL = accountURL
    self.profile = profile
    let directory = statusURL.deletingLastPathComponent()
    self.restartURL = directory.appendingPathComponent("account-restart.json")
    self.restartRequestURL = directory.appendingPathComponent("restart-request")
    self.switchGuardURL = directory.appendingPathComponent("switch-guard")
    self.noticeOffURL = directory.appendingPathComponent("status-window-off")
    self.importsURL = accountURL?.deletingLastPathComponent().appendingPathComponent("chrome-import-sites.json")
    self.sidebarDatabaseURL = accountURL?.deletingLastPathComponent()
      .appendingPathComponent("Local Storage").appendingPathComponent("leveldb")
    super.init()
    self.sidebarDatabaseStamp = self.sidebarStamp()
    if accountURL != nil {
      do {
        if FileManager.default.fileExists(atPath: restartURL.path) {
          let saved = try JSONDecoder().decode(RestartReceipt.self, from: privateData(restartURL))
          let hash = saved.accountHash
          let phase = saved.phase
          guard hash.count == 64, hash.allSatisfy({ $0.isHexDigit }),
            ["ready", "finished", "checking", "quitting", "syncing", "needs-attention"].contains(phase)
          else { throw CocoaError(.fileReadCorruptFile) }
          if let workspace = saved.workspaceHash {
            guard workspace.count == 64, workspace.allSatisfy({ $0.isHexDigit })
            else { throw CocoaError(.fileReadCorruptFile) }
            attemptedWorkspaceHash = workspace
          }
          accountHash = hash
          workspaceCheckPending = saved.workspaceCheck == true
          if phase == "checking" {
            // Older helpers quit Claude after an account check. Validate the
            // receipt, then drop the pending check: switches never quit Claude.
            guard let candidate = saved.candidateHash, candidate.count == 64,
              candidate.allSatisfy({ $0.isHexDigit }), candidate != hash,
              let attempts = saved.preflightAttempts, (1...3).contains(attempts),
              let retryAt = saved.retryNotBefore, retryAt.isFinite, retryAt >= 0
            else { throw CocoaError(.fileReadCorruptFile) }
            restartPhase = "ready"
          } else if !["ready", "finished"].contains(phase) {
            restartPhase = "needs-attention"
          }
        } else if let hash = readAccountHash() {
          accountHash = hash
          try saveRestartState()
        }
      } catch {
        restartPhase = "needs-attention"
        // An unreadable receipt must never become permission to quit.
      }
      let timer = DispatchSource.makeTimerSource(queue: queue)
      timer.schedule(deadline: .now() + 1, repeating: 1)
      timer.setEventHandler { [weak self] in self?.tick() }
      timer.resume()
      accountTimer = timer
    }
    // A login or an update starts the helper; only a problem opens the window then.
    let attention = restartPhase == "needs-attention"
    showStatus(attention ? "Sync needs attention" : readyMessage, banner: attention)
  }

  private var readyMessage: String {
    accountURL != nil ? "Sync is on. Chats sync when Claude quits or you switch accounts."
      : "Sync ready. Quit Claude to sync."
  }

  private func privateData(_ url: URL) throws -> Data {
    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
    guard values.isRegularFile == true, values.isSymbolicLink != true,
      let size = values.fileSize, size <= 1_048_576
    else { throw CocoaError(.fileReadCorruptFile) }
    return try Data(contentsOf: url)
  }

  private func readAccountHash() -> String? {
    guard let url = accountURL, let data = try? privateData(url),
      let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let value = document["lastKnownAccountUuid"] as? String,
      let uuid = UUID(uuidString: value)
    else { return nil }
    // Never retain or log the surrounding config, which can contain credentials.
    return SHA256.hash(data: Data(uuid.uuidString.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  private func readSignedIn() -> Bool? {
    guard let url = accountURL, let data = try? privateData(url),
      let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    // Claude sets this to false the moment it signs out, and to true at sign-in.
    return document["windowSizeWasSignedIn"] as? Bool
  }

  private func saveRestartState() throws {
    guard let hash = accountHash else { return }
    let directory = restartURL.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    guard (try directory.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true
    else { throw CocoaError(.fileWriteNoPermission) }
    if FileManager.default.fileExists(atPath: restartURL.path) { _ = try privateData(restartURL) }
    var receipt = RestartReceipt(accountHash: hash, phase: restartPhase)
    if workspaceCheckPending { receipt.workspaceCheck = true }
    if let workspaceHash = attemptedWorkspaceHash { receipt.workspaceHash = workspaceHash }
    let data = try JSONEncoder().encode(receipt)
    try data.write(to: restartURL, options: [.atomic])
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: restartURL.path)
    let file = try FileHandle(forWritingTo: restartURL)
    defer { file.closeFile() }
    try file.synchronize()
    let descriptor = open(directory.path, O_RDONLY | O_NOFOLLOW)
    guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
    defer { close(descriptor) }
    guard fsync(descriptor) == 0 else { throw CocoaError(.fileWriteUnknown) }
  }

  // The sync tool runs with no shell and no keyboard, and its errors are
  // dropped: everything it reports comes back as JSON on standard output.
  private func cliProcess(_ arguments: [String], output: Any) -> Process? {
    guard let executable = command.first else { return nil }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = Array(command.dropFirst()) + arguments
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    return process
  }

  private func restartPIDs() -> RestartCheck {
    let pipe = Pipe()
    guard let profile = profile, let process = cliProcess(["restart-check", profile], output: pipe)
    else { return .blocked }
    do {
      try process.run()
      DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Limits.restartCheckLimit) {
        if process.isRunning { process.terminate() }
      }
      let data = pipe.fileHandleForReading.readData(ofLength: Limits.restartCheckOutputBytes + 1)
      process.waitUntilExit()
      if process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGTERM {
        return .retryable
      }
      guard data.count <= Limits.restartCheckOutputBytes,
        let document = try JSONSerialization.jsonObject(with: data) as? [String: Any]
      else { return .blocked }
      if process.terminationStatus != 0,
        document["error_type"] as? String == "process-timeout",
        document["reason"] as? String == "process-inspection-timeout" {
        return .retryable
      }
      guard process.terminationStatus == 0,
        document["state"] as? String == "ready", let pids = document["pids"] as? [Int],
        pids.allSatisfy({ $0 > 0 && $0 <= Int(Int32.max) }) else { return .blocked }
      return .ready(Set(pids.map { pid_t($0) }))
    } catch { return .blocked }
  }

  private func tick() {
    if switchSyncing() { quitClaudeOpenedDuringSwitch() }
    if restartRequested && restartPhase == "quitting" {
      let attempt = restartAttempt
      // Quit notifications can omit the executable URL. Also observe actual exit.
      DispatchQueue.main.async { [weak self] in
        guard let self = self else { return }
        let stillRunning = NSWorkspace.shared.runningApplications.contains {
          $0.executableURL?.standardizedFileURL.path == self.claudeExecutable
        }
        self.queue.async {
          if !stillRunning && self.restartRequested && self.restartPhase == "quitting" && self.restartAttempt == attempt {
            self.startAutoIfNeeded()
          }
        }
      }
      return
    }
    if FileManager.default.fileExists(atPath: restartRequestURL.path) {
      let request = (try? privateData(restartRequestURL)).flatMap { String(data: $0.prefix(64), encoding: .utf8) } ?? ""
      try? FileManager.default.removeItem(at: restartRequestURL)
      requestRestart(mode: request.contains("adopt-current-sidebar") ? "adopt-current-sidebar" : nil)
      return
    }
    scheduleBrowserLoginSnapshot()
    scheduleWorkspaceProbe()
    checkSignedOut()
    checkAccount()
  }

  private func checkSignedOut() {
    // A sign-out during the groups check is picked up once the check ends.
    guard !groupsChecking else { return }
    let now = readSignedIn()
    defer { if now != nil { signedIn = now } }
    guard signedIn == true, now == false, profile != nil, !restartRequested, !running,
      let departing = accountHash
    else { return }
    startSignedOutSync(departing: departing)
  }

  // Claude reads the next account's chats and routines when it signs in, so
  // they sync now, while the sign-in page is open, and the switch may need no
  // restart at all. The sync tool checks that Claude is open and signed out.
  private func startSignedOutSync(departing: String) {
    guard let profile = profile else { return }
    let output = Pipe()
    guard let task = cliProcess(["signed-out-sync", profile, "--json"], output: output)
    else { return }
    signedOutResult = nil
    running = true
    signedOutRunning = true
    showStatus("Signed out. Syncing chats for the next account.")
    let quits = quitCount
    let completion = ProcessCompletion { [weak self] exitStatus, data in
      self?.queue.async {
        self?.finishSignedOut(
          exitStatus: exitStatus, output: data, departing: departing, quits: quits)
      }
    }
    task.terminationHandler = { process in
      completion.record(exitStatus: process.terminationStatus)
    }
    do {
      try task.run()
      drain(output, into: completion)
    } catch {
      task.terminationHandler = nil
      completion.cancel()
      running = false
      signedOutRunning = false
      runQueuedWork(restarting: false)
    }
  }

  private func finishSignedOut(exitStatus: Int32, output: Data, departing: String, quits: Int) {
    running = false
    signedOutRunning = false
    let result = (try? JSONSerialization.jsonObject(with: output)) as? [String: Any]
    let restart = exitStatus != 0 || (result?["restart"] as? Bool ?? true)
    // After a quit the next sign-in is a fresh start; the quit sync covers it.
    signedOutResult = quits != quitCount ? nil : SignedOutResult(
      accountHash: departing, restart: restart,
      reasons: result?["restart_reasons"] as? [String] ?? [])
    if result?["state"] as? String != "skipped" {
      writeStatus(exitStatus: exitStatus, output: output, launchFailed: false)
    }
    showStatus(restart ? readyMessage : "Chats synced for the next account. Claude stays open.")
    runQueuedWork(restarting: false)
  }

  private func restartMessage(_ reasons: [String]) -> String {
    let names = ["groups": "groups", "browser-logins": "browser logins",
                 "routines": "routines", "archive": "archived chats"]
    let parts = reasons.compactMap { names[$0] }
    guard !parts.isEmpty, parts.count == reasons.count else {
      return "Account changed. Restarting Claude once to sync."
    }
    return "Account changed. Chats are synced. Restarting Claude once for "
      + parts.joined(separator: " and ") + "."
  }

  // Every 15 minutes, and a few seconds after Claude records an import.
  // The sync tool decides whether the copy is worth keeping.
  private func scheduleBrowserLoginSnapshot() {
    guard let url = importsURL, profile != nil else { return }
    let now = Date()
    // URL resource values are cached per URL object, so ask the file system each time.
    let stamp = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    if stamp != importsStamp {
      if importsStamp != nil || stamp != nil { snapshotDue = now.addingTimeInterval(BrowserLoginSchedule.afterImport) }
      importsStamp = stamp
    }
    if now >= nextPeriodicSnapshot && snapshotDue == nil { snapshotDue = now }
    guard let due = snapshotDue, now >= due, !snapshotRunning, !running, !restartRequested else { return }
    snapshotDue = nil
    nextPeriodicSnapshot = now.addingTimeInterval(BrowserLoginSchedule.every)
    guard let task = cliProcess(["browser-logins", "snapshot", "--json"], output: FileHandle.nullDevice)
    else { return }
    task.terminationHandler = { [weak self] _ in self?.queue.async { self?.snapshotRunning = false } }
    do {
      try task.run()
      snapshotRunning = true
    } catch {
      NSLog("claude-session-sync watcher could not start a browser login snapshot")
    }
  }

  private func checkAccount() {
    guard !restartRequested, !groupsChecking else { return }
    guard let hash = readAccountHash() else {
      candidateHash = nil
      candidateSince = nil
      return
    }
    guard let previous = accountHash else {
      accountHash = hash
      do { try saveRestartState() } catch { restartFailed("Could not save account-switch status.") }
      return
    }
    guard hash != previous else {
      candidateHash = nil
      candidateSince = nil
      // Signed in again to the account it left: that sync is no switch's.
      if signedIn == true && !signedOutRunning { signedOutResult = nil }
      return
    }
    if candidateHash != hash {
      candidateHash = hash
      candidateSince = Date()
      return
    }
    guard let since = candidateSince, Date().timeIntervalSince(since) >= 3 else { return }
    accountHash = hash
    candidateHash = nil
    candidateSince = nil
    reopenRetries = 0
    workspaceCheckPending = true
    attemptedWorkspaceHash = nil
    if restartPhase != "needs-attention" { restartPhase = "ready" }
    let signedOut = signedOutResult
    signedOutResult = nil
    if let result = signedOut, result.accountHash == previous, !result.restart,
      !signedOutRunning {
      // Everything synced while Claude was signed out, and nothing left needs it closed.
      finishWithoutRestart("synced-while-signed-out",
        "Account changed. Chats were synced while you signed in, so Claude stays open.")
      return
    }
    let reasons = signedOut?.accountHash == previous ? signedOut?.reasons ?? [] : []
    // Another sync still running keeps the restart, which waits for it. The
    // receipt keeps the account just left until the check decides, so a
    // helper restarted meanwhile sees the switch again.
    if reasons == ["groups"], !running {
      startGroupsCheck()
      return
    }
    do { try saveRestartState() } catch {
      restartFailed("Could not save account-switch status.")
      return
    }
    restartAfterSwitch(reasons)
  }

  private func restartAfterSwitch(_ reasons: [String]) {
    showStatus(restartMessage(reasons), banner: true)
    requestRestart(mode: "after-account-switch")
  }

  private func finishWithoutRestart(_ reason: String, _ message: String) {
    if restartPhase != "needs-attention" { restartPhase = "finished" }
    do { try saveRestartState() } catch {
      restartFailed("Could not save account-switch status.")
      return
    }
    let data = (try? JSONSerialization.data(
      withJSONObject: ["progress": "finished", "restart_skipped": reason])) ?? Data()
    writeStatus(exitStatus: 0, output: data, launchFailed: false)
    notify(message)
    startWorkspaceCheck()
  }

  // Latest modification time of Claude's Local Storage directory and files.
  // Cheap to stat on every tick; only a change schedules a single-shot check.
  private func sidebarStamp() -> Date? {
    guard let url = sidebarDatabaseURL else { return nil }
    var latest = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    guard let entries = try? FileManager.default.contentsOfDirectory(
      at: url, includingPropertiesForKeys: [.contentModificationDateKey], options: [])
    else { return latest }
    for entry in entries {
      if let date = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
        if latest == nil || date > latest! { latest = date }
      }
    }
    return latest
  }

  // Watch for a later move between workspaces of the same account (for example
  // from a Team workspace to a personal plan) after the post-switch window.
  private func scheduleWorkspaceProbe() {
    guard profile != nil, sidebarDatabaseURL != nil else { return }
    let now = Date()
    let stamp = sidebarStamp()
    if stamp != sidebarDatabaseStamp {
      if stamp != nil {
        let target = max(now.addingTimeInterval(WorkspaceProbeSchedule.debounceLimit), nextWorkspaceProbe)
        if workspaceProbeDue == nil || target < workspaceProbeDue! {
          workspaceProbeDue = target
        }
      }
      sidebarDatabaseStamp = stamp
    }
    guard let due = workspaceProbeDue, now >= due, now >= nextWorkspaceProbe,
      signedIn != false, !running, !restartRequested, !groupsChecking,
      !workspaceCheckRunning, !workspaceCheckPending,
      restartPhase != "needs-attention"
    else { return }
    workspaceProbeDue = nil
    nextWorkspaceProbe = now.addingTimeInterval(WorkspaceProbeSchedule.cooldownLimit)
    runWorkspaceCheck(once: true)
  }

  // An account can belong to several workspaces. Claude opens one at the
  // sign-in and can move to another seconds later, by itself or by a click,
  // while the switch's copy went to the first. One check per switch watches
  // for that move. Only a certain answer restarts Claude again, because a
  // restart ends every open chat.
  private func startWorkspaceCheck() {
    guard workspaceCheckPending, !workspaceCheckRunning, let profile = profile else { return }
    // Saved before the check starts, so a helper relaunched meanwhile never
    // runs a second one for the same switch.
    workspaceCheckPending = false
    do { try saveRestartState() } catch { return }
    runWorkspaceCheck(once: false)
  }

  private func runWorkspaceCheck(once: Bool) {
    guard !workspaceCheckRunning, let profile = profile else { return }
    workspaceProbeDue = nil
    nextWorkspaceProbe = Date().addingTimeInterval(WorkspaceProbeSchedule.cooldownLimit)
    let output = Pipe()
    var arguments = ["workspace-after-switch", profile]
    if once { arguments.append("--once") }
    arguments.append("--json")
    guard let task = cliProcess(arguments, output: output)
    else { return }
    workspaceCheckRunning = true
    let account = accountHash
    let completion = ProcessCompletion { [weak self] exitStatus, data in
      self?.queue.async {
        self?.finishWorkspaceCheck(exitStatus: exitStatus, output: data, account: account, once: once)
      }
    }
    task.terminationHandler = { process in
      completion.record(exitStatus: process.terminationStatus)
    }
    do {
      try task.run()
      drain(output, into: completion)
    } catch {
      task.terminationHandler = nil
      completion.cancel()
      workspaceCheckRunning = false
    }
  }

  private func finishWorkspaceCheck(exitStatus: Int32, output: Data, account: String?, once: Bool) {
    workspaceCheckRunning = false
    let result = (try? JSONSerialization.jsonObject(with: output)) as? [String: Any]
    let reason = result?["reason"] as? String ?? ""
    let scopeHash = (result?["scope_hash"] as? String).flatMap {
      $0.count == 64 && $0.allSatisfy({ $0.isHexDigit }) ? $0 : nil
    }
    if exitStatus == 0, reason == "same-groups", attemptedWorkspaceHash != nil {
      attemptedWorkspaceHash = nil
      try? saveRestartState()
    }
    let messages = [
      "workspace-changed": "Claude opened another workspace. Restarting once more for your groups.",
      "account-folder-outside-sync":
        "This account's chats are not here yet. Restarting once more to bring them.",
    ]
    guard exitStatus == 0, result?["restart"] as? Bool == true,
      let message = messages[reason],
      let checked = account, checked == accountHash, readAccountHash() == checked,
      !restartRequested, !groupsChecking
    else { return }
    if once && scopeHash == nil { return }
    if let hash = scopeHash {
      if hash == attemptedWorkspaceHash { return }
      attemptedWorkspaceHash = hash
      do { try saveRestartState() } catch { return }
    }
    showStatus(message, banner: true)
    requestRestart(mode: "after-account-switch")
  }

  // Claude loads the new account's groups from its servers at sign-in. When
  // they already match the account just left's, the restart has nothing to
  // copy. The sync tool reads a copy of Claude's database, waits up to about
  // 20 seconds for Claude to settle the sign-in, and keeps the restart when
  // anything is unclear.
  private func startGroupsCheck() {
    let output = Pipe()
    guard let profile = profile,
      let task = cliProcess(["signed-in-groups", profile, "--json"], output: output)
    else {
      restartAfterGroupsCheck()
      return
    }
    running = true
    groupsChecking = true
    showStatus("Account changed. Chats are synced. Checking the groups.")
    let quits = quitCount
    let completion = ProcessCompletion { [weak self] exitStatus, data in
      self?.queue.async {
        self?.finishGroupsCheck(exitStatus: exitStatus, output: data, quits: quits)
      }
    }
    task.terminationHandler = { process in
      completion.record(exitStatus: process.terminationStatus)
    }
    do {
      try task.run()
      drain(output, into: completion)
    } catch {
      task.terminationHandler = nil
      completion.cancel()
      running = false
      groupsChecking = false
      restartAfterGroupsCheck()
    }
  }

  private func finishGroupsCheck(exitStatus: Int32, output: Data, quits: Int) {
    running = false
    groupsChecking = false
    let result = (try? JSONSerialization.jsonObject(with: output)) as? [String: Any]
    let reason = result?["reason"] as? String ?? ""
    let keepOpen = exitStatus == 0 && result?["restart"] as? Bool == false
    if (quits != quitCount || reason == "claude-closed") && keepOpen {
      // Claude quit during the check and the groups already matched: the
      // quit sync is enough.
      do { try saveRestartState() } catch {
        restartFailed("Could not save account-switch status.")
        return
      }
      // A quit notice can come late or not at all, so the sync is asked for here too.
      if quits == quitCount { requestAuto(afterQuit: true) }
      runQueuedWork(restarting: false)
      return
    }
    if keepOpen {
      finishWithoutRestart(reason.isEmpty ? "groups-checked" : reason, reason == "same-groups"
        ? "Account changed. Chats are synced and the groups already match, so Claude stays open."
        : "Account changed. Chats are synced, so Claude stays open.")
      runQueuedWork(restarting: false)
      return
    }
    // Anything else restarts as before, even a sign-out during the check: the
    // switch's copy still needs Claude closed, and skipping it could leave the
    // account signed in to with old groups if the next sign-in is to it again.
    // A Claude that quit during the check takes the same restart: one found
    // closed syncs as the restart's own sync and opens again after it.
    restartAfterGroupsCheck()
  }

  // Queued like a restart asked for during a sync, so a request that came in
  // meanwhile runs once, with its own mode when it named one.
  private func restartAfterGroupsCheck() {
    do { try saveRestartState() } catch {
      restartFailed("Could not save account-switch status.")
      return
    }
    showStatus(restartMessage(["groups"]), banner: true)
    restartPending = true
    if pendingRestartMode == nil { pendingRestartMode = "after-account-switch" }
    runQueuedWork(restarting: false)
  }

  // A request made while a sync runs waits for it instead of being dropped.
  private func requestRestart(mode: String?) {
    guard !restartRequested, profile != nil else { return }
    if running {
      restartPending = true
      if mode != nil { pendingRestartMode = mode }
      showStatus("Restart queued. It starts when the current sync finishes.")
      return
    }
    beginRestart(mode: mode)
  }

  // Quit Claude once, sync everything, and reopen it. Runs on an account switch
  // or a restart request, never on its own.
  // A busy moment is retried a few times instead of dropping the request.
  private func beginRestart(attempt: Int = 1, mode: String? = nil) {
    guard !restartRequested, profile != nil else { return }
    if running {
      restartPending = true
      if mode != nil { pendingRestartMode = mode }
      pendingRestartAttempt = max(pendingRestartAttempt, attempt)
      return
    }
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      let applications = NSWorkspace.shared.runningApplications.filter {
        $0.executableURL?.standardizedFileURL.path == self.claudeExecutable
      }
      self.queue.async {
        guard !self.restartRequested else { return }
        if self.running {
          self.restartPending = true
          if mode != nil { self.pendingRestartMode = mode }
          self.pendingRestartAttempt = max(self.pendingRestartAttempt, attempt)
          return
        }
        guard !applications.isEmpty else {
          if attempt < 3 {
            self.queue.asyncAfter(deadline: .now() + 1) { [weak self] in
              self?.beginRestart(attempt: attempt + 1, mode: mode)
            }
            return
          }
          if mode == "after-account-switch" {
            // Claude closed during the switch: on 04-11-2026 it quit to
            // install an update at the sign-in, and opened again two minutes
            // later. The switch's sync is still owed. It runs as this
            // restart's own sync, so a Claude that opens meanwhile is asked
            // to quit, and Claude opens when the sync is done.
            self.restartPhase = "quitting"
            self.restartRequested = true
            self.pending = false
            self.restartMode = mode
            self.restartAttempt = UUID()
            self.quittingPIDs = []
            self.showStatus("Account changed while Claude was closed. Syncing, then opening Claude.")
            self.startAutoIfNeeded()
            return
          }
          self.noteRestartSkipped("claude-not-open")
          self.showStatus("Claude is not open, so it was not restarted.", banner: true)
          self.runPendingIfNeeded()
          return
        }
        let approvedPIDs: Set<pid_t>
        switch self.restartPIDs() {
        case .ready(let pids):
          approvedPIDs = pids
        case .retryable:
          // A sync that waited for the restart runs meanwhile; the restart
          // then waits for it in turn.
          self.runPendingIfNeeded()
          if attempt < Limits.restartCheckAttempts {
            let quick = attempt < Limits.restartCheckQuickAttempts
            if !quick && attempt == Limits.restartCheckQuickAttempts {
              self.showStatus("Mac is busy. The restart tries again in 30 seconds.")
            }
            let delay = quick ? Limits.restartCheckQuickRetry : Limits.restartCheckBusyRetry
            self.queue.asyncAfter(deadline: .now() + delay) { [weak self] in
              self?.beginRestart(attempt: attempt + 1, mode: mode)
            }
            return
          }
          self.restartFailed("The Mac stayed too busy to restart Claude. Quit Claude to sync.",
            reason: "process-check-busy")
          return
        case .blocked:
          self.restartFailed("Could not confirm the default Claude profile. Claude was left open.")
          self.runPendingIfNeeded()
          return
        }
        let targets = applications.filter { approvedPIDs.contains($0.processIdentifier) }
        guard !targets.isEmpty else {
          self.restartFailed("Could not confirm the default Claude profile. Claude was left open.")
          return
        }
        self.restartPhase = "quitting"
        do { try self.saveRestartState() } catch {
          self.restartFailed("Could not save the restart guard. Claude was left open.")
          return
        }
        self.restartRequested = true
        // The switch syncs everything itself, so a queued sync is not needed.
        self.pending = false
        self.restartMode = mode
        let attempt = UUID()
        self.restartAttempt = attempt
        self.quittingPIDs = Set(targets.map { $0.processIdentifier })
        self.writeStatus(exitStatus: 0, output: Data("{\"progress\":\"quitting-Claude\"}".utf8), launchFailed: false)
        self.notify("Restarting Claude to sync.")
        // Request a normal quit only for the configured executable, never force-kill.
        DispatchQueue.main.async {
          for application in targets { _ = application.terminate() }
        }
        self.queue.asyncAfter(deadline: .now() + 30) {
          if self.restartRequested && self.restartPhase == "quitting" && self.restartAttempt == attempt {
            self.restartFailed("Claude did not close. Finish any quit prompt, then try again.")
          }
        }
      }
    }
  }

  private func noteRestartSkipped(_ reason: String) {
    let data = (try? JSONSerialization.data(withJSONObject: ["progress": "finished", "restart_skipped": reason])) ?? Data()
    writeStatus(exitStatus: 0, output: data, launchFailed: false)
  }

  private func restartFailed(_ message: String, reason: String = "restart-failed",
                             steps: [String: String] = [:]) {
    restartRequested = false
    restartPhase = "needs-attention"
    try? saveRestartState()
    var document: [String: Any] = ["progress": "needs-attention", "reason": reason]
    if !steps.isEmpty { document["steps"] = steps }
    let data = (try? JSONSerialization.data(withJSONObject: document)) ?? Data()
    writeStatus(exitStatus: 1, output: data, launchFailed: false)
    notify("Sync needs attention. " + message)
  }

  // Each part of a switch's sync that did not finish, with its reason, as
  // the sync tool lists it. The status then says what to look at instead of
  // only that a restart failed. A result that stopped before any part ran
  // gives its own reason.
  private func syncSteps(_ result: [String: Any]?) -> [String: String] {
    if let steps = result?["steps"] as? [String: String], !steps.isEmpty { return steps }
    guard let reason = (result?["reason"] ?? result?["state"]) as? String else { return [:] }
    return ["sync": reason]
  }

  func requestAuto(afterQuit: Bool = false) {
    queue.async { [weak self] in
      if afterQuit {
        self?.retryDeadline = Date().addingTimeInterval(30)
      }
      self?.startAutoIfNeeded()
    }
  }

  private func startAutoIfNeeded() {
    if running {
      pending = true
      return
    }
    guard !command.isEmpty else { return }
    running = true
    let output = Pipe()
    let restarting = restartRequested && profile != nil
    var arguments = ["auto", "--json"]
    if restarting, let profile = profile {
      restartPhase = "syncing"
      do { try saveRestartState() } catch {
        running = false
        restartFailed("Could not save sync status. Claude has not been reopened.")
        return
      }
      arguments = ["switch", profile, "--wait-for-exit", "30", "--json"]
      if let mode = restartMode { arguments.append("--" + mode) }
      writeStatus(exitStatus: 0, output: Data("{\"progress\":\"syncing\"}".utf8), launchFailed: false)
      showStatus("Syncing, then reopening Claude")
    }
    guard let task = cliProcess(arguments, output: output) else {
      running = false
      return
    }
    let completion = ProcessCompletion { [weak self] exitStatus, data in
      self?.queue.async {
        self?.finishAuto(exitStatus: exitStatus, output: data, restarting: restarting)
      }
    }
    // Register before run so even an immediate child exit has a completion path.
    task.terminationHandler = { process in
      completion.record(exitStatus: process.terminationStatus)
    }
    do {
      try task.run()
      drain(output, into: completion)
    } catch {
      task.terminationHandler = nil
      completion.cancel()
      writeStatus(exitStatus: 127, output: Data(), launchFailed: true)
      notify("Sync needs attention. The sync tool could not start.")
      NSLog("claude-session-sync watcher could not start auto")
      running = false
      if restarting { restartFailed("The sync tool could not start. Claude has not been reopened.") }
      runPendingIfNeeded()
    }
  }

  // Drain while the child runs, but retain only bounded aggregate output.
  private func drain(_ output: Pipe, into completion: ProcessCompletion) {
    DispatchQueue.global(qos: .utility).async {
      var data = Data()
      while true {
        let chunk = output.fileHandleForReading.readData(ofLength: Limits.readChunkBytes)
        if chunk.isEmpty { break }
        data.append(chunk.prefix(max(0, Limits.syncOutputBytes - data.count)))
      }
      completion.record(output: data)
    }
  }

  private func finishAuto(exitStatus: Int32, output: Data, restarting: Bool) {
    let result = (try? JSONSerialization.jsonObject(with: output)) as? [String: Any]
    let reason = result?["reason"] as? String
    let progress = result?["progress"] as? String
    running = false
    let finishedMode = restartMode
    if restarting {
      restartRequested = false
      restartMode = nil
    }
    if restarting && (reason == "claude-open" || reason == "app-running")
      && reopenRetries < Limits.reopenRetries {
      // Claude opened before or during the sync and did not close in time,
      // as after the update on 04-11-2026. The sync is still owed: restart
      // again, now that Claude is open to be asked to quit.
      reopenRetries += 1
      restartPhase = "ready"
      writeStatus(exitStatus: 0, output: output, launchFailed: false)
      showStatus("Claude opened during the sync. Restarting it once more.", banner: true)
      restartPending = true
      pendingRestartMode = finishedMode
      runQueuedWork(restarting: false)
      return
    }
    if restarting && (exitStatus != 0 || progress != "finished") {
      // The switch command reopens Claude even when its sync fails. Then the
      // restart worked and only part of the sync did not.
      let reopened = result?["launch"] as? String == "started"
      reopenRetries = 0
      restartFailed(reopened
        ? "Sync needs attention. Claude is reopening."
        : "Sync needs attention. Claude was not reopened.",
        reason: reopened ? "sync-incomplete" : "restart-failed",
        steps: syncSteps(result))
      runPendingIfNeeded()
      return
    }
    if restarting { reopenRetries = 0 }
    if exitStatus == 0 && progress == "finished" {
      restartPhase = "finished"
      if restarting, let hash = readAccountHash() { accountHash = hash }
      if !restarting { attemptedWorkspaceHash = nil }
      do { try saveRestartState() } catch {
        restartFailed("Sync finished, but its account-switch receipt could not be saved.")
        return
      }
    }
    writeStatus(exitStatus: result == nil ? 1 : exitStatus, output: output, launchFailed: false)
    // Nothing synced, or pins, groups, or routines waited, because Claude is open.
    let waitingForClaude = progress == "waiting-for-Claude"
    if waitingForClaude && NSWorkspace.shared.runningApplications.contains(where: {
      $0.executableURL?.standardizedFileURL.path == claudeExecutable
    }) {
      retryDeadline = nil
      showStatus(restartPhase == "needs-attention" ? "Sync needs attention" : readyMessage)
      runQueuedWork(restarting: restarting)
      return
    }
    if reason == "busy" || (waitingForClaude && retryDeadline != nil) {
      if retryDeadline == nil { retryDeadline = Date().addingTimeInterval(30) }
      if let deadline = retryDeadline, Date() < deadline {
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.startAutoIfNeeded() }
        return
      }
      writeStatus(exitStatus: 1, output: output, launchFailed: false)
      reportFailure("Sync is still waiting. Run claude-session-sync status for details.", key: "waiting")
    } else if exitStatus == 0 && progress == "finished" {
      lastFailureKey = nil
      if restarting {
        notify("Sync finished. Claude is reopening.")
        startWorkspaceCheck()
      } else {
        showStatus("Sync finished")
      }
    } else if exitStatus != 0 || progress == "needs-attention" || result == nil {
      reportFailure("Sync needs attention. Run claude-session-sync doctor for details.",
        key: "\(exitStatus)|\(reason ?? "")|\(result?["error_type"] as? String ?? "")")
    }
    retryDeadline = nil
    if exitStatus != 0 {
      NSLog("claude-session-sync auto failed with exit status %d", exitStatus)
    }
    runQueuedWork(restarting: restarting)
  }

  // A restart queued during a sync runs next. It syncs everything itself, so
  // a queued sync is not needed.
  private func runQueuedWork(restarting: Bool) {
    if restartPending && !restarting {
      // A queued sync stays queued until Claude is asked to quit: a restart
      // that finds Claude closed still runs it.
      restartPending = false
      let mode = pendingRestartMode
      pendingRestartMode = nil
      let attempt = pendingRestartAttempt
      pendingRestartAttempt = 1
      beginRestart(attempt: attempt, mode: mode)
      return
    }
    runPendingIfNeeded()
  }

  // Syncs run every few seconds; the same failure shows its banner only once.
  private func reportFailure(_ message: String, key: String) {
    let repeated = key == lastFailureKey
    lastFailureKey = key
    showStatus(message, banner: !repeated)
  }

  private func notify(_ message: String) {
    showStatus(message, banner: true)
  }

  private func showStatus(_ message: String, banner: Bool = false) {
    if ProcessInfo.processInfo.environment["CLAUDE_SESSION_SYNC_DISABLE_NOTIFICATIONS"] == "1" {
      return
    }
    if message == lastMessage && !banner { return }
    lastMessage = message
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      if self.statusItem == nil {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
      }
      self.statusItem?.button?.title = message.contains("attention") ? "Sync !" :
        message.contains("finished") ? "Sync ✓" : "Sync"
      self.statusItem?.button?.toolTip = message
      self.menuMessage = message
      self.rebuildMenu()
      guard banner, self.noticeOn else { return }
      self.notice.show(message)
    }
  }

  private var noticeOn: Bool {
    !FileManager.default.fileExists(atPath: noticeOffURL.path)
  }

  private func rebuildMenu() {
    let menu = NSMenu()
    menu.addItem(NSMenuItem(title: menuMessage, action: nil, keyEquivalent: ""))
    menu.addItem(.separator())
    let toggle = NSMenuItem(
      title: "Show the status window", action: #selector(toggleNotice(_:)), keyEquivalent: "")
    toggle.target = self
    toggle.state = noticeOn ? .on : .off
    menu.addItem(toggle)
    statusItem?.menu = menu
  }

  @objc private func toggleNotice(_ sender: NSMenuItem) {
    if noticeOn {
      FileManager.default.createFile(
        atPath: noticeOffURL.path, contents: Data(), attributes: [.posixPermissions: 0o600])
      notice.close()
    } else {
      try? FileManager.default.removeItem(at: noticeOffURL)
    }
    rebuildMenu()
  }

  private func runPendingIfNeeded() {
    if pending {
      pending = false
      startAutoIfNeeded()
    }
  }

  private func writeStatus(exitStatus: Int32, output: Data, launchFailed: Bool) {
    let bounded = output.prefix(2_048)
    let outputText = String(data: bounded, encoding: .utf8) ?? ""
    let document: [String: Any] = [
      "exit_status": Int(exitStatus), "launch_failed": launchFailed,
      "output": outputText, "state": exitStatus == 0 ? "ok" : "failed",
      "timestamp": ISO8601DateFormatter().string(from: Date()),
      "restart_phase": restartPhase,
      "automatic_restart": accountURL != nil,
    ]
    do {
      let directory = statusURL.deletingLastPathComponent()
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o700], ofItemAtPath: directory.path)
      let data = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
      try data.write(to: statusURL, options: [.atomic])
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: statusURL.path)
    } catch { NSLog("claude-session-sync watcher could not persist status") }
  }

  // A switch syncs chats with Claude closed. Claude opened again during that
  // sync, by a sign-in page handing back to Claude or a click, stopped it on
  // 20-10-2026. It is asked to quit again and reopens when the sync is done.
  @objc func applicationLaunched(_ notification: Notification) {
    guard
      let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
        as? NSRunningApplication,
      application.executableURL?.standardizedFileURL.path == claudeExecutable
        || application.bundleIdentifier == "com.anthropic.claudefordesktop"
    else { return }
    queue.async { [weak self] in
      guard let self = self, self.switchSyncing() else { return }
      self.notify("Finishing the sync first. Claude reopens by itself.")
      self.quitDuringSwitch(application, attempt: 1)
    }
  }

  private func switchSyncing() -> Bool {
    restartRequested && restartPhase == "syncing"
      && FileManager.default.fileExists(atPath: switchGuardURL.path)
  }

  // The notice that an app opened can be missed, so while a switch syncs the
  // helper also looks for an open Claude every second and asks it to quit.
  private func quitClaudeOpenedDuringSwitch() {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      let opened = NSWorkspace.shared.runningApplications.filter {
        !$0.isTerminated && $0.executableURL?.standardizedFileURL.path == self.claudeExecutable
      }
      guard !opened.isEmpty else { return }
      self.queue.async {
        // The switch removes its guard before it opens Claude itself.
        guard self.switchSyncing() else { return }
        DispatchQueue.main.async {
          for application in opened where !application.isTerminated { _ = application.terminate() }
        }
      }
    }
  }

  // A Claude still starting up can refuse a quit, so it is asked again.
  private func quitDuringSwitch(_ application: NSRunningApplication, attempt: Int) {
    guard attempt <= 20, switchSyncing() else { return }
    DispatchQueue.main.async { [weak self] in
      guard !application.isTerminated else { return }
      _ = application.terminate()
      self?.queue.asyncAfter(deadline: .now() + 1.5) {
        self?.quitDuringSwitch(application, attempt: attempt + 1)
      }
    }
  }

  @objc func applicationTerminated(_ notification: Notification) {
    guard
      let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
        as? NSRunningApplication
    else { return }
    let executableMatches = application.executableURL?.standardizedFileURL.path == claudeExecutable
    let knownBundle = application.bundleIdentifier == "com.anthropic.claudefordesktop"
    let pid = application.processIdentifier
    queue.async { [weak self] in
      guard let self = self else { return }
      if executableMatches || knownBundle || self.quittingPIDs.contains(pid) {
        self.quittingPIDs.remove(pid)
        // A quit syncs everything itself; a sign-in after it is a fresh start.
        self.signedOutResult = nil
        self.quitCount += 1
        self.requestAuto(afterQuit: true)
      }
    }
  }
}

private let separatorIndex = CommandLine.arguments.firstIndex(of: "--")
guard let separator = separatorIndex else {
  fputs(
    "usage: SessionSyncWatcher --claude-executable PATH --status PATH -- COMMAND [ARG ...]\n",
    stderr)
  exit(64)
}
let watcherArguments = Array(CommandLine.arguments[1..<separator])
var claudeExecutable: String?
var statusPath: String?
var accountPath: String?
var profile: String?
var index = 0
while index < watcherArguments.count {
  guard index + 1 < watcherArguments.count else {
    fputs("SessionSyncWatcher option requires a value\n", stderr)
    exit(64)
  }
  switch watcherArguments[index] {
  case "--claude-executable": claudeExecutable = watcherArguments[index + 1]
  case "--status": statusPath = watcherArguments[index + 1]
  case "--account-file": accountPath = watcherArguments[index + 1]
  case "--profile": profile = watcherArguments[index + 1]
  default:
    fputs("SessionSyncWatcher received an unknown option\n", stderr)
    exit(64)
  }
  index += 2
}
let command = Array(CommandLine.arguments.dropFirst(separator + 1))
guard let configuredExecutable = claudeExecutable,
  let configuredStatusPath = statusPath, !command.isEmpty,
  (accountPath == nil) == (profile == nil)
else {
  fputs("SessionSyncWatcher requires executable, status, and command arguments\n", stderr)
  exit(64)
}
let application = NSApplication.shared
application.setActivationPolicy(.accessory)
private let watcher = SessionSyncWatcher(
  command: command, claudeExecutable: configuredExecutable,
  statusURL: URL(fileURLWithPath: configuredStatusPath),
  accountURL: accountPath.map { URL(fileURLWithPath: $0) }, profile: profile
)
NSWorkspace.shared.notificationCenter.addObserver(
  watcher, selector: #selector(SessionSyncWatcher.applicationTerminated(_:)),
  name: NSWorkspace.didTerminateApplicationNotification, object: nil
)
NSWorkspace.shared.notificationCenter.addObserver(
  watcher, selector: #selector(SessionSyncWatcher.applicationLaunched(_:)),
  name: NSWorkspace.didLaunchApplicationNotification, object: nil
)
watcher.requestAuto()
application.run()
