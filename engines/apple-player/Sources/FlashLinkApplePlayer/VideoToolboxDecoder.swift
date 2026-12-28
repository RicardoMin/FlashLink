// SPDX-License-Identifier: GPL-3.0-only

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// RtpVideoQueue divides the 32-bit, 90 kHz timestamp by 90 *before*
/// handing it to Swift. A stream can cross that boundary every 13h15m.
/// Hosts without PTS use a separate 32-bit millisecond uptime counter.
struct VideoPresentationClock {
    private static let rtpPeriod = Int64(UInt32.max) / 90 + 1
    private var previous: UInt32?
    private var elapsed: Int64 = 0

    mutating func next(_ milliseconds: UInt32) -> CMTime {
        defer { previous = milliseconds }
        if let previous {
            var step = Int64(milliseconds &- previous)
            if milliseconds < previous, previous < Self.rtpPeriod {
                step = Self.rtpPeriod - Int64(previous) + Int64(milliseconds)
            }
            // A host clock reset, duplicate or synthetic PTS at RTP zero
            // must not move the live decoder timeline forward by days.
            // Re-anchor at this sample, then resume using source intervals.
            elapsed += (1...60_000).contains(step) ? step : 1
        }
        return CMTime(value: elapsed, timescale: 1_000)
    }
}

/// Decoded video frame produced by VideoToolbox and handed off to a presenter.
public struct DecodedVideoFrame: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer
    public let presentationTimeStamp: CMTime
    public let width: Int
    public let height: Int
    public let sessionToken: UInt64
    public let formatGeneration: UInt64
    public let isKeyFrame: Bool
    /// `nil` when hardware acceleration status is unavailable (e.g. iOS 16 or query failure).
    public let hardwareAccelerated: Bool?
    /// Submission to asynchronous VT output. Includes time queued at the decoder.
    public let decodeNanoseconds: UInt64?
    var frameTiming: AppleFrameTiming?

    public init(
        pixelBuffer: CVPixelBuffer,
        presentationTimeStamp: CMTime,
        width: Int,
        height: Int,
        sessionToken: UInt64 = 1,
        formatGeneration: UInt64,
        isKeyFrame: Bool,
        hardwareAccelerated: Bool?,
        decodeNanoseconds: UInt64? = nil
    ) {
        self.pixelBuffer = pixelBuffer
        self.presentationTimeStamp = presentationTimeStamp
        self.width = width
        self.height = height
        self.sessionToken = sessionToken
        self.formatGeneration = formatGeneration
        self.isKeyFrame = isKeyFrame
        self.hardwareAccelerated = hardwareAccelerated
        self.decodeNanoseconds = decodeNanoseconds
    }
}

public struct VideoDecoderCallbacks: Sendable {
    public var onFrameDecoded: @Sendable (_ frame: DecodedVideoFrame) -> Void
    public var onFormatChanged: @Sendable (_ sessionToken: UInt64, _ generation: UInt64, _ width: Int, _ height: Int) -> Void
    public var onDecodeFailure: @Sendable (_ isFirstFrame: Bool, _ osStatus: OSStatus, _ message: String) -> Void
    public var onFrameDropped: @Sendable () -> Void

    public init(
        onFrameDecoded: @escaping @Sendable (DecodedVideoFrame) -> Void,
        onFormatChanged: @escaping @Sendable (UInt64, UInt64, Int, Int) -> Void,
        onDecodeFailure: @escaping @Sendable (Bool, OSStatus, String) -> Void,
        onFrameDropped: @escaping @Sendable () -> Void
    ) {
        self.onFrameDecoded = onFrameDecoded
        self.onFormatChanged = onFormatChanged
        self.onDecodeFailure = onDecodeFailure
        self.onFrameDropped = onFrameDropped
    }
}

public protocol AppleVideoDecoding: AnyObject, Sendable {
    func configure(
        sessionToken: UInt64,
        codec: AppleVideoCodec,
        initialWidth: Int,
        initialHeight: Int,
        callbacks: VideoDecoderCallbacks
    ) -> Bool
    func submit(_ unit: EncodedVideoUnit) -> DecodeSubmissionResult
    func suspendForBackground()
    func resumeFromBackground()
    var hasActiveSession: Bool { get }
    func shutdown()
}

public extension AppleVideoDecoding {
    func suspendForBackground() {}
    func resumeFromBackground() {}
    var hasActiveSession: Bool { false }
}

/// Real-time VideoToolbox decoder for H.264 and HEVC Main.
///
/// Key invariants:
/// - Explicit buffer ownership: incoming Annex B bytes are converted and copied into an owned
///   CMBlockBuffer before invoking asynchronous VTDecompressionSessionDecodeFrame.
/// - Single authority for `formatGeneration`: each configured session starts its format generation
///   at 0 and increments to 1, 2, ... on parameter-set / resolution changes, paired with `sessionToken`
///   to isolate frames across sessions.
/// - Clean shutdown: `shutdown()` synchronously invalidates the session on the decode queue and
///   suppresses all subsequent callbacks.
public final class VideoToolboxDecoder: AppleVideoDecoding, @unchecked Sendable {
    /// A simulator may report the Mac's capabilities. Only advertise
    /// hardware HEVC to a host when running on the client itself.
    public static let supportsHardwareHEVC: Bool = {
        #if targetEnvironment(simulator)
        return false
        #else
        return VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
        #endif
    }()

    private struct ParameterSetSignature: Equatable {
        let vps: [Data]
        let sps: [Data]
        let pps: [Data]
    }

    private final class DecodeFrameContext {
        let submittedAt = DispatchTime.now().uptimeNanoseconds
        let arrival: AppleFrameArrival?
        let sessionToken: UInt64
        let generation: UInt64
        let isKeyFrame: Bool
        let presentationTimeStamp: CMTime
        let hardwareAccelerated: Bool?

        init(
            arrival: AppleFrameArrival?,
            sessionToken: UInt64,
            generation: UInt64,
            isKeyFrame: Bool,
            presentationTimeStamp: CMTime,
            hardwareAccelerated: Bool?
        ) {
            self.arrival = arrival
            self.sessionToken = sessionToken
            self.generation = generation
            self.isKeyFrame = isKeyFrame
            self.presentationTimeStamp = presentationTimeStamp
            self.hardwareAccelerated = hardwareAccelerated
        }
    }

    private let decodeQueue = DispatchQueue(label: "com.flashlink.apple-player.vt-decode", qos: .userInteractive)
    private let stateLock = NSLock()

    // Protected by stateLock for cross-thread access from VT output callback and shutdown.
    private var isShutdown = false
    private var isSuspendedInBackground = false
    private var activeSessionToken: UInt64 = 0
    private var activeGeneration: UInt64 = 0
    private var hasDecodedAnyFrame = false
    private var consecutiveDecodeErrors = 0
    private var callbacks: VideoDecoderCallbacks?

    // Accessed strictly on decodeQueue.
    private var codec: AppleVideoCodec = .h264
    private var formatDescription: CMVideoFormatDescription?
    private var decompressionSession: VTDecompressionSession?
    private var parameterSignature: ParameterSetSignature?
    private var currentDimensions = CMVideoDimensions(width: 0, height: 0)
    private var usingHardwareDecoder: Bool?
    private var presentationClock = VideoPresentationClock()

    private let maxFirstFrameErrors = 3
    private let maxRuntimeConsecutiveErrors = 10

    public init() {}

    deinit {
        shutdown()
    }

    public func configure(
        sessionToken: UInt64,
        codec: AppleVideoCodec,
        initialWidth: Int,
        initialHeight: Int,
        callbacks: VideoDecoderCallbacks
    ) -> Bool {
        decodeQueue.sync {
            invalidateSessionLockedOnQueue()
            self.codec = codec
            self.currentDimensions = CMVideoDimensions(width: Int32(initialWidth), height: Int32(initialHeight))
            self.presentationClock = VideoPresentationClock()
            self.parameterSignature = nil
            self.usingHardwareDecoder = nil

            stateLock.lock()
            self.isShutdown = false
            self.isSuspendedInBackground = false
            self.activeSessionToken = sessionToken
            self.activeGeneration = 0
            self.hasDecodedAnyFrame = false
            self.consecutiveDecodeErrors = 0
            self.callbacks = callbacks
            stateLock.unlock()
        }
        return true
    }

    public var hasActiveSession: Bool {
        decodeQueue.sync { decompressionSession != nil }
    }

    public func suspendForBackground() {
        stateLock.lock()
        guard !isShutdown else {
            stateLock.unlock()
            return
        }
        isSuspendedInBackground = true
        // Advance generation so any in-flight async VT output callback from before backgrounding is dropped.
        activeGeneration &+= 1
        stateLock.unlock()

        decodeQueue.sync {
            invalidateSessionLockedOnQueue()
            parameterSignature = nil
        }
    }

    public func resumeFromBackground() {
        decodeQueue.sync {
            invalidateSessionLockedOnQueue()
            parameterSignature = nil
            stateLock.lock()
            if !isShutdown {
                isSuspendedInBackground = false
                consecutiveDecodeErrors = 0
            }
            stateLock.unlock()
        }
    }

    public func submit(_ unit: EncodedVideoUnit) -> DecodeSubmissionResult {
        decodeQueue.sync {
            stateLock.lock()
            let stoppedOrSuspended = isShutdown || isSuspendedInBackground
            stateLock.unlock()
            if stoppedOrSuspended {
                return .ok
            }

            let parsed = AnnexBParser.parse(annexB: unit.annexBData, codec: codec, forDecoder: true)

            if parsed.hasParameterSets {
                let signature = ParameterSetSignature(vps: parsed.vps, sps: parsed.sps, pps: parsed.pps)
                let repair = unit.rebuildDecoder && unit.isKeyFrame && parsed.containsKeyFrameSlice
                if signature != parameterSignature || decompressionSession == nil || repair {
                    let rebuildStatus = rebuildSessionOnQueue(from: parsed, signature: signature)
                    if rebuildStatus != noErr {
                        reportDecodeFailure(
                            osStatus: rebuildStatus,
                            message: "VideoToolbox 解码会话初始化失败（OSStatus \(rebuildStatus)）。"
                        )
                        return .needIDR
                    }
                }
            }

            guard let session = decompressionSession, let formatDescription else {
                // Waiting for initial SPS/PPS keyframe; request an IDR without treating as local decode failure.
                return .needIDR
            }

            guard !parsed.sliceNALUs.isEmpty else {
                // Parameter-set-only packet; wait for picture data.
                return .ok
            }

            let pts = presentationClock.next(unit.presentationTimeMs)
            guard let sampleBuffer = createOwnedSampleBuffer(
                slices: parsed.sliceNALUs,
                formatDescription: formatDescription,
                pts: pts,
                isKeyFrame: unit.isKeyFrame || parsed.containsKeyFrameSlice
            ) else {
                reportDecodeFailure(
                    osStatus: kCMSampleBufferError_AllocationFailed,
                    message: "无法创建 VideoToolbox CMSampleBuffer。"
                )
                return .needIDR
            }

            stateLock.lock()
            let sessionToken = activeSessionToken
            let generation = activeGeneration
            stateLock.unlock()

            let frameContext = DecodeFrameContext(
                arrival: unit.arrival,
                sessionToken: sessionToken,
                generation: generation,
                isKeyFrame: unit.isKeyFrame || parsed.containsKeyFrameSlice,
                presentationTimeStamp: pts,
                hardwareAccelerated: usingHardwareDecoder
            )
            let rawFrameContext = Unmanaged.passRetained(frameContext).toOpaque()

            // The host streams progressive frames without B-frame reordering.
            // Do not permit VT to hold output for multi-frame processing.
            let flags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression]
            var infoFlags = VTDecodeInfoFlags()
            let status = VTDecompressionSessionDecodeFrame(
                session,
                sampleBuffer: sampleBuffer,
                flags: flags,
                frameRefcon: rawFrameContext,
                infoFlagsOut: &infoFlags
            )

            if status != noErr {
                // Callback will NOT fire when VTDecompressionSessionDecodeFrame returns an error.
                Unmanaged<DecodeFrameContext>.fromOpaque(rawFrameContext).release()

                if status == kVTInvalidSessionErr || status == kVTVideoDecoderMalfunctionErr {
                    stateLock.lock()
                    activeGeneration &+= 1
                    stateLock.unlock()
                    invalidateSessionLockedOnQueue()
                    parameterSignature = nil
                    // One transient reset can recover at the next IDR. Count
                    // persistent hardware faults across session rebuilds too.
                }

                let shouldFailHard = recordDecodeErrorAndCheckFatal()
                if shouldFailHard {
                    reportDecodeFailure(
                        osStatus: status,
                        message: "VideoToolbox 提交解码帧失败（OSStatus \(status)）。"
                    )
                }
                return .needIDR
            }

            return .ok
        }
    }

    public func shutdown() {
        stateLock.lock()
        isShutdown = true
        isSuspendedInBackground = false
        activeGeneration &+= 1
        callbacks = nil
        stateLock.unlock()

        decodeQueue.sync {
            invalidateSessionLockedOnQueue()
            parameterSignature = nil
            presentationClock = VideoPresentationClock()
        }
    }

    // MARK: - Private helpers (decodeQueue)

    private func rebuildSessionOnQueue(
        from parsed: ParsedAccessUnit,
        signature: ParameterSetSignature
    ) -> OSStatus {
        guard let newFormat = createFormatDescription(from: parsed) else {
            return kCMFormatDescriptionError_InvalidParameter
        }

        let newDimensions = CMVideoFormatDescriptionGetDimensions(newFormat)

        // Increment generation BEFORE invalidating the old session so any in-flight callback
        // belonging to the old dimensions/format is discarded immediately.
        stateLock.lock()
        activeGeneration &+= 1
        let sessionToken = activeSessionToken
        let nextGeneration = activeGeneration
        let cb = callbacks
        stateLock.unlock()

        if decompressionSession != nil {
            invalidateSessionLockedOnQueue()
        }

        var decoderSpec: [CFString: Any] = [:]
        if #available(iOS 17.0, macOS 10.9, *) {
            if codec == .hevc && Self.supportsHardwareHEVC {
                // Reapply on every resize and foreground rebuild. Silently
                // switching to software at 120 fps can swamp the device.
                decoderSpec[kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder] = kCFBooleanTrue
            } else {
                decoderSpec[kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder] = kCFBooleanTrue
            }
        }

        let destinationAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: NSNumber(value: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: kCFBooleanTrue!,
        ]

        var callbackRecord = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: Self.vtOutputCallback,
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
        )

        var newSession: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: newFormat,
            decoderSpecification: decoderSpec.isEmpty ? nil : (decoderSpec as CFDictionary),
            imageBufferAttributes: destinationAttributes as CFDictionary,
            outputCallback: &callbackRecord,
            decompressionSessionOut: &newSession
        )

        guard status == noErr, let createdSession = newSession else {
            return status == noErr ? kVTVideoDecoderNotAvailableNowErr : status
        }

        VTSessionSetProperty(createdSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)

        // kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder is available on
        // iOS 17.0+ and macOS 10.9+. On iOS 16 or if the query fails, report unknown (`nil`).
        if #available(iOS 17.0, macOS 10.9, *) {
            var hwProp: Unmanaged<CFBoolean>?
            let hwStatus = withUnsafeMutablePointer(to: &hwProp) { ptr in
                VTSessionCopyProperty(
                    createdSession,
                    key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                    allocator: kCFAllocatorDefault,
                    valueOut: UnsafeMutableRawPointer(ptr)
                )
            }
            if hwStatus == noErr, let cfBool = hwProp?.takeRetainedValue() {
                usingHardwareDecoder = CFBooleanGetValue(cfBool)
            } else {
                usingHardwareDecoder = nil
            }
        } else {
            usingHardwareDecoder = nil
        }

        formatDescription = newFormat
        decompressionSession = createdSession
        parameterSignature = signature
        currentDimensions = newDimensions

        cb?.onFormatChanged(sessionToken, nextGeneration, Int(newDimensions.width), Int(newDimensions.height))
        return noErr
    }

    private func invalidateSessionLockedOnQueue() {
        if let session = decompressionSession {
            VTDecompressionSessionInvalidate(session)
            decompressionSession = nil
        }
        formatDescription = nil
    }

    private func createFormatDescription(from parsed: ParsedAccessUnit) -> CMVideoFormatDescription? {
        var formatDesc: CMVideoFormatDescription?
        let status: OSStatus

        switch parsed.codec {
        case .h264:
            let paramSets = parsed.sps + parsed.pps
            guard !paramSets.isEmpty else { return nil }
            status = withParameterSetPointers(paramSets) { pointers, sizes in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &formatDesc
                )
            }
        case .hevc:
            let paramSets = parsed.vps + parsed.sps + parsed.pps
            guard !paramSets.isEmpty else { return nil }
            status = withParameterSetPointers(paramSets) { pointers, sizes in
                CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    extensions: nil,
                    formatDescriptionOut: &formatDesc
                )
            }
        }

        return status == noErr ? formatDesc : nil
    }

    private func withParameterSetPointers<R>(
        _ sets: [Data],
        body: ([UnsafePointer<UInt8>], [Int]) -> R
    ) -> R {
        // Retain contiguous NSData buffers for the duration of the C call.
        let nsCopies = sets.map { NSData(data: $0) }
        let pointers = nsCopies.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let sizes = nsCopies.map { $0.length }
        return withExtendedLifetime(nsCopies) {
            body(pointers, sizes)
        }
    }

    /// Copy directly from the received access unit into one CoreMedia-owned
    /// block. No intermediate AVCC/HVCC Data or borrowed bytes survive submit.
    static func makeOwnedBlock(slices: [Data]) -> CMBlockBuffer? {
        var length = 0
        for nalu in slices {
            guard !nalu.isEmpty, nalu.count <= UInt32.max,
                  length <= Int.max - nalu.count - 4 else { return nil }
            length += 4 + nalu.count
        }
        guard length > 0 else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        ) == noErr, let block else { return nil }
        var bytes: UnsafeMutablePointer<Int8>?
        var contiguous = 0
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &contiguous,
                                          totalLengthOut: nil, dataPointerOut: &bytes) == noErr,
              let bytes, contiguous >= length else { return nil }
        let destination = UnsafeMutableRawPointer(bytes)
        var offset = 0
        for nalu in slices {
            // Successive length fields need not be aligned.
            var size = UInt32(nalu.count).bigEndian
            destination.advanced(by: offset).copyMemory(from: &size, byteCount: 4)
            offset += 4
            nalu.copyBytes(to: UnsafeMutableRawBufferPointer(start: destination + offset, count: nalu.count))
            offset += nalu.count
        }
        return block
    }

    private func createOwnedSampleBuffer(
        slices: [Data],
        formatDescription: CMVideoFormatDescription,
        pts: CMTime,
        isKeyFrame: Bool
    ) -> CMSampleBuffer? {
        guard let ownedBlockBuffer = Self.makeOwnedBlock(slices: slices) else { return nil }
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sampleSize = CMBlockBufferGetDataLength(ownedBlockBuffer)
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: ownedBlockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let readyBuffer = sampleBuffer else {
            return nil
        }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(readyBuffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(isKeyFrame ? kCFBooleanFalse : kCFBooleanTrue).toOpaque()
            )
        }

        return readyBuffer
    }

    private func recordDecodeErrorAndCheckFatal() -> Bool {
        stateLock.lock()
        consecutiveDecodeErrors += 1
        let isFirst = !hasDecodedAnyFrame
        let threshold = isFirst ? maxFirstFrameErrors : maxRuntimeConsecutiveErrors
        let fatal = consecutiveDecodeErrors >= threshold
        stateLock.unlock()
        return fatal
    }

    private func reportDecodeFailure(osStatus: OSStatus, message: String) {
        stateLock.lock()
        if isShutdown {
            stateLock.unlock()
            return
        }
        let isFirst = !hasDecodedAnyFrame
        let cb = callbacks
        stateLock.unlock()
        cb?.onDecodeFailure(isFirst, osStatus, message)
    }

    // MARK: - VideoToolbox asynchronous output callback

    private static let vtOutputCallback: VTDecompressionOutputCallback = {
        decompressionOutputRefCon,
        sourceFrameRefCon,
        status,
        infoFlags,
        imageBuffer,
        presentationTimeStamp,
        _ in

        guard let sourceFrameRefCon else { return }
        let frameContext = Unmanaged<DecodeFrameContext>.fromOpaque(sourceFrameRefCon).takeRetainedValue()
        guard let decompressionOutputRefCon else { return }
        let decoder = Unmanaged<VideoToolboxDecoder>.fromOpaque(decompressionOutputRefCon).takeUnretainedValue()

        decoder.handleOutputCallback(
            frameContext: frameContext,
            status: status,
            infoFlags: infoFlags,
            imageBuffer: imageBuffer,
            presentationTimeStamp: presentationTimeStamp
        )
    }

    private func handleOutputCallback(
        frameContext: DecodeFrameContext,
        status: OSStatus,
        infoFlags: VTDecodeInfoFlags,
        imageBuffer: CVImageBuffer?,
        presentationTimeStamp: CMTime
    ) {
        stateLock.lock()
        if isShutdown ||
            isSuspendedInBackground ||
            frameContext.sessionToken != activeSessionToken ||
            frameContext.generation != activeGeneration {
            // Discard stale frames from older sessions, older format generations, backgrounding, or shutdown.
            stateLock.unlock()
            return
        }
        let cb = callbacks
        stateLock.unlock()

        // A VT error can also carry the dropped flag. Don't swallow a
        // hardware failure as an ordinary real-time frame skip.
        if status == noErr, infoFlags.contains(.frameDropped) {
            cb?.onFrameDropped()
            return
        }

        guard status == noErr, let pixelBuffer = imageBuffer else {
            let fatal = recordDecodeErrorAndCheckFatal()
            if fatal {
                reportDecodeFailure(
                    osStatus: status,
                    message: "VideoToolbox 异步解码失败（OSStatus \(status)）。"
                )
            } else {
                cb?.onFrameDropped()
            }
            return
        }

        stateLock.lock()
        if isShutdown ||
            frameContext.sessionToken != activeSessionToken ||
            frameContext.generation != activeGeneration {
            stateLock.unlock()
            return
        }
        hasDecodedAnyFrame = true
        consecutiveDecodeErrors = 0
        stateLock.unlock()

        let pts = presentationTimeStamp.isValid ? presentationTimeStamp : frameContext.presentationTimeStamp
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)

        let outputNs = DispatchTime.now().uptimeNanoseconds
        var decoded = DecodedVideoFrame(
            pixelBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            width: width,
            height: height,
            sessionToken: frameContext.sessionToken,
            formatGeneration: frameContext.generation,
            isKeyFrame: frameContext.isKeyFrame,
            hardwareAccelerated: frameContext.hardwareAccelerated,
            decodeNanoseconds: outputNs - frameContext.submittedAt
        )
        if let arrival = frameContext.arrival {
            decoded.frameTiming = AppleFrameTiming(arrival: arrival, submitNs: frameContext.submittedAt,
                                                   outputNs: outputNs)
        }
        cb?.onFrameDecoded(decoded)
    }
}
