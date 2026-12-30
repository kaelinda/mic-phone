#pragma once

#include <algorithm>
#include <array>
#include <atomic>
#include <cstdint>
#include <limits>

namespace micphone {

// One serialized WriteMix producer. Readers address the same samples by device
// time, so recording from a second app never consumes the first app's audio.
class AudioTimeline final {
public:
    static constexpr uint32_t delayFrames = 2048;

    // Invalidate even an in-flight write without waiting for the I/O thread.
    void reset() noexcept { epoch_.fetch_add(1); }

    void write(int64_t first, uint32_t count, const float* samples) noexcept {
        if (!count) return;
        if (!samples || first > std::numeric_limits<int64_t>::max() - count) {
            reset();
            return;
        }

        auto epoch = epoch_.load();
        if (first != end_.load()) {
            // Discontinuity. If reset won the race, discard this old callback.
            if (!epoch_.compare_exchange_strong(epoch, epoch + 1)) return;
            ++epoch;
        }
        const auto end = first + count;
        const auto start = published_.load() == epoch ? begin_.load() : first;
        const auto retained = std::min<int64_t>(end - start, capacity);

        // Retire overwritten positions before touching their slots. Publish the
        // new end only once all samples in this callback have been written.
        begin_.store(end - retained);
        for (auto i = count - std::min(count, capacity); i < count; ++i)
            slots_[index(first + i)].store(samples[i], std::memory_order_release);
        end_.store(end);
        published_.store(epoch);
    }

    void read(int64_t first, uint32_t count, float* samples) const noexcept {
        if (!samples || !count) return;
        std::fill_n(samples, count, 0.0f);
        if (first < std::numeric_limits<int64_t>::min() + delayFrames) return;
        first -= delayFrames;
        if (first > std::numeric_limits<int64_t>::max() - count) return;

        const auto epoch = published_.load();
        const auto end = std::min(first + count, end_.load());
        const auto begin = std::max(first, begin_.load());
        if (end <= begin || epoch_.load() != epoch) return;

        for (auto frame = begin; frame < end; ++frame)
            samples[frame - first] = slots_[index(frame)].load(std::memory_order_acquire);

        // Never return a mixture of old and new data if the writer wrapped or
        // the feed stopped during the copy. Silence is preferable to a retry.
        if (begin_.load() > begin || epoch_.load() != epoch)
            std::fill_n(samples, count, 0.0f);
    }

private:
    // Writing one block ahead and reading one behind needs 3 blocks plus delay.
    static constexpr uint32_t capacity = 32768;
    static_assert(capacity >= 3 * 8192 + delayFrames);
    static constexpr uint32_t index(int64_t frame) noexcept {
        return static_cast<uint32_t>(frame) % capacity;
    }
    static_assert(std::atomic<float>::is_always_lock_free);
    static_assert(std::atomic<int64_t>::is_always_lock_free);
    static_assert(std::atomic<uint64_t>::is_always_lock_free);

    std::array<std::atomic<float>, capacity> slots_{};
    std::atomic<int64_t> begin_{0}, end_{0};
    std::atomic<uint64_t> epoch_{1}, published_{0};
};

} // namespace micphone
