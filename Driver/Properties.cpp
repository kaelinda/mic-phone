#include "Devices.hpp"
#include "AudioTimeline.hpp"
#include <algorithm>
#include <cstring>
#include <initializer_list>

namespace micphone {
namespace {
constexpr OSStatus unknown = kAudioHardwareUnknownPropertyError;
constexpr OSStatus badSize = kAudioHardwareBadPropertySizeError;

// Use one property table for discovery, size queries and values. HAL can request
// a prefix of an object list, but a scalar must always fit in full.
struct Reply {
    UInt32 &used;
    void *data = nullptr;
    UInt32 capacity = 0;
    const void *qualifier = nullptr;
    UInt32 qualifierSize = 0;

    template <class T> OSStatus scalar(const T &value) const {
        if (data && capacity < sizeof(T)) return badSize;
        if (data) std::memcpy(data, &value, sizeof(T));
        used = sizeof(T);
        return noErr;
    }
    OSStatus number(UInt32 value) const { return scalar(value); }

    OSStatus string(CFStringRef value) const {
        OSStatus result = scalar(value);
        if (!result && data) CFRetain(value);
        return result;
    }

    OSStatus ids(std::initializer_list<ID> values) const {
        const size_t count = data ? std::min(values.size(), capacity / sizeof(ID)) : values.size();
        used = static_cast<UInt32>(count * sizeof(ID));
        if (used && data) std::memcpy(data, values.begin(), used);
        return noErr;
    }

    OSStatus owned(AudioClassID type, std::initializer_list<ID> values) const {
        if (!qualifierSize) return ids(values);
        if (!qualifier || qualifierSize % sizeof(AudioClassID)) return badSize;
        auto classes = static_cast<const AudioClassID *>(qualifier);
        for (size_t i = 0; i < qualifierSize / sizeof(AudioClassID); ++i) {
            if (classes[i] == type || classes[i] == kAudioObjectClassID ||
                classes[i] == kAudioObjectClassIDWildcard) return ids(values);
        }
        return ids({});
    }
};

OSStatus pluginProperty(const Address &a, const Reply &out) {
    switch (a.mSelector) {
        case kAudioObjectPropertyClass: return out.number(kAudioPlugInClassID);
        case kAudioObjectPropertyOwner: return out.number(kAudioObjectUnknown);
        case kAudioObjectPropertyName: return out.string(CFSTR("Mic Phone"));
        case kAudioObjectPropertyOwnedObjects:
            return out.owned(kAudioDeviceClassID, {microphone.id, feed.id});
        case kAudioPlugInPropertyBundleID: return out.string(CFSTR("local.micphone.driver"));
        case kAudioPlugInPropertyResourceBundle: return out.string(CFSTR(""));
        case kAudioPlugInPropertyDeviceList: return out.ids({microphone.id, feed.id});
        case kAudioPlugInPropertyBoxList:
        case kAudioPlugInPropertyClockDeviceList: return out.ids({});
        case kAudioPlugInPropertyTranslateUIDToDevice:
        case kAudioPlugInPropertyTranslateUIDToBox:
        case kAudioPlugInPropertyTranslateUIDToClockDevice: {
            ID found = kAudioObjectUnknown;
            if (out.data) {
                CFStringRef uid;
                if (out.qualifierSize != sizeof(uid) || !out.qualifier) return badSize;
                std::memcpy(&uid, out.qualifier, sizeof(uid));
                if (!uid || CFGetTypeID(uid) != CFStringGetTypeID()) return kAudioHardwareIllegalOperationError;
                if (a.mSelector == kAudioPlugInPropertyTranslateUIDToDevice) {
                    if (CFEqual(uid, microphone.uid())) found = microphone.id;
                    else if (CFEqual(uid, feed.uid())) found = feed.id;
                }
            }
            return out.number(found);
        }
        default: return unknown;
    }
}

OSStatus deviceProperty(const Device &d, const Address &a, const Reply &out) {
    const bool included = d.includes(a.mScope);
    switch (a.mSelector) {
        case kAudioObjectPropertyClass: return out.number(kAudioDeviceClassID);
        case kAudioObjectPropertyOwner: return out.number(plugin);
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyModelName: return out.string(d.name());
        case kAudioObjectPropertyOwnedObjects:
            return included ? out.owned(kAudioStreamClassID, {d.stream}) : out.ids({});
        case kAudioDevicePropertyDeviceUID: return out.string(d.uid());
        case kAudioDevicePropertyModelUID:
            return out.string(d.input ? CFSTR("local.micphone.model.mic") : CFSTR("local.micphone.model.feed"));
        case kAudioDevicePropertyTransportType: return out.number(kAudioDeviceTransportTypeVirtual);
        case kAudioDevicePropertyRelatedDevices: return out.ids({d.id});
        case kAudioDevicePropertyClockDomain: return out.number(0x4d50686e); // MPhn
        case kAudioDevicePropertyClockAlgorithm: return out.number(kAudioDeviceClockAlgorithmRaw);
        case kAudioDevicePropertyClockIsStable:
        case kAudioDevicePropertyDeviceIsAlive: return out.number(1);
        case kAudioDevicePropertyDeviceIsRunning: return out.number(d.clients != 0);
        case kAudioDevicePropertyDeviceCanBeDefaultDevice: return out.number(d.input && included);
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: return out.number(0);
        case kAudioDevicePropertyLatency: return out.number(d.input && included ? AudioTimeline::delayFrames : 0);
        case kAudioDevicePropertySafetyOffset: return out.number(0);
        case kAudioDevicePropertyStreams: return included ? out.ids({d.stream}) : out.ids({});
        case kAudioObjectPropertyControlList: return out.ids({});
        case kAudioDevicePropertyNominalSampleRate: return out.scalar(sampleRate);
        case kAudioDevicePropertyAvailableNominalSampleRates:
            return out.scalar(AudioValueRange{sampleRate, sampleRate});
        case kAudioDevicePropertyIsHidden: return out.number(!d.input);
        case kAudioDevicePropertyZeroTimeStampPeriod: return out.number(periodFrames);
        default: return unknown;
    }
}

OSStatus streamProperty(const Device &d, const Address &a, const Reply &out) {
    switch (a.mSelector) {
        case kAudioObjectPropertyClass: return out.number(kAudioStreamClassID);
        case kAudioObjectPropertyOwner: return out.number(d.id);
        case kAudioObjectPropertyName: return out.string(d.name());
        case kAudioObjectPropertyOwnedObjects: return out.ids({});
        case kAudioStreamPropertyIsActive: return out.number(d.active);
        case kAudioStreamPropertyDirection: return out.number(d.input);
        case kAudioStreamPropertyTerminalType:
            return out.number(d.input ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeLine);
        case kAudioStreamPropertyStartingChannel: return out.number(1);
        case kAudioStreamPropertyLatency: return out.number(0);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: return out.scalar(format);
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            return out.scalar(AudioStreamRangedDescription{format, {sampleRate, sampleRate}});
        default: return unknown;
    }
}

OSStatus property(Driver self, ID id, const Address *address, const Reply &out) {
    if (!valid(self) || (id != plugin && !device(id) && !streamOwner(id))) return kAudioHardwareBadObjectError;
    if (!address) return kAudioHardwareIllegalOperationError;
    if (address->mElement != kAudioObjectPropertyElementMain) return unknown;
    if (address->mScope != kAudioObjectPropertyScopeGlobal &&
        (!device(id) || (address->mScope != kAudioObjectPropertyScopeInput &&
                         address->mScope != kAudioObjectPropertyScopeOutput))) return unknown;
    switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass: return out.number(kAudioObjectClassID);
        case kAudioObjectPropertyManufacturer: return out.string(CFSTR("Mic Phone"));
        case kAudioObjectPropertyCustomPropertyInfoList: return out.ids({});
        default: break;
    }
    if (id == plugin) return pluginProperty(*address, out);
    if (auto *d = device(id)) return deviceProperty(*d, *address, out);
    return streamProperty(*streamOwner(id), *address, out);
}
}

Boolean has(Driver self, ID id, pid_t, const Address *address) {
    UInt32 bytes = 0;
    return property(self, id, address, {bytes}) == noErr;
}

OSStatus size(Driver self, ID id, pid_t, const Address *address, UInt32 qSize, const void *q, UInt32 *bytes) {
    if (!bytes) return kAudioHardwareIllegalOperationError;
    *bytes = 0;
    return property(self, id, address, {*bytes, nullptr, 0, q, qSize});
}

OSStatus get(Driver self, ID id, pid_t, const Address *address, UInt32 qSize, const void *q,
             UInt32 capacity, UInt32 *used, void *data) {
    if (!used || !data) return kAudioHardwareIllegalOperationError;
    *used = 0;
    return property(self, id, address, {*used, data, capacity, q, qSize});
}

OSStatus settable(Driver self, ID id, pid_t, const Address *a, Boolean *writable) {
    if (!writable) return kAudioHardwareIllegalOperationError;
    UInt32 bytes = 0;
    OSStatus result = property(self, id, a, {bytes});
    *writable = !result && streamOwner(id) && a->mSelector == kAudioStreamPropertyIsActive;
    return result;
}

OSStatus set(Driver self, ID id, pid_t pid, const Address *a, UInt32, const void *,
             UInt32 length, const void *data) {
    Boolean writable = false;
    OSStatus result = settable(self, id, pid, a, &writable);
    if (result) return result;
    if (!writable || !data) return kAudioHardwareIllegalOperationError;
    UInt32 value;
    if (length != sizeof(value)) return badSize;
    std::memcpy(&value, data, sizeof(value));
    setActive(*streamOwner(id), value != 0);
    return noErr;
}
}
