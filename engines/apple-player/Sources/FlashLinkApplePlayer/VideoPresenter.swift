// SPDX-License-Identifier: GPL-3.0-only

import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore

/// Presenter abstraction so PR 1 ships with `AVSampleBufferDisplayLayer` while keeping a clean
/// seam to benchmark a Metal renderer (`CVMetalTextureCache` + `MTKView`) against the same stream.
public protocol AppleVideoPresenting: AnyObject, Sendable {
    func enqueue(
        _ frame: DecodedVideoFrame,
        onPresented: @escaping @Sendable (_ width: Int, _ height: Int) -> Void
    ) -> Bool

    func resetForFormatChange(generation: UInt64)
    func flushAndClear()
}

/// System display-layer presenter using `AVSampleBufferDisplayLayer`.
///
/// Operations against `AVSampleBufferDisplayLayer` (`enqueue`, `flushAndRemoveImage`) are
/// thread-safe per AVFoundation and serialized on `presentQueue` so decoder callbacks never block
/// on or deadlock against the main thread.
public final class AVSampleBufferDisplayLayerPresenter: AppleVideoPresenting, @unchecked Sendable {
    public let displayLayer: AVSampleBufferDisplayLayer

    private let presentQueue = DispatchQueue(label: "com.flashlink.apple-player.display-layer", qos: .userInteractive)
    private var activeGeneration: UInt64 = 0
    private var lastPresentedSize: (width: Int, height: Int) = (0, 0)

    public init(displayLayer: AVSampleBufferDisplayLayer = AVSampleBufferDisplayLayer()) {
        self.displayLayer = displayLayer
        self.displayLayer.videoGravity = .resizeAspect
        self.displayLayer.backgroundColor = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
    }

    public func resetForFormatChange(generation: UInt64) {
        presentQueue.sync {
            if generation >= activeGeneration {
                activeGeneration = generation
                lastPresentedSize = (0, 0)
            }
            flushLayerAndRemoveImageOnQueue()
        }
    }

    public func flushAndClear() {
        presentQueue.sync {
            activeGeneration &+= 1
            lastPresentedSize = (0, 0)
            flushLayerAndRemoveImageOnQueue()
        }
    }

    public func enqueue(
        _ frame: DecodedVideoFrame,
        onPresented: @escaping @Sendable (_ width: Int, _ height: Int) -> Void
    ) -> Bool {
        var didEnqueue = false

        presentQueue.sync {
            guard frame.formatGeneration >= activeGeneration else {
                return
            }
            if frame.formatGeneration > activeGeneration {
                activeGeneration = frame.formatGeneration
                lastPresentedSize = (0, 0)
            }

            let dimensionsChanged = lastPresentedSize.width != 0 &&
                (lastPresentedSize.width != frame.width || lastPresentedSize.height != frame.height)
            lastPresentedSize = (frame.width, frame.height)

            guard let sampleBuffer = Self.makeDisplaySampleBuffer(for: frame) else {
                return
            }

            if isLayerFailedOnQueue() || dimensionsChanged {
                flushLayerAndRemoveImageOnQueue()
            }
            if !isLayerFailedOnQueue() {
                enqueueSampleBufferOnQueue(sampleBuffer)
                didEnqueue = true
            }
        }

        if didEnqueue {
            onPresented(frame.width, frame.height)
        }
        return didEnqueue
    }

    private func isLayerFailedOnQueue() -> Bool {
        if #available(iOS 17.0, macOS 14.0, *) {
            return displayLayer.sampleBufferRenderer.status == .failed
        } else {
            return displayLayer.status == .failed
        }
    }

    private func flushLayerAndRemoveImageOnQueue() {
        if #available(iOS 17.0, macOS 14.0, *) {
            displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        } else {
            displayLayer.flushAndRemoveImage()
        }
    }

    private func enqueueSampleBufferOnQueue(_ sampleBuffer: CMSampleBuffer) {
        if #available(iOS 17.0, macOS 14.0, *) {
            displayLayer.sampleBufferRenderer.enqueue(sampleBuffer)
        } else {
            displayLayer.enqueue(sampleBuffer)
        }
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

    private static func makeDisplaySampleBuffer(for frame: DecodedVideoFrame) -> CMSampleBuffer? {
        var formatDesc: CMVideoFormatDescription?
        let fmtStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: frame.pixelBuffer,
            formatDescriptionOut: &formatDesc
        )
        guard fmtStatus == noErr, let formatDescription = formatDesc else {
            return nil
        }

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
