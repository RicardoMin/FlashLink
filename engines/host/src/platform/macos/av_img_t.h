/**
 * @file src/platform/macos/av_img_t.h
 * @brief Capture image backed by a locked Core Video buffer.
 */
#pragma once

#include <cstdint>
#include <limits>
#include <utility>

#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>

#include "src/platform/common.h"

namespace platf {
  // The image pool already shares the whole image with all its consumers.
  // Only replace the sample after the capture loop has reclaimed the image.
  struct av_img_t: img_t {
    ~av_img_t() override {
      release(sample_, pixel_);
    }

    // Borrowed until the next assign(). Encoders must take their own reference.
    [[nodiscard]] CVPixelBufferRef pixel_buffer() const noexcept {
      return pixel_;
    }

    [[nodiscard]] bool assign(CMSampleBufferRef sample) noexcept {
      if (!sample || !CMSampleBufferIsValid(sample) || !CMSampleBufferDataIsReady(sample)) {
        return false;
      }

      auto pixel = CMSampleBufferGetImageBuffer(sample);
      if (!pixel) {
        return false;
      }
      if (pixel == pixel_) {
        // A different sample can refer to an already locked image.
        CFRetain(sample);
        CFRelease(std::exchange(sample_, sample));
        return true;
      }

      int pitch;
      switch (CVPixelBufferGetPixelFormatType(pixel)) {
        case kCVPixelFormatType_32BGRA:
          pitch = 4;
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

      const auto w = CVPixelBufferGetWidth(pixel);
      const auto h = CVPixelBufferGetHeight(pixel);
      constexpr auto limit = std::numeric_limits<std::int32_t>::max();
      if (!w || !h || w > limit || h > limit ||
          CVPixelBufferLockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
        return false;
      }

      // For bi-planar VideoToolbox input the generic base address may be null
      // or describe the plane layout. Expose the actual luma plane to img_t.
      const bool planar = pitch != 4;
      auto base = planar ? CVPixelBufferGetBaseAddressOfPlane(pixel, 0) : CVPixelBufferGetBaseAddress(pixel);
      const auto stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(pixel, 0) : CVPixelBufferGetBytesPerRow(pixel);
      if (!base || stride < w * pitch || stride > limit) {
        CVPixelBufferUnlockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly);
        return false;
      }

      CFRetain(sample);
      auto old_sample = std::exchange(sample_, sample);
      auto old_pixel = std::exchange(pixel_, pixel);
      data = static_cast<std::uint8_t *>(base);
      width = static_cast<std::int32_t>(w);
      height = static_cast<std::int32_t>(h);
      row_pitch = static_cast<std::int32_t>(stride);
      pixel_pitch = pitch;
      release(old_sample, old_pixel);
      return true;
    }

  private:
    static void release(CMSampleBufferRef sample, CVPixelBufferRef pixel) noexcept {
      if (sample) {
        CVPixelBufferUnlockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly);
        CFRelease(sample);
      }
    }

    CMSampleBufferRef sample_ {};  ///< Owns the image while the pool slot is in use.
    CVPixelBufferRef pixel_ {};  ///< Borrowed from sample_ and locked for read-only access.
  };
}  // namespace platf
