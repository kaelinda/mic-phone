#include "MicPhoneFeed.h"
#include "PlaybackBuffer.hpp"
#include "RenderStats.h"

#include <CoreAudio/CoreAudio.h>
#include <CoreAudio/HostTime.h>
#include <CoreFoundation/CoreFoundation.h>
#include <algorithm>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <new>

using micphone::PlaybackBuffer;

struct MPFeed {
    AudioDeviceID device = kAudioObjectUnknown;
    AudioDeviceIOProcID proc = nullptr;
    std::atomic<uint64_t> lastCallback{0};
    std::atomic<bool> failed{false};
    PlaybackBuffer buffer;
    micphone::RenderStats stats;
};

namespace {
static_assert(std::atomic<bool>::is_always_lock_free);
constexpr auto global = kAudioObjectPropertyScopeGlobal;
constexpr auto output = kAudioObjectPropertyScopeOutput;

// The device probe runs only on the management path. Never format messages in render().
struct Inspection {
    char *description;
    uint32_t capacity;

    void describe(const char *format, ...) const __attribute__((format(printf, 2, 3))) {
        if (!description || !capacity) return;
        char line[512]{};
        va_list args;
        va_start(args, format);
        std::vsnprintf(line, sizeof(line), format, args);
        va_end(args);
        auto length = std::min<size_t>(capacity - 1, std::strlen(line));
        while (length && (line[length] & 0xc0) == 0x80) --length;
        std::memcpy(description, line, length);
        description[length] = 0;
    }

    bool check(const char *step, OSStatus status, UInt32 size, UInt32 expected) const {
        if (status != noErr) {
            const auto bits = static_cast<UInt32>(status);
            char code[5]{};
            for (int i = 0; i < 4; ++i) {
                const auto c = (bits >> (24 - i * 8)) & 0xff;
                if (c < 32 || c > 126) {
                    describe("%s失败，OSStatus %d", step, status);
                    return false;
                }
                code[i] = static_cast<char>(c);
            }
            describe("%s失败，OSStatus %d ('%s')", step, status, code);
            return false;
        }
        if (size == expected) return true;
        describe("%s返回 %u 字节，预期 %u 字节", step, size, expected);
        return false;
    }

    template<class T>
    bool read(const char *step, AudioObjectID object, AudioObjectPropertySelector selector, T &value,
              AudioObjectPropertyScope scope = global, CFStringRef uid = nullptr) const {
        const AudioObjectPropertyAddress address{selector, scope, kAudioObjectPropertyElementMain};
        UInt32 size = sizeof(value);
        const auto status = AudioObjectGetPropertyData(object, &address, uid ? sizeof(uid) : 0,
                                                        uid ? &uid : nullptr, &size, &value);
        return check(step, status, size, sizeof(value));
    }
};

// Never select the default output, even when the driver is missing or malformed.
AudioDeviceID findFeed(Inspection log = {}) {
    const auto uid = CFSTR("local.micphone.feed");
    AudioDeviceID device = kAudioObjectUnknown;
    if (!log.read("查询 local.micphone.feed", kAudioObjectSystemObject,
                  kAudioHardwarePropertyTranslateUIDToDevice, device, global, uid))
        return kAudioObjectUnknown;
    if (device == kAudioObjectUnknown) {
        log.describe("Core Audio 未注册 local.micphone.feed（设备 ID 为 0）");
        return kAudioObjectUnknown;
    }
    CFStringRef actual = nullptr;
    if (!log.read("读取设备 UID", device, kAudioDevicePropertyDeviceUID, actual))
        return kAudioObjectUnknown;
    if (!actual) {
        log.describe("设备 ID %u 的 UID 为空", device);
        return kAudioObjectUnknown;
    }
    const bool matches = CFEqual(actual, uid);
    CFRelease(actual);
    if (!matches) {
        log.describe("设备 ID %u 的 UID 不匹配，预期 local.micphone.feed", device);
        return kAudioObjectUnknown;
    }

    const auto flag = [&](const char *step, AudioObjectPropertySelector selector, bool expected,
                          AudioObjectPropertyScope scope = global) {
        UInt32 value = 0;
        if (!log.read(step, device, selector, value, scope)) return false;
        if ((value != 0) == expected) return true;
        log.describe("%s异常，实际 %u，预期 %d", step, value, expected);
        return false;
    };
    UInt32 transport = 0;
    if (!flag("设备在线状态", kAudioDevicePropertyDeviceIsAlive, true) ||
        !flag("设备隐藏状态", kAudioDevicePropertyIsHidden, true) ||
        !log.read("读取设备类型", device, kAudioDevicePropertyTransportType, transport))
        return kAudioObjectUnknown;
    if (transport != kAudioDeviceTransportTypeVirtual) {
        log.describe("传输类型 0x%08x，预期虚拟设备", transport);
        return kAudioObjectUnknown;
    }
    if (!flag("允许作为默认输出", kAudioDevicePropertyDeviceCanBeDefaultDevice, false, output) ||
        !flag("允许作为系统提示音输出", kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, false, output))
        return kAudioObjectUnknown;

    const auto streams = [&](const char *step, AudioObjectPropertyScope scope, UInt32 expected) {
        const AudioObjectPropertyAddress address{kAudioDevicePropertyStreams, scope, kAudioObjectPropertyElementMain};
        UInt32 size = 0;
        const auto status = AudioObjectGetPropertyDataSize(device, &address, 0, nullptr, &size);
        return log.check(step, status, size, expected);
    };
    AudioStreamID stream = kAudioObjectUnknown;
    AudioStreamBasicDescription format{};
    if (!streams("输入流列表", kAudioObjectPropertyScopeInput, 0) ||
        !streams("输出流列表", output, sizeof(stream)) ||
        !log.read("读取输出流", device, kAudioDevicePropertyStreams, stream, output) ||
        !log.read("读取音频格式", stream, kAudioStreamPropertyVirtualFormat, format))
        return kAudioObjectUnknown;
    if (format.mFormatID != kAudioFormatLinearPCM || !(format.mFormatFlags & kAudioFormatFlagIsFloat) ||
        (format.mFormatFlags & kAudioFormatFlagIsBigEndian) || format.mSampleRate != PlaybackBuffer::sampleRate ||
        format.mChannelsPerFrame != 1 || format.mBytesPerFrame != sizeof(float) || format.mBitsPerChannel != 32) {
        log.describe("输出流格式不符，实际 %g Hz，%u 声道，%u 位，%u 字节/帧，ID 0x%08x，flags 0x%x。"
                     "预期 48000 Hz 单声道 Float32 小端 PCM",
                     format.mSampleRate, format.mChannelsPerFrame, format.mBitsPerChannel,
                     format.mBytesPerFrame, format.mFormatID, format.mFormatFlags);
        return kAudioObjectUnknown;
    }
    log.describe("local.micphone.feed 已就绪，设备 ID %u，输出流 ID %u，%g Hz 单声道 Float32",
                 device, stream, format.mSampleRate);
    return device;
}

OSStatus render(AudioDeviceID device, const AudioTimeStamp *, const AudioBufferList *, const AudioTimeStamp *,
                AudioBufferList *out, const AudioTimeStamp *, void *context) {
    auto &feed = *static_cast<MPFeed *>(context);
    if (device != feed.device || !out || out->mNumberBuffers != 1 || !out->mBuffers[0].mData ||
        out->mBuffers[0].mNumberChannels != 1 || !out->mBuffers[0].mDataByteSize ||
        out->mBuffers[0].mDataByteSize % sizeof(float) ||
        out->mBuffers[0].mDataByteSize > PlaybackBuffer::maxFrames * sizeof(float) || feed.failed.load()) {
        feed.failed.store(true);
        if (out) {
            for (UInt32 i = 0; i < out->mNumberBuffers; ++i) {
                const auto &buffer = out->mBuffers[i];
                if (buffer.mData) std::memset(buffer.mData, 0, buffer.mDataByteSize);
            }
        }
        return noErr;
    }
    auto &buffer = out->mBuffers[0];
    auto *samples = static_cast<float *>(buffer.mData);
    const uint32_t frames = buffer.mDataByteSize / sizeof(float);
    const auto trimmed = feed.buffer.render(samples, frames);
    feed.stats.add(samples, frames, trimmed);
    feed.lastCallback.store(AudioGetCurrentHostTime());
    return noErr;
}
} // namespace

bool MPFeedAvailable() { return findFeed() != kAudioObjectUnknown; }

bool MPFeedInspect(char *description, uint32_t capacity) {
    return findFeed({description, capacity}) != kAudioObjectUnknown;
}

MPFeed *MPFeedStart(int32_t *error) {
    const auto device = findFeed();
    if (device == kAudioObjectUnknown) {
        if (error) *error = kAudioHardwareBadDeviceError;
        return nullptr;
    }

    auto *feed = new (std::nothrow) MPFeed;
    if (!feed) {
        if (error) *error = kAudioHardwareUnspecifiedError;
        return nullptr;
    }
    feed->device = device;
    OSStatus status = AudioDeviceCreateIOProcID(device, render, feed, &feed->proc);
    if (status == noErr) {
        feed->lastCallback.store(AudioGetCurrentHostTime());
        status = AudioDeviceStart(device, feed->proc);
        if (status != noErr) AudioDeviceDestroyIOProcID(device, feed->proc);
    }
    if (error) *error = status;
    if (status == noErr) return feed;
    delete feed;
    return nullptr;
}

void MPFeedPush(MPFeed *feed, const uint8_t *bytes, uint32_t byteCount) {
    if (feed) feed->buffer.push(bytes, byteCount);
}

void MPFeedFlush(MPFeed *feed) {
    if (feed) feed->buffer.flush();
}

void MPFeedClear(MPFeed *feed) {
    if (feed) feed->buffer.clear();
}

MPFeedStats MPFeedGetStats(MPFeed *feed) {
    return feed ? feed->stats.snapshot() : MPFeedStats{};
}

bool MPFeedHealthy(MPFeed *feed) {
    if (!feed || feed->failed.load()) return false;
    const auto last = feed->lastCallback.load();
    return AudioGetCurrentHostTime() - last < AudioConvertNanosToHostTime(1000000000);
}

void MPFeedStop(MPFeed *feed) {
    if (!feed) return;
    feed->failed.store(true);
    AudioDeviceStop(feed->device, feed->proc);
    AudioDeviceDestroyIOProcID(feed->device, feed->proc);
    delete feed;
}
