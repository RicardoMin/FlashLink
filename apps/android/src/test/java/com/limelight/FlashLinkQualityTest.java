// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

public final class FlashLinkQualityTest {
    public static void main(String[] args) {
        // The last working quality can use native dimensions and a display-capped FPS.
        // The activity-result round trip must preserve it exactly for rollback.
        FlashLinkQuality previous = new FlashLinkQuality(2280, 1080, 59, 12500);
        assert previous.equals(FlashLinkQuality.fromArray(previous.toArray()));
        assert !previous.equals(new FlashLinkQuality(2280, 1080, 59, 12000));
        assert !previous.equals(new FlashLinkQuality(2280, 1080, 60, 12500));
        assert !previous.equals(new FlashLinkQuality(1920, 1080, 59, 12500));
        assert previous.preset() == FlashLinkQuality.Preset.CUSTOM;
        assert previous.displayText().equals("自定义（12.5 Mbps） · 2280 × 1080 · 59帧");
        for (FlashLinkQuality.Preset preset : FlashLinkQuality.Preset.values()) {
            if (preset == FlashLinkQuality.Preset.CUSTOM) continue;
            FlashLinkQuality selected = new FlashLinkQuality(previous.width, previous.height, previous.fps, preset.kbps);
            assert selected.preset() == preset;
            assert selected.presetLabel().equals(preset.label);
            assert previous.nextChange(selected) == FlashLinkLiveSetting.Kind.BITRATE;
        }
        assert new FlashLinkQuality(1920, 1080, 60, 20001).preset() == FlashLinkQuality.Preset.CUSTOM;
        FlashLinkQuality frameRate = new FlashLinkQuality(2280, 1080, 30, 12500);
        FlashLinkQuality bitrate = new FlashLinkQuality(2280, 1080, 59, 15000);
        assert previous.nextChange(frameRate) == FlashLinkLiveSetting.Kind.FRAME_RATE;
        assert previous.nextChange(bitrate) == FlashLinkLiveSetting.Kind.BITRATE;
        FlashLinkQuality target = new FlashLinkQuality(1920, 1080, 30, 15000);
        assert previous.nextChange(target) == FlashLinkLiveSetting.Kind.FRAME_RATE;
        assert frameRate.nextChange(target) == FlashLinkLiveSetting.Kind.RESOLUTION;
        assert new FlashLinkQuality(1920, 1080, 30, 12500).nextChange(target) == FlashLinkLiveSetting.Kind.BITRATE;
        assert target.nextChange(target) == null;
        FlashLinkQuality live = new FlashLinkQuality(1920, 1080, 60, 20000);
        FlashLinkQuality.Deferred pending = new FlashLinkQuality.Deferred();
        assert pending.editor(live).equals(live);
        pending.width = 3840;
        pending.height = 2160;
        pending.fps = 30;
        pending.bitrateKbps = 10000;
        FlashLinkQuality queued = pending.editor(live);
        assert queued.equals(new FlashLinkQuality(3840, 2160, 30, 10000));
        assert pending.liveTarget(live, queued, false).equals(live);
        assert pending.liveTarget(live, queued, true).width == 3840;
        FlashLinkQuality bitrateOnly = new FlashLinkQuality(3840, 2160, 30, 40000);
        assert pending.liveTarget(live, bitrateOnly, false).equals(new FlashLinkQuality(1920, 1080, 60, 40000));
        assert !queued.equals(live) && pending.liveTarget(live, live, false).equals(live);
        pending.fps = pending.bitrateKbps = 0;
        assert pending.editor(live).equals(new FlashLinkQuality(3840, 2160, 60, 20000));
        assert target.nextChange(previous) == FlashLinkLiveSetting.Kind.RESOLUTION;
        // Matching the stream requires a virtual display reply with both exact dimensions.
        FlashLinkVideoMode.Desktop virtual = FlashLinkVideoMode.Desktop.parse("DESKTOP/1 OK 1920 1080 VIRTUAL");
        assert virtual.matchesVirtual(target.width, target.height);
        assert !virtual.matchesVirtual(previous.width, previous.height);
        assert !virtual.matchesVirtual(target.width, 1200);
        assert !FlashLinkVideoMode.Desktop.parse("DESKTOP/1 OK 1920 1080 PRIMARY")
                .matchesVirtual(target.width, target.height);
        assert FlashLinkVideoMode.Desktop.parse("DESKTOP/1 UNAVAILABLE") == null;
        assert FlashLinkVideoMode.Desktop.parse("NO") == null;
        assert FlashLinkQuality.mbps(500).equals("0.5");
        assert FlashLinkQuality.mbps(150000).equals("150");
        assert previous.playbackSummary().equals("自定义 · 2280 × 1080 · 59 帧/秒 · 12.5 Mbps");
        FlashLinkQuality precise = new FlashLinkQuality(1920, 1080, 60, 12345);
        assert precise.playbackSummary().endsWith("12.345 Mbps");
        String[] rates = {"30", "60", "90", "120"};
        assert FlashLinkQuality.hasExtraRates(rates, 60);
        assert !FlashLinkQuality.hasExtraRates(rates, 119.9f);
        assert previous.frameRates(rates, 60, false).equals(java.util.List.of(30, 59, 60));
        assert precise.frameRates(rates, 60, true).equals(java.util.List.of(30, 60, 90, 120));
        assert precise.frameRates(rates, 89.9f, false).equals(java.util.List.of(30, 60, 90));
        assert precise.frameRates(rates, 144, false).equals(java.util.List.of(30, 60, 90, 120, 144));
        assert FlashLinkQuality.fromArray(null) == null;
        assert FlashLinkQuality.fromArray(new int[]{1920, 1080, 60}) == null;
        assert FlashLinkQuality.fromArray(new int[]{1920, 1080, 60, 0}) == null;
        System.out.println("Android stream quality checks passed");
    }
}
