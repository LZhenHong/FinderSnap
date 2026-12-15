//
//  WindowFixerTests.swift
//  FinderSnapTests
//
//  Regression tests for WindowFixer lifecycle re-attachment and AX startup retries.
//

import ApplicationServices
import Cocoa
import Foundation

// MARK: - Minimal Assertion Harness

private var failedAssertions: [String] = []

private func expect(
  _ condition: @autoclosure () -> Bool,
  _ message: String,
  file: StaticString = #filePath,
  line: UInt = #line
) {
  if !condition() {
    let entry = "FAIL (\(file):\(line)): \(message)"
    failedAssertions.append(entry)
    fputs("\(entry)\n", stderr)
  }
}

private func expectEqual<T: Equatable>(
  _ actual: T,
  _ expected: T,
  _ message: String = "",
  file: StaticString = #filePath,
  line: UInt = #line
) {
  if actual != expected {
    let suffix = message.isEmpty ? "" : " - \(message)"
    expect(false, "expected \(expected), got \(actual)\(suffix)", file: file, line: line)
  }
}

// MARK: - Fake Environment

private final class FakeWorkspaceHarness {
  struct ScheduledRetry {
    let delay: TimeInterval
    let action: () -> Void
    var cancelled = false
  }

  let bundleID = "com.test.target"
  let notificationCenter = NotificationCenter()

  var runningPIDs: [pid_t] = []
  var alivePIDs: Set<pid_t> = []
  var attachHandler: ((pid_t, @escaping () -> Void) -> WindowFixer.AttachResult)?

  var attachAttempts: [pid_t] = []
  var detachEvents: [pid_t] = []
  var scheduledRetries: [ScheduledRetry] = []

  func makeEnvironment(retryDelays: [TimeInterval] = [0.1, 0.2, 0.4]) -> WindowFixer.Environment {
    WindowFixer.Environment(
      notificationCenter: notificationCenter,
      extractAppEvent: { notification in
        guard let pid = notification.userInfo?["pid"] as? pid_t else { return nil }
        let bundle = notification.userInfo?["bundleID"] as? String
        return WindowFixer.AppEvent(bundleIdentifier: bundle, processIdentifier: pid)
      },
      runningAppPIDs: { [weak self] bundleID in
        guard let self, bundleID == self.bundleID else { return [] }
        return self.runningPIDs
      },
      isProcessRunning: { [weak self] pid in
        self?.alivePIDs.contains(pid) ?? false
      },
      attachAXObserver: { [weak self] pid, onWindowCreated in
        guard let self else { return .failed(.failure) }
        self.attachAttempts.append(pid)
        return self.attachHandler?(pid, onWindowCreated) ?? .failed(.cannotComplete)
      },
      retryDelays: retryDelays,
      scheduleRetry: { [weak self] delay, action in
        guard let self else { return {} }
        let index = self.scheduledRetries.count
        self.scheduledRetries.append(ScheduledRetry(delay: delay, action: action))
        return { [weak self] in
          guard let self, index < self.scheduledRetries.count else { return }
          self.scheduledRetries[index].cancelled = true
        }
      }
    )
  }

  func makeConnection(
    pid: pid_t,
    windows: @escaping () -> [AXUIElement] = { [] }
  ) -> WindowFixer.ObserverConnection {
    WindowFixer.ObserverConnection(
      fetchWindows: windows,
      detach: { [weak self] in
        self?.detachEvents.append(pid)
      }
    )
  }

  func post(_ name: NSNotification.Name, pid: pid_t, bundleID: String? = nil) {
    notificationCenter.post(
      name: name,
      object: nil,
      userInfo: [
        "bundleID": bundleID ?? self.bundleID,
        "pid": pid,
      ]
    )
  }

  func runRetry(at index: Int) {
    guard index < scheduledRetries.count else {
      expect(false, "retry index \(index) out of bounds (\(scheduledRetries.count))")
      return
    }
    let retry = scheduledRetries[index]
    if !retry.cancelled {
      retry.action()
    }
  }
}

// MARK: - Unit Tests

private func testInitialAttachRetriesAfterCannotCompleteAndReceivesWindowEvents() {
  let harness = FakeWorkspaceHarness()
  harness.runningPIDs = [101]
  harness.alivePIDs = [101]

  let initialWindow = AXUIElementCreateApplication(1001)
  let newWindow = AXUIElementCreateApplication(1002)
  var currentWindows = [initialWindow]
  var triggerWindowCreated: (() -> Void)?

  var attempt = 0
  harness.attachHandler = { pid, onWindowCreated in
    attempt += 1
    if attempt < 3 {
      return .failed(.cannotComplete)
    }
    triggerWindowCreated = onWindowCreated
    return .attached(harness.makeConnection(pid: pid, windows: { currentWindows }))
  }

  var observedNewCounts: [Int] = []
  let fixer = WindowFixer(
    appBundleIdentifier: harness.bundleID,
    environment: harness.makeEnvironment()
  ) { newWindows, _, _ in
    observedNewCounts.append(newWindows.count)
  }

  expectEqual(harness.attachAttempts, [101], "initial attempt")
  expectEqual(fixer.attachedPID, nil, "should not be attached while failing")
  expectEqual(harness.scheduledRetries.count, 1)
  expectEqual(harness.scheduledRetries[0].delay, 0.1)

  harness.runRetry(at: 0)
  expectEqual(harness.attachAttempts, [101, 101], "second attempt")
  expectEqual(fixer.attachedPID, nil)
  expectEqual(harness.scheduledRetries.count, 2)
  expectEqual(harness.scheduledRetries[1].delay, 0.2)

  harness.runRetry(at: 1)
  expectEqual(harness.attachAttempts, [101, 101, 101], "third attempt succeeds")
  expectEqual(fixer.attachedPID, 101)
  expectEqual(harness.scheduledRetries.count, 2, "no more retries after success")

  currentWindows = [initialWindow, newWindow]
  triggerWindowCreated?()
  expectEqual(observedNewCounts, [1], "new window callback fires after retry attach")
}

private func testWillLaunchFailureRecoversImmediatelyOnDidLaunchAndCancelsStaleRetry() {
  let harness = FakeWorkspaceHarness()
  harness.runningPIDs = [100]
  harness.alivePIDs = [100, 200]

  var failNextPID200 = true
  harness.attachHandler = { pid, _ in
    if pid == 200, failNextPID200 {
      failNextPID200 = false
      return .failed(.cannotComplete)
    }
    return .attached(harness.makeConnection(pid: pid))
  }

  let fixer = WindowFixer(
    appBundleIdentifier: harness.bundleID,
    environment: harness.makeEnvironment()
  ) { _, _, _ in }

  expectEqual(fixer.attachedPID, 100)

  // Target app begins relaunching: willLaunch fails transiently, scheduling retry.
  harness.runningPIDs = [200]
  harness.post(NSWorkspace.willLaunchApplicationNotification, pid: 200)
  expectEqual(harness.detachEvents, [100], "old PID detached on new PID attempt")
  expectEqual(fixer.attachedPID, nil)
  expectEqual(harness.scheduledRetries.count, 1)
  expectEqual(harness.scheduledRetries[0].cancelled, false)

  // didLaunch arrives before retry timer fires: attaches immediately and cancels stale retry.
  harness.post(NSWorkspace.didLaunchApplicationNotification, pid: 200)
  expectEqual(fixer.attachedPID, 200)
  expectEqual(harness.scheduledRetries[0].cancelled, true, "stale retry cancelled")

  // Even if the old retry closure ran, token guard prevents any duplicate attach.
  let attemptsBeforeStale = harness.attachAttempts.count
  harness.scheduledRetries[0].action()
  expectEqual(harness.attachAttempts.count, attemptsBeforeStale, "stale retry action is a no-op")
}

private func testCrashAndRespawnWithoutWillLaunchRecoversOnDidTerminateAndDidLaunch() {
  let harness = FakeWorkspaceHarness()
  harness.runningPIDs = [100]
  harness.alivePIDs = [100]

  var triggerForPID: [pid_t: () -> Void] = [:]
  var windowsForPID: [pid_t: [AXUIElement]] = [100: [], 200: []]
  harness.attachHandler = { pid, onWindowCreated in
    triggerForPID[pid] = onWindowCreated
    return .attached(harness.makeConnection(pid: pid, windows: { windowsForPID[pid] ?? [] }))
  }

  var callbackCount = 0
  let fixer = WindowFixer(
    appBundleIdentifier: harness.bundleID,
    environment: harness.makeEnvironment()
  ) { newWindows, _, _ in
    callbackCount += newWindows.count
  }

  expectEqual(fixer.attachedPID, 100)

  // Finder crashes (SIGABRT)
  harness.runningPIDs = []
  harness.alivePIDs = []
  harness.post(NSWorkspace.didTerminateApplicationNotification, pid: 100)
  expectEqual(harness.detachEvents, [100])
  expectEqual(fixer.attachedPID, nil)

  // launchd respawns Finder as PID 200; only didLaunch fires (no willLaunch)
  harness.runningPIDs = [200]
  harness.alivePIDs = [200]
  harness.post(NSWorkspace.didLaunchApplicationNotification, pid: 200)
  expectEqual(fixer.attachedPID, 200)

  windowsForPID[200] = [AXUIElementCreateApplication(2001)]
  triggerForPID[200]?()
  expectEqual(callbackCount, 1, "receives window events from respawned PID")
}

private func testDidTerminateAttachesImmediatelyWhenReplacementAlreadyRunning() {
  let harness = FakeWorkspaceHarness()
  harness.runningPIDs = [100]
  harness.alivePIDs = [100, 200]
  harness.attachHandler = { pid, _ in
    .attached(harness.makeConnection(pid: pid))
  }

  let fixer = WindowFixer(
    appBundleIdentifier: harness.bundleID,
    environment: harness.makeEnvironment()
  ) { _, _, _ in }

  expectEqual(fixer.attachedPID, 100)

  // Replacement PID 200 is already running when didTerminate arrives for PID 100.
  harness.runningPIDs = [100, 200]
  harness.alivePIDs = [200]
  harness.post(NSWorkspace.didTerminateApplicationNotification, pid: 100)

  expectEqual(harness.detachEvents, [100])
  expectEqual(fixer.attachedPID, 200, "switches immediately to replacement PID")
}

private func testSelfHealsOnDidActivateWhenLaunchNotificationsMissed() {
  let harness = FakeWorkspaceHarness()
  harness.runningPIDs = [100]
  harness.alivePIDs = [100]
  harness.attachHandler = { pid, _ in
    .attached(harness.makeConnection(pid: pid))
  }

  let fixer = WindowFixer(
    appBundleIdentifier: harness.bundleID,
    environment: harness.makeEnvironment()
  ) { _, _, _ in }

  expectEqual(fixer.attachedPID, 100)

  // PID 100 replaced by PID 200 silently (no willLaunch, no didLaunch, no didTerminate).
  harness.runningPIDs = [200]
  harness.alivePIDs = [200]
  harness.post(NSWorkspace.didActivateApplicationNotification, pid: 200)

  expectEqual(harness.detachEvents, [100])
  expectEqual(fixer.attachedPID, 200, "self-heals on activation")
}

private func testOutOfOrderDidTerminateForOldPIDDoesNotDetachNewPID() {
  let harness = FakeWorkspaceHarness()
  harness.runningPIDs = [100]
  harness.alivePIDs = [100, 200]
  harness.attachHandler = { pid, _ in
    .attached(harness.makeConnection(pid: pid))
  }

  let fixer = WindowFixer(
    appBundleIdentifier: harness.bundleID,
    environment: harness.makeEnvironment()
  ) { _, _, _ in }

  // New PID launches and attaches before old PID termination notification is delivered.
  harness.runningPIDs = [200]
  harness.post(NSWorkspace.didLaunchApplicationNotification, pid: 200)
  expectEqual(fixer.attachedPID, 200)
  expectEqual(harness.detachEvents, [100])

  // Late didTerminate for old PID 100 must NOT detach PID 200.
  harness.alivePIDs = [200]
  harness.post(NSWorkspace.didTerminateApplicationNotification, pid: 100)
  expectEqual(fixer.attachedPID, 200, "new PID remains attached")
  expectEqual(harness.detachEvents, [100], "new PID was not detached")
}

private func testDuplicateActivateForSamePIDDoesNotReattachOrResetTrackedWindows() {
  let harness = FakeWorkspaceHarness()
  harness.runningPIDs = [100]
  harness.alivePIDs = [100]

  let existingWindow = AXUIElementCreateApplication(3001)
  var triggerWindowCreated: (() -> Void)?
  harness.attachHandler = { pid, onWindowCreated in
    triggerWindowCreated = onWindowCreated
    return .attached(harness.makeConnection(pid: pid, windows: { [existingWindow] }))
  }

  var callbacks = 0
  let fixer = WindowFixer(
    appBundleIdentifier: harness.bundleID,
    environment: harness.makeEnvironment()
  ) { _, _, _ in
    callbacks += 1
  }

  expectEqual(fixer.attachedPID, 100)
  expectEqual(harness.attachAttempts, [100])

  harness.post(NSWorkspace.didActivateApplicationNotification, pid: 100)
  harness.post(NSWorkspace.didLaunchApplicationNotification, pid: 100)

  expectEqual(harness.attachAttempts, [100], "no redundant re-attach")
  expectEqual(harness.detachEvents, [], "no detach")

  triggerWindowCreated?()
  expectEqual(callbacks, 0, "trackedWindows preserved, existing window not treated as new")
}

private func testApiDisabledDoesNotSpinRetriesAndRecoversOnLaterActivate() {
  let harness = FakeWorkspaceHarness()
  harness.runningPIDs = [100]
  harness.alivePIDs = [100]

  var permissionGranted = false
  harness.attachHandler = { pid, _ in
    if !permissionGranted {
      return .failed(.apiDisabled)
    }
    return .attached(harness.makeConnection(pid: pid))
  }

  let fixer = WindowFixer(
    appBundleIdentifier: harness.bundleID,
    environment: harness.makeEnvironment()
  ) { _, _, _ in }

  expectEqual(fixer.attachedPID, nil)
  expectEqual(harness.scheduledRetries.count, 0, "apiDisabled should not schedule retries")

  permissionGranted = true
  harness.post(NSWorkspace.didActivateApplicationNotification, pid: 100)
  expectEqual(fixer.attachedPID, 100, "recovers on activation once permission is granted")
}

private func testPendingRetryStopsIfProcessExitsAndAttachesToReplacement() {
  let harness = FakeWorkspaceHarness()
  harness.runningPIDs = [100]
  harness.alivePIDs = [100]

  harness.attachHandler = { pid, _ in
    if pid == 100 {
      return .failed(.cannotComplete)
    }
    return .attached(harness.makeConnection(pid: pid))
  }

  let fixer = WindowFixer(
    appBundleIdentifier: harness.bundleID,
    environment: harness.makeEnvironment()
  ) { _, _, _ in }

  expectEqual(harness.attachAttempts, [100])
  expectEqual(harness.scheduledRetries.count, 1)

  // PID 100 dies before retry fires; PID 200 is now running.
  harness.alivePIDs = [200]
  harness.runningPIDs = [200]
  harness.runRetry(at: 0)

  expectEqual(harness.attachAttempts, [100, 200], "skips dead PID 100 and attaches to PID 200")
  expectEqual(fixer.attachedPID, 200)
}

private func testDeinitCancelsRetryRemovesObserversAndDetaches() {
  let harness = FakeWorkspaceHarness()
  harness.runningPIDs = [100]
  harness.alivePIDs = [100, 200]

  var failPID200 = true
  harness.attachHandler = { pid, _ in
    if pid == 200, failPID200 {
      return .failed(.cannotComplete)
    }
    return .attached(harness.makeConnection(pid: pid))
  }

  do {
    let fixer = WindowFixer(
      appBundleIdentifier: harness.bundleID,
      environment: harness.makeEnvironment()
    ) { _, _, _ in }
    expectEqual(fixer.attachedPID, 100)

    harness.post(NSWorkspace.willLaunchApplicationNotification, pid: 200)
    expectEqual(harness.scheduledRetries.count, 1)
    expectEqual(harness.detachEvents, [100])
  }

  // After fixer deinit, retry must be cancelled and subsequent notifications ignored.
  expectEqual(harness.scheduledRetries[0].cancelled, true, "retry cancelled on deinit")
  failPID200 = false
  let attemptsBeforePost = harness.attachAttempts.count
  harness.post(NSWorkspace.didLaunchApplicationNotification, pid: 200)
  expectEqual(harness.attachAttempts.count, attemptsBeforePost, "observers removed on deinit")
}

// MARK: - Live macOS AX Integration Test

private func runLiveAXIntegrationTest(dummyAppPath: String) {
  guard AXIsProcessTrusted() else {
    print("SKIP live AX integration test (process is not Accessibility-trusted)")
    return
  }

  let targetBundleID = "com.test.findersnap.dummytarget"
  let executablePath = dummyAppPath + "/Contents/MacOS/DummyTarget"

  func spawnDummy() -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executablePath)
    do {
      try process.run()
    } catch {
      expect(false, "failed to spawn DummyTarget: \(error)")
    }
    return process
  }

  func waitForRunningApp(pid: pid_t, timeout: TimeInterval = 2.0) {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if NSRunningApplication.runningApplications(withBundleIdentifier: targetBundleID)
        .contains(where: { $0.processIdentifier == pid })
      {
        return
      }
      RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
  }

  func pumpRunLoop(until condition: () -> Bool, timeout: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() {
        return true
      }
      RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    return condition()
  }

  // Use live AXObserver/runningApp/retry implementation with a controllable NotificationCenter
  // (LSUIElement test target does not emit global NSWorkspace launch notifications).
  let testCenter = NotificationCenter()
  var liveEnv = WindowFixer.Environment.live
  liveEnv.notificationCenter = testCenter
  liveEnv.extractAppEvent = { notification in
    guard let pid = notification.userInfo?["pid"] as? pid_t else { return nil }
    let bundle = notification.userInfo?["bundleID"] as? String
    return WindowFixer.AppEvent(bundleIdentifier: bundle, processIdentifier: pid)
  }

  // Phase 1: Freshly spawned target (AX server initially returns kAXErrorCannotComplete)
  let proc1 = spawnDummy()
  defer {
    if proc1.isRunning {
      proc1.terminate()
      proc1.waitUntilExit()
    }
  }
  waitForRunningApp(pid: proc1.processIdentifier)

  var eventsPerPID: [pid_t: Int] = [:]
  var fixerRef: WindowFixer?
  let fixer = WindowFixer(appBundleIdentifier: targetBundleID, environment: liveEnv) { newWindows, _, _ in
    if let pid = fixerRef?.attachedPID {
      eventsPerPID[pid, default: 0] += newWindows.count
    }
  }
  fixerRef = fixer

  let phase1OK = pumpRunLoop(
    until: { (eventsPerPID[proc1.processIdentifier] ?? 0) >= 1 },
    timeout: 2.5
  )
  expect(phase1OK, "live AX phase 1: should retry past startup -25204 and receive window event from PID \(proc1.processIdentifier)")
  expectEqual(fixer.attachedPID, proc1.processIdentifier, "live AX phase 1 attachedPID")

  // Phase 2: Kill PID #1 and respawn PID #2 (simulating Finder crash + launchd respawn)
  let oldPID = proc1.processIdentifier
  proc1.terminate()
  proc1.waitUntilExit()
  testCenter.post(
    name: NSWorkspace.didTerminateApplicationNotification,
    object: nil,
    userInfo: ["bundleID": targetBundleID, "pid": oldPID]
  )
  expectEqual(fixer.attachedPID, nil, "live AX phase 2: detached after terminate")

  let proc2 = spawnDummy()
  defer {
    if proc2.isRunning {
      proc2.terminate()
      proc2.waitUntilExit()
    }
  }
  waitForRunningApp(pid: proc2.processIdentifier)
  // Notify via willLaunch immediately (before PID #2 AX server is ready) to exercise full relaunch + retry path
  testCenter.post(
    name: NSWorkspace.willLaunchApplicationNotification,
    object: nil,
    userInfo: ["bundleID": targetBundleID, "pid": proc2.processIdentifier]
  )

  let phase2OK = pumpRunLoop(
    until: { (eventsPerPID[proc2.processIdentifier] ?? 0) >= 1 },
    timeout: 2.5
  )
  expect(phase2OK, "live AX phase 2: should re-attach to respawned PID \(proc2.processIdentifier) and receive window event")
  expectEqual(fixer.attachedPID, proc2.processIdentifier, "live AX phase 2 attachedPID")
}

// MARK: - Main

@main
struct WindowFixerTestRunner {
  static func main() {
    let unitTests: [(String, () -> Void)] = [
      ("initial attach retries after .cannotComplete and receives window events", testInitialAttachRetriesAfterCannotCompleteAndReceivesWindowEvents),
      ("willLaunch failure recovers immediately on didLaunch and cancels stale retry", testWillLaunchFailureRecoversImmediatelyOnDidLaunchAndCancelsStaleRetry),
      ("crash and respawn without willLaunch recovers on didTerminate + didLaunch", testCrashAndRespawnWithoutWillLaunchRecoversOnDidTerminateAndDidLaunch),
      ("didTerminate attaches immediately when replacement is already running", testDidTerminateAttachesImmediatelyWhenReplacementAlreadyRunning),
      ("self-heals on didActivate when launch notifications were missed", testSelfHealsOnDidActivateWhenLaunchNotificationsMissed),
      ("out-of-order didTerminate for old PID does not detach new PID", testOutOfOrderDidTerminateForOldPIDDoesNotDetachNewPID),
      ("duplicate didActivate for same PID does not re-attach or reset trackedWindows", testDuplicateActivateForSamePIDDoesNotReattachOrResetTrackedWindows),
      ("apiDisabled does not spin retries and recovers on later didActivate", testApiDisabledDoesNotSpinRetriesAndRecoversOnLaterActivate),
      ("pending retry stops if process exits and switches to replacement", testPendingRetryStopsIfProcessExitsAndAttachesToReplacement),
      ("deinit cancels retry, removes observers, and detaches active observer", testDeinitCancelsRetryRemovesObserversAndDetaches),
    ]

    for (name, test) in unitTests {
      let before = failedAssertions.count
      test()
      let status = failedAssertions.count == before ? "PASS" : "FAIL"
      print("[\(status)] \(name)")
    }

    if let liveFlagIndex = CommandLine.arguments.firstIndex(of: "--live-ax"),
       liveFlagIndex + 1 < CommandLine.arguments.count
    {
      let dummyAppPath = CommandLine.arguments[liveFlagIndex + 1]
      let before = failedAssertions.count
      runLiveAXIntegrationTest(dummyAppPath: dummyAppPath)
      let status = failedAssertions.count == before ? "PASS" : "FAIL"
      print("[\(status)] live macOS AX integration (fresh spawn + relaunch recovery)")
    }

    if !failedAssertions.isEmpty {
      fputs("\n\(failedAssertions.count) assertion(s) failed.\n", stderr)
      exit(1)
    }

    print("\nAll WindowFixer tests passed.")
  }
}
