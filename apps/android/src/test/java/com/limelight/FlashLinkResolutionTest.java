// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import java.io.ByteArrayInputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.HashSet;
import java.util.List;

public final class FlashLinkResolutionTest {
    private static final int HD = FlashLinkResolution.pack(1280, 720);
    private static final int FULL_HD = FlashLinkResolution.pack(1920, 1080);
    private static final FlashLinkLiveSetting.Result ACK = FlashLinkLiveSetting.Result.APPLIED;

    private static final class Host implements FlashLinkResolution.Listener {
        final FlashLinkResolution size = new FlashLinkResolution(this);
        int target, saved, restored, failures;
        @Override public boolean request(int value) { target = value; return true; }
        @Override public void finished(int value, boolean remember) {
            if (remember) saved = value;
            else restored = value;
        }
        @Override public void unconfirmed() { failures++; }
    }

    private static void checkModes() throws IOException {
        FlashLinkVideoMode phone = FlashLinkVideoMode.landscape(1080, 2400);
        List<FlashLinkVideoMode.Choice> local = phone.choices(null, mode -> true);
        assert local.size() == 2;
        assert local.get(0).label().equals("自动 · 2400 × 1080");
        assert local.get(1).size.value().equals("1600x720");
        assert phone.resolve(FlashLinkVideoMode.Tier.AUTO, null, m -> m.width <= 1920).value().equals("1920x864");
        assert phone.choices(null, mode -> false).isEmpty();
        assert !FlashLinkVideoMode.codecAllowed("video/av01", "auto");
        assert FlashLinkVideoMode.codecAllowed("video/av01", "forceav1");
        assert FlashLinkVideoMode.codecAllowed("video/hevc", "auto");
        assert !FlashLinkVideoMode.codecAllowed("video/hevc", "neverh265");
        assert FlashLinkVideoMode.codecAllowed("video/avc", "neverh265");
        // AVC stops at 1920; the HEVC decoder's 4K ceiling cannot raise a forced-AVC launch.
        assert phone.resolve(FlashLinkVideoMode.Tier.AUTO, null,
                m -> m.width <= 1920 || FlashLinkVideoMode.codecAllowed("video/hevc", "neverh265"))
                .value().equals("1920x864");
        assert phone.wasDefault(FlashLinkVideoMode.parse("1920x1080"));
        assert !phone.wasDefault(FlashLinkVideoMode.parse("1280x720"));
        assert FlashLinkVideoMode.parse("2412x1080").wasDefault(FlashLinkVideoMode.parse("2400x1080"));
        assert FlashLinkVideoMode.parse("2560x1600").wasDefault(FlashLinkVideoMode.parse("2560x1440"));
        assert FlashLinkVideoMode.parse("2560x1600").wasDefault(FlashLinkVideoMode.parse("2560x1600"));
        assert FlashLinkVideoMode.parse("1600x900").wasDefault(FlashLinkVideoMode.parse("1600x900"));
        for (String display : new String[]{"1920x1080", "2560x1440", "3840x2160"}) {
            assert !FlashLinkVideoMode.parse(display).wasDefault(FlashLinkVideoMode.parse("1600x900"));
        }
        FlashLinkVideoMode uhd = FlashLinkVideoMode.parse("3840x2160");
        assert uhd.wasDefault(FlashLinkVideoMode.parse("2560x1440"));
        assert !uhd.wasDefault(uhd);
        assert FlashLinkVideoMode.Tier.saved("P720") == FlashLinkVideoMode.Tier.P720;
        assert FlashLinkVideoMode.Tier.saved("unknown") == null && FlashLinkVideoMode.Tier.saved(null) == null;
        for (String invalid : new String[]{null, "", "1280x", "0x0", "2461x1080", "9999999999x9999", "4096x4096"})
            assert FlashLinkVideoMode.legacySize(invalid, mode -> true) == null;
        assert FlashLinkVideoMode.legacySize("2048x1536", mode -> false) == null;
        assert FlashLinkVideoMode.legacySize("2048x1536", mode -> true).value().equals("2048x1536");
        assert !new FlashLinkVideoMode(65536 + 1920, 1080).liveSize();
        for (String display : new String[]{"3840x2160", "2732x1844", "5120x2880", "2533x1171", "1366x768",
                "7680x4320", "2400x1080", "1440x1440", "2560x1600", "1280x720"}) {
            FlashLinkVideoMode panel = FlashLinkVideoMode.parse(display);
            List<FlashLinkVideoMode.Choice> choices = panel.choices(null, mode -> true);
            assert choices.size() >= 1 && choices.size() <= 4;
            HashSet<String> sizes = new HashSet<>();
            for (FlashLinkVideoMode.Choice choice : choices) {
                assert sizes.add(choice.size.value());
                assert !choice.matchVirtual && choice.size.liveSize() && choice.size.sameAspect(panel);
                assert choice.size.width <= Math.min(panel.width, 3840) && choice.size.height <= Math.min(panel.height, 2160);
                assert !choice.label().contains(":");
            }
        }

        String reply = FlashLinkDisplayControl.readLine(new ByteArrayInputStream(
                "DESKTOP/1 OK 2560 1600 PRIMARY\n".getBytes(StandardCharsets.US_ASCII)));
        FlashLinkVideoMode.Desktop primary = FlashLinkVideoMode.Desktop.parse(reply);
        assert primary != null && !primary.virtual && primary.mode.value().equals("2560x1600");
        List<FlashLinkVideoMode.Choice> physical = phone.choices(primary, mode -> true);
        assert physical.size() == 2;
        assert physical.get(0).size.value().equals("1728x1080") && physical.get(1).size.value().equals("1152x720");
        for (FlashLinkVideoMode.Choice choice : physical) {
            assert !choice.matchVirtual && choice.size.sameAspect(primary.mode);
        }
        assert primary.mode.value().equals("2560x1600");
        FlashLinkVideoMode.Desktop portrait = FlashLinkVideoMode.Desktop.parse("DESKTOP/1 OK 1080 1920 PRIMARY");
        assert phone.choices(portrait, m -> true).get(0).size.value().equals("608x1080");

        FlashLinkVideoMode.Desktop vdd = FlashLinkVideoMode.Desktop.parse(
                "DESKTOP/1 OK 2560 1600 VIRTUAL 2400x1080 2560x1600 1600x720");
        FlashLinkVideoMode wide = new FlashLinkVideoMode(2412, 1080);
        // A background fit is always video-only, even if the virtual screen advertises a better mode.
        assert wide.resolve(FlashLinkVideoMode.Tier.AUTO, vdd, m -> true).value().equals("1728x1080");
        List<FlashLinkVideoMode.Choice> virtual = wide.choices(vdd, mode -> true);
        assert virtual.get(0).matchVirtual && virtual.get(0).size.value().equals("2400x1080");
        assert virtual.get(0).pickerLabel().equals("自动 · 2400 × 1080（同步虚拟屏）");
        assert virtual.get(1).tier == FlashLinkVideoMode.Tier.P1080;
        for (int i = 1; i < virtual.size(); i++) {
            assert !virtual.get(i).matchVirtual && virtual.get(i).size.sameAspect(vdd.mode);
        }
        assert vdd.virtualMatch(wide, m -> m.width <= 1920).value().equals("1600x720");
        assert vdd.virtualMatch(wide, m -> false) == null;
        assert vdd.virtualMatch(new FlashLinkVideoMode(1920, 1200), m -> true) == null;
        assert FlashLinkVideoMode.Desktop.parse("DESKTOP/1 OK 1920 1200 VIRTUAL").virtualMatch(wide, m -> true) == null;
        assert FlashLinkVideoMode.Desktop.parse("DESKTOP/1 OK 2560 1600 VIRTUAL 2411x1080") == null;
        assert FlashLinkVideoMode.Desktop.parse("DESKTOP/1 OK 2560 1600 PRIMARY 2400x1080") == null;
        assert !FlashLinkVideoMode.Desktop.parse("DESKTOP/1 OK 7680 4320 PRIMARY").mode.liveSize();
        String largeReply = FlashLinkDisplayControl.readLine(new ByteArrayInputStream(
                "DESKTOP/1 OK 16384 10240 PRIMARY\n".getBytes(StandardCharsets.US_ASCII)));
        FlashLinkVideoMode.Desktop large = FlashLinkVideoMode.Desktop.parse(largeReply);
        assert large != null && large.mode.pixels().contains("16384 × 10240") && !large.mode.liveSize();
        for (String invalid : new String[]{"NO", "DESKTOP/1 UNAVAILABLE", "DESKTOP/1 OK 0 1600 PRIMARY",
                "DESKTOP/1 OK 67456 1080 PRIMARY", "DESKTOP/1 OK 2560 1600 SECONDARY",
                "DESKTOP/1 OK 2560 1600 PRIMARY extra", "DESKTOP/1 OK 2560 -1 PRIMARY"}) {
            assert FlashLinkVideoMode.Desktop.parse(invalid) == null;
        }
    }

    public static void main(String[] args) throws IOException {
        checkModes();
        // This AVC decoder rejects option 0 at every size. Option 1 must get
        // another chance with 4K bounds even after trying 720p under option 0.
        FlashLinkDecoderBounds bounds = new FlashLinkDecoderBounds(1280, 720, 3840, (w, h) -> true);
        for (int width : new int[]{3840, 2560, 1920, 1280}) {
            assert bounds.option() == 0 && bounds.width() == width;
            assert bounds.retry(true);
        }
        assert bounds.option() == 1 && bounds.width() == 3840;
        FlashLinkDecoderBounds tablet = new FlashLinkDecoderBounds(1920, 1080, 4096,
                (w, h) -> w <= 2560 && h <= 1600);
        assert tablet.width() == 2560 && tablet.height() == 1600;
        FlashLinkDecoderBounds lowRam = new FlashLinkDecoderBounds(1280, 720, 1920,
                (w, h) -> h <= 1200);
        assert lowRam.width() == 1920 && lowRam.height() == 1200;
        FlashLinkDecoderBounds legacy = new FlashLinkDecoderBounds(1280, 720, 4096,
                (w, h) -> w <= 1920 && h <= 1080);
        assert legacy.width() == 1920 && legacy.height() == 1080;
        // A codec without adaptive playback tries its startup geometry once per option.
        FlashLinkDecoderBounds fixed = new FlashLinkDecoderBounds(1280, 720, 0, null);
        assert fixed.atStartupSize() && fixed.retry(true) && fixed.width() == 1280;
        assert fixed.option() == 1 && !fixed.retry(false);

        assert FlashLinkResolution.valid(FULL_HD);
        assert !FlashLinkResolution.valid(0);
        assert !FlashLinkResolution.valid(FlashLinkResolution.pack(1921, 1080));
        assert !FlashLinkResolution.valid(FlashLinkResolution.pack(4096, 4096));
        Host host = new Host();
        assert host.size.begin(HD, FULL_HD);
        host.size.response(ACK, FULL_HD);
        assert host.size.pending() && host.saved == 0;
        host.size.presented(FULL_HD);
        assert host.saved == FULL_HD && !host.size.pending();
        assert host.size.begin(FULL_HD, HD);
        host.size.presented(HD);
        assert host.size.pending() && host.saved == FULL_HD;
        host.size.response(ACK, HD);
        assert host.saved == HD;
        host.size.inputTooSmall(FULL_HD); // A delayed callback from the previous geometry.
        assert host.failures == 0 && !host.size.pending();
        host.size.inputTooSmall(HD); // A later keyframe exceeds the codec's actual input capacity.
        assert host.target == FULL_HD && host.size.pending();
        host.size.response(ACK, FULL_HD);
        host.size.presented(FULL_HD);
        assert host.saved == FULL_HD && !host.size.pending();

        host = new Host();
        assert host.size.begin(HD, FULL_HD);
        int token = host.size.generation();
        host.size.response(ACK, FULL_HD); // Missing output triggers a reverse request.
        host.size.timeout(token);
        assert host.target == HD && host.size.pending();
        host.size.timeout(token);
        assert host.failures == 0;
        host.size.response(ACK, HD);
        assert host.size.pending() && host.restored == 0;
        host.size.presented(HD);
        assert host.saved == 0 && host.restored == HD && !host.size.pending();

        assert host.size.begin(HD, FULL_HD);
        host.size.presented(FULL_HD);
        host.size.timeout(host.size.generation());
        host.size.timeout(host.size.generation()); // In-session rollback also failed.
        assert host.saved == 0 && host.failures == 1 && !host.size.pending();
        assert host.size.begin(HD, FULL_HD);
        host.size.response(FlashLinkLiveSetting.Result.REJECTED, HD);
        assert !host.size.pending() && host.saved == 0;
        host.size.close();
        host.size.response(ACK, FULL_HD);
        assert host.saved == 0;
        System.out.println("Android resolution confirmation checks passed");
    }
}
