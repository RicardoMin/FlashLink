/**
 * @file src/platform/macos/av_img_t.h
 * @brief Capture pool slot backed by a Core Video pixel buffer.
 */
#pragma once

#include <cstdint>
#include <limits>

#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>

#include "src/platform/common.h"

namespace platf {
  // Readers share the image itself. Only replace its buffer after the capture
  // loop has reclaimed the slot from every consumer.
  struct av_img_t: img_t {
    ~av_img_t() override {
      release();
    }

    // Borrowed until the next assignment. FFmpeg takes its own reference.
    [[nodiscard]] CVPixelBufferRef pixel_buffer() const noexcept {
      return pixel_;
    }

    // Called from AVCaptureVideoDataOutput's didOutput callback for delivered
    // video frames. Only the image is used downstream, never sample metadata.
    [[nodiscard]] bool assign(CMSampleBufferRef sample) noexcept {
      // The accessor returns null on error, including invalidated samples.
      // A separate validity query cannot protect against concurrent invalidation.
      auto pixel = sample ? CMSampleBufferGetImageBuffer(sample) : nullptr;
      if (!pixel) {
        return false;
      }
      if (pixel == pixel_) {
        return true;
      }

      const auto w = CVPixelBufferGetWidth(pixel);
      const auto h = CVPixelBufferGetHeight(pixel);
      constexpr auto limit = std::numeric_limits<std::int32_t>::max();
      if (!w || !h || w > limit || h > limit) {
        return false;
      }

      // Only software encoding reads CPU memory. Never map VideoToolbox
      // surfaces or treat their two planes as a contiguous byte buffer.
      void *base = nullptr;
      std::size_t stride = 0;
      int pitch;
      switch (CVPixelBufferGetPixelFormatType(pixel)) {
        case kCVPixelFormatType_32BGRA:
          pitch = 4;
          if (CVPixelBufferLockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
            return false;
          }
          base = CVPixelBufferGetBaseAddress(pixel);
          stride = CVPixelBufferGetBytesPerRow(pixel);
          if (!base || stride < w * pitch || stride > limit) {
            CVPixelBufferUnlockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly);
            return false;
          }
          break;
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
          pitch = 1;
          break;
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
          pitch = 2;
          break;
        default:
          return false;
      }

      CVPixelBufferRetain(pixel);
      release();
      pixel_ = pixel;
      data = static_cast<std::uint8_t *>(base);
      width = static_cast<std::int32_t>(w);
      height = static_cast<std::int32_t>(h);
      row_pitch = static_cast<std::int32_t>(stride);
      pixel_pitch = pitch;
      return true;
    }

  private:
    void release() noexcept {
      if (pixel_) {
        if (data) {
          CVPixelBufferUnlockBaseAddress(pixel_, kCVPixelBufferLock_ReadOnly);
        }
        CVPixelBufferRelease(pixel_);
      }
    }

    CVPixelBufferRef pixel_ {};
  };
}  // namespace platf
