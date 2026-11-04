//
//  AXUIElement+.swift
//  FinderSnap
//
//  Created by Eden on 2024/5/6.
//

import Cocoa

// MARK: - Attribute Access

extension NSAccessibility.Attribute {
  static let enhancedUserInterface = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
}

extension AXUIElement {
  func getAttribute<T>(_ attribute: NSAccessibility.Attribute) -> T? {
    var value: CFTypeRef?
    let result = AXUIElementCopyAttributeValue(self, attribute.rawValue as CFString, &value)
    guard result == .success else { return nil }
    return value as? T
  }

  @discardableResult
  func setAttribute(_ attribute: NSAccessibility.Attribute, value: CFTypeRef) -> Bool {
    let result = AXUIElementSetAttributeValue(self, attribute.rawValue as CFString, value)
    return result == .success
  }
}

// MARK: - Common Attributes

extension AXUIElement {
  var axTitle: String? {
    getAttribute(.title)
  }

  var axRole: String? {
    getAttribute(.role)
  }

  var axSubrole: String? {
    getAttribute(.subrole)
  }

  var axWindows: [AXUIElement]? {
    getAttribute(.windows)
  }
}

// MARK: - Enhanced User Interface

private let enhancedUserInterfaceLock = NSLock()
private var enhancedUserInterfaceSessions: [pid_t: (application: AXUIElement, count: Int, restore: Bool)] = [:]

extension AXUIElement {
  func suspendEnhancedUserInterface() -> (() -> Void)? {
    var pid = pid_t(0)
    guard AXUIElementGetPid(self, &pid) == .success else { return nil }

    enhancedUserInterfaceLock.lock()
    if var session = enhancedUserInterfaceSessions[pid] {
      session.count += 1
      enhancedUserInterfaceSessions[pid] = session
    } else {
      let application = AXUIElementCreateApplication(pid)
      let wasEnabled: Bool? = application.getAttribute(.enhancedUserInterface)
      enhancedUserInterfaceSessions[pid] = (application, 1, wasEnabled == true)
      if wasEnabled == true {
        application.setAttribute(.enhancedUserInterface, value: kCFBooleanFalse)
      }
    }
    enhancedUserInterfaceLock.unlock()

    return {
      enhancedUserInterfaceLock.lock()
      guard var session = enhancedUserInterfaceSessions[pid] else {
        enhancedUserInterfaceLock.unlock()
        return
      }

      session.count -= 1
      if session.count == 0 {
        if session.restore {
          session.application.setAttribute(.enhancedUserInterface, value: kCFBooleanTrue)
        }
        enhancedUserInterfaceSessions.removeValue(forKey: pid)
      } else {
        enhancedUserInterfaceSessions[pid] = session
      }
      enhancedUserInterfaceLock.unlock()
    }
  }
}

// MARK: - Window Operations

extension AXUIElement {
  func setSize(_ size: CGSize) {
    var mutableSize = size
    guard let value = AXValueCreate(.cgSize, &mutableSize) else { return }
    setAttribute(.size, value: value)
  }

  func setPosition(_ position: CGPoint) {
    var mutablePosition = position
    guard let value = AXValueCreate(.cgPoint, &mutablePosition) else { return }
    setAttribute(.position, value: value)
  }

  func setSizeAndPosition(
    _ size: CGSize,
    positionForActualSize: @escaping (CGSize) -> CGPoint,
    completion: (() -> Void)? = nil
  ) {
    if let currentSize = getSize(), let currentPosition = getPosition(),
       sizeMatches(currentSize, size),
       positionMatches(currentPosition, positionForActualSize(currentSize)) {
      completion?()
      return
    }

    let restore = suspendEnhancedUserInterface()
    setSizeAndPosition(size, positionForActualSize: positionForActualSize, remainingAttempts: 5) {
      restore?()
      completion?()
    }
  }

  private func setSizeAndPosition(
    _ size: CGSize,
    positionForActualSize: @escaping (CGSize) -> CGPoint,
    remainingAttempts: Int,
    completion: @escaping () -> Void
  ) {
    setSize(size)
    DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.1) {
      let actualSize = self.getSize() ?? size
      let position = positionForActualSize(actualSize)
      self.setPosition(position)

      DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.1) {
        if let currentSize = self.getSize(), let currentPosition = self.getPosition(),
           self.sizeMatches(currentSize, size),
           self.positionMatches(currentPosition, position) {
          completion()
          return
        }

        guard remainingAttempts > 1 else {
          completion()
          return
        }
        self.setSizeAndPosition(
          size,
          positionForActualSize: positionForActualSize,
          remainingAttempts: remainingAttempts - 1,
          completion: completion
        )
      }
    }
  }

  private func sizeMatches(_ size: CGSize, _ target: CGSize) -> Bool {
    abs(size.width - target.width) <= 1 && abs(size.height - target.height) <= 1
  }

  private func positionMatches(_ position: CGPoint, _ target: CGPoint) -> Bool {
    abs(position.x - target.x) <= 1 && abs(position.y - target.y) <= 1
  }

  func getSize() -> CGSize? {
    guard let value: AXValue = getAttribute(.size) else { return nil }
    var size = CGSize.zero
    guard AXValueGetValue(value, .cgSize, &size) else { return nil }
    return size
  }

  func getPosition() -> CGPoint? {
    guard let value: AXValue = getAttribute(.position) else { return nil }
    var position = CGPoint.zero
    guard AXValueGetValue(value, .cgPoint, &position) else { return nil }
    return position
  }
}
