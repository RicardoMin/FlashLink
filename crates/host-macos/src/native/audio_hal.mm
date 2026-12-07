// SPDX-License-Identifier: GPL-3.0-only
#import <AudioToolbox/AudioServices.h>
#import <CoreAudio/CoreAudio.h>
#include <stddef.h>
#include <stdint.h>
#include <vector>

namespace {

bool device_has_output_streams(AudioDeviceID device_id) {
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyStreams,
        kAudioDevicePropertyScopeOutput,
        kAudioObjectPropertyElementMain,
    };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(device_id, &addr, 0, nullptr, &size) != noErr) {
        return false;
    }
    return size > 0;
}

bool device_is_alive(AudioDeviceID device_id) {
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyDeviceIsAlive,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain,
    };
    UInt32 alive = 0;
    UInt32 size = sizeof(alive);
    if (AudioObjectGetPropertyData(device_id, &addr, 0, nullptr, &size, &alive) != noErr) {
        return false;
    }
    return alive != 0;
}

bool find_mute_address(AudioDeviceID device_id, AudioObjectPropertyAddress *out_addr) {
    for (UInt32 element : {static_cast<UInt32>(kAudioObjectPropertyElementMain), static_cast<UInt32>(1)}) {
        AudioObjectPropertyAddress addr = {
            kAudioDevicePropertyMute,
            kAudioDevicePropertyScopeOutput,
            element,
        };
        if (AudioObjectHasProperty(device_id, &addr)) {
            *out_addr = addr;
            return true;
        }
    }
    return false;
}

}  // namespace

extern "C" {

int32_t flashlink_mac_audio_default(uint32_t *device_id) {
    if (!device_id) {
        return -1;
    }
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain,
    };
    AudioDeviceID id = kAudioObjectUnknown;
    UInt32 size = sizeof(id);
    OSStatus status = AudioObjectGetPropertyData(
        kAudioObjectSystemObject, &addr, 0, nullptr, &size, &id);
    if (status != noErr || id == kAudioObjectUnknown) {
        return status != noErr ? static_cast<int32_t>(status) : -1;
    }
    *device_id = static_cast<uint32_t>(id);
    return 0;
}

int32_t flashlink_mac_audio_active(uint32_t *out_ids, size_t capacity, size_t *out_count) {
    if (!out_count) {
        return -1;
    }
    *out_count = 0;
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain,
    };
    UInt32 size = 0;
    OSStatus status = AudioObjectGetPropertyDataSize(
        kAudioObjectSystemObject, &addr, 0, nullptr, &size);
    if (status != noErr) {
        return static_cast<int32_t>(status);
    }
    size_t total = size / sizeof(AudioDeviceID);
    if (total == 0) {
        return 0;
    }
    std::vector<AudioDeviceID> devices(total);
    status = AudioObjectGetPropertyData(
        kAudioObjectSystemObject, &addr, 0, nullptr, &size, devices.data());
    if (status != noErr) {
        return static_cast<int32_t>(status);
    }
    size_t written = 0;
    for (AudioDeviceID id : devices) {
        if (!device_is_alive(id) || !device_has_output_streams(id)) {
            continue;
        }
        AudioObjectPropertyAddress mute_addr{};
        if (!find_mute_address(id, &mute_addr)) {
            continue;
        }
        Boolean settable = false;
        if (AudioObjectIsPropertySettable(id, &mute_addr, &settable) != noErr || !settable) {
            continue;
        }
        if (out_ids && written < capacity) {
            out_ids[written] = static_cast<uint32_t>(id);
        }
        ++written;
    }
    *out_count = written;
    return 0;
}

int32_t flashlink_mac_audio_get_mute(uint32_t device_id, int32_t *muted) {
    if (!muted) {
        return -1;
    }
    AudioObjectPropertyAddress addr{};
    if (!find_mute_address(static_cast<AudioDeviceID>(device_id), &addr)) {
        return -1;
    }
    UInt32 value = 0;
    UInt32 size = sizeof(value);
    OSStatus status = AudioObjectGetPropertyData(
        static_cast<AudioDeviceID>(device_id), &addr, 0, nullptr, &size, &value);
    if (status != noErr) {
        return static_cast<int32_t>(status);
    }
    *muted = value != 0 ? 1 : 0;
    return 0;
}

int32_t flashlink_mac_audio_set(uint32_t device_id, int32_t percent, int32_t muted) {
    AudioDeviceID id = static_cast<AudioDeviceID>(device_id);
    if (percent >= 0) {
        Float32 scalar = static_cast<Float32>(percent > 100 ? 100 : percent) / 100.0f;
        AudioObjectPropertyAddress virt_addr = {
            kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            kAudioDevicePropertyScopeOutput,
            kAudioObjectPropertyElementMain,
        };
        Boolean settable = false;
        if (AudioObjectHasProperty(id, &virt_addr) &&
            AudioObjectIsPropertySettable(id, &virt_addr, &settable) == noErr && settable) {
            OSStatus status = AudioObjectSetPropertyData(
                id, &virt_addr, 0, nullptr, sizeof(scalar), &scalar);
            if (status != noErr) {
                return static_cast<int32_t>(status);
            }
        } else {
            for (UInt32 ch : {static_cast<UInt32>(kAudioObjectPropertyElementMain), static_cast<UInt32>(1), static_cast<UInt32>(2)}) {
                AudioObjectPropertyAddress vol_addr = {
                    kAudioDevicePropertyVolumeScalar,
                    kAudioDevicePropertyScopeOutput,
                    ch,
                };
                Boolean ch_settable = false;
                if (AudioObjectHasProperty(id, &vol_addr) &&
                    AudioObjectIsPropertySettable(id, &vol_addr, &ch_settable) == noErr && ch_settable) {
                    AudioObjectSetPropertyData(id, &vol_addr, 0, nullptr, sizeof(scalar), &scalar);
                }
            }
        }
    }
    AudioObjectPropertyAddress mute_addr{};
    if (!find_mute_address(id, &mute_addr)) {
        return -1;
    }
    Boolean settable = false;
    if (AudioObjectIsPropertySettable(id, &mute_addr, &settable) != noErr || !settable) {
        return -1;
    }
    UInt32 value = muted != 0 ? 1 : 0;
    OSStatus status = AudioObjectSetPropertyData(
        id, &mute_addr, 0, nullptr, sizeof(value), &value);
    return status == noErr ? 0 : static_cast<int32_t>(status);
}

}  // extern "C"
