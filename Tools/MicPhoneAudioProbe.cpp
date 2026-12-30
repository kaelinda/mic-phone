// The probe never selects a system device or records to disk. Each process
// opens one explicit HAL UID; output is refused if the Feed is not hidden.
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

namespace {
constexpr UInt32 rate = 48000;
constexpr UInt32 period = 48; // 1 kHz
constexpr float amplitude = 0.2f;
constexpr double twoPi = 6.283185307179586;
constexpr auto systemID = kAudioObjectSystemObject;
constexpr auto global = kAudioObjectPropertyScopeGlobal;
constexpr auto input = kAudioObjectPropertyScopeInput;
constexpr auto output = kAudioObjectPropertyScopeOutput;

void check(OSStatus status, const char *operation) {
    if (status != noErr)
        throw std::runtime_error(std::string(operation) + "，OSStatus " + std::to_string(status));
}

template<class T>
T property(AudioObjectID id, AudioObjectPropertySelector selector, AudioObjectPropertyScope scope = global,
           CFStringRef uid = nullptr) {
    const AudioObjectPropertyAddress address{selector, scope, kAudioObjectPropertyElementMain};
    T result{};
    UInt32 size = sizeof(result);
    check(AudioObjectGetPropertyData(id, &address, uid ? sizeof(uid) : 0, uid ? &uid : nullptr, &size, &result),
          "读取 Core Audio 属性失败");
    if (size != sizeof(result)) throw std::runtime_error("Core Audio 返回了非预期的属性大小");
    return result;
}

std::vector<AudioObjectID> objects(AudioObjectID id, AudioObjectPropertySelector selector,
                                   AudioObjectPropertyScope scope = global) {
    const AudioObjectPropertyAddress address{selector, scope, kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    check(AudioObjectGetPropertyDataSize(id, &address, 0, nullptr, &size), "读取设备或流列表大小失败");
    if (size == 0) return {};
    if (size % sizeof(AudioObjectID)) throw std::runtime_error("Core Audio 列表格式异常");
    std::vector<AudioObjectID> ids(size / sizeof(AudioObjectID));
    check(AudioObjectGetPropertyData(id, &address, 0, nullptr, &size, ids.data()), "读取设备或流列表失败");
    ids.resize(size / sizeof(AudioObjectID));
    return ids;
}

AudioObjectID device(bool feed) {
    CFStringRef uid = feed ? CFSTR("local.micphone.feed") : CFSTR("local.micphone.input");
    const auto id = property<AudioObjectID>(systemID, kAudioHardwarePropertyTranslateUIDToDevice, global, uid);
    if (id == kAudioObjectUnknown)
        throw std::runtime_error(feed ? "找不到 Mic Phone Feed，请检查已安装的驱动版本"
                                      : "找不到 Mic Phone，请先安装驱动并确认系统已加载");
    auto actual = property<CFStringRef>(id, kAudioDevicePropertyDeviceUID);
    const bool matches = actual && CFEqual(actual, uid);
    if (actual) CFRelease(actual);
    if (!matches || !property<UInt32>(id, kAudioDevicePropertyDeviceIsAlive) ||
        property<UInt32>(id, kAudioDevicePropertyTransportType) != kAudioDeviceTransportTypeVirtual)
        throw std::runtime_error("设备身份、类型或可用状态异常");

    const auto visible = objects(systemID, kAudioHardwarePropertyDevices);
    const bool listed = std::find(visible.begin(), visible.end(), id) != visible.end();
    const auto scope = feed ? output : input;
    if (listed == feed || bool(property<UInt32>(id, kAudioDevicePropertyIsHidden)) != feed ||
        bool(property<UInt32>(id, kAudioDevicePropertyDeviceCanBeDefaultDevice, scope)) == feed ||
        (feed && property<UInt32>(id, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, output)))
        throw std::runtime_error("Mic Phone 或 Feed 的可见性、默认设备资格异常");

    const auto streams = objects(id, kAudioDevicePropertyStreams, scope);
    if (streams.size() != 1 || !objects(id, kAudioDevicePropertyStreams, feed ? input : output).empty())
        throw std::runtime_error("流数量或输入输出方向异常");
    const auto format = property<AudioStreamBasicDescription>(streams.front(), kAudioStreamPropertyVirtualFormat);
    if (format.mFormatID != kAudioFormatLinearPCM || !(format.mFormatFlags & kAudioFormatFlagIsFloat) ||
        (format.mFormatFlags & kAudioFormatFlagIsBigEndian) || format.mSampleRate != rate ||
        format.mChannelsPerFrame != 1 || format.mBytesPerFrame != sizeof(float) || format.mBitsPerChannel != 32)
        throw std::runtime_error("设备必须为 48 kHz 单声道 Float32");
    return id;
}

struct Transfer {
    bool writing;
    std::vector<float> data;
    std::atomic<UInt32> frames{0};
    std::atomic<bool> invalid{false};
    // The IOProc is serialized per device. Inspect these after destroying it.
    Float64 expectedTime = 0;
    UInt32 timedBuffers = 0;
    UInt32 gaps = 0;
};

// All synthesis, analysis, logging and allocation happen outside the callback.
OSStatus transfer(AudioObjectID, const AudioTimeStamp *, const AudioBufferList *in, const AudioTimeStamp *inTime,
                  AudioBufferList *out, const AudioTimeStamp *outTime, void *context) {
    auto &t = *static_cast<Transfer *>(context);
    const AudioBufferList *list = t.writing ? out : in;
    if (!list || list->mNumberBuffers != 1 || list->mBuffers[0].mNumberChannels != 1 ||
        !list->mBuffers[0].mData || list->mBuffers[0].mDataByteSize % sizeof(float)) {
        t.invalid.store(true);
        return noErr;
    }
    const AudioBuffer &buffer = list->mBuffers[0];
    const UInt32 offset = t.frames.load(std::memory_order_relaxed);
    const size_t frames = buffer.mDataByteSize / sizeof(float);
    const auto count = std::min(t.data.size() - offset, frames);
    const auto *time = t.writing ? outTime : inTime;
    if (count && time && (time->mFlags & kAudioTimeStampSampleTimeValid)) {
        if (t.timedBuffers && std::abs(time->mSampleTime - t.expectedTime) >= 0.5) ++t.gaps;
        t.expectedTime = time->mSampleTime + static_cast<Float64>(frames);
        ++t.timedBuffers;
    }
    if (t.writing && frames > count)
        std::fill_n(static_cast<float *>(buffer.mData) + count, frames - count, 0.0f);
    if (count != 0) {
        if (t.writing) std::memcpy(buffer.mData, t.data.data() + offset, count * sizeof(float));
        else std::memcpy(t.data.data() + offset, buffer.mData, count * sizeof(float));
        t.frames.store(offset + static_cast<UInt32>(count), std::memory_order_release);
    }
    return noErr;
}

void generate(std::vector<float> &data) {
    for (size_t i = 0; i < data.size(); ++i)
        data[i] = static_cast<float>(amplitude * std::sin(twoPi * (i % period) / period));
}

void run(AudioObjectID id, Transfer &t) {
    using namespace std::chrono;
    AudioDeviceIOProcID proc = nullptr;
    check(AudioDeviceCreateIOProcID(id, transfer, &t, &proc), "注册音频回调失败");
    const auto start = AudioDeviceStart(id, proc);
    if (start != noErr) {
        AudioDeviceDestroyIOProcID(id, proc);
        check(start, t.writing ? "无法写入 Feed" : "无法读取 Mic Phone，请检查麦克风授权");
    }
    bool announced = false;
    const auto deadline = steady_clock::now() + seconds(t.data.size() / rate + 30);
    while (t.frames.load() < t.data.size() && !t.invalid.load() && steady_clock::now() < deadline) {
        if (!announced && t.frames.load() >= rate / 2) {
            std::printf("READY %s\n", t.writing ? "local.micphone.feed" : "local.micphone.input");
            std::fflush(stdout);
            announced = true;
        }
        std::this_thread::sleep_for(milliseconds(10));
    }
    const auto stop = AudioDeviceStop(id, proc);
    check(AudioDeviceDestroyIOProcID(id, proc), "移除音频回调失败");
    check(stop, "停止音频失败");
    if (t.invalid.load()) throw std::runtime_error("音频回调的缓冲格式不符");
    if (t.frames.load() != t.data.size()) throw std::runtime_error("未收到足够的音频帧，请检查驱动及麦克风授权");
    std::printf("%s frames=%u buffers=%u gaps=%u\n", t.writing ? "feed" : "input",
                t.frames.load(), t.timedBuffers, t.gaps);
    if (!t.timedBuffers || t.gaps) throw std::runtime_error("音频时间戳缺失或不连续");
}

// A 100 ms window spans exactly 100 periods. Measure both quadratures so the
// writer and reader can start at arbitrary phases in separate processes.
enum class Level { quiet, tone, other };

Level classify(const float *samples) {
    constexpr UInt32 window = rate / 10;
    double energy = 0, sine = 0, cosine = 0, peak = 0;
    for (UInt32 i = 0; i < window; ++i) {
        const double x = samples[i];
        if (!std::isfinite(x)) throw std::runtime_error("出现无效音频样本");
        const double phase = twoPi * (i % period) / period;
        energy += x * x;
        peak = std::max(peak, std::abs(x));
        sine += x * std::sin(phase);
        cosine += x * std::cos(phase);
    }
    if (peak < 1e-5) return Level::quiet;
    const double magnitude = 2 * std::hypot(sine, cosine) / window;
    const double purity = magnitude * magnitude * window / (2 * energy);
    return std::abs(magnitude - amplitude) < 0.02 && purity > 0.98 ? Level::tone : Level::other;
}

bool verify(const std::vector<float> &data, const std::string &mode) {
    std::vector<Level> windows;
    for (size_t i = 0; i < data.size(); i += rate / 10) windows.push_back(classify(data.data() + i));
    const int tone = static_cast<int>(std::count(windows.begin(), windows.end(), Level::tone));
    const int quiet = static_cast<int>(std::count(windows.begin(), windows.end(), Level::quiet));
    const int total = static_cast<int>(windows.size());
    std::printf("%s 1000Hz=%.1fs silent=%.1fs other=%.1fs\n",
                mode.c_str(), tone * 0.1, quiet * 0.1, (total - tone - quiet) * 0.1);
    if (mode == "silence") return quiet == total;
    if (mode == "tone") return tone >= total - 2;
    // Expect one continuous two-second pulse bracketed by silence. Allow only
    // the two partial windows containing its beginning and end to be mixed.
    if (tone < 16 || tone > 20 || total - tone - quiet > 2) return false;
    const auto first = std::find(windows.begin(), windows.end(), Level::tone);
    return first - windows.begin() >= 3 && windows.end() - (first + tone) >= 5 &&
           std::all_of(first, first + tone, [](Level value) { return value == Level::tone; }) &&
           std::count(windows.begin(), windows.begin() + 2, Level::quiet) == 2 &&
           std::count(windows.end() - 4, windows.end(), Level::quiet) == 4;
}

bool selfTest() {
    // Exercise the actual callback without opening an audio device.
    Transfer writer{true, std::vector<float>(rate)};
    Transfer reader{false, std::vector<float>(rate)};
    generate(writer.data);
    float buffer[512]{};
    AudioBufferList bus{1, {{1, sizeof(buffer), buffer}}};
    for (UInt32 i = 0; i < rate; i += 512) {
        transfer(0, nullptr, nullptr, nullptr, &bus, nullptr, &writer);
        transfer(0, nullptr, &bus, nullptr, nullptr, nullptr, &reader);
    }
    if (writer.invalid || reader.invalid || writer.frames != rate || reader.frames != rate ||
        writer.data != reader.data || !verify(reader.data, "tone")) return false;

    std::vector<float> data(rate * 4);
    if (!verify(data, "silence") || verify(data, "tone")) return false;
    generate(data);
    if (verify(data, "silence")) return false;
    std::fill_n(data.begin(), rate + 37, 0);
    std::fill(data.begin() + rate * 3 + 37, data.end(), 0);
    if (!verify(data, "cycle")) return false;
    data.back() = 0.1f;
    return !verify(data, "cycle");
}
} // namespace

int main(int argc, char *argv[]) {
    try {
        const std::string action = argc > 1 ? argv[1] : "";
        if (action == "self-test" && argc == 2) {
            if (!selfTest()) throw std::runtime_error("离线信号检测失败");
            std::puts("PASS 离线回调、频率及静音检测");
            return 0;
        }
        if ((action == "defaults" || action == "inspect") && argc == 2) {
            if (action == "inspect") {
                const auto mic = device(false);
                const auto feed = device(true);
                std::printf("Mic Phone      local.micphone.input  id=%u input  visible  mono 48000Hz Float32\n", mic);
                std::printf("Mic Phone Feed local.micphone.feed   id=%u output hidden   mono 48000Hz Float32\n", feed);
            }
            std::printf("input=%u output=%u system=%u\n",
                property<AudioObjectID>(systemID, kAudioHardwarePropertyDefaultInputDevice),
                property<AudioObjectID>(systemID, kAudioHardwarePropertyDefaultOutputDevice),
                property<AudioObjectID>(systemID, kAudioHardwarePropertyDefaultSystemOutputDevice));
            return 0;
        }
        const bool writing = action == "tone";
        const std::string mode = argc == 4 ? argv[2] : "";
        if (!(writing && argc == 3) && !(action == "capture" && argc == 4 &&
              (mode == "silence" || mode == "tone" || mode == "cycle"))) {
            std::fprintf(stderr, "MicPhoneAudioProbe inspect | defaults | self-test | tone SECONDS | capture {cycle|tone|silence} SECONDS\n");
            return 2;
        }
        const std::string duration = argv[argc - 1];
        if (duration.empty() || duration.size() > 2 || duration.find_first_not_of("0123456789") != std::string::npos)
            throw std::runtime_error("请输入 1 到 60 秒");
        const auto seconds = static_cast<UInt32>(std::stoul(duration));
        if (seconds < 1 || seconds > 60) throw std::runtime_error("请输入 1 到 60 秒");
        const auto id = device(writing);
        Transfer t{writing, std::vector<float>(rate * seconds)};
        if (writing) generate(t.data);
        run(id, t);
        if (!writing && !verify(t.data, mode))
            throw std::runtime_error("未收到预期信号，请检查 Mic Phone 驱动、麦克风权限和其他写入进程");
        return 0;
    } catch (const std::exception &error) {
        std::fprintf(stderr, "Mic Phone 测试失败，%s\n", error.what());
        return 1;
    }
}
