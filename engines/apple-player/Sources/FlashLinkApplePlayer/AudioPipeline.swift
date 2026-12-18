// SPDX-License-Identifier: GPL-3.0-only

import AVFoundation
import CFlashLinkClientCore
import Foundation

/// Negotiated Opus multistream configuration delivered by `AudioRendererInit`.
public struct OpusAudioConfig: Sendable, Equatable {
    public let sampleRate: Int
    public let channelCount: Int
    public let streams: Int
    public let coupledStreams: Int
    public let samplesPerFrame: Int
    public let mapping: [UInt8]

    public init(
        sampleRate: Int,
        channelCount: Int,
        streams: Int,
        coupledStreams: Int,
        samplesPerFrame: Int,
        mapping: [UInt8]
    ) {
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.streams = streams
        self.coupledStreams = coupledStreams
        self.samplesPerFrame = max(120, samplesPerFrame)
        var padded = Array(mapping.prefix(Int(FL_AUDIO_MAX_CHANNELS)))
        if padded.count < Int(FL_AUDIO_MAX_CHANNELS) {
            padded.append(contentsOf: repeatElement(0, count: Int(FL_AUDIO_MAX_CHANNELS) - padded.count))
        }
        self.mapping = padded
    }

    public static func stereo48k(samplesPerFrame: Int = 240) -> OpusAudioConfig {
        OpusAudioConfig(
            sampleRate: 48_000,
            channelCount: 2,
            streams: 1,
            coupledStreams: 1,
            samplesPerFrame: samplesPerFrame,
            mapping: [0, 1]
        )
    }

    init(cConfig: FLOpusConfig) {
        let mapBytes = withUnsafeBytes(of: cConfig.mapping) { Array($0) }
        self.init(
            sampleRate: Int(cConfig.sample_rate),
            channelCount: Int(cConfig.channel_count),
            streams: Int(cConfig.streams),
            coupledStreams: Int(cConfig.coupled_streams),
            samplesPerFrame: Int(cConfig.samples_per_frame),
            mapping: mapBytes
        )
    }

    func toCConfig() -> FLOpusConfig {
        var cfg = FLOpusConfig()
        cfg.sample_rate = Int32(sampleRate)
        cfg.channel_count = Int32(channelCount)
        cfg.streams = Int32(streams)
        cfg.coupled_streams = Int32(coupledStreams)
        cfg.samples_per_frame = Int32(samplesPerFrame)
        withUnsafeMutableBytes(of: &cfg.mapping) { dst in
            let count = min(dst.count, mapping.count)
            for idx in 0..<count {
                dst[idx] = mapping[idx]
            }
        }
        return cfg
    }
}

public struct AudioDiagnosticsSnapshot: Sendable, Equatable {
    public let sampleRate: Int
    public let channelCount: Int
    public let decodedPackets: UInt64
    public let decodeErrors: UInt64
    public let underrunInterruptions: UInt64
    public let overflowDrops: UInt64
    public let systemInterruptions: UInt64
    public let routeChanges: UInt64
    public let isMuted: Bool
    public let volume: Float
    public let isRunning: Bool

    public static let idle = AudioDiagnosticsSnapshot(
        sampleRate: 0,
        channelCount: 0,
        decodedPackets: 0,
        decodeErrors: 0,
        underrunInterruptions: 0,
        overflowDrops: 0,
        systemInterruptions: 0,
        routeChanges: 0,
        isMuted: false,
        volume: 1.0,
        isRunning: false
    )
}

/// Low-latency interleaved Float32 PCM ring buffer with latency capping (~60 ms)
/// and contiguous underrun tracking.
public final class AudioPCMBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let channelCount: Int
    private let capacityFrames: Int
    private let maxQueuedFrames: Int
    private var storage: [Float]
    private var readFrameIndex = 0
    private var writeFrameIndex = 0
    private var bufferedFrames = 0
    private var inUnderrun = false

    private var _underrunInterruptions: UInt64 = 0
    private var _overflowDrops: UInt64 = 0

    public var underrunInterruptions: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _underrunInterruptions
    }

    public var overflowDrops: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _overflowDrops
    }

    public init(sampleRate: Int, channelCount: Int, capacityMs: Int = 120, maxLatencyMs: Int = 60) {
        self.channelCount = max(1, channelCount)
        self.capacityFrames = max(480, (sampleRate * capacityMs) / 1000)
        self.maxQueuedFrames = max(240, min(self.capacityFrames, (sampleRate * maxLatencyMs) / 1000))
        self.storage = [Float](repeating: 0, count: self.capacityFrames * self.channelCount)
    }

    public var queuedFrames: Int {
        lock.lock()
        defer { lock.unlock() }
        return bufferedFrames
    }

    public func clear() {
        lock.lock()
        readFrameIndex = 0
        writeFrameIndex = 0
        bufferedFrames = 0
        inUnderrun = false
        lock.unlock()
    }

    /// Writes interleaved Float32 samples into the ring buffer, applying gain/mute.
    /// If queued latency exceeds `maxQueuedFrames`, drops the incoming excess to keep audio
    /// locked to live video (aligned with `tools/win-player/audio_wasapi.cpp`).
    @discardableResult
    public func writeInterleaved(
        _ samples: UnsafeBufferPointer<Float>,
        frameCount: Int,
        gain: Float
    ) -> Bool {
        guard frameCount > 0, samples.count >= frameCount * channelCount else { return false }

        lock.lock()
        defer { lock.unlock() }

        if bufferedFrames + frameCount > maxQueuedFrames || bufferedFrames + frameCount > capacityFrames {
            _overflowDrops &+= 1
            return false
        }

        let muted = gain <= 0.0001
        let unity = gain >= 0.999

        let firstFrames = min(frameCount, capacityFrames - writeFrameIndex)
        let secondFrames = frameCount - firstFrames

        copyFramesLocked(
            srcBase: samples.baseAddress!,
            srcFrameOffset: 0,
            dstFrameOffset: writeFrameIndex,
            frameCount: firstFrames,
            muted: muted,
            unity: unity,
            gain: gain
        )
        if secondFrames > 0 {
            copyFramesLocked(
                srcBase: samples.baseAddress!,
                srcFrameOffset: firstFrames,
                dstFrameOffset: 0,
                frameCount: secondFrames,
                muted: muted,
                unity: unity,
                gain: gain
            )
        }

        writeFrameIndex = (writeFrameIndex + frameCount) % capacityFrames
        bufferedFrames += frameCount
        return true
    }

    /// Pulls `frameCount` frames into a non-interleaved or interleaved CoreAudio `AudioBufferList`.
    /// Zero-fills remaining samples on underrun without blocking or allocating.
    public func read(into bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        let abl = UnsafeMutableAudioBufferListPointer(bufferList)
        guard !abl.isEmpty, frameCount > 0 else { return }

        lock.lock()
        defer { lock.unlock() }

        let available = min(frameCount, bufferedFrames)
        if available < frameCount {
            if !inUnderrun && bufferedFrames == 0 {
                _underrunInterruptions &+= 1
                inUnderrun = true
            }
        } else {
            inUnderrun = false
        }

        let isInterleaved = abl.count == 1 && channelCount > 1

        if isInterleaved {
            guard let rawDst = abl[0].mData else { return }
            let dst = rawDst.assumingMemoryBound(to: Float.self)
            var remaining = available
            var dstFrame = 0
            while remaining > 0 {
                let chunk = min(remaining, capacityFrames - readFrameIndex)
                let srcOffset = readFrameIndex * channelCount
                let dstOffset = dstFrame * channelCount
                let sampleCount = chunk * channelCount
                storage.withUnsafeBufferPointer { srcBuf in
                    dst.advanced(by: dstOffset).update(from: srcBuf.baseAddress!.advanced(by: srcOffset), count: sampleCount)
                }
                readFrameIndex = (readFrameIndex + chunk) % capacityFrames
                bufferedFrames -= chunk
                dstFrame += chunk
                remaining -= chunk
            }
            if available < frameCount {
                let silenceSamples = (frameCount - available) * channelCount
                dst.advanced(by: available * channelCount).initialize(repeating: 0, count: silenceSamples)
            }
            return
        }

        // Non-interleaved (standard AVAudioEngine Float32 format: one buffer per channel).
        let outputChannels = min(abl.count, channelCount)
        for ch in 0..<abl.count {
            if let raw = abl[ch].mData {
                raw.assumingMemoryBound(to: Float.self).initialize(repeating: 0, count: frameCount)
            }
        }

        guard available > 0 else { return }

        var remaining = available
        var dstFrame = 0
        storage.withUnsafeBufferPointer { srcBuf in
            guard let srcBase = srcBuf.baseAddress else { return }
            while remaining > 0 {
                let chunk = min(remaining, capacityFrames - readFrameIndex)
                for f in 0..<chunk {
                    let srcFrameBase = (readFrameIndex + f) * channelCount
                    let outIdx = dstFrame + f
                    for ch in 0..<outputChannels {
                        if let raw = abl[ch].mData {
                            raw.assumingMemoryBound(to: Float.self)[outIdx] = srcBase[srcFrameBase + ch]
                        }
                    }
                }
                readFrameIndex = (readFrameIndex + chunk) % capacityFrames
                bufferedFrames -= chunk
                dstFrame += chunk
                remaining -= chunk
            }
        }
    }

    /// Reads interleaved Float32 samples into a plain Swift array (used for deterministic testing).
    public func readInterleaved(frameCount: Int) -> [Float] {
        var out = [Float](repeating: 0, count: max(0, frameCount) * channelCount)
        guard frameCount > 0 else { return out }
        lock.lock()
        defer { lock.unlock() }

        let available = min(frameCount, bufferedFrames)
        if available < frameCount {
            if !inUnderrun && bufferedFrames == 0 {
                _underrunInterruptions &+= 1
                inUnderrun = true
            }
        } else {
            inUnderrun = false
        }

        var remaining = available
        var dstFrame = 0
        while remaining > 0 {
            let chunk = min(remaining, capacityFrames - readFrameIndex)
            let srcOffset = readFrameIndex * channelCount
            let dstOffset = dstFrame * channelCount
            let count = chunk * channelCount
            out.withUnsafeMutableBufferPointer { dst in
                storage.withUnsafeBufferPointer { src in
                    dst.baseAddress!.advanced(by: dstOffset).update(from: src.baseAddress!.advanced(by: srcOffset), count: count)
                }
            }
            readFrameIndex = (readFrameIndex + chunk) % capacityFrames
            bufferedFrames -= chunk
            dstFrame += chunk
            remaining -= chunk
        }
        return out
    }

    private func copyFramesLocked(
        srcBase: UnsafePointer<Float>,
        srcFrameOffset: Int,
        dstFrameOffset: Int,
        frameCount: Int,
        muted: Bool,
        unity: Bool,
        gain: Float
    ) {
        let count = frameCount * channelCount
        let srcOffset = srcFrameOffset * channelCount
        let dstOffset = dstFrameOffset * channelCount
        storage.withUnsafeMutableBufferPointer { dstBuf in
            guard let dstBase = dstBuf.baseAddress else { return }
            if muted {
                dstBase.advanced(by: dstOffset).initialize(repeating: 0, count: count)
            } else if unity {
                dstBase.advanced(by: dstOffset).update(from: srcBase.advanced(by: srcOffset), count: count)
            } else {
                for idx in 0..<count {
                    dstBase[dstOffset + idx] = srcBase[srcOffset + idx] * gain
                }
            }
        }
    }
}

/// Decodes Opus multistream packets into interleaved Float32 PCM using bundled `libopus`.
public final class OpusAudioDecoder: @unchecked Sendable {
    private let lock = NSLock()
    private var decoder: FLOpusDecoderRef?
    private var config: OpusAudioConfig?
    private var pcmScratch: [Float] = []

    public init() {}

    deinit {
        cleanup()
    }

    public func initialize(config: OpusAudioConfig) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        destroyLocked()

        var cConfig = config.toCConfig()
        var err: Int32 = 0
        guard let created = fl_opus_decoder_create(&cConfig, &err), err == 0 else {
            return false
        }
        decoder = created
        self.config = config
        // Allow up to 120ms max Opus frame size (5760 samples @ 48 kHz).
        let maxFrames = max(5760, config.samplesPerFrame * 4)
        pcmScratch = [Float](repeating: 0, count: maxFrames * config.channelCount)
        return true
    }

    /// Decodes one Opus packet (or runs PLC if `packet` is empty) and invokes `consumer` with
    /// the decoded interleaved Float32 buffer and per-channel frame count.
    @discardableResult
    public func decode(
        packet: Data?,
        consumer: (UnsafeBufferPointer<Float>, Int) -> Void
    ) -> Int {
        lock.lock()
        defer { lock.unlock() }

        guard let decoder, let config else { return -1 }
        let maxFrames = Int32(pcmScratch.count / max(1, config.channelCount))
        guard maxFrames > 0 else { return -1 }

        let decodedFrames: Int32 = pcmScratch.withUnsafeMutableBufferPointer { dst in
            guard let dstPtr = dst.baseAddress else { return -1 }
            if let packet, !packet.isEmpty {
                return packet.withUnsafeBytes { raw in
                    let srcPtr = raw.bindMemory(to: UInt8.self).baseAddress
                    return fl_opus_decoder_decode_float(decoder, srcPtr, Int32(packet.count), dstPtr, maxFrames, false)
                }
            } else {
                // Packet loss concealment (PLC)
                return fl_opus_decoder_decode_float(decoder, nil, 0, dstPtr, Int32(config.samplesPerFrame), false)
            }
        }

        guard decodedFrames > 0 else { return Int(decodedFrames) }
        pcmScratch.withUnsafeBufferPointer { buf in
            consumer(buf, Int(decodedFrames))
        }
        return Int(decodedFrames)
    }

    public func cleanup() {
        lock.lock()
        destroyLocked()
        lock.unlock()
    }

    private func destroyLocked() {
        if let decoder {
            fl_opus_decoder_destroy(decoder)
            self.decoder = nil
        }
        config = nil
        pcmScratch.removeAll(keepingCapacity: false)
    }
}

/// Audio renderer abstraction injected into `AppleStreamPlayer`.
public protocol AppleAudioRendering: AnyObject, Sendable {
    func initialize(config: OpusAudioConfig) -> Bool
    func start()
    func stop()
    func cleanup()
    func decodeAndPlay(packet: Data?)

    func setMuted(_ muted: Bool)
    var isMuted: Bool { get }
    func setVolume(_ volume: Float)
    var volume: Float { get }
    var diagnostics: AudioDiagnosticsSnapshot { get }
}

/// Production Apple native audio renderer backed by `libopus` + `AVAudioEngine` (`AVAudioSourceNode`).
///
/// Handles stereo & multistream Opus decode, software mute/gain, headphone/route changes, and
/// iOS `AVAudioSession` interruption recovery without leaking observers or leaving duplicate playback.
public final class AVAudioEngineAudioRenderer: AppleAudioRendering, @unchecked Sendable {
    private let lock = NSLock()
    private let opusDecoder = OpusAudioDecoder()
    private var ringBuffer: AudioPCMBuffer?
    private var config: OpusAudioConfig?

    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var observers: [NSObjectProtocol] = []

    private var muted = false
    private var gain: Float = 1.0
    private var running = false
    private var interrupted = false

    private var decodedPackets: UInt64 = 0
    private var decodeErrors: UInt64 = 0
    private var systemInterruptions: UInt64 = 0
    private var routeChanges: UInt64 = 0

    /// When false, decodes Opus into the PCM ring buffer without starting hardware `AVAudioEngine`
    /// (useful in headless CI runners or unit tests without an audio output device).
    public let enableHardwareOutput: Bool

    public init(enableHardwareOutput: Bool = true) {
        self.enableHardwareOutput = enableHardwareOutput
    }

    deinit {
        cleanup()
    }

    public func initialize(config: OpusAudioConfig) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        teardownLocked()

        guard config.sampleRate > 0, config.channelCount > 0, config.channelCount <= Int(FL_AUDIO_MAX_CHANNELS) else {
            return false
        }
        guard opusDecoder.initialize(config: config) else {
            return false
        }

        self.config = config
        self.ringBuffer = AudioPCMBuffer(sampleRate: config.sampleRate, channelCount: config.channelCount)
        self.decodedPackets = 0
        self.decodeErrors = 0
        self.systemInterruptions = 0
        self.routeChanges = 0
        self.interrupted = false

        if enableHardwareOutput {
            configureAudioSessionIfNeeded()
            _ = buildEngineLocked(config: config)
            installObserversLocked()
        }
        return true
    }

    public func start() {
        lock.lock()
        defer { lock.unlock() }
        guard config != nil else { return }
        interrupted = false
        if enableHardwareOutput {
            startEngineLocked()
        } else {
            running = true
        }
    }

    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        if let engine, engine.isRunning {
            engine.pause()
        }
        ringBuffer?.clear()
        running = false
    }

    public func cleanup() {
        lock.lock()
        defer { lock.unlock() }
        teardownLocked()
    }

    public func decodeAndPlay(packet: Data?) {
        lock.lock()
        let buffer = ringBuffer
        let isMutedNow = muted
        let gainNow = isMutedNow ? 0.0 : gain
        let isActive = config != nil && !interrupted
        lock.unlock()

        guard isActive, let buffer else { return }

        let frames = opusDecoder.decode(packet: packet) { samples, frameCount in
            _ = buffer.writeInterleaved(samples, frameCount: frameCount, gain: gainNow)
        }

        lock.lock()
        if frames > 0 {
            decodedPackets &+= 1
        } else {
            decodeErrors &+= 1
        }
        lock.unlock()
    }

    public func setMuted(_ muted: Bool) {
        lock.lock()
        self.muted = muted
        lock.unlock()
    }

    public var isMuted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return muted
    }

    public func setVolume(_ volume: Float) {
        let clamped = max(0.0, min(1.0, volume))
        lock.lock()
        self.gain = clamped
        lock.unlock()
    }

    public var volume: Float {
        lock.lock()
        defer { lock.unlock() }
        return gain
    }

    public var diagnostics: AudioDiagnosticsSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return AudioDiagnosticsSnapshot(
            sampleRate: config?.sampleRate ?? 0,
            channelCount: config?.channelCount ?? 0,
            decodedPackets: decodedPackets,
            decodeErrors: decodeErrors,
            underrunInterruptions: ringBuffer?.underrunInterruptions ?? 0,
            overflowDrops: ringBuffer?.overflowDrops ?? 0,
            systemInterruptions: systemInterruptions,
            routeChanges: routeChanges,
            isMuted: muted,
            volume: gain,
            isRunning: running
        )
    }

    // MARK: - Interruption & route change recovery (public hooks for lifecycle integration and testing)

    public func handleSystemInterruptionBegan() {
        lock.lock()
        defer { lock.unlock() }
        guard config != nil else { return }
        systemInterruptions &+= 1
        interrupted = true
        if let engine, engine.isRunning {
            engine.pause()
        }
        ringBuffer?.clear()
        running = false
    }

    public func handleSystemInterruptionEnded(shouldResume: Bool = true) {
        lock.lock()
        defer { lock.unlock() }
        guard let config else { return }
        interrupted = false
        guard shouldResume else { return }
        ringBuffer?.clear()
        if enableHardwareOutput {
            configureAudioSessionIfNeeded()
            if engine == nil {
                _ = buildEngineLocked(config: config)
            }
            startEngineLocked()
        } else {
            running = true
        }
    }

    public func handleAudioRouteChanged() {
        lock.lock()
        defer { lock.unlock() }
        guard let config else { return }
        routeChanges &+= 1
        ringBuffer?.clear()
        guard enableHardwareOutput else { return }

        let shouldRestart = running && !interrupted
        stopAndDetachEngineLocked()
        configureAudioSessionIfNeeded()
        if buildEngineLocked(config: config), shouldRestart {
            startEngineLocked()
        }
    }

    /// Exposes the underlying PCM buffer for deterministic testing in headless environments.
    public func pullDecodedInterleavedPCMForTesting(frameCount: Int) -> [Float] {
        lock.lock()
        let buffer = ringBuffer
        lock.unlock()
        return buffer?.readInterleaved(frameCount: frameCount) ?? []
    }

    // MARK: - Private helpers

    private func buildEngineLocked(config: OpusAudioConfig) -> Bool {
        guard let buffer = ringBuffer else { return false }
        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: Double(config.sampleRate),
            channels: AVAudioChannelCount(config.channelCount)
        ) else {
            return false
        }

        let newEngine = AVAudioEngine()
        let node = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            buffer.read(into: audioBufferList, frameCount: Int(frameCount))
            return noErr
        }

        newEngine.attach(node)
        newEngine.connect(node, to: newEngine.mainMixerNode, format: format)
        newEngine.prepare()

        self.engine = newEngine
        self.sourceNode = node
        return true
    }

    private func startEngineLocked() {
        guard let engine else {
            // Headless machine without audio device: keep video streaming alive.
            running = false
            return
        }
        if engine.isRunning {
            running = true
            return
        }
        do {
            try engine.start()
            running = true
        } catch {
            running = false
        }
    }

    private func stopAndDetachEngineLocked() {
        if let engine {
            engine.stop()
            if let sourceNode {
                engine.detach(sourceNode)
            }
            engine.reset()
        }
        sourceNode = nil
        engine = nil
        running = false
    }

    private func teardownLocked() {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        stopAndDetachEngineLocked()
        ringBuffer?.clear()
        ringBuffer = nil
        opusDecoder.cleanup()
        config = nil
        interrupted = false
    }

    private func configureAudioSessionIfNeeded() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setPreferredSampleRate(Double(config?.sampleRate ?? 48_000))
            try session.setPreferredIOBufferDuration(0.005)
            try session.setActive(true)
        } catch {
            // Non-fatal: continue even if audio session activation is deferred by the system.
        }
        #endif
    }

    private func installObserversLocked() {
        let center = NotificationCenter.default

        #if os(iOS)
        let interruptObs = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            guard let self,
                  let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
                return
            }
            switch type {
            case .began:
                self.handleSystemInterruptionBegan()
            case .ended:
                let rawOpt = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let options = AVAudioSession.InterruptionOptions(rawValue: rawOpt)
                self.handleSystemInterruptionEnded(shouldResume: options.contains(.shouldResume) || rawOpt == 0)
            @unknown default:
                break
            }
        }
        observers.append(interruptObs)

        let routeObs = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            guard let self,
                  let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else {
                return
            }
            switch reason {
            case .newDeviceAvailable, .oldDeviceUnavailable, .categoryChange, .override, .routeConfigurationChange:
                self.handleAudioRouteChanged()
            default:
                break
            }
        }
        observers.append(routeObs)
        #endif

        if let engine {
            let configObs = center.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: nil
            ) { [weak self] _ in
                self?.handleAudioRouteChanged()
            }
            observers.append(configObs)
        }
    }
}
