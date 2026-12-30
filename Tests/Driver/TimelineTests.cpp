#include "../../Driver/AudioTimeline.hpp"

#include <array>
#include <cassert>
#include <cstdio>
#include <thread>
#include <vector>

using micphone::AudioTimeline;
constexpr auto delay = AudioTimeline::delayFrames;

static void delayedNonDestructiveRead() {
    AudioTimeline ring;
    const float input[] = {0.25f, 0.5f, -0.25f, -0.75f};
    std::array<float, 8> output;
    output.fill(1);
    const std::array<float, 8> silence{};
    ring.read(0, 8, output.data());
    assert(output == silence);
    ring.write(-2, 2, input);
    ring.write(0, 2, input + 2);
    ring.read(0, 8, output.data());
    assert(output == silence);
    const std::array<float, 8> expected{0, 0, 0.25f, 0.5f, -0.25f, -0.75f, 0, 0};
    for (int client = 0; client < 2; ++client) {
        ring.read(delay - 4, 8, output.data());
        assert(output == expected);
    }
}

static void jumpsAndStop() {
    AudioTimeline ring;
    const float data[] = {1, 2, 3, 4};
    std::array<float, 8> output;
    auto read = [&] {
        ring.read(delay, 8, output.data());
        return output;
    };
    ring.write(0, 4, data);
    ring.write(6, 2, data);
    assert((read() == std::array<float, 8>{0, 0, 0, 0, 0, 0, 1, 2}));
    ring.write(0, 4, data);
    assert((read() == std::array<float, 8>{1, 2, 3, 4}));
    ring.reset();
    assert((read() == std::array<float, 8>{}));
    // Resuming at exactly the old cursor must not revive its previous prefix.
    ring.write(4, 1, data + 3);
    assert((read() == std::array<float, 8>{0, 0, 0, 0, 4}));
    ring.write(1, 1, data);
    assert((read() == std::array<float, 8>{0, 1}));
}

static void wrapAndExpiry() {
    AudioTimeline ring;
    constexpr int64_t start = (int64_t{1} << 42) - 9;
    std::vector<float> data(65536);
    for (size_t i = 0; i < data.size(); ++i) data[i] = float(i + 1);
    for (int i = 0; i < 65536; i += 512) {
        ring.write(start + i, 512, data.data() + i);
        std::array<float, 512> output;
        ring.read(start + i, 512, output.data());
        for (int j = 0; j < 512; ++j)
            assert(output[j] == (i < int(delay) ? 0 : data[i + j - delay]));
    }
    float value;
    ring.read(start + delay, 1, &value);
    assert(value == 0);
    ring.write(start, 65536, data.data());
    ring.read(start + delay, 1, &value);
    assert(value == 0);
    ring.read(start + delay + 65535, 1, &value);
    assert(value == data.back());
}

static void concurrentReaders() {
    AudioTimeline ring;
    constexpr int block = 256;
    std::atomic<int> cursor{0};
    std::atomic<int> ready{0};
    auto read = [&] {
        std::array<float, block> data;
        ++ready;
        int index;
        do {
            index = cursor.load();
            if (index <= 0) continue;
            ring.read(int64_t(index) * block + delay, block, data.data());
            // A late reader may miss a block entirely, never get another block.
            assert(data.front() == 0 || data.front() == index);
            for (float v : data) assert(v == data.front());
        } while (index >= 0);
    };
    std::thread first(read), second(read);
    while (ready.load() != 2) std::this_thread::yield();
    for (int i = 1; i <= 10000; ++i) {
        std::array<float, block> data;
        data.fill(float(i));
        ring.write(int64_t(i) * block, block, data.data());
        cursor.store(i);
        if (i % 97 == 0) ring.reset();
    }
    cursor.store(-1);
    first.join();
    second.join();
}

int main() {
    delayedNonDestructiveRead();
    jumpsAndStop();
    wrapAndExpiry();
    concurrentReaders();
    std::puts("PASS AudioTimeline: delay, two readers, gaps, jumps, reset, wrap, expiry, concurrency");
}
