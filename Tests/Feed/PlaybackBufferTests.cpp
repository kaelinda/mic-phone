#include "../../Sources/MicPhoneFeed/PlaybackBuffer.hpp"
#include "../../Sources/MicPhoneFeed/RenderStats.h"

#include <array>
#include <cassert>
#include <cmath>
#include <cstdio>
#include <thread>
#include <vector>

using micphone::PlaybackBuffer;
constexpr auto packet = PlaybackBuffer::packet;

static void push(PlaybackBuffer &buffer, int sample) {
    alignas(4) uint8_t bytes[1 + packet * 2];
    for (uint32_t i = 0; i < packet; ++i) {
        bytes[1 + i * 2] = static_cast<uint8_t>(sample);
        bytes[2 + i * 2] = static_cast<uint8_t>(uint16_t(sample) >> 8);
    }
    buffer.push(bytes + 1, packet * 2);
}

template<size_t N>
static void expect(PlaybackBuffer &buffer, float value) {
    std::array<float, N> out;
    out.fill(7);
    buffer.render(out.data(), N);
    for (float v : out) assert(v == value);
}

static void renderStats() {
    PlaybackBuffer buffer;
    micphone::RenderStats stats;
    auto counts = stats.snapshot();
    assert(counts.frames == 0 && counts.signalFrames == 0 && counts.bufferFrames == 0);

    std::array<float, packet> block;
    push(buffer, 8192);
    buffer.render(block.data(), 128); // Prebuffered speech has not reached HAL yet.
    stats.add(block.data(), 128);
    counts = stats.snapshot();
    assert(counts.frames == 128 && counts.signalFrames == 0 && counts.bufferFrames == 128);

    buffer.flush();
    buffer.render(block.data(), packet);
    stats.add(block.data(), packet);
    for (float sample : block) assert(sample == 0.25f);
    counts = stats.snapshot();
    assert(counts.frames == 128 + packet && counts.signalFrames == packet && counts.bufferFrames == packet);

    push(buffer, 8192);
    buffer.clear();
    buffer.render(block.data(), packet);
    stats.add(block.data(), packet);
    const float quiet[] = {0.0012f, 0}; // Peak above threshold, RMS below.
    const float signal[] = {0.001f, -0.001f};
    stats.add(quiet, 2);
    stats.add(signal, 2);
    counts = stats.snapshot();
    assert(counts.frames == 128 + 2 * packet + 4 && counts.signalFrames == packet + 2 && counts.bufferFrames == 2);
}

static void decodingAndGaps() {
    PlaybackBuffer buffer;
    const uint8_t bytes[packet * 2 + 1]{};
    buffer.push(nullptr, packet * 2);
    buffer.push(bytes, packet * 2 - 1);
    buffer.push(bytes, packet * 2 + 1);
    assert(buffer.buffered() == 0);
    expect<512>(buffer, 0);

    push(buffer, -32768);
    expect<128>(buffer, 0);
    push(buffer, 32767);
    expect<128>(buffer, 0);
    push(buffer, -12345);
    expect<480>(buffer, -1);
    expect<480>(buffer, 32767 / 32768.0f);

    // HAL blocks may be larger or smaller than a network packet.
    std::array<float, 512> out;
    buffer.render(out.data(), out.size());
    for (size_t i = 0; i < out.size(); ++i)
        assert(out[i] == (i < packet ? -12345 / 32768.0f : 0));
    assert(buffer.buffered() == 0);
    expect<256>(buffer, 0);

    // A single remaining packet must neither wait for future speech nor repeat.
    push(buffer, 8192);
    for (int i = 0; i < 3; ++i) expect<480>(buffer, 0);
    expect<480>(buffer, 0.25f);
    expect<480>(buffer, 0);
    expect<480>(buffer, 0);
}

static void overrunAndResume() {
    PlaybackBuffer buffer;
    for (int i = 1; i <= 500; ++i) push(buffer, i);
    for (int i = 498; i <= 500; ++i) expect<480>(buffer, i / 32768.0f);
    expect<480>(buffer, 0);

    for (int i = 0; i < 6; ++i) push(buffer, 16384);
    expect<2048>(buffer, 0.5f);
    assert(buffer.buffered() == 832);
}

static void repeatedNetworkBursts() {
    // 100 ms of packets arrive together. Keep the newest 90 ms instead
    // of dropping 70 ms of speech every time the queue crosses its limit.
    PlaybackBuffer buffer;
    micphone::RenderStats stats;
    std::array<float, packet> output;
    for (int first = 1; first <= 500; first += 10) {
        for (int i = first; i < first + 10; ++i) push(buffer, i);
        const auto trimmed = buffer.render(output.data(), packet);
        assert(trimmed == packet);
        stats.add(output.data(), packet, trimmed);
        for (float sample : output) assert(sample == (first + 1) / 32768.0f);
        for (int i = first + 2; i < first + 10; ++i) expect<packet>(buffer, i / 32768.0f);
        expect<packet>(buffer, 0);
    }
    assert(stats.snapshot().trimmedFrames == 50 * packet);
    for (int i = 0; i < 10; ++i) push(buffer, i);
    buffer.clear();
    assert(buffer.render(output.data(), packet) == 0);
}

static void utteranceBoundaries() {
    PlaybackBuffer buffer;
    push(buffer, -32768);
    expect<128>(buffer, 0);
    buffer.flush();
    expect<480>(buffer, -1);

    // Exact packet alignment can leave the player running. The next phrase
    // still needs its own prebuffer, even without a callback between phrases.
    buffer.clear();
    push(buffer, 8192);
    expect<128>(buffer, 0);
    buffer.flush();
    buffer.clear();
    assert(buffer.buffered() == 0);
    expect<512>(buffer, 0);

    for (int i = 0; i < 4; ++i) push(buffer, -32768);
    expect<512>(buffer, -1);
    buffer.clear();
    buffer.clear();
    push(buffer, 16384);
    assert(buffer.buffered() == packet);
    expect<128>(buffer, 0);
    buffer.flush();
    expect<480>(buffer, 0.5f);
    expect<512>(buffer, 0);
}

// Advance the producer and consumer clocks in sample time, without sleeping.
static void clockDrift(int ppm, uint32_t frames) {
    PlaybackBuffer buffer;
    std::array<float, 2048> out;
    uint64_t nextPacket = 0, minimum = UINT64_MAX, maximum = 0;
    const auto rate = PlaybackBuffer::sampleRate;
    for (uint64_t t = 0; t < 30 * 60 * rate; t += frames) {
        while (nextPacket <= t * (1000000 + ppm)) {
            push(buffer, 8192);
            nextPacket += uint64_t(packet) * 1000000;
        }
        buffer.render(out.data(), frames);
        if (t < rate) continue;
        for (uint32_t i = 0; i < frames; ++i) assert(out[i] == 0.25f);
        minimum = std::min(minimum, buffer.buffered());
        maximum = std::max(maximum, buffer.buffered());
    }
    std::printf("30 min simulated: %+d ppm, %u frames, post-render queue %llu...%llu samples\n",
                ppm, frames, minimum, maximum);
    assert(minimum > 0 && maximum < 5 * packet);
}

constexpr double radians = 6.283185307179586 / 48;

struct Tone {
    double rms, magnitude, purity;
};

static Tone measureTone(const float *samples, uint32_t count) {
    double energy = 0, sine = 0, cosine = 0;
    for (uint32_t i = 0; i < count; ++i) {
        const double x = samples[i];
        energy += x * x;
        sine += x * std::sin(radians * (i % 48));
        cosine += x * std::cos(radians * (i % 48));
    }
    const double magnitude = 2 * std::hypot(sine, cosine) / count;
    const double purity = energy > 0 ? magnitude * magnitude * count / (2 * energy) : 0;
    return {std::sqrt(energy / count), magnitude, purity};
}

static void stallAndRecover(int ppm, uint32_t stallMS, uint32_t jitterMS) {
    constexpr auto rate = PlaybackBuffer::sampleRate;
    constexpr uint32_t frames = 512, window = rate / 10, stall = 5 * rate;
    const auto resume = stall + stallMS * rate / 1000;
    std::array<uint8_t, 2 * packet> bytes;
    for (uint32_t i = 0; i < packet; ++i) {
        const auto sample = uint16_t(std::lround(0.2 * 32768 * std::sin(radians * i)));
        bytes[2 * i] = uint8_t(sample);
        bytes[2 * i + 1] = uint8_t(sample >> 8);
    }

    PlaybackBuffer buffer;
    std::vector<float> out(31 * rate + frames);
    uint64_t next = 0;
    uint32_t burst = 0;
    for (uint64_t t = 0; t < 31 * rate; t += frames) {
        // Delay alternating packets. After one longer stall, deliver all
        // pending packets together, as a reliable stream would.
        if (t < stall || t >= resume) {
            const auto jitter = jitterMS * rate / 1000;
            while ((next + (next / packet % 2) * jitter) * 1000000 <= t * (1000000 + ppm)) {
                buffer.push(bytes.data(), bytes.size());
                if (t >= resume && t < resume + frames) ++burst;
                next += packet;
            }
        }
        buffer.render(out.data() + t, frames);
        if (stallMS == 58 && t >= resume && t < resume + frames) {
            // Seven full packets of identical tone can hide a dropped packet.
            assert(burst == 7 && buffer.buffered() == 7 * packet - frames);
        }
    }

    // Same 100 ms windows and acceptance thresholds as MicPhoneAudioProbe.
    double worst = 1;
    for (uint32_t t = rate; t < 31 * rate; t += window) {
        const auto tone = measureTone(out.data() + t, window);
        if (t == stall) {
            assert(tone.rms < std::sqrt(0.018)); // Confirm actual starvation.
            continue;
        }
        assert(std::abs(tone.magnitude - 0.2) < 0.02 && tone.purity > 0.98);
        worst = std::min(worst, tone.purity);
    }
    std::printf("%u ms stall: %+d ppm, worst 1 kHz purity outside stall %.5f\n", stallMS, ppm, worst);
    if (stallMS == 58) {
        // Like the AVFoundation reader, measure one continuous 2 s window.
        // Short windows alone can miss a sustained rate error after recovery.
        assert(ppm == 0);
        const auto tone = measureTone(out.data() + 8 * rate, 2 * rate);
        std::printf("Seven packets after stall: 8–10 s RMS %.6f purity %.6f\n", tone.rms, tone.purity);
        assert(std::abs(tone.rms - 0.2 / std::sqrt(2.0)) < 0.01 && tone.purity > 0.98);
    }
}

static void concurrentWrap(bool utterances) {
    PlaybackBuffer buffer;
    std::atomic<bool> done{false};
    std::atomic<int> discarded{0};
    std::thread writer([&] {
        for (int i = 1; i <= 25000; ++i) {
            push(buffer, i);
            if (utterances && i % 7 == 0) {
                buffer.clear();
                discarded.store(i);
            } else if (utterances && i % 7 == 6) {
                buffer.flush();
            }
            if (i % 3 == 0) std::this_thread::yield();
        }
        done.store(true);
    });
    float previous = 0;
    while (!done.load() || buffer.buffered()) {
        std::array<float, 256> out;
        const float cutoff = discarded.load() / 32768.0f;
        buffer.render(out.data(), out.size());
        for (float v : out) {
            if (!v) continue;
            // Each input packet has a unique increasing value. Skips under
            // overload are allowed, reading the wrong generation is not.
            assert(v >= previous && v > cutoff);
            previous = v;
        }
    }
    writer.join();
    assert(previous == 25000 / 32768.0f);
}

int main() {
    renderStats();
    decodingAndGaps();
    overrunAndResume();
    repeatedNetworkBursts();
    utteranceBoundaries();
    clockDrift(500, 512);
    clockDrift(-500, 512);
    clockDrift(-500, 960);
    clockDrift(-500, 1024);
    for (int ppm : {-500, 0, 500}) stallAndRecover(ppm, 40, 4);
    stallAndRecover(0, 58, 0);
    concurrentWrap(false);
    concurrentWrap(true);
    std::puts("PASS PlaybackBuffer: PCM16LE, prebuffer, variable frames, silence, overrun, drift, clear, flush, concurrency, render stats");
}
