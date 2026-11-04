//
//  WindowAnimator.swift
//  FinderSnap
//
//  Created by Eden on 2024/5/6.
//

import Cocoa

// MARK: - WindowAnimator

/// Animates window frame changes using a dispatch timer.
final class WindowAnimator {
  // MARK: - Properties

  private let window: AXUIElement
  private let startFrame: CGRect
  private let targetFrame: CGRect
  private let duration: TimeInterval
  private let finalPosition: (CGSize) -> CGPoint

  private let animationQueue = DispatchQueue(label: "com.lzhlovesjyq.FinderSnap.WindowAnimator")
  private var timer: DispatchSourceTimer?
  private var startTime: CFTimeInterval = 0
  private var restoreEnhancedUserInterface: (() -> Void)?
  private var retainedSelf: Unmanaged<WindowAnimator>?

  // MARK: - Initialization

  init(
    window: AXUIElement,
    from startFrame: CGRect,
    to targetFrame: CGRect,
    duration: TimeInterval = 0.25,
    finalPosition: @escaping (CGSize) -> CGPoint
  ) {
    self.window = window
    self.startFrame = startFrame
    self.targetFrame = targetFrame
    self.duration = duration
    self.finalPosition = finalPosition
  }

  // MARK: - Public Methods

  func start() {
    guard timer == nil else { return }
    guard startFrame != targetFrame else {
      applyFinalFrame()
      return
    }

    restoreEnhancedUserInterface = window.suspendEnhancedUserInterface()
    startTime = CACurrentMediaTime()
    retainedSelf = Unmanaged.passRetained(self)

    let timer = DispatchSource.makeTimerSource(queue: animationQueue)
    timer.schedule(deadline: .now(), repeating: 1.0 / 60.0)
    timer.setEventHandler { [weak self] in
      self?.handleTimer()
    }
    self.timer = timer
    timer.resume()
  }
}

// MARK: - Animation Logic

private extension WindowAnimator {
  func handleTimer() {
    let elapsed = CACurrentMediaTime() - startTime
    let progress = min(elapsed / duration, 1.0)
    let easedProgress = easeOutCubic(progress)
    let interpolatedFrame = interpolateFrame(progress: easedProgress)

    window.setSize(interpolatedFrame.size)
    window.setPosition(interpolatedFrame.origin)

    if progress >= 1.0 {
      stop()
    }
  }

  func stop() {
    guard let timer else { return }

    timer.cancel()
    self.timer = nil
    applyFinalFrame()
  }

  func applyFinalFrame() {
    window.setSizeAndPosition(targetFrame.size, positionForActualSize: finalPosition) { [weak self] in
      self?.restoreEnhancedUserInterface?()
      self?.restoreEnhancedUserInterface = nil
      self?.retainedSelf?.release()
      self?.retainedSelf = nil
    }
  }
}

// MARK: - Interpolation

private extension WindowAnimator {
  func interpolateFrame(progress: Double) -> CGRect {
    let x = startFrame.origin.x + (targetFrame.origin.x - startFrame.origin.x) * progress
    let y = startFrame.origin.y + (targetFrame.origin.y - startFrame.origin.y) * progress
    let width = startFrame.width + (targetFrame.width - startFrame.width) * progress
    let height = startFrame.height + (targetFrame.height - startFrame.height) * progress

    return CGRect(x: x, y: y, width: width, height: height)
  }

  /// Ease-out cubic easing function for smooth deceleration
  func easeOutCubic(_ t: Double) -> Double {
    let t1 = t - 1
    return t1 * t1 * t1 + 1
  }
}
