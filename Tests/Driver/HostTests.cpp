// Load the packaged driver exactly through its CFPlugIn registration. This host
// never opens an actual audio device, requests permission or changes a default.
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <thread>

namespace {
constexpr auto plugin = kAudioObjectPlugInObject;
constexpr auto global = kAudioObjectPropertyScopeGlobal;
constexpr auto input = kAudioObjectPropertyScopeInput;
constexpr auto output = kAudioObjectPropertyScopeOutput;
constexpr auto readInput = kAudioServerPlugInIOOperationReadInput;
constexpr auto writeMix = kAudioServerPlugInIOOperationWriteMix;
constexpr UInt32 reader1 = 101, reader2 = 102, writer = 201;
constexpr UInt32 delay = 2048;
constexpr Float64 sampleRate = 48000;
using Block = std::array<float, 480>; // 10 ms
using DeviceList = std::array<AudioObjectID, 2>;
AudioServerPlugInDriverRef driver = nullptr;

#define CHECK(expr) do { if (!(expr)) { \
    std::fprintf(stderr, "HostTests.cpp:%d failed: %s\n", __LINE__, #expr); \
    std::exit(1); \
} } while (false)

const AudioServerPlugInHostInterface host = {
    [](auto, auto, auto, auto) -> OSStatus { return noErr; },
    [](auto, auto, auto data) -> OSStatus { *data = nullptr; return noErr; },
    [](auto, auto, auto) -> OSStatus { return kAudioHardwareUnsupportedOperationError; },
    [](auto, auto) -> OSStatus { return kAudioHardwareUnsupportedOperationError; },
    [](auto, auto, auto, auto) -> OSStatus { return kAudioHardwareUnsupportedOperationError; }
};

CFPlugInRef loadDriver(const char *path) {
    const auto absolute = std::filesystem::absolute(path).string();
    auto url = CFURLCreateFromFileSystemRepresentation(nullptr,
        reinterpret_cast<const UInt8 *>(absolute.data()), absolute.size(), true);
    CHECK(url);
    auto bundle = CFPlugInCreate(nullptr, url);
    CFRelease(url);
    CHECK(bundle);
    auto factories = CFPlugInFindFactoriesForPlugInTypeInPlugIn(kAudioServerPlugInTypeUUID, bundle);
    CHECK(factories && CFArrayGetCount(factories) == 1);
    auto uuid = static_cast<CFUUIDRef>(CFArrayGetValueAtIndex(factories, 0));
    auto instance = static_cast<IUnknownVTbl **>(CFPlugInInstanceCreate(nullptr, uuid, kAudioServerPlugInTypeUUID));
    CFRelease(factories);
    CHECK(instance && *instance);
    CHECK(CFBundleGetFunctionPointerForName(CFPlugInGetBundle(bundle), CFSTR("MicPhone_Create")));
    void *result = nullptr;
    auto iid = CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID);
    CHECK((*instance)->QueryInterface(instance, iid, &result) == S_OK);
    (*instance)->Release(instance);
    driver = static_cast<AudioServerPlugInDriverRef>(result);
    CHECK(driver && *driver);
    CHECK((*driver)->Initialize(driver, &host) == noErr);
    return bundle;
}

template<typename T>
T property(AudioObjectID id, AudioObjectPropertySelector selector,
           AudioObjectPropertyScope scope = global, CFStringRef uid = nullptr) {
    const AudioObjectPropertyAddress address{selector, scope, kAudioObjectPropertyElementMain};
    const UInt32 qualifierSize = uid ? sizeof(uid) : 0;
    const auto qualifier = uid ? &uid : nullptr;
    UInt32 size = 0, used = 0;
    T value{};
    CHECK((*driver)->HasProperty(driver, id, getpid(), &address));
    CHECK((*driver)->GetPropertyDataSize(driver, id, getpid(), &address, qualifierSize, qualifier, &size) == noErr);
    CHECK(size == sizeof(value));
    CHECK((*driver)->GetPropertyData(driver, id, getpid(), &address, qualifierSize, qualifier,
                                     size, &used, &value) == noErr);
    CHECK(used == sizeof(value));
    return value;
}

AudioObjectID translate(CFStringRef uid) {
    return property<AudioObjectID>(plugin, kAudioPlugInPropertyTranslateUIDToDevice, global, uid);
}

struct Endpoint {
    AudioObjectID device;
    AudioObjectID stream;
};

Endpoint inspect(CFStringRef uid, CFStringRef name, bool mic) {
    const auto id = translate(uid);
    CHECK(id != kAudioObjectUnknown && id != plugin);
    CHECK(property<UInt32>(id, kAudioObjectPropertyClass) == kAudioDeviceClassID);
    CHECK(property<UInt32>(id, kAudioObjectPropertyOwner) == plugin);
    auto actualUID = property<CFStringRef>(id, kAudioDevicePropertyDeviceUID);
    auto actualName = property<CFStringRef>(id, kAudioObjectPropertyName);
    CHECK(actualUID && CFEqual(actualUID, uid));
    CHECK(actualName && CFEqual(actualName, name));
    CFRelease(actualUID);
    CFRelease(actualName);
    CHECK(property<UInt32>(id, kAudioDevicePropertyIsHidden) == !mic);
    CHECK(property<UInt32>(id, kAudioDevicePropertyDeviceIsAlive) == 1);
    CHECK(property<UInt32>(id, kAudioDevicePropertyDeviceIsRunning) == 0);
    const auto scope = mic ? input : output;
    CHECK(property<UInt32>(id, kAudioDevicePropertyLatency, scope) == (mic ? delay : 0));
    CHECK(property<UInt32>(id, kAudioDevicePropertyDeviceCanBeDefaultDevice, scope) == mic);
    if (!mic) CHECK(property<UInt32>(id, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, output) == 0);
    const auto stream = property<AudioObjectID>(id, kAudioDevicePropertyStreams, scope);
    CHECK(property<UInt32>(stream, kAudioObjectPropertyClass) == kAudioStreamClassID);
    CHECK(property<UInt32>(stream, kAudioObjectPropertyOwner) == id);
    CHECK(property<UInt32>(stream, kAudioStreamPropertyDirection) == mic);
    const AudioObjectPropertyAddress opposite{kAudioDevicePropertyStreams, mic ? output : input, 0};
    if ((*driver)->HasProperty(driver, id, getpid(), &opposite)) {
        UInt32 bytes = 1;
        CHECK((*driver)->GetPropertyDataSize(driver, id, getpid(), &opposite, 0, nullptr, &bytes) == noErr);
        CHECK(bytes == 0);
    }
    CHECK(property<Float64>(id, kAudioDevicePropertyNominalSampleRate) == sampleRate);
    const auto rates = property<AudioValueRange>(id, kAudioDevicePropertyAvailableNominalSampleRates);
    CHECK(rates.mMinimum == sampleRate && rates.mMaximum == sampleRate);
    for (auto selector : {kAudioStreamPropertyVirtualFormat, kAudioStreamPropertyPhysicalFormat}) {
        const auto format = property<AudioStreamBasicDescription>(stream, selector);
        CHECK(format.mSampleRate == sampleRate && format.mChannelsPerFrame == 1);
        CHECK(format.mFormatID == kAudioFormatLinearPCM && (format.mFormatFlags & kAudioFormatFlagIsFloat));
        CHECK(format.mBitsPerChannel == 32 && format.mBytesPerFrame == sizeof(float));
        CHECK(format.mFramesPerPacket == 1 && format.mBytesPerPacket == sizeof(float));
    }
    // A scalar cannot be truncated. A rejected call must leave the destination alone.
    const AudioObjectPropertyAddress rate{kAudioDevicePropertyNominalSampleRate, global, 0};
    UInt32 used = 0;
    Float64 sentinel = 1234;
    CHECK((*driver)->GetPropertyData(driver, id, getpid(), &rate, 0, nullptr, sizeof(sentinel) - 1,
                                     &used, &sentinel) == kAudioHardwareBadPropertySizeError);
    CHECK(sentinel == 1234);
    Boolean writable = true;
    CHECK((*driver)->IsPropertySettable(driver, id, getpid(), &rate, &writable) == noErr);
    CHECK(!writable);
    return {id, stream};
}

void activate(AudioObjectID stream, UInt32 active) {
    const AudioObjectPropertyAddress address{kAudioStreamPropertyIsActive, global, 0};
    CHECK((*driver)->SetPropertyData(driver, stream, getpid(), &address, 0, nullptr, sizeof(active), &active) == noErr);
    CHECK(property<UInt32>(stream, address.mSelector) == active);
}

void registerClient(Endpoint endpoint, UInt32 client, bool add) {
    const AudioServerPlugInClientInfo info{client, getpid(), true, CFSTR("local.micphone.hosttest")};
    const auto method = add ? (*driver)->AddDeviceClient : (*driver)->RemoveDeviceClient;
    CHECK(method(driver, endpoint.device, &info) == noErr);
    if (!add) return;
    for (auto op : {readInput, writeMix}) {
        Boolean enabled = false, inPlace = false;
        CHECK((*driver)->WillDoIOOperation(driver, endpoint.device, client, op, &enabled, &inPlace) == noErr);
        CHECK(enabled == (client == writer ? op == writeMix : op == readInput));
        if (enabled) CHECK(inPlace);
    }
}

struct Stamp { Float64 sample; UInt64 ticks; UInt64 seed; };
Stamp stamp(Endpoint endpoint, UInt32 client) {
    Stamp value{};
    CHECK((*driver)->GetZeroTimeStamp(driver, endpoint.device, client,
                                      &value.sample, &value.ticks, &value.seed) == noErr);
    CHECK(std::isfinite(value.sample) && value.ticks > 0);
    return value;
}

void checkClock(Endpoint mic, Endpoint feed) {
    const auto period = property<UInt32>(mic.device, kAudioDevicePropertyZeroTimeStampPeriod);
    CHECK(period >= 10923 && period <= sampleRate);
    CHECK(period == property<UInt32>(feed.device, kAudioDevicePropertyZeroTimeStampPeriod));
    const auto first = stamp(mic, reader1);
    std::this_thread::sleep_for(std::chrono::duration<double>((period + 96) / sampleRate));
    const auto second = stamp(mic, reader1);
    CHECK(second.sample >= first.sample + period && second.ticks > first.ticks && first.seed == second.seed);
    mach_timebase_info_data_t timebase{};
    CHECK(mach_timebase_info(&timebase) == KERN_SUCCESS);
    const double framesPerTick = timebase.numer * sampleRate / (1e9 * timebase.denom);
    // Consecutive queries may cross a period boundary. Compare time origins.
    for (auto other : {second, stamp(feed, writer)}) {
        const double elapsedFrames = (double(other.ticks) - double(first.ticks)) * framesPerTick;
        CHECK(std::abs(other.sample - first.sample - elapsedFrames) < 1);
    }
}

template <typename Buffer>
Buffer transfer(Endpoint endpoint, UInt32 client, Float64 frame, Buffer data) {
    const auto operation = client == writer ? writeMix : readInput;
    AudioServerPlugInIOCycleInfo cycle{};
    cycle.mNominalIOBufferFrameSize = data.size();
    cycle.mIOCycleCounter = 1 + UInt64(frame / data.size());
    auto &time = client == writer ? cycle.mOutputTime : cycle.mInputTime;
    time.mSampleTime = frame;
    time.mFlags = kAudioTimeStampSampleTimeValid;
    CHECK((*driver)->BeginIOOperation(driver, endpoint.device, client, operation, data.size(), &cycle) == noErr);
    CHECK((*driver)->DoIOOperation(driver, endpoint.device, endpoint.stream, client, operation, data.size(),
                                   &cycle, data.data(), nullptr) == noErr);
    CHECK((*driver)->EndIOOperation(driver, endpoint.device, client, operation, data.size(), &cycle) == noErr);
    return data;
}

template <size_t frames>
void testReadWindow(Endpoint mic, Endpoint feed, double jitter) {
    CHECK((*driver)->StartIO(driver, feed.device, writer) == noErr);
    CHECK((*driver)->StartIO(driver, mic.device, reader1) == noErr);
    std::array<float, frames> signal{}, silence{};
    const auto sample = [](size_t i) { return float(1 + i % 65536) / 65536; };
    constexpr size_t base = 65536;
    // Write one block ahead, then read one block behind on the same clock.
    // Perturb alternate timestamps just below an exact sample boundary.
    for (size_t n = 0; n < 20; ++n) {
        const auto now = base + n * frames;
        for (size_t i = 0; i < frames; ++i) signal[i] = sample(now + frames + i);
        transfer(feed, writer, now + frames - (n % 2 ? jitter : 0), signal);
        const auto received = transfer(mic, reader1, now - frames - (n % 2 ? 0 : jitter), silence);
        for (size_t i = 0; i < frames; ++i) {
            const auto source = now - frames - delay + i;
            CHECK(received[i] == (source < base + frames ? 0 : sample(source)));
        }
    }
    // Skipping a whole frame still invalidates audio before the gap.
    constexpr auto next = base + 21 * frames;
    transfer(feed, writer, next + 1, signal);
    CHECK(transfer(mic, reader1, next - frames + delay, signal) == silence);
    CHECK(transfer(mic, reader1, next + 1 + delay, silence) == signal);
    CHECK((*driver)->StopIO(driver, feed.device, writer) == noErr);
    CHECK(transfer(mic, reader1, next + 1 + delay, signal) == silence);
    CHECK((*driver)->StopIO(driver, mic.device, reader1) == noErr);
    std::printf("PASS %zu-frame read window, %.6f-frame jitter, gap and stop silence\n", frames, jitter);
}

void testIO(Endpoint mic, Endpoint feed, bool readerFirst) {
    Block tone{}, poison{}, silence{};
    poison.fill(42); // Detect a driver that simply left the read buffer untouched.
    Float64 frame = 8192;
    if (readerFirst) {
        CHECK((*driver)->StartIO(driver, mic.device, reader1) == noErr);
        CHECK(transfer(mic, reader1, frame, poison) == silence);
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    CHECK((*driver)->StartIO(driver, feed.device, writer) == noErr);
    if (!readerFirst) {
        transfer(feed, writer, frame - 2 * delay, poison);
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
        CHECK((*driver)->StartIO(driver, mic.device, reader1) == noErr);
        CHECK(transfer(mic, reader1, frame, poison) == silence);
    }
    CHECK((*driver)->StartIO(driver, mic.device, reader2) == noErr);
    checkClock(mic, feed);
    CHECK(property<UInt32>(feed.device, kAudioDevicePropertyDeviceIsRunning) == 1);
    // Exercise multiple ring wraparounds, with a different phase on every block.
    for (size_t n = 0; n < 100; ++n, frame += tone.size()) {
        for (size_t i = 0; i < tone.size(); ++i)
            tone[i] = 0.5f * std::sin(2 * M_PI * 997 * (frame + i) / sampleRate);
        transfer(feed, writer, frame, tone);
        if (!n) CHECK(transfer(mic, reader1, frame + delay - tone.size(), poison) == silence);
        CHECK(transfer(mic, reader1, frame + delay, poison) == tone);
        CHECK(transfer(mic, reader2, frame + delay, poison) == tone);
    }
    CHECK((*driver)->StopIO(driver, mic.device, reader1) == noErr);
    CHECK(property<UInt32>(mic.device, kAudioDevicePropertyDeviceIsRunning) == 1);
    transfer(feed, writer, frame, tone);
    CHECK(transfer(mic, reader2, frame + delay, poison) == tone);
    CHECK((*driver)->StopIO(driver, feed.device, writer) == noErr);
    CHECK(transfer(mic, reader2, frame + delay, poison) == silence);
    CHECK((*driver)->StartIO(driver, feed.device, writer) == noErr);
    CHECK(transfer(mic, reader2, frame + delay, poison) == silence);
    transfer(feed, writer, frame + tone.size(), tone);
    CHECK(transfer(mic, reader2, frame + delay + tone.size(), poison) == tone);
    activate(feed.stream, 0);
    CHECK(transfer(mic, reader2, frame + delay + tone.size(), poison) == silence);
    activate(feed.stream, 1);
    CHECK(transfer(mic, reader2, frame + delay + tone.size(), poison) == silence);
    CHECK((*driver)->StopIO(driver, feed.device, writer) == noErr);
    CHECK((*driver)->StopIO(driver, mic.device, reader2) == noErr);
    CHECK(property<UInt32>(mic.device, kAudioDevicePropertyDeviceIsRunning) == 0);
    CHECK(property<UInt32>(feed.device, kAudioDevicePropertyDeviceIsRunning) == 0);
    std::printf("PASS %s first, shared clock, 997 Hz x 48000 exact samples at +%u frames, two readers, stop/restart silence\n",
                readerFirst ? "reader" : "writer", delay);
}
} // namespace

int main(int argc, char **argv) {
    CHECK(argc == 2);
    const auto bundle = loadDriver(argv[1]);
    CHECK(property<UInt32>(plugin, kAudioObjectPropertyClass) == kAudioPlugInClassID);
    const auto devices = property<DeviceList>(plugin, kAudioPlugInPropertyDeviceList);
    const auto mic = inspect(CFSTR("local.micphone.input"), CFSTR("Mic Phone"), true);
    const auto feed = inspect(CFSTR("local.micphone.feed"), CFSTR("Mic Phone Feed"), false);
    CHECK(mic.device != feed.device && mic.stream != feed.stream);
    for (auto id : {mic.device, feed.device}) CHECK(std::count(devices.begin(), devices.end(), id) == 1);
    CHECK(translate(CFSTR("local.micphone.unknown")) == kAudioObjectUnknown);
    const AudioObjectPropertyAddress lookup{kAudioPlugInPropertyTranslateUIDToDevice, global, 0};
    UInt32 used = 0;
    AudioObjectID result = kAudioObjectUnknown;
    CHECK((*driver)->GetPropertyData(driver, plugin, getpid(), &lookup, 0, nullptr, sizeof(result), &used,
                                     &result) == kAudioHardwareBadPropertySizeError);
    std::puts("PASS CFPlugIn factory, UIDs, visibility, directions, defaults, 48 kHz mono Float32, bounds");
    for (bool add : {true, false}) {
        registerClient(mic, reader1, add);
        registerClient(mic, reader2, add);
        registerClient(feed, writer, add);
        if (add) {
            testReadWindow<8192>(mic, feed, 0);
            testReadWindow<512>(mic, feed, 1e-6);
            testIO(mic, feed, true);
            testIO(mic, feed, false);
        }
    }
    (*driver)->Release(driver);
    CFRelease(bundle);
}
