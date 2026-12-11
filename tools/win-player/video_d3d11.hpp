// SPDX-License-Identifier: GPL-3.0-only
#pragma once

#include <windows.h>
#include <d3d11.h>
#include <dxgi1_2.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mftransform.h>
#include <wrl/client.h>

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <functional>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

struct VideoRect {
    int left = 0;
    int top = 0;
    int width = 1;
    int height = 1;
};

class D3D11VideoRenderer {
public:
    D3D11VideoRenderer() = default;
    ~D3D11VideoRenderer();

    static int probe_supported_video_formats();

    bool initialize(HWND hwnd, int video_format, int width, int height, int fps,
                    std::function<void()> on_first_frame,
                    std::function<void(const std::string&)> on_fatal_error = nullptr);
    void shutdown();
    void resize(int client_width, int client_height);
    int submit_frame(const uint8_t* data, size_t size, int64_t pts_hns, bool is_idr);
    VideoRect current_video_rect() const;

private:
    enum class OutputResult {
        GotFrame,
        NeedMoreInput,
        StreamChange,
        Error,
    };

    bool create_device_and_swapchain(HWND hwnd, int width, int height);
    bool create_video_processor(int in_width, int in_height, int out_width, int out_height);
    bool create_decoder(int video_format, int width, int height, int fps, bool software_only = false);
    void teardown_decoder_only();
    bool recover_decoder();
    bool configure_decoder_types(bool hw_enabled);
    bool configure_output_type();
    OutputResult process_one_output_locked();
    bool drain_and_render();
    void async_event_loop(Microsoft::WRL::ComPtr<IMFMediaEventGenerator> event_gen);
    bool render_texture(ID3D11Texture2D* tex, UINT subresource_index, int src_width, int src_height);
    bool upload_nv12_and_render(const uint8_t* src, DWORD len, int src_width, int src_height, int stride);
    void release_swapchain_views();
    bool apply_pending_resize();
    int input_failed();

    std::mutex lifecycle_mutex_;
    std::mutex mutex_;
    std::atomic<SIZE> window_size_{SIZE{0, 0}};
    std::atomic<SIZE> content_size_{SIZE{1920, 1080}};
    unsigned consecutive_input_failures_ = 0; // Moonlight serializes decode submissions.
    HWND hwnd_ = nullptr;
    int video_format_ = 0;
    int stream_width_ = 1920;
    int stream_height_ = 1080;
    int stream_fps_ = 60;
    int client_width_ = 1280;
    int client_height_ = 720;
    int decoded_width_ = 1920;
    int decoded_height_ = 1080;
    int decoded_stride_ = 1920;
    bool hw_decoder_ = false;
    bool mf_started_ = false;
    std::atomic<bool> shutting_down_{false};
    std::atomic<bool> fatal_error_{false};
    std::atomic<int> recovery_attempts_{0};
    std::atomic<bool> first_frame_emitted_{false};
    std::function<void()> on_first_frame_;
    std::function<void(const std::string&)> on_fatal_error_;

    Microsoft::WRL::ComPtr<ID3D11Device> device_;
    Microsoft::WRL::ComPtr<ID3D11DeviceContext> context_;
    Microsoft::WRL::ComPtr<ID3D11VideoDevice> video_device_;
    Microsoft::WRL::ComPtr<ID3D11VideoContext> video_context_;
    Microsoft::WRL::ComPtr<IDXGISwapChain1> swapchain_;
    Microsoft::WRL::ComPtr<ID3D11VideoProcessorEnumerator> vp_enum_;
    Microsoft::WRL::ComPtr<ID3D11VideoProcessor> vp_;
    Microsoft::WRL::ComPtr<ID3D11VideoProcessorOutputView> vp_output_view_;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> staging_nv12_;
    int staging_width_ = 0;
    int staging_height_ = 0;
    int vp_in_width_ = 0;
    int vp_in_height_ = 0;
    int vp_out_width_ = 0;
    int vp_out_height_ = 0;

    Microsoft::WRL::ComPtr<IMFDXGIDeviceManager> dxgi_manager_;
    UINT dxgi_reset_token_ = 0;
    Microsoft::WRL::ComPtr<IMFTransform> decoder_;
    Microsoft::WRL::ComPtr<IMFMediaEventGenerator> decoder_event_gen_;
    Microsoft::WRL::ComPtr<IMFShutdown> decoder_shutdown_;
    std::atomic<bool> is_async_{false};
    std::mutex async_mutex_;
    std::condition_variable async_cv_;
    size_t need_input_count_ = 0;
    bool async_error_ = false;
    std::atomic<bool> async_stopping_{false};
    std::thread async_event_thread_;
    DWORD input_stream_id_ = 0;
    DWORD output_stream_id_ = 0;
    MFT_OUTPUT_STREAM_INFO output_info_{};
    bool decoder_provides_samples_ = false;
    std::vector<uint8_t> frame_scratch_;
};
