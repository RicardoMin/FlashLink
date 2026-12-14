// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import java.util.UUID;
import java.util.concurrent.Executor;
import java.util.function.Consumer;
import java.util.function.ObjLongConsumer;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/** Delivers a shortcut preview once and keeps the computer's recording session alive until confirmation. */
final class FlashLinkShortcutCapture {
    private static final int POLL_MS = 700;
    private static final Pattern OK = Pattern.compile("SHORTCUT/1 OK ([0-9]{1,3}) ([0-9]{1,2})");

    interface Request {
        String exchange(String message) throws Exception;
    }

    static final class Result {
        final int vk;
        final byte modifiers;
        final String error;

        private Result(int vk, byte modifiers, String error) {
            this.vk = vk;
            this.modifiers = modifiers;
            this.error = error;
        }

        private Result(String error) {
            this(FlashLinkVirtualKeyboardLayout.VK_NONE, (byte) 0, error);
        }
    }

    // Serialize start, poll and cancel so a quick stop cannot overtake an in-flight start.
    private final Executor worker;
    private final ObjLongConsumer<Runnable> postDelayed;
    private final Consumer<Runnable> removeCallbacks;
    private final Request request;
    private final Consumer<Result> listener;
    private final String token = UUID.randomUUID().toString().replace("-", "");
    private final Runnable poll = () -> send("poll");
    private volatile boolean finished;
    private boolean sent; // Worker only.
    private boolean previewDelivered;

    FlashLinkShortcutCapture(Executor worker, ObjLongConsumer<Runnable> postDelayed,
                              Consumer<Runnable> removeCallbacks, Request request, Consumer<Result> listener) {
        this.worker = worker;
        this.postDelayed = postDelayed;
        this.removeCallbacks = removeCallbacks;
        this.request = request;
        this.listener = listener;
    }

    void start() {
        send("start");
    }

    void stop() {
        finish(null, true);
    }

    private String exchange(String action) {
        try {
            return request.exchange("FLASHLINK_SHORTCUT/1 " + action + " " + token);
        } catch (Exception unavailable) {
            return null;
        }
    }

    private void send(String action) {
        worker.execute(() -> {
            if (finished) return;
            sent = true;
            String reply = exchange(action);
            if (!finished) postDelayed.accept(() -> receive(reply), 0);
        });
    }

    private void receive(String reply) {
        if (finished) return;
        if ("SHORTCUT/1 WAIT".equals(reply)) {
            postDelayed.accept(poll, POLL_MS);
            return;
        }
        Result result;
        if ("NO".equals(reply)) {
            result = new Result("请更新 Windows 端后再从电脑录制。");
        } else if ("SHORTCUT/1 CANCELLED".equals(reply)) {
            result = new Result("电脑已取消录制。");
        } else if ("SHORTCUT/1 BUSY".equals(reply)) {
            result = new Result("电脑正忙，请稍后重试。");
        } else if ("SHORTCUT/1 UNAVAILABLE".equals(reply)) {
            result = new Result("电脑暂时无法录制快捷键。");
        } else {
            Matcher match = OK.matcher(reply == null ? "" : reply);
            if (!match.matches()) {
                // The request may have reached the computer even if its reply was lost.
                finish(new Result("未收到有效的录制结果，请重试。"), true);
                return;
            }
            int vk = Integer.parseInt(match.group(1));
            byte modifiers = Byte.parseByte(match.group(2));
            if (!FlashLinkCustomKeys.supported(vk, modifiers)) {
                finish(new Result("暂不支持这个按键，请换一个。"), true);
                return;
            }
            // The same OK may be returned on every poll until the phone closes the preview.
            postDelayed.accept(poll, POLL_MS);
            if (!previewDelivered) {
                previewDelivered = true;
                listener.accept(new Result(vk, modifiers, null));
            }
            return;
        }
        finish(result, false);
    }

    private void finish(Result result, boolean cancel) {
        if (finished) return;
        finished = true;
        removeCallbacks.accept(poll);
        if (cancel) worker.execute(() -> {
            if (sent) exchange("cancel");
        });
        if (result != null) listener.accept(result);
    }
}
