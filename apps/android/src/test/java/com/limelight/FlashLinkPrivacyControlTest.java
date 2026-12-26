// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import java.io.ByteArrayInputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import static com.limelight.FlashLinkPrivacyControl.Action;
import static com.limelight.FlashLinkPrivacyControl.Notice;
import static com.limelight.FlashLinkPrivacyControl.State;

public final class FlashLinkPrivacyControlTest {
    private static final class Screen implements FlashLinkPrivacyControl.Listener {
        final FlashLinkPrivacyControl control = new FlashLinkPrivacyControl(this);
        final List<Action> requests = new ArrayList<>();
        int exits;
        boolean confirmed;
        public void send(Action action) { requests.add(action); }
        public void changed() {}
        public void disconnected(FlashLinkPrivacyControl.Reply reply) {
            exits++;
            confirmed = reply != null && reply.state == State.LEAVING;
        }
        void receive(Action action, String reply) throws IOException { control.complete(action, parse(reply + "\n")); }
    }

    private static FlashLinkPrivacyControl.Reply parse(String reply) throws IOException {
        return FlashLinkPrivacyControl.readReply(new ByteArrayInputStream(reply.getBytes(StandardCharsets.UTF_8)));
    }

    private static Screen toggleAndCollapse(boolean on) throws IOException {
        Screen screen = new Screen();
        screen.control.menu(true);
        screen.receive(Action.QUERY, on ? "PRIVACY/1 OFF" : "PRIVACY/1 ON");
        screen.control.set(on);
        screen.control.menu(false);
        screen.control.poll();
        assert screen.requests.size() == 2;
        screen.receive(on ? Action.ON : Action.OFF, "PRIVACY/1 PREPARING");
        assert screen.control.canPoll() && !screen.control.canToggle();
        return screen;
    }

    private static void checkHiddenPolling() throws IOException {
        for (boolean on : new boolean[]{true, false}) {
            Screen hidden = toggleAndCollapse(on);
            hidden.control.poll();
            hidden.control.poll(); // Never queue two checks while one is pending.
            hidden.control.foreground(false);
            hidden.receive(Action.QUERY, "PRIVACY/1 PREPARING");
            hidden.control.poll();
            assert hidden.requests.size() == 3 && !hidden.control.canPoll();
            hidden.control.foreground(true);
            hidden.control.poll();
            hidden.receive(Action.QUERY, on ? "PRIVACY/1 ON" : "PRIVACY/1 OFF");
            assert hidden.control.canPoll() && hidden.control.state() == (on ? State.ON : State.OFF);
            assert hidden.control.notice() == Notice.NONE;
            assert hidden.control.pollDelayMs() == (on ? 2000 : 10000);
            assert hidden.requests.equals(List.of(Action.QUERY, on ? Action.ON : Action.OFF, Action.QUERY, Action.QUERY));
        }
        Screen stalled = toggleAndCollapse(true);
        for (int i = 0; i < FlashLinkPrivacyControl.MAX_HIDDEN_CHECKS; i++) {
            assert stalled.control.canPoll() && stalled.control.pollDelayMs() == 700;
            stalled.control.poll();
            stalled.receive(Action.QUERY, "PRIVACY/1 PREPARING");
        }
        assert stalled.control.pollDelayMs() == 2000 && stalled.control.notice() == Notice.UNCERTAIN;
        assert stalled.requests.size() == 2 + FlashLinkPrivacyControl.MAX_HIDDEN_CHECKS;

        Screen leaving = toggleAndCollapse(false);
        leaving.control.leave(false);
        leaving.control.poll();
        assert leaving.requests.size() == 3 && leaving.requests.get(2) == Action.LEAVE_RESTORE;
        Screen closed = toggleAndCollapse(true);
        closed.control.close();
        closed.control.poll();
        assert !closed.control.canPoll() && closed.requests.size() == 2;

        Screen observer = new Screen();
        observer.control.menu(true);
        observer.receive(Action.QUERY, "PRIVACY/1 PREPARING");
        observer.control.menu(false);
        assert observer.control.pollDelayMs() == 10000; // No burst for someone else's toggle.
    }

    private static void firstEnableFailed() throws IOException {
        Screen s = new Screen();
        s.control.menu(true);
        s.receive(Action.QUERY, "PRIVACY/1 OFF");
        s.control.set(true);
        s.control.menu(false);
        s.receive(Action.ON, "PRIVACY/1 UNAVAILABLE 显示配置不稳定，实体屏已恢复。");
        assert s.control.notice() == Notice.UNCERTAIN && s.control.pollDelayMs() == 2000;
        s.control.poll();
        s.receive(Action.QUERY, "PRIVACY/1 OFF");
        assert s.control.notice() == Notice.NOT_ENABLED;
        s.control.reenable();
        assert s.requests.get(s.requests.size() - 1) == Action.ON;
        s.receive(Action.ON, "PRIVACY/1 ON");
        assert s.control.notice() == Notice.NONE;
        s.control.poll();
        s.receive(Action.QUERY, "PRIVACY/1 OFF");
        assert s.control.notice() == Notice.VISIBLE;
        s.control.leave(false);
        assert s.requests.get(s.requests.size() - 1) == Action.LEAVE_LOCK;
    }

    private static void unexpectedRestore() throws IOException {
        // No control center or performance badge. Another device enables and then disables privacy.
        Screen s = new Screen();
        s.control.poll();
        s.receive(Action.QUERY, "PRIVACY/1 OFF");
        assert s.control.notice() == Notice.NONE;
        s.control.poll();
        s.receive(Action.QUERY, "PRIVACY/1 ON");
        assert s.control.notice() == Notice.NONE && s.control.pollDelayMs() == 2000;
        for (int i = 0; i < 30; i++) {
            s.control.poll();
            s.control.poll();
            assert s.requests.size() == 3 + i;
            s.receive(Action.QUERY, "PRIVACY/1 OFF");
            assert s.control.notice() == Notice.VISIBLE;
        }
        s.control.menu(true);
        s.control.menu(false);
        assert s.control.notice() == Notice.VISIBLE;
        s.control.reenable();
        s.control.reenable();
        assert s.requests.size() == 34 && s.requests.get(33) == Action.ON;
        s.receive(Action.QUERY, "PRIVACY/1 OFF"); // Superseded by the explicit retry.
        assert s.control.notice() == Notice.UNCERTAIN;
        s.receive(Action.ON, "PRIVACY/1 PREPARING");
        assert s.control.notice() == Notice.UNCERTAIN;
        s.control.poll();
        s.receive(Action.QUERY, "PRIVACY/1 ON");
        assert s.control.notice() == Notice.NONE;
        s.control.reenable();
        assert s.requests.size() == 35;

        // A failed display repair temporarily reports UNAVAILABLE before the host confirms OFF.
        s.control.poll();
        s.receive(Action.QUERY, "PRIVACY/1 UNAVAILABLE 显示配置不稳定，实体屏已恢复。");
        assert s.control.notice() == Notice.UNCERTAIN && s.control.pollDelayMs() == 2000;
        s.control.poll();
        s.receive(Action.QUERY, "PRIVACY/1 OFF");
        assert s.control.notice() == Notice.VISIBLE;
        s.control.poll();
        s.receive(Action.QUERY, "PRIVACY/1 ON"); // A second viewer fixed it.
        assert s.control.notice() == Notice.NONE;
    }

    private static void confirmationLoss() throws IOException {
        Screen s = toggleAndCollapse(true);
        s.control.poll();
        s.receive(Action.QUERY, "PRIVACY/1 ON");
        s.control.poll();
        s.control.slowQuery();
        assert s.control.notice() == Notice.UNCERTAIN && !s.control.canPoll();
        s.receive(Action.QUERY, "PRIVACY/1 ON");
        assert s.control.notice() == Notice.NONE;
        s.control.foreground(false);
        s.control.poll();
        assert s.requests.size() == 4;
        s.control.foreground(true);
        assert s.control.notice() == Notice.UNCERTAIN && s.control.pollDelayMs() == 0;
        s.control.poll();
        s.control.complete(Action.QUERY, null);
        assert s.control.notice() == Notice.UNCERTAIN && s.control.canPoll();
        s.control.poll();
        s.receive(Action.QUERY, "PRIVACY/1 ON");
        assert s.control.notice() == Notice.NONE;
        s.control.poll();
        s.control.foreground(false);
        s.control.foreground(true);
        s.receive(Action.QUERY, "PRIVACY/1 ON"); // Started before the pause.
        assert s.control.notice() == Notice.UNCERTAIN && s.control.pollDelayMs() == 0;
        s.control.poll();
        s.control.complete(Action.QUERY, null);
        s.control.leave(false);
        assert s.requests.get(s.requests.size() - 1) == Action.LEAVE_LOCK;
        assert s.control.notice() == Notice.NONE && !s.control.canPoll();
        s.receive(Action.LEAVE_LOCK, "PRIVACY/1 LEAVING");
        assert s.exits == 1 && !s.control.canPoll();

        Screen legacy = new Screen();
        legacy.control.poll();
        legacy.receive(Action.QUERY, "NO");
        legacy.control.menu(true);
        legacy.control.foreground(false);
        legacy.control.foreground(true);
        legacy.control.poll();
        assert legacy.requests.size() == 1 && legacy.control.notice() == Notice.NONE;
    }

    private static void authenticatedCapabilities() throws IOException {
        // Parse via the Android JNI binding, including the no-newline form used by the TLS reader.
        FlashLinkCapabilities available = FlashLinkCapabilities.parse("CAPABILITIES/1 windows host,client available none");
        FlashLinkCapabilities blocked = FlashLinkCapabilities.parse(
                "CAPABILITIES/1 windows host,client unavailable heartbeat_required\n");
        assert available.identity().equals(blocked.identity());
        assert FlashLinkCapabilities.deviceInfo(blocked.identity()).equals(
                Map.of("platform", "windows", "roles", List.of("host", "client")));
        assert FlashLinkCapabilities.deviceInfo("") == null;
        assert FlashLinkCapabilities.parse("NO") == null;
        assert FlashLinkCapabilities.parse("CAPABILITIES/1 windows") == null;
        assert FlashLinkCapabilities.parse("CAPABILITIES/1 windows host").privacy.equals("unknown");
        FlashLinkCapabilities future = FlashLinkCapabilities.parse("CAPABILITIES/1 future tv custom custom");
        assert future.privacy.equals("unknown") && future.platform.equals("unknown");
        assert future.sessionInfo().get("roles").equals(List.of());
        assert FlashLinkCapabilities.parse("CAPABILITIES/1 windows client available none").privacy.equals("unknown");

        Screen s = new Screen();
        s.control.capabilities(available);
        s.control.menu(true);
        assert s.control.state() == State.CHECKING && !s.control.canToggle();
        s.control.capabilities(blocked);
        s.receive(Action.QUERY, "PRIVACY/1 OFF");
        assert s.control.supported() && !s.control.canToggle();
        assert s.control.reason().contains("等待") && s.control.needsCapabilityRefresh(State.CHECKING, 0);
        assert !s.control.needsCapabilityRefresh(State.OFF, 0);
        s.control.set(true);
        assert s.requests.equals(List.of(Action.QUERY));
        for (FlashLinkCapabilities fallback : new FlashLinkCapabilities[]{future, null, available}) {
            s.control.capabilities(fallback);
            assert s.control.canToggle() && s.control.state() == State.OFF;
        }
        s.control.set(true);
        s.receive(Action.ON, "PRIVACY/1 UNAVAILABLE 电脑还没有准备好。");
        s.control.capabilities(available);
        assert s.control.state() == State.UNAVAILABLE && !s.control.canToggle();
        s.control.poll();
        s.receive(Action.QUERY, "PRIVACY/1 OFF");
        s.control.capabilities(blocked);
        s.control.reenable();
        assert !s.control.canReenable() && s.requests.size() == 3;
        s.control.poll();
        s.control.authorizationRevoked();
        s.control.capabilities(available);
        s.receive(Action.QUERY, "PRIVACY/1 ON");
        assert s.control.revoked() && !s.control.canToggle() && !s.control.canPoll();
        assert s.control.state() == State.UNAVAILABLE;

        Screen mac = new Screen();
        mac.control.capabilities(FlashLinkCapabilities.parse("CAPABILITIES/1 macos host unsupported unsupported"));
        mac.control.menu(true);
        mac.control.capabilities(null); // Menu refresh timed out on the same Mac.
        mac.control.poll();
        mac.control.set(true);
        assert !mac.control.supported() && !mac.control.canToggle() && mac.requests.isEmpty();
        mac.control.close();
        mac.control.capabilities(available);
        assert !mac.control.canToggle() && !mac.control.canPoll();
    }

    private static void capabilityRefreshWhileOpen() throws IOException {
        FlashLinkCapabilities ready = FlashLinkCapabilities.parse("CAPABILITIES/1 windows host available none");
        for (String reason : List.of("busy", "heartbeat_required", "stream_required")) {
            Screen s = new Screen();
            s.control.menu(true);
            s.receive(Action.QUERY, "PRIVACY/1 OFF");
            // The earlier capability check finishes after the newer status request.
            s.control.capabilities(FlashLinkCapabilities.parse(
                    "CAPABILITIES/1 windows host unavailable " + reason));
            s.control.poll();
            s.receive(Action.QUERY, "PRIVACY/1 OFF");
            assert !s.control.canToggle() && !s.control.needsCapabilityRefresh(State.OFF, 2000);
            s.control.poll();
            s.receive(Action.QUERY, "PRIVACY/1 OFF");
            assert s.control.needsCapabilityRefresh(State.OFF, 4000);
            s.control.menu(false);
            assert !s.control.needsCapabilityRefresh(State.OFF, 8000);
            s.control.menu(true);
            s.receive(Action.QUERY, "PRIVACY/1 OFF");
            s.control.capabilities(ready);
            assert s.control.canToggle() && !s.control.needsCapabilityRefresh(State.OFF, 8000);
            s.control.capabilities(null);
            assert s.control.canToggle() && !s.control.needsCapabilityRefresh(State.OFF, 8000);
        }
        Screen setup = new Screen();
        setup.control.menu(true);
        setup.receive(Action.QUERY, "PRIVACY/1 UNAVAILABLE 驱动已安装，请先重启电脑。");
        setup.control.capabilities(FlashLinkCapabilities.parse("CAPABILITIES/1 windows host unavailable unavailable"));
        assert setup.control.reason().contains("重启电脑");

        Screen paused = new Screen();
        paused.control.menu(true);
        paused.receive(Action.QUERY, "PRIVACY/1 OFF");
        paused.control.set(true);
        paused.control.foreground(false);
        paused.control.foreground(true);
        paused.receive(Action.ON, "PRIVACY/1 ON");
        assert paused.control.state() == State.CHECKING && paused.control.notice() == Notice.UNCERTAIN;
        paused.control.poll();
        paused.receive(Action.QUERY, "PRIVACY/1 ON");
        assert paused.control.state() == State.ON;
        paused.control.leave(true);
        paused.control.foreground(false);
        paused.control.capabilities(ready);
        paused.receive(Action.LEAVE_LOCK, "PRIVACY/1 LEAVING");
        assert paused.exits == 1 && paused.confirmed && !paused.control.canPoll();
    }

    public static void main(String[] args) throws IOException {
        authenticatedCapabilities();
        capabilityRefreshWhileOpen();
        checkHiddenPolling();
        firstEnableFailed();
        unexpectedRestore();
        confirmationLoss();
        Screen s = new Screen();
        s.control.menu(true);
        assert s.requests.get(0) == Action.QUERY && !s.control.canToggle();
        s.receive(Action.QUERY, "PRIVACY/1 OFF");
        assert s.control.state() == State.OFF && s.control.canToggle();
        s.control.poll();
        s.control.set(true);
        s.control.set(true);
        s.control.poll();
        s.receive(Action.QUERY, "PRIVACY/1 OFF"); // A stale poll returned after the tap.
        assert s.requests.size() == 3 && !s.control.canToggle() && s.control.state() == State.PREPARING;
        s.receive(Action.ON, "PRIVACY/1 PREPARING");
        assert !s.control.canToggle();
        s.control.poll();
        s.receive(Action.QUERY, "PRIVACY/1 ON");
        assert s.control.state() == State.ON && s.control.canToggle();
        s.control.set(false);
        s.control.complete(Action.OFF, null); // Unknown result after loss of connectivity.
        assert !s.control.canToggle() && s.control.state() == State.UNAVAILABLE;
        s.control.menu(false);
        int sent = s.requests.size();
        assert s.control.notice() == Notice.NONE && s.control.pollDelayMs() == 10000;
        s.control.menu(true);
        s.receive(Action.QUERY, "PRIVACY/1 UNAVAILABLE 请先在电脑上允许安装显示驱动。");
        assert !s.control.canToggle() && s.control.reason().contains("显示驱动");
        s.control.poll();
        s.receive(Action.QUERY, "NO");
        s.control.poll();
        assert s.control.state() == State.LEGACY && !s.control.canToggle();
        assert s.requests.size() == sent + 2;
        for (boolean lock : new boolean[]{true, false}) {
            Screen exiting = new Screen();
            exiting.control.menu(true);
            exiting.control.leave(lock);
            exiting.control.leave(!lock);
            exiting.receive(Action.QUERY, "PRIVACY/1 ON");
            Action action = lock ? Action.LEAVE_LOCK : Action.LEAVE_RESTORE;
            assert exiting.requests.size() == 2 && exiting.requests.get(1) == action;
            assert exiting.control.leaving() && exiting.exits == 0;
            if (lock) exiting.receive(action, "PRIVACY/1 LEAVING");
            else exiting.control.complete(action, null);
            exiting.control.complete(action, null); // Timer after an acknowledgement.
            exiting.receive(action, "PRIVACY/1 LEAVING"); // Late ack after finishing.
            assert exiting.exits == 1 && exiting.confirmed == lock;
        }
        Screen stopped = new Screen();
        stopped.control.leave(true);
        stopped.control.close(); // Activity or transport stopped while LEAVE was in flight.
        stopped.control.complete(Action.LEAVE_LOCK, null);
        stopped.receive(Action.LEAVE_LOCK, "PRIVACY/1 LEAVING");
        assert stopped.exits == 0;
        for (String invalid : new String[]{"PRIVACY/1 ON", "PRIVACY/1 ON extra\n", "OK\n",
                "PRIVACY/1 UNAVAILABLE \n", new String(new char[520]) + "\n"}) {
            try { parse(invalid); throw new AssertionError("malformed reply accepted"); }
            catch (IOException expected) {}
        }
    }
}
