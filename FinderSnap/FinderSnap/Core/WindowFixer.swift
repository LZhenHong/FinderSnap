//
//  WindowFixer.swift
//  FinderSnap
//
//  Created by Eden on 2024/5/9.
//

import Cocoa

// MARK: - WindowFixer

/// Monitors window creation events for a specific application using Accessibility API.
final class WindowFixer {
  // MARK: - Types

  typealias WindowChangeHandler = (
    _ newWindows: [AXUIElement],
    _ allWindows: [AXUIElement],
    _ previousWindows: [AXUIElement]
  ) -> Void

  struct AppEvent {
    let bundleIdentifier: String?
    let processIdentifier: pid_t
  }

  struct ObserverConnection {
    let fetchWindows: () -> [AXUIElement]
    let detach: () -> Void
  }

  enum AttachResult {
    case attached(ObserverConnection)
    case failed(AXError)
  }

  struct Environment {
    var notificationCenter: NotificationCenter
    var extractAppEvent: (Notification) -> AppEvent?
    var runningAppPIDs: (String) -> [pid_t]
    var isProcessRunning: (pid_t) -> Bool
    var attachAXObserver: (pid_t, @escaping () -> Void) -> AttachResult
    var retryDelays: [TimeInterval]
    var scheduleRetry: (TimeInterval, @escaping () -> Void) -> () -> Void

    static var live: Self {
      Self(
        notificationCenter: NSWorkspace.shared.notificationCenter,
        extractAppEvent: { notification in
          guard let app = notification.runningApplication else { return nil }
          return AppEvent(
            bundleIdentifier: app.bundleIdentifier,
            processIdentifier: app.processIdentifier
          )
        },
        runningAppPIDs: { bundleIdentifier in
          NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleIdentifier)
            .filter { !$0.isTerminated && $0.processIdentifier > 0 }
            .map(\.processIdentifier)
        },
        isProcessRunning: { pid in
          guard pid > 0 else { return false }
          if let app = NSRunningApplication(processIdentifier: pid) {
            return !app.isTerminated
          }
          return kill(pid, 0) == 0 || errno == EPERM
        },
        attachAXObserver: { pid, onWindowCreated in
          Self.makeLiveObserverConnection(for: pid, onWindowCreated: onWindowCreated)
        },
        retryDelays: [0.1, 0.2, 0.4, 0.8, 1.5, 3.0],
        scheduleRetry: { delay, action in
          let workItem = DispatchWorkItem(block: action)
          DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
          return { workItem.cancel() }
        }
      )
    }

    private static func makeLiveObserverConnection(
      for pid: pid_t,
      onWindowCreated: @escaping () -> Void
    ) -> AttachResult {
      let application = AXUIElementCreateApplication(pid)

      var observer: AXObserver?
      let callback: AXObserverCallback = { _, _, _, refcon in
        guard let refcon else { return }
        let box = Unmanaged<AXCallbackBox>.fromOpaque(refcon).takeUnretainedValue()
        box.handler()
      }

      let createError = AXObserverCreate(pid, callback, &observer)
      guard createError == .success, let observer else {
        return .failed(createError == .success ? .failure : createError)
      }

      let callbackBox = AXCallbackBox(handler: onWindowCreated)
      let addError = AXObserverAddNotification(
        observer,
        application,
        kAXWindowCreatedNotification as CFString,
        Unmanaged.passUnretained(callbackBox).toOpaque()
      )
      guard addError == .success else {
        return .failed(addError)
      }

      let runLoopSource = AXObserverGetRunLoopSource(observer)
      CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .defaultMode)

      var isDetached = false
      let connection = ObserverConnection(
        fetchWindows: { application.axWindows ?? [] },
        detach: {
          guard !isDetached else { return }
          isDetached = true
          CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .defaultMode)
          AXObserverRemoveNotification(observer, application, kAXWindowCreatedNotification as CFString)
          withExtendedLifetime(callbackBox) {}
        }
      )
      return .attached(connection)
    }
  }

  // MARK: - Properties

  let appBundleIdentifier: String
  private let environment: Environment
  private let onWindowChanged: WindowChangeHandler

  private var workspaceObservers: [NSObjectProtocol] = []
  private var observerConnection: ObserverConnection?
  private(set) var attachedPID: pid_t?
  private var trackedWindows: [AXUIElement] = []

  private var cancelPendingRetryWork: (() -> Void)?
  private var pendingRetryPID: pid_t?
  private var attachAttemptToken: UInt64 = 0

  // MARK: - Initialization

  init(
    appBundleIdentifier: String,
    environment: Environment = .live,
    onWindowChanged: @escaping WindowChangeHandler
  ) {
    self.appBundleIdentifier = appBundleIdentifier
    self.environment = environment
    self.onWindowChanged = onWindowChanged

    setUp()
  }

  deinit {
    cancelPendingRetry()
    removeWorkspaceObservers()
    detachObserver()
  }
}

// MARK: - Setup

private extension WindowFixer {
  func setUp() {
    startMonitoringAppLifecycle()
    attachToRunningAppIfNeeded()
  }
}

// MARK: - Application Monitoring

private extension WindowFixer {
  func startMonitoringAppLifecycle() {
    let center = environment.notificationCenter

    let attachNotifications: [NSNotification.Name] = [
      NSWorkspace.willLaunchApplicationNotification,
      NSWorkspace.didLaunchApplicationNotification,
      NSWorkspace.didActivateApplicationNotification,
    ]

    for name in attachNotifications {
      let token = center.addObserver(forName: name, object: nil, queue: nil) { [weak self] notification in
        self?.dispatchOnMain {
          self?.handleAppAvailable(notification)
        }
      }
      workspaceObservers.append(token)
    }

    let terminateToken = center.addObserver(
      forName: NSWorkspace.didTerminateApplicationNotification,
      object: nil,
      queue: nil
    ) { [weak self] notification in
      self?.dispatchOnMain {
        self?.handleAppDidTerminate(notification)
      }
    }
    workspaceObservers.append(terminateToken)
  }

  func removeWorkspaceObservers() {
    for observer in workspaceObservers {
      environment.notificationCenter.removeObserver(observer)
    }
    workspaceObservers.removeAll()
  }

  func dispatchOnMain(_ work: @escaping () -> Void) {
    if Thread.isMainThread {
      work()
    } else {
      DispatchQueue.main.async(execute: work)
    }
  }

  func handleAppAvailable(_ notification: Notification) {
    guard let event = environment.extractAppEvent(notification),
          event.bundleIdentifier == appBundleIdentifier,
          event.processIdentifier > 0
    else {
      return
    }
    ensureAttached(to: event.processIdentifier)
  }

  func handleAppDidTerminate(_ notification: Notification) {
    guard let event = environment.extractAppEvent(notification),
          event.bundleIdentifier == appBundleIdentifier
    else {
      return
    }

    let terminatedPID = event.processIdentifier
    if pendingRetryPID == terminatedPID {
      cancelPendingRetry()
    }
    if attachedPID == terminatedPID {
      detachObserver()
    }

    // If a replacement process is already running (e.g. launchd respawned Finder), attach to it.
    attachToRunningAppIfNeeded(excluding: terminatedPID)
  }

  func attachToRunningAppIfNeeded(excluding excludedPID: pid_t? = nil) {
    guard let pid = environment.runningAppPIDs(appBundleIdentifier).first(where: { $0 != excludedPID && $0 > 0 }) else {
      return
    }
    ensureAttached(to: pid)
  }
}

// MARK: - AXObserver Management

private extension WindowFixer {
  func ensureAttached(to pid: pid_t) {
    guard pid > 0 else { return }

    // Already attached to this exact PID; preserve trackedWindows and skip redundant re-attach.
    if observerConnection != nil, attachedPID == pid {
      cancelPendingRetry()
      return
    }

    attemptAttach(to: pid, retryIndex: 0)
  }

  func attemptAttach(to pid: pid_t, retryIndex: Int) {
    cancelPendingRetry()

    if attachedPID != pid {
      detachObserver()
    }

    attachAttemptToken &+= 1
    let currentToken = attachAttemptToken

    let result = environment.attachAXObserver(pid) { [weak self] in
      self?.handleWindowCreated()
    }

    switch result {
    case let .attached(connection):
      observerConnection = connection
      attachedPID = pid
      trackedWindows = connection.fetchWindows()
    case let .failed(error):
      guard shouldRetryAttach(after: error),
            retryIndex < environment.retryDelays.count,
            environment.isProcessRunning(pid)
      else {
        return
      }

      let delay = environment.retryDelays[retryIndex]
      pendingRetryPID = pid
      cancelPendingRetryWork = environment.scheduleRetry(delay) { [weak self] in
        guard let self, self.attachAttemptToken == currentToken else { return }
        self.cancelPendingRetryWork = nil
        self.pendingRetryPID = nil

        if self.environment.isProcessRunning(pid) {
          self.attemptAttach(to: pid, retryIndex: retryIndex + 1)
        } else {
          self.attachToRunningAppIfNeeded(excluding: pid)
        }
      }
    }
  }

  func shouldRetryAttach(after error: AXError) -> Bool {
    switch error {
    case .cannotComplete, .invalidUIElement, .failure, .notificationUnsupported:
      true
    default:
      false
    }
  }

  func cancelPendingRetry() {
    attachAttemptToken &+= 1
    cancelPendingRetryWork?()
    cancelPendingRetryWork = nil
    pendingRetryPID = nil
  }

  func detachObserver() {
    let connection = observerConnection
    observerConnection = nil
    attachedPID = nil
    trackedWindows = []
    connection?.detach()
  }
}

// MARK: - Window Tracking

private extension WindowFixer {
  func handleWindowCreated() {
    let currentWindows = fetchWindows()
    let newWindows = currentWindows.filter { !trackedWindows.contains($0) }

    guard !newWindows.isEmpty else { return }

    onWindowChanged(newWindows, currentWindows, trackedWindows)
    trackedWindows = currentWindows
  }

  func fetchWindows() -> [AXUIElement] {
    observerConnection?.fetchWindows() ?? []
  }
}

// MARK: - Helpers

private final class AXCallbackBox {
  let handler: () -> Void

  init(handler: @escaping () -> Void) {
    self.handler = handler
  }
}

private extension Notification {
  var runningApplication: NSRunningApplication? {
    userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
  }
}
