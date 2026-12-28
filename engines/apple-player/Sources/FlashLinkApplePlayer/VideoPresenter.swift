// SPDX-License-Identifier: GPL-3.0-only

import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Presenter abstraction so PR 1 ships with `AVSampleBufferDisplayLayer` while keeping a clean
/// seam to benchmark a Metal renderer (`CVMetalTextureCache` + `MTKView`) against the same stream.
public protocol AppleVideoPresenting: AnyObject, Sendable {
    /// Associates the presenter with a new streaming session token and resets format tracking.
    func beginSession(token: UInt64)

    /// Enqueues a decoded frame for display.
    /// - `onEnqueued`: fires when the frame is accepted into the display layer queue.
    /// - `onPresented`: fires only when the frame is confirmed committed onto a mounted, visible
    ///   display layer without having been cleared in the meantime.
    func enqueue(
        _ frame: DecodedVideoFrame,
        onEnqueued: @escaping @Sendable (_ width: Int, _ height: Int) -> Void,
        onPresented: @escaping @Sendable (_ width: Int, _ height: Int) -> Void
    ) -> Bool

    /// Updates the minimum accepted format generation for the given session and clears stale imagery.
    func resetForFormatChange(sessionToken: UInt64, generation: UInt64)

    /// Clears displayed imagery without modifying decoder-owned format generation numbering.
    /// Pass `sessionToken == nil` to clear unconditionally and invalidate the active session slot.
    func flushAndClear(sessionToken: UInt64?)

    /// Suspends frame presentation while app is in background and removes stale on-screen imagery.
    func suspendForBackground(sessionToken: UInt64)

    /// Re-enables frame presentation when returning to foreground.
    func resumeFromBackground(sessionToken: UInt64)
}

public extension AppleVideoPresenting {
    func suspendForBackground(sessionToken: UInt64) {
        flushAndClear(sessionToken: sessionToken)
    }
    func resumeFromBackground(sessionToken: UInt64) {}
}

/// System display-layer presenter using `AVSampleBufferDisplayLayer`.
///
/// Format generation numbering is solely owned by the decoder (`VideoToolboxDecoder`); this
/// presenter isolates cross-session stale frames via `sessionToken` and never increments
/// `activeGeneration` on `flushAndClear`, avoiding generation drift after repeated early failures.
public final class AVSampleBufferDisplayLayerPresenter: AppleVideoPresenting, @unchecked Sendable {
    public let displayLayer: AVSampleBufferDisplayLayer

    private let presentQueue = DispatchQueue(label: "com.flashlink.apple-player.display-layer", qos: .userInteractive)
    private var activeSessionToken: UInt64 = 0
    private var activeGeneration: UInt64 = 0
    private var clearEpoch: UInt64 = 0
    private var isBackgroundSuspended = false
    private var lastPresentedSize: (width: Int, height: Int) = (0, 0)

    private let canPresent: @MainActor @Sendable (AVSampleBufferDisplayLayer) -> Bool

    // AVFoundation receives images immediately. Coalesce *before* crossing
    // to the main queue so a busy window cannot build up one UI task per
    // decoded frame. No pixel buffers are retained by these confirmations.
    private struct Submission: Sendable {
        let sequence: UInt64
        let epoch: UInt64
        let width: Int
        let height: Int
        let confirm: @Sendable (Int, Int) -> Void
    }

    // All mutable fields below belong to presentQueue.
    private var sequence: UInt64 = 0
    private var paced = false
    private var scheduled = false
    private var pending: Submission?
    private var displayFormat: CMVideoFormatDescription?
    private var latestPTS = CMTime.invalid
    private var external: ExternalVideoOutput?

    /// Only the current, foreground stream can opt into a second surface.
    /// Never mirror UI, send input to a second session or change primary metrics.
    @MainActor @discardableResult
    public func setExternalDisplay(_ layer: AVSampleBufferDisplayLayer?) -> Bool {
        guard layer !== displayLayer else { return false }
        return setExternalOutput(layer.map { ExternalVideoOutput(layer: $0) })
    }

    @discardableResult
    func setExternalOutput(_ output: ExternalVideoOutput?) -> Bool {
        presentQueue.sync {
            external?.clear()
            external = nil
            guard let output else { return true }
            guard activeSessionToken != 0, !isBackgroundSuspended else { return false }
            external = output
            return true
        }
    }

    @MainActor func setDisplayLinkActive(_ enabled: Bool) {
        presentQueue.sync { paced = enabled }
        if !enabled { displayTick() }
    }

    @MainActor func displayTick() {
        confirmLatest(fromMainQueue: false)
    }

    @MainActor private func confirmLatest(fromMainQueue: Bool) {
        let next = presentQueue.sync { () -> Submission? in
            if fromMainQueue {
                scheduled = false
                if paced { return nil }
            }
            defer { pending = nil }
            return pending
        }
        guard let next, isDisplayLayerMountedAndVisibleOnMain(),
              isSnapshotValid(next) else { return }
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.isDisplayLayerMountedAndVisibleOnMain(),
                  self.isSnapshotValid(next) else { return }
            next.confirm(next.width, next.height)
        }
        displayLayer.setNeedsDisplay()
        CATransaction.commit()
    }

    public convenience init(displayLayer: AVSampleBufferDisplayLayer = AVSampleBufferDisplayLayer()) {
        self.init(displayLayer: displayLayer, canPresent: { Self.hasVisibleOutput($0) })
    }

    init(displayLayer: AVSampleBufferDisplayLayer,
         canPresent: @escaping @MainActor @Sendable (AVSampleBufferDisplayLayer) -> Bool) {
        self.canPresent = canPresent
        self.displayLayer = displayLayer
        self.displayLayer.videoGravity = .resizeAspect
        self.displayLayer.backgroundColor = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
    }

    public func beginSession(token: UInt64) {
        presentQueue.sync {
            external?.clear()
            external = nil
            activeSessionToken = token
            activeGeneration = 0
            clearEpoch &+= 1
            isBackgroundSuspended = false
            lastPresentedSize = (0, 0)
            flushLayerAndRemoveImageOnQueue()
        }
    }

    public func suspendForBackground(sessionToken: UInt64) {
        presentQueue.sync {
            guard sessionToken == activeSessionToken else { return }
            external?.clear()
            external = nil
            isBackgroundSuspended = true
            clearEpoch &+= 1
            lastPresentedSize = (0, 0)
            flushLayerAndRemoveImageOnQueue()
        }
    }

    public func resumeFromBackground(sessionToken: UInt64) {
        presentQueue.sync {
            guard sessionToken == activeSessionToken else { return }
            isBackgroundSuspended = false
            clearEpoch &+= 1
            lastPresentedSize = (0, 0)
        }
    }

    public func resetForFormatChange(sessionToken: UInt64, generation: UInt64) {
        presentQueue.sync {
            guard sessionToken == activeSessionToken else { return }
            if generation >= activeGeneration {
                activeGeneration = generation
                clearEpoch &+= 1
                lastPresentedSize = (0, 0)
                flushLayerAndRemoveImageOnQueue()
            }
        }
    }

    public func flushAndClear(sessionToken: UInt64? = nil) {
        presentQueue.sync {
            if let sessionToken, sessionToken != activeSessionToken {
                return
            }
            external?.clear()
            external = nil
            if sessionToken == nil {
                activeSessionToken = 0
                activeGeneration = 0
            }
            isBackgroundSuspended = false
            // Increment clearEpoch to cancel any pending presentation confirmation,
            // while NEVER altering decoder-owned activeGeneration.
            clearEpoch &+= 1
            lastPresentedSize = (0, 0)
            flushLayerAndRemoveImageOnQueue()
        }
    }

    public func enqueue(
        _ frame: DecodedVideoFrame,
        onEnqueued: @escaping @Sendable (_ width: Int, _ height: Int) -> Void,
        onPresented: @escaping @Sendable (_ width: Int, _ height: Int) -> Void
    ) -> Bool {
        var submission: Submission?

        presentQueue.sync {
            guard activeSessionToken != 0, !isBackgroundSuspended,
                  frame.sessionToken == activeSessionToken,
                  frame.formatGeneration >= activeGeneration else {
                return
            }
            // A late VT callback from the same generation must not clear
            // a newer image, even if the old image has different dimensions.
            let pts = frame.presentationTimeStamp
            if frame.formatGeneration == activeGeneration, latestPTS.isNumeric,
               pts.isNumeric, pts < latestPTS { return }
            let dimensionsChanged = lastPresentedSize.width != 0 &&
                (lastPresentedSize.width != frame.width || lastPresentedSize.height != frame.height)
            if frame.formatGeneration > activeGeneration || isLayerFailedOnQueue() || dimensionsChanged {
                activeGeneration = frame.formatGeneration
                clearEpoch &+= 1
                flushLayerAndRemoveImageOnQueue()
            }
            guard let sampleBuffer = Self.makeDisplaySampleBuffer(for: frame, displayFormat: &displayFormat),
                  !isLayerFailedOnQueue() else { return }
            if pts.isNumeric { latestPTS = pts }
            lastPresentedSize = (frame.width, frame.height)
            displayLayer.submitFrame(sampleBuffer)
            external?.offer(frame)
            sequence &+= 1
            submission = Submission(sequence: sequence, epoch: clearEpoch, width: frame.width,
                                    height: frame.height, confirm: onPresented)
        }

        guard let next = submission else { return false }
        // Client callbacks may re-enter the presenter. Publish only after
        // enqueue notification and never overwrite a newer submission.
        onEnqueued(next.width, next.height)
        let schedule = presentQueue.sync { () -> Bool in
            guard sequence == next.sequence, clearEpoch == next.epoch else { return false }
            pending = next
            guard !paced, !scheduled else { return false }
            scheduled = true
            return true
        }
        if schedule {
            DispatchQueue.main.async { [weak self] in self?.confirmLatest(fromMainQueue: true) }
        }
        return true
    }

    private func isSnapshotValid(_ submission: Submission) -> Bool {
        presentQueue.sync { clearEpoch == submission.epoch && !isLayerFailedOnQueue() }
    }

    @MainActor private func isDisplayLayerMountedAndVisibleOnMain() -> Bool {
        guard displayLayer.superlayer != nil,
              !displayLayer.isHidden, displayLayer.opacity > 0,
              displayLayer.bounds.width > 0,
              displayLayer.bounds.height > 0 else {
            return false
        }
        return canPresent(displayLayer)
    }

    // A standalone CALayer tree can complete transactions even without a window.
    @MainActor private static func hasVisibleOutput(_ layer: AVSampleBufferDisplayLayer) -> Bool {
        if #available(iOS 17.4, macOS 14.4, *), !layer.isReadyForDisplay { return false }
        var ancestor = layer.superlayer
        while let current = ancestor {
            guard !current.isHidden, current.opacity > 0 else { return false }
            #if canImport(UIKit)
            if let view = current.delegate as? UIView, let window = view.window {
                guard !window.isHidden, window.alpha > 0,
                      window.windowScene?.activationState == .foregroundActive else { return false }
                var parent: UIView? = view
                while let node = parent {
                    if node.isHidden || node.alpha == 0 { return false }
                    parent = node.superview
                }
                return view.convert(view.bounds, to: window).intersects(window.bounds)
            }
            #elseif canImport(AppKit)
            if let view = current.delegate as? NSView, let window = view.window {
                return window.isVisible && !window.isMiniaturized && !view.isHiddenOrHasHiddenAncestor &&
                    !view.visibleRect.isEmpty
            }
            #endif
            ancestor = current.superlayer
        }
        return false
    }

    private func isLayerFailedOnQueue() -> Bool { displayLayer.needsReset }

    private func flushLayerAndRemoveImageOnQueue() {
        pending = nil
        latestPTS = .invalid
        displayFormat = nil
        displayLayer.clearFrames()
        external?.clear()
    }

    /// Computes the actual aspect-fit video rectangle inside a container view (deducting letterbox
    /// or pillarbox bars) so PR 2 input coordinate mapping aligns cleanly with `.resizeAspect`.
    public static func aspectFitVideoRect(
        videoWidth: Int,
        videoHeight: Int,
        containerSize: CGSize
    ) -> CGRect {
        guard videoWidth > 0, videoHeight > 0, containerSize.width > 0, containerSize.height > 0 else {
            return .zero
        }
        let videoAspect = CGFloat(videoWidth) / CGFloat(videoHeight)
        let containerAspect = containerSize.width / containerSize.height

        if containerAspect > videoAspect {
            let height = containerSize.height
            let width = height * videoAspect
            return CGRect(x: (containerSize.width - width) * 0.5, y: 0, width: width, height: height)
        } else {
            let width = containerSize.width
            let height = width / videoAspect
            return CGRect(x: 0, y: (containerSize.height - height) * 0.5, width: width, height: height)
        }
    }

    static func makeDisplaySampleBuffer(
        for frame: DecodedVideoFrame, displayFormat: inout CMVideoFormatDescription?
    ) -> CMSampleBuffer? {
        if displayFormat.map({ CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: frame.pixelBuffer) }) != true {
            var description: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: frame.pixelBuffer, formatDescriptionOut: &description
            ) == noErr else { return nil }
            displayFormat = description
        }
        guard let formatDescription = displayFormat else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: frame.presentationTimeStamp,
            decodeTimeStamp: .invalid
        )

        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: frame.pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let readyBuffer = sampleBuffer else {
            return nil
        }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(readyBuffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        return readyBuffer
    }
}
