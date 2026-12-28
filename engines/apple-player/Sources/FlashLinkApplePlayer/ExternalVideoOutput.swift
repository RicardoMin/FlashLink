// SPDX-License-Identifier: GPL-3.0-only

import AVFoundation
import Foundation

extension AVSampleBufferDisplayLayer {
    var needsReset: Bool {
        if #available(iOS 17.0, macOS 14.0, *) {
            return sampleBufferRenderer.status == .failed || sampleBufferRenderer.requiresFlushToResumeDecoding
        }
        return status == .failed || requiresFlushToResumeDecoding
    }

    func clearFrames() {
        if #available(iOS 17.0, macOS 14.0, *) {
            sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        } else {
            flushAndRemoveImage()
        }
    }

    func submitFrame(_ sample: CMSampleBuffer, ifReady: Bool = false) {
        if #available(iOS 17.0, macOS 14.0, *) {
            let renderer = sampleBufferRenderer
            if !ifReady || renderer.isReadyForMoreMediaData { renderer.enqueue(sample) }
        } else if !ifReady || isReadyForMoreMediaData {
            enqueue(sample)
        }
    }
}

/// A slow external screen must not delay the primary rendering path. Share
/// the immutable decoded image, but give each renderer its own sample and
/// attachments. At most one image waits behind the one being submitted.
final class ExternalVideoOutput: @unchecked Sendable {
    private let worker = DispatchQueue(label: "com.flashlink.apple-player.external", qos: .userInitiated)
    private let lock = NSLock()
    private var pending: DecodedVideoFrame?
    private let draw: (DecodedVideoFrame) -> Void
    private let blank: () -> Void

    convenience init(layer: AVSampleBufferDisplayLayer) {
        // Both closures run only on worker.
        var format: CMVideoFormatDescription?
        self.init(draw: { frame in
            if layer.needsReset { layer.clearFrames() }
            if let sample = AVSampleBufferDisplayLayerPresenter.makeDisplaySampleBuffer(
                for: frame, displayFormat: &format
            ) {
                layer.submitFrame(sample, ifReady: true)
            }
        }, blank: {
            format = nil
            layer.clearFrames()
        })
    }

    init(draw: @escaping (DecodedVideoFrame) -> Void, blank: @escaping () -> Void) {
        self.draw = draw
        self.blank = blank
    }

    // Both entry points are serialized by the presenter's presentQueue.
    func offer(_ frame: DecodedVideoFrame) {
        lock.lock()
        let schedule = pending == nil
        pending = frame
        lock.unlock()
        if schedule {
            worker.async { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let frame = self.pending
                self.pending = nil
                self.lock.unlock()
                if let frame { self.draw(frame) }
            }
        }
    }

    func clear() {
        lock.lock()
        pending = nil
        lock.unlock()
        // Drain the active submission before clearing, including on unplug.
        worker.sync { blank() }
    }
}
