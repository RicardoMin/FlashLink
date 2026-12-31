// SPDX-License-Identifier: GPL-3.0-only
#pragma once

#include <chrono>
#include <cstdint>
#include <memory>

namespace input {
  // The desktop has one left button. Its physical state belongs to the
  // sender of DOWN, even during Moonlight's short right-click grace period.
  // All methods and timer callbacks run on the same input worker.
  template<class Emit>
  class mouse_left_button_t {
  public:
    explicit mouse_left_button_t(Emit sink): send(sink) {}

    void press(const std::shared_ptr<void> &source) {
      flush();
      if (state != up && !owner.expired()) {
        return;
      }
      reset();
      owner = source;
      state = down;
      send(false);
    }

    void release(const std::shared_ptr<void> &source, bool absolute, auto schedule) {
      if (state != down || owner.lock() != source) {
        return;
      }
      if (!absolute) {
        reset();
        return;
      }
      state = pending;
      // A flush can be followed by a new DOWN and UP before this timer runs.
      schedule([this, ticket = ++generation] {
        if (ticket == generation) {
          flush();
        }
      }, std::chrono::milliseconds(10));
    }

    bool pending_for(const std::shared_ptr<void> &source) const {
      return state == pending && owner.lock() == source;
    }

    void flush() {
      if (state == pending) {
        reset();
      }
    }

    void reset(const std::shared_ptr<void> &source = {}) {
      if (state != up && (!source || owner.lock() == source)) {
        state = up;
        owner.reset();
        send(true);
      }
    }

  private:
    Emit send;
    std::weak_ptr<void> owner;
    enum { up, down, pending } state = up;
    std::uint64_t generation {};
  };
}  // namespace input
