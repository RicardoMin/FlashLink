// SPDX-License-Identifier: GPL-3.0-only
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <functional>
#include <limits>
#include <memory>
#include <string>
#include <thread>
#include <vector>

#include "input_batch.h"
#include "mouse_left_button.h"
#include "thread_safe.h"

using namespace std::chrono_literals;

#define CHECK(expr) do { \
  if (!(expr)) { \
    std::fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__, __LINE__, #expr); \
    std::exit(1); \
  } \
} while (0)

static void test_event_instant_wakeup() {
  auto images = std::make_shared<safe::event_t<int>>();
  auto bitrate = std::make_shared<safe::event_t<int>>();
  auto idr = std::make_shared<safe::event_t<bool>>();

  auto wake = [weak = std::weak_ptr<safe::event_t<int>>(images)]() {
    if (auto target = weak.lock()) {
      target->wake();
    }
  };
  auto g1 = bitrate->on_raise(wake);
  auto g2 = idr->on_raise(wake);

  auto pred = [&]() {
    return bitrate->peek() || idr->peek();
  };

  std::atomic<bool> started {false};
  std::thread raiser([&]() {
    while (!started.load(std::memory_order_acquire)) {
      std::this_thread::yield();
    }
    std::this_thread::sleep_for(5ms);
    bitrate->raise(12000);
  });

  started.store(true, std::memory_order_release);
  const auto t0 = std::chrono::steady_clock::now();
  auto img = images->pop(500ms, pred);
  const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
    std::chrono::steady_clock::now() - t0
  );
  raiser.join();

  CHECK(!img.has_value());
  CHECK(elapsed < 100ms);
  auto req = bitrate->try_pop();
  CHECK(req.has_value() && *req == 12000);
  CHECK(!bitrate->peek());

  // Raising stop() must also wake listeners immediately.
  std::thread stopper([&]() {
    std::this_thread::sleep_for(5ms);
    idr->stop();
  });
  const auto t1 = std::chrono::steady_clock::now();
  auto img2 = images->pop(500ms, [&]() { return !idr->running(); });
  const auto elapsed2 = std::chrono::duration_cast<std::chrono::milliseconds>(
    std::chrono::steady_clock::now() - t1
  );
  stopper.join();
  CHECK(!img2.has_value());
  CHECK(elapsed2 < 100ms);
  CHECK(!idr->running());
}

static void test_wake_guard_lifetime() {
  safe::event_t<int> src;
  std::atomic<int> calls {0};
  {
    auto guard = src.on_raise([&]() { calls.fetch_add(1, std::memory_order_relaxed); });
    src.raise(1);
    CHECK(calls.load() == 1);
    auto moved = std::move(guard);
    src.raise(2);
    CHECK(calls.load() == 2);
  }
  // Guard has been destroyed; callback must no longer be invoked.
  src.raise(3);
  CHECK(calls.load() == 2);
}

static void test_concurrent_wake_no_missed_wakeup() {
  auto images = std::make_shared<safe::event_t<int>>();
  auto ctrl = std::make_shared<safe::event_t<int>>();
  auto guard = ctrl->on_raise([weak = std::weak_ptr<safe::event_t<int>>(images)]() {
    if (auto target = weak.lock()) {
      target->wake();
    }
  });

  constexpr int kRounds = 200;
  std::atomic<int> received {0};
  std::thread consumer([&]() {
    while (received.load(std::memory_order_acquire) < kRounds) {
      (void) images->pop(200ms, [&]() { return ctrl->peek(); });
      if (auto v = ctrl->try_pop()) {
        received.fetch_add(1, std::memory_order_release);
      }
    }
  });

  for (int i = 1; i <= kRounds; ++i) {
    ctrl->raise(i);
    while (received.load(std::memory_order_acquire) < i) {
      std::this_thread::yield();
    }
  }
  consumer.join();
  CHECK(received.load() == kRounds);
}

static void test_left_button_ordering() {
  auto a = std::make_shared<int>(1);
  auto b = std::make_shared<int>(2);
  std::string events;
  input::mouse_left_button_t left {[&](bool release) { events += release ? 'U' : 'D'; }};
  std::vector<std::function<void()>> timers;
  auto schedule = [&](auto finish, auto delay) {
    CHECK(delay == 10ms);
    timers.emplace_back(finish);
  };

  // Two taps before the worker can run its first timer must be two clicks.
  left.press(a);
  left.release(a, true, schedule);
  left.press(a);
  left.release(a, true, schedule);
  CHECK(events == "DUD" && timers.size() == 2);
  timers[0]();
  CHECK(events == "DUD" && left.pending_for(a));
  timers[1]();
  CHECK(events == "DUDU");

  // Flush a pending UP before moving the shared cursor, never during a drag.
  events.clear();
  left.press(a);
  left.flush();
  CHECK(events == "D");
  left.release(a, true, schedule);
  left.flush();
  events += 'M';
  timers.at(2)();
  CHECK(events == "DUM");

  // The same viewer can issue a right click before the delayed left UP.
  events.clear();
  left.press(a);
  left.release(a, true, schedule);
  CHECK(left.pending_for(a) && !left.pending_for(b) && events == "D");
  events += 'R';
  timers.at(3)();
  CHECK(events == "DRU");

  // Reset, backend refresh, and stale timers cannot strand or steal a press.
  events.clear();
  left.press(a);
  left.release(a, true, schedule);
  left.reset(a);
  CHECK(events == "DU");
  left.press(b);
  left.reset(a);
  left.release(a, false, schedule);
  timers.at(4)();
  CHECK(events == "DUD");
  left.release(b, true, schedule);
  left.reset();
  CHECK(events == "DUDU");
  left.press(a);
  timers.at(5)();
  CHECK(events == "DUDUD");
  left.release(a, false, schedule);  // Relative input has no grace period.
  CHECK(events == "DUDUDU" && timers.size() == 6);

  // One viewer leaves while the next already has an UP pending.
  events.clear();
  left.press(a);
  left.release(a, true, schedule);
  left.press(b);
  left.release(b, true, schedule);
  left.reset(a);
  timers.at(6)();
  CHECK(events == "DUD" && left.pending_for(b));
  timers.at(7)();
  CHECK(events == "DUDU");
}

static void test_scroll_batching() {
  // A full tick must reach the OS before the partial reverse step.
  CHECK(!input::batch_scroll(120, -30));
  CHECK(!input::batch_scroll(-120, 30));
  CHECK(!input::batch_scroll(120, -120));
  CHECK(input::batch_scroll(30, 90) == 120);
  CHECK(input::batch_scroll(-30, -90) == -120);
  CHECK(input::batch_scroll(32760, 7) == 32767);
  CHECK(input::batch_scroll(-32760, -8) == -32768);
  CHECK(!input::batch_scroll(32767, 1));
  CHECK(!input::batch_scroll(-32768, -1));
}

static void test_signed_16bit_overflow_contract() {
  // Mirrors the relative mouse batching contract:
  // __builtin_add_overflow returns true iff signed 16-bit overflow occurs.
  auto overflows = [](short a, short b, short &out) {
    return __builtin_add_overflow(a, b, &out);
  };

  short sum = 0;
  CHECK(!overflows(10, 20, sum) && sum == 30);
  CHECK(!overflows(-120, 45, sum) && sum == -75);
  CHECK(!overflows(32767, 0, sum) && sum == 32767);
  CHECK(!overflows(-32768, 0, sum) && sum == -32768);
  CHECK(overflows(32760, 20, sum));
  CHECK(overflows(-32760, -20, sum));
  CHECK(overflows(32767, 1, sum));
  CHECK(overflows(-32768, -1, sum));
}

int main() {
  test_event_instant_wakeup();
  test_wake_guard_lifetime();
  test_concurrent_wake_no_missed_wakeup();
  test_left_button_ordering();
  test_scroll_batching();
  test_signed_16bit_overflow_contract();
  std::printf("host-fastpath tests passed\n");
  return 0;
}
