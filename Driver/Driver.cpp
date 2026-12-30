#include "Devices.hpp"
#include "AudioTimeline.hpp"
#include <mach/mach_time.h>
#include <cmath>
#include <cstring>
#include <mutex>

namespace micphone {
Device microphone{2, 3, true};
Device feed{4, 5, false};
AudioServerPlugInHostRef host = nullptr;

namespace {
AudioTimeline timeline;
std::mutex lifecycle; // Start/Stop only. The realtime callbacks never take this lock.
UInt64 epoch = 0;
UInt64 periodTicks = 0;
std::atomic<ULONG> references{0};

ULONG retain(void *self) {
    if (!valid(self)) return 0;
    return ++references;
}

ULONG release(void *self) {
    if (!valid(self)) return 0;
    ULONG value = references.load();
    while (value && !references.compare_exchange_weak(value, value - 1)) {}
    return value ? value - 1 : 0;
}

HRESULT query(void *self, REFIID type, LPVOID *result) {
    if (!result) return E_POINTER;
    *result = nullptr;
    if (!valid(self)) return E_NOINTERFACE;
    CFUUIDRef uuid = CFUUIDCreateFromUUIDBytes(nullptr, type);
    const bool supported = CFEqual(uuid, IUnknownUUID) || CFEqual(uuid, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(uuid);
    if (!supported) return E_NOINTERFACE;
    retain(self);
    *result = self;
    return S_OK;
}

OSStatus initialize(Driver self, AudioServerPlugInHostRef server) {
    if (!valid(self) || !server) return kAudioHardwareBadObjectError;
    mach_timebase_info_data_t tb{};
    if (mach_timebase_info(&tb) != KERN_SUCCESS || !tb.numer || !tb.denom) {
        return kAudioHardwareUnspecifiedError;
    }
    host = server;
    // Both endpoints keep a common epoch, even when the second one starts much later.
    periodTicks = 250000000ULL * tb.denom / tb.numer;
    epoch = mach_absolute_time();
    return noErr;
}

OSStatus create(Driver, CFDictionaryRef, const AudioServerPlugInClientInfo *, ID *) {
    return kAudioHardwareUnsupportedOperationError;
}
OSStatus destroy(Driver, ID) { return kAudioHardwareUnsupportedOperationError; }

OSStatus client(Driver self, ID id, const AudioServerPlugInClientInfo *) {
    return valid(self) && device(id) ? noErr : kAudioHardwareBadDeviceError;
}
OSStatus configuration(Driver self, ID id, UInt64, void *) {
    return valid(self) && device(id) ? noErr : kAudioHardwareBadDeviceError;
}

OSStatus start(Driver self, ID id, UInt32) {
    Device *d = device(id);
    if (!valid(self) || !d) return kAudioHardwareBadDeviceError;
    std::lock_guard<std::mutex> lock(lifecycle);
    if (!d->input && d->clients == 0) timeline.reset();
    ++d->clients;
    return noErr;
}

OSStatus stop(Driver self, ID id, UInt32) {
    Device *d = device(id);
    if (!valid(self) || !d) return kAudioHardwareBadDeviceError;
    std::lock_guard<std::mutex> lock(lifecycle);
    if (!d->clients) return kAudioHardwareIllegalOperationError;
    if (--d->clients == 0 && !d->input) timeline.reset();
    return noErr;
}

OSStatus timestamp(Driver self, ID id, UInt32, Float64 *sample, UInt64 *ticks,
                   UInt64 *seed) noexcept CA_REALTIME_API {
    if (!valid(self) || !device(id)) return kAudioHardwareBadDeviceError;
    if (!sample || !ticks || !seed || !periodTicks) return kAudioHardwareIllegalOperationError;
    const UInt64 periods = (mach_absolute_time() - epoch) / periodTicks;
    *sample = static_cast<Float64>(periods * periodFrames);
    *ticks = epoch + periods * periodTicks;
    *seed = 1;
    return noErr;
}

bool handles(const Device &d, UInt32 operation) {
    return operation == (d.input ? kAudioServerPlugInIOOperationReadInput : kAudioServerPlugInIOOperationWriteMix);
}

OSStatus willDo(Driver self, ID id, UInt32, UInt32 op, Boolean *supported, Boolean *inPlace) {
    Device *d = device(id);
    if (!valid(self) || !d) return kAudioHardwareBadDeviceError;
    if (supported) *supported = handles(*d, op);
    if (inPlace) *inPlace = true;
    return noErr;
}

OSStatus boundary(Driver self, ID id, UInt32, UInt32, UInt32,
                  const AudioServerPlugInIOCycleInfo *) noexcept CA_REALTIME_API {
    return valid(self) && device(id) ? noErr : kAudioHardwareBadDeviceError;
}

OSStatus process(Driver self, ID id, ID stream, UInt32, UInt32 op, UInt32 count,
                 const AudioServerPlugInIOCycleInfo *cycle, void *main, void *) noexcept CA_REALTIME_API {
    Device *d = device(id);
    if (!valid(self) || !d) return kAudioHardwareBadDeviceError;
    if (stream != d->stream) return kAudioHardwareBadStreamError;
    if (!handles(*d, op)) return kAudioHardwareUnsupportedOperationError;
    if (!count) return noErr;
    if (!cycle || !main) return kAudioHardwareIllegalOperationError;
    const double time = (d->input ? cycle->mInputTime : cycle->mOutputTime).mSampleTime;
    auto *samples = static_cast<float *>(main);
    // Host sample times can be negative during preroll. Leave enough headroom for
    // offsets and use only the range where Float64 represents individual frames.
    if (!std::isfinite(time) || std::abs(time) >= 0x1p53 ||
        !d->active || !d->clients || !feed.active || !feed.clients) {
        if (d->input) std::memset(samples, 0, count * sizeof(float));
        return noErr;
    }
    // Tiny errors just below an integer must not look like a one-frame gap.
    const auto first = static_cast<int64_t>(std::round(time));
    if (d->input) timeline.read(first, count, samples);
    else timeline.write(first, count, samples);
    return noErr;
}

AudioServerPlugInDriverInterface methods{
    nullptr, query, retain, release, initialize, create, destroy, client, client,
    configuration, configuration, has, settable, size, get, set,
    start, stop, timestamp, willDo, boundary, process, boundary
};
}
AudioServerPlugInDriverInterface *interface = &methods;

void setActive(Device &d, bool enabled) {
    if (d.active.exchange(enabled) == enabled) return;
    if (!d.input) timeline.reset();
    const Address address{kAudioStreamPropertyIsActive, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    if (host && host->PropertiesChanged) host->PropertiesChanged(host, d.stream, 1, &address);
}
}

extern "C" __attribute__((visibility("default"))) void *MicPhone_Create(CFAllocatorRef, CFUUIDRef type) {
    if (!type || !CFEqual(type, kAudioServerPlugInTypeUUID)) return nullptr;
    micphone::retain(&micphone::interface);
    return &micphone::interface;
}
