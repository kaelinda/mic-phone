#pragma once

#include "include/MicPhoneFeed.h"
#include <atomic>

namespace micphone {

class RenderStats final {
public:
    void add(const float *samples, uint32_t frames, uint64_t trimmed = 0) noexcept {
        double energy = 0;
        for (uint32_t i = 0; i < frames; ++i) {
            const double sample = samples[i];
            energy += sample * sample;
        }
        // Each block increments exactly one counter, so a concurrent snapshot
        // can never report more signal frames than total frames.
        auto &counter = energy >= 0.001 * 0.001 * frames ? signal_ : quiet_;
        counter.fetch_add(frames, std::memory_order_relaxed);
        if (trimmed) trimmed_.fetch_add(trimmed, std::memory_order_relaxed);
        block_.store(frames, std::memory_order_relaxed);
    }

    MPFeedStats snapshot() const noexcept {
        const auto signal = signal_.load(std::memory_order_relaxed);
        return {signal + quiet_.load(std::memory_order_relaxed), signal,
                block_.load(std::memory_order_relaxed), trimmed_.load(std::memory_order_relaxed)};
    }

private:
    static_assert(std::atomic<uint64_t>::is_always_lock_free);
    static_assert(std::atomic<uint32_t>::is_always_lock_free);
    std::atomic<uint64_t> signal_{0}, quiet_{0}, trimmed_{0};
    std::atomic<uint32_t> block_{0};
};

} // namespace micphone
