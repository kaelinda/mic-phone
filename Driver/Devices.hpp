#pragma once
#include <CoreAudio/AudioServerPlugIn.h>
#include <atomic>

namespace micphone {
using Driver = AudioServerPlugInDriverRef;
using Address = AudioObjectPropertyAddress;
using ID = AudioObjectID;

constexpr ID plugin = kAudioObjectPlugInObject;
constexpr Float64 sampleRate = 48000;
constexpr UInt32 periodFrames = 12000; // quarter second, above HAL's 10,923-frame minimum
constexpr AudioStreamBasicDescription format{
    sampleRate, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked,
    sizeof(Float32), 1, sizeof(Float32), 1, 32, 0
};

struct Device {
    const ID id;
    const ID stream;
    const bool input;
    std::atomic<UInt32> clients{0};
    std::atomic<bool> active{true};

    CFStringRef uid() const { return input ? CFSTR("local.micphone.input") : CFSTR("local.micphone.feed"); }
    CFStringRef name() const { return input ? CFSTR("Mic Phone") : CFSTR("Mic Phone Feed"); }
    bool includes(AudioObjectPropertyScope scope) const {
        return scope == kAudioObjectPropertyScopeGlobal ||
            scope == (input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput);
    }
};
extern Device microphone;
extern Device feed;
extern AudioServerPlugInHostRef host;
extern AudioServerPlugInDriverInterface *interface;
inline bool valid(void *driver) { return driver == &interface; }
inline Device *device(ID id) {
    if (id == microphone.id) return &microphone;
    if (id == feed.id) return &feed;
    return nullptr;
}
inline Device *streamOwner(ID id) {
    if (id == microphone.stream) return &microphone;
    if (id == feed.stream) return &feed;
    return nullptr;
}

void setActive(Device &, bool enabled);
Boolean has(Driver, ID, pid_t, const Address *);
OSStatus settable(Driver, ID, pid_t, const Address *, Boolean *);
OSStatus size(Driver, ID, pid_t, const Address *, UInt32, const void *, UInt32 *);
OSStatus get(Driver, ID, pid_t, const Address *, UInt32, const void *, UInt32, UInt32 *, void *);
OSStatus set(Driver, ID, pid_t, const Address *, UInt32, const void *, UInt32, const void *);
}
