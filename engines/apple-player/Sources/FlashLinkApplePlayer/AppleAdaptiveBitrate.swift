// SPDX-License-Identifier: GPL-3.0-only

/// Mirrors Android's FlashLinkAdaptiveBitrate. The player supplies one
/// independent window at a time. Only the control channel can confirm a rate.
struct AppleAdaptiveBitrate {
    private enum Change { case lossCut, probeCut, rttCut, cleanRise, gapRise, rise }
    private struct Request {
        var change: Change
        let at: Int
        let kbps: Int
    }

    let ceiling: Int
    private(set) var confirmed = 0
    private(set) var cuts = 0
    private(set) var rises = 0
    private(set) var reversals = 0
    private var pending: Request?
    private var lastWindow: Int?
    private var appliedAt = 0
    private var nextChange = 0
    private var awaitingRecovery = false
    private var minimumRTT = Int.max
    private var cleanMinimum = Int.max
    private var cleanRTTs = 0
    private var congested = 0
    private var healthy = 0
    private var mildLoss = 0
    private var loaded = 0
    private var recent: [AppleVideoWindow] = []

    private var cleanRises = 0
    private var probeFrom = 0
    private var stableRate = 0
    private var failedRate = 0
    private var payloadBeforeProbe = 0
    private var gapProbe = false
    private var gapBackoffUntil = 0
    private var retryDelay = 0
    private var widenedUntil = 0
    private var extraRetry = 0
    private var recoveringLoss = false

    init(ceiling: Int) { self.ceiling = ceiling }

    // Android samples RTT independently from decoder windows. A busy editor
    // suspends rate decisions, but a fresh RTT can still lower the path floor.
    mutating func resetWindows(observingRTT rttMs: Int? = nil) {
        if let rttMs { minimumRTT = min(minimumRTT, rttMs) }
        cleanRises = 0
        resetSamples()
    }

    private mutating func resetSamples() {
        congested = 0
        healthy = 0
        mildLoss = 0
        loaded = 0
        cleanRTTs = 0
        recent.removeAll(keepingCapacity: true)
    }

    /// A readback can resolve a lost SET reply. An ordinary read never
    /// increments counters or bypasses the cooldown after a rejected SET.
    mutating func read(_ kbps: Int, now: Int) {
        if pending != nil {
            complete(kbps, now: now)
        } else if confirmed != kbps {
            confirmed = kbps
            clearRecovery()
            resetWindows()
        }
    }

    mutating func complete(_ kbps: Int?, now: Int, uncertain: Bool = false) {
        guard let request = pending else { return }
        resetSamples()
        if request.kbps == kbps {
            awaitingRecovery = request.change != .probeCut && request.kbps < confirmed
            confirmedChange(request, now: now)
            appliedAt = now
            nextChange = now + 4_000
        } else {
            cleanRises = 0
            if let kbps, kbps != confirmed { clearRecovery() }
            if pending?.change == .cleanRise { pending?.change = .rise }
            nextChange = now + 30_000
        }
        if let kbps { confirmed = kbps }
        if !uncertain { pending = nil }
    }

    private mutating func clearRecovery() {
        probeFrom = 0
        failedRate = 0
        gapBackoffUntil = 0
        widenedUntil = 0
        recoveringLoss = false
        awaitingRecovery = false
    }

    private mutating func confirmedChange(_ request: Request, now: Int) {
        if request.kbps > confirmed {
            rises += 1
            probeFrom = confirmed
            gapProbe = request.change == .gapRise
            if request.kbps - confirmed > max(250, ceiling / 20) {
                if now > widenedUntil { extraRetry = 0 }
                extraRetry = min(16_000, extraRetry + 2_500)
                widenedUntil = now + 15_000
            }
            cleanRises = request.change == .cleanRise ? min(2, cleanRises + 1) : 0
            return
        }

        cuts += 1
        let reversed = probeFrom > 0 && request.at - appliedAt <= 15_000
        if reversed {
            reversals += 1
            if request.change == .probeCut {
                retryDelay = 48_000
            } else if failedRate != 0 {
                retryDelay = 32_000
            } else {
                retryDelay = 16_000 + (request.at <= widenedUntil ? extraRetry : 0)
            }
            stableRate = probeFrom
            failedRate = confirmed
            if gapProbe { gapBackoffUntil = now + 30_000 }
        }
        widenedUntil = 0
        probeFrom = 0
        cleanRises = 0
        recoveringLoss = request.change == .lossCut || request.change == .probeCut || (reversed && recoveringLoss)
    }

    private func probeTarget(now: Int, fast: Bool) -> Int {
        let wider = ceiling * 3 / 40
        let widen = fast && loaded >= 5 && failedRate == 0 && wider <= confirmed / 5
            && (confirmed + wider) * 4 <= ceiling * 3
        let step = max(250, min(widen ? wider : ceiling / 20, confirmed / 5))
        if failedRate == 0 { return confirmed + step }
        if confirmed < stableRate { return min(stableRate, confirmed + step) }
        if confirmed == stableRate && now - appliedAt < retryDelay { return confirmed }
        return min(failedRate, confirmed + min(step, max(250, confirmed / 10)))
    }

    private mutating func observePath(_ rtt: Int, clean: Bool) {
        minimumRTT = min(minimumRTT, rtt)
        guard clean else { cleanRTTs = 0; return }
        cleanMinimum = cleanRTTs == 0 ? rtt : min(cleanMinimum, rtt)
        cleanRTTs += 1
        // A route change can permanently raise the RTT floor.
        if cleanRTTs >= 8 {
            minimumRTT = cleanMinimum
            cleanRTTs = 0
        }
    }

    private mutating func isolatedGap(_ window: AppleVideoWindow, measured: Bool) -> Bool {
        guard measured, window.missing <= 1 else {
            recent.removeAll(keepingCapacity: true)
            return false
        }
        if recent.count == 8 { recent.removeFirst() }
        recent.append(window)
        return recent.count == 8 && healthy >= 2 && recent.reduce(0) { $0 + $1.missing } == 1
            && recent.reduce(0) { $0 + $1.received } >= 199
    }

    mutating func sample(_ window: AppleVideoWindow, fps: Int, now: Int) -> Int? {
        if let lastWindow {
            guard now > lastWindow else { return nil }
            if now - lastWindow > 2_500 { resetWindows() }
        }
        lastWindow = now
        let received = window.received
        let missing = window.missing
        guard pending == nil, confirmed > 0, (1_000...2_500).contains(window.durationMs),
              received > 0, missing >= 0 else {
            resetWindows(observingRTT: window.rttMs)
            return nil
        }

        let loss = missing >= (window.poor ? 1 : 2) && missing * 100 >= (received + missing) * 5
        let active = window.videoKbps >= confirmed / 8 && received >= min(5, fps)
        let presentations = window.expectedPresentations
        let slow = window.decodeMs * fps > received * 1_000 || window.rendered * 2 < presentations
        let smooth = window.rttMs != nil && !window.poor && active && !slow
        if let rtt = window.rttMs {
            observePath(rtt, clean: smooth && missing == 0)
        } else {
            cleanRTTs = 0
        }
        let queued = window.rttMs.map { $0 - minimumRTT >= max(40, minimumRTT / 2) } ?? false
        // A stalled local decoder alone is not evidence of network loss.
        let pressure = (loss && (!slow || window.poor || queued)) ||
            (!awaitingRecovery && queued && active && !slow)
        let stable = smooth && (window.rttMs ?? 0) - minimumRTT <= max(15, minimumRTT / 4)
        congested = pressure ? congested + 1 : 0
        healthy = stable && missing == 0 ? healthy + 1 : 0
        let measured = stable && fps > 0 && window.decoded > 0
        loaded = measured && missing == 0 && window.rendered * 10 >= presentations * 9 &&
            window.videoKbps * 3 >= confirmed * 2 && window.videoKbps > payloadBeforeProbe ? loaded + 1 : 0
        mildLoss = loss && measured && missing * 5 < received + missing &&
            window.videoKbps * 5 >= payloadBeforeProbe * 4 ? mildLoss + 1 : 0
        let viaGap = isolatedGap(window, measured: measured) && now >= gapBackoffUntil
        if !stable || missing != 0 { cleanRises = 0 }
        let recovered = healthy >= 8 || viaGap
        let fast = recoveringLoss && cleanRises >= 2 && confirmed != failedRate
        if failedRate != 0 && confirmed >= failedRate && recovered { failedRate = 0 }
        let clean = recent.count >= 5 && healthy >= (fast ? 5 : 8)
        if healthy >= 8 { awaitingRecovery = false }
        guard now >= nextChange else { return nil }

        var target: Int
        var change: Change
        if congested >= 2 {
            target = max(500, confirmed * 3 / 5)
            change = loss ? .lossCut : .rttCut
            if mildLoss >= 2 && !gapProbe && probeFrom * 4 >= ceiling * 3 &&
                now - appliedAt <= 15_000 && probeFrom * 9 / 10 > target {
                target = probeFrom * 9 / 10
                change = .probeCut
            }
        } else if (recovered || clean) && confirmed < ceiling {
            target = probeTarget(now: now, fast: fast)
            change = viaGap ? .gapRise : clean ? .cleanRise : .rise
        } else {
            return nil
        }
        target = min(ceiling, target)
        guard target != confirmed, (500...150_000).contains(target) else { return nil }
        resetSamples()
        pending = Request(change: change, at: now, kbps: target)
        if target > confirmed { payloadBeforeProbe = window.videoKbps }
        return target
    }
}
