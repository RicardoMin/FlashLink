// SPDX-License-Identifier: GPL-3.0-only

import CFlashLinkClientCore
import FlashLinkApplePlayer
import Foundation
import XCTest

final class AudioPipelineTests: XCTestCase {
    private func makeRealOpusStereoPacket(sampleRate: Int32 = 48_000, frameSize: Int32 = 240, frequencyHz: Float = 440.0) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: 1500)
        let encodedLen = buffer.withUnsafeMutableBufferPointer { dst in
            fl_opus_test_encode_stereo_sine(sampleRate, frameSize, frequencyHz, dst.baseAddress, Int32(dst.count))
        }
        XCTAssertGreaterThan(encodedLen, 0, "libopus test encoder failed with code \(encodedLen)")
        return Data(buffer.prefix(Int(encodedLen)))
    }

    func testRealOpusStereoDecodeMuteVolumeAndPLC() throws {
        let packet = try makeRealOpusStereoPacket(sampleRate: 48_000, frameSize: 240, frequencyHz: 440.0)
        let renderer = AVAudioEngineAudioRenderer(enableHardwareOutput: false)
        XCTAssertTrue(renderer.initialize(config: .stereo48k(samplesPerFrame: 240)))
        renderer.start()

        // Warm up decoder with two packets (Opus has small algorithmic lookahead) and verify non-zero PCM.
        renderer.decodeAndPlay(packet: packet)
        renderer.decodeAndPlay(packet: packet)
        let fullPCM = renderer.pullDecodedInterleavedPCMForTesting(frameCount: 480)
        let peakFull = fullPCM.map { abs($0) }.max() ?? 0
        XCTAssertGreaterThan(peakFull, 0.05, "Expected audible decoded stereo sine wave")

        // Muting still advances Opus decoder state while outputting silence.
        renderer.setMuted(true)
        renderer.decodeAndPlay(packet: packet)
        let mutedPCM = renderer.pullDecodedInterleavedPCMForTesting(frameCount: 240)
        let peakMuted = mutedPCM.map { abs($0) }.max() ?? 0
        XCTAssertEqual(peakMuted, 0.0, accuracy: 0.0001)
        XCTAssertEqual(renderer.diagnostics.decodedPackets, 3)

        // Unmute with 50% gain restores non-zero audio scaled down.
        renderer.setMuted(false)
        renderer.setVolume(0.5)
        renderer.decodeAndPlay(packet: packet)
        let halfPCM = renderer.pullDecodedInterleavedPCMForTesting(frameCount: 240)
        let peakHalf = halfPCM.map { abs($0) }.max() ?? 0
        XCTAssertGreaterThan(peakHalf, 0.02)
        XCTAssertLessThan(peakHalf, peakFull * 0.85)

        // Packet loss concealment (nil packet) decodes smoothly without error.
        renderer.decodeAndPlay(packet: nil)
        XCTAssertEqual(renderer.diagnostics.decodeErrors, 0)
        XCTAssertEqual(renderer.diagnostics.decodedPackets, 5)

        renderer.cleanup()
        XCTAssertFalse(renderer.diagnostics.isRunning)
    }

    func testRingBufferCapsLatencyAndTracksUnderrunInterruptions() {
        let buffer = AudioPCMBuffer(sampleRate: 48_000, channelCount: 2, capacityMs: 120, maxLatencyMs: 60)
        let frameCount = 240 // 5ms @ 48kHz
        let tone = [Float](repeating: 0.25, count: frameCount * 2)

        // 12 packets = 60ms fit within latency cap; 13th should drop to prevent drift.
        var accepted = 0
        for _ in 0..<15 {
            let ok = tone.withUnsafeBufferPointer { buf in
                buffer.writeInterleaved(buf, frameCount: frameCount, gain: 1.0)
            }
            if ok { accepted += 1 }
        }
        XCTAssertEqual(accepted, 12)
        XCTAssertEqual(buffer.overflowDrops, 3)

        // Drain all queued frames.
        _ = buffer.readInterleaved(frameCount: 12 * frameCount)
        XCTAssertEqual(buffer.queuedFrames, 0)

        // Contiguous reads on an empty buffer count as a single underrun interruption event and return silence.
        let silence1 = buffer.readInterleaved(frameCount: frameCount)
        let silence2 = buffer.readInterleaved(frameCount: frameCount)
        XCTAssertEqual(silence1.map { abs($0) }.max() ?? 1, 0, accuracy: 0.0001)
        XCTAssertEqual(silence2.map { abs($0) }.max() ?? 1, 0, accuracy: 0.0001)
        XCTAssertEqual(buffer.underrunInterruptions, 1)
    }

    func testSystemInterruptionAndRouteChangeRecovery() throws {
        let packet = try makeRealOpusStereoPacket()
        let renderer = AVAudioEngineAudioRenderer(enableHardwareOutput: false)
        XCTAssertTrue(renderer.initialize(config: .stereo48k()))
        renderer.start()
        XCTAssertTrue(renderer.diagnostics.isRunning)

        // System interruption (e.g. phone call): pauses and ignores packets while interrupted.
        renderer.handleSystemInterruptionBegan()
        XCTAssertFalse(renderer.diagnostics.isRunning)
        XCTAssertEqual(renderer.diagnostics.systemInterruptions, 1)

        renderer.decodeAndPlay(packet: packet)
        XCTAssertEqual(renderer.diagnostics.decodedPackets, 0)

        // Interruption ends: resumes and decodes incoming audio normally.
        renderer.handleSystemInterruptionEnded(shouldResume: true)
        XCTAssertTrue(renderer.diagnostics.isRunning)
        renderer.decodeAndPlay(packet: packet)
        XCTAssertEqual(renderer.diagnostics.decodedPackets, 1)

        // Route change (e.g. headphones plugged/unplugged): records change and stays healthy.
        renderer.handleAudioRouteChanged()
        XCTAssertEqual(renderer.diagnostics.routeChanges, 1)
        renderer.decodeAndPlay(packet: packet)
        XCTAssertEqual(renderer.diagnostics.decodedPackets, 2)

        renderer.cleanup()
    }

    func testPlayerIntegratesAudioLifecycleAndStopsAudioOnTeardown() throws {
        let packet = try makeRealOpusStereoPacket()

        final class AudioMockBackend: StreamingCoreBackend, @unchecked Sendable {
            let lock = NSLock()
            var lastToken: UInt64 = 0
            var lastCallbacks: StreamingCoreCallbacks?

            func startConnection(
                token: UInt64,
                params: AppleStreamLaunchParameters,
                callbacks: StreamingCoreCallbacks
            ) -> Int32 {
                lock.lock()
                lastToken = token
                lastCallbacks = callbacks
                lock.unlock()

                let audioRes = callbacks.onAudioInit(token, 0, .stereo48k())
                guard audioRes == 0 else { return -1 }
                callbacks.onAudioStart(token)
                _ = callbacks.onVideoSetup(token, params.codec.limelightFormatMask, params.width, params.height, params.fps)
                callbacks.onConnectionStarted(token)
                return 0
            }

            func interruptConnection() {}
            func stopConnection() {}
            func detachCallbacks(token: UInt64) {}
            func requestIdrFrame() {}
            func stageName(for stage: Int32) -> String { "stage_\(stage)" }
        }

        let backend = AudioMockBackend()
        let audioRenderer = AVAudioEngineAudioRenderer(enableHardwareOutput: false)
        let player = AppleStreamPlayer(
            backend: backend,
            audioRenderer: audioRenderer,
            sessionGate: ProcessStreamingSessionGate()
        )

        let connected = expectation(description: "connected with audio")
        player.setEventHandler { event in
            if case .connectionStarted = event {
                connected.fulfill()
            }
        }

        let params = AppleStreamLaunchParameters(
            attemptId: 801,
            address: "192.168.1.99",
            remoteInputAesKey: Data(repeating: 0x44, count: 16),
            remoteInputAesIv: AppleStreamLaunchParameters.makeAesIv(rikeyId: 801)
        )
        try player.start(with: params)
        wait(for: [connected], timeout: 2.0)

        backend.lock.lock()
        let token = backend.lastToken
        let callbacks = try XCTUnwrap(backend.lastCallbacks)
        backend.lock.unlock()

        callbacks.onAudioDecodeAndPlay(token, packet)
        callbacks.onAudioDecodeAndPlay(token, packet)
        XCTAssertEqual(player.audioDiagnostics.decodedPackets, 2)
        XCTAssertTrue(player.audioDiagnostics.isRunning)

        player.stopAndWait()
        XCTAssertFalse(player.audioDiagnostics.isRunning)

        // Late audio callback after stop must be ignored cleanly (counter stays at 2).
        callbacks.onAudioDecodeAndPlay(token, packet)
        XCTAssertEqual(player.audioDiagnostics.decodedPackets, 2)
    }
}
