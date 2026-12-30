#pragma once

#include <algorithm>
#include <array>
#include <atomic>
#include <cstdint>

namespace micphone {

// One serial network producer and one HAL consumer, with independent clocks.
class PlaybackBuffer final {
public:
    static constexpr uint32_t sampleRate = 48000;
    static constexpr uint32_t packet = sampleRate / 100;
    static constexpr uint32_t maxFrames = 8192;

    void push(const uint8_t *bytes, uint32_t byteCount) noexcept {
        if (!bytes || byteCount != 2 * packet) return;
        const auto start = end_.load(std::memory_order_relaxed);
        for (uint32_t i = 0; i < packet; ++i) {
            // Network payloads may have odd byte offsets.
            int32_t value = bytes[i * 2] | (bytes[i * 2 + 1] << 8);
            if (value >= 32768) value -= 65536;
            samples_[(start + i) % capacity].store(value / 32768.0f, std::memory_order_release);
        }
        end_.store(start + packet, std::memory_order_release);
    }

    // The producer publishes absolute boundaries, never moving the playhead.
    // A flush cannot bypass the next utterance's prebuffer after a clear.
    void flush() noexcept {
        flushed_.store(end_.load(std::memory_order_relaxed), std::memory_order_release);
    }

    void clear() noexcept {
        start_.store(end_.load(std::memory_order_relaxed), std::memory_order_release);
    }

    // Only the consumer touches the playhead, startup delay and rate controller.
    uint64_t buffered() const noexcept {
        const auto first = std::max(cursor_, start_.load(std::memory_order_acquire));
        return end_.load(std::memory_order_acquire) - first;
    }

    // Return only source frames skipped to bound backlog, excluding explicit clears.
    uint64_t render(float *out, uint32_t frames) noexcept {
        // Reading end first ensures that observing a new packet also observes
        // any preceding clear. A concurrent clear may already be past this end.
        const auto end = end_.load(std::memory_order_acquire);
        const auto start = start_.load(std::memory_order_acquire);
        if (start != currentStart_) {
            currentStart_ = cursor_ = start;
            reset();
        }
        if (cursor_ >= end) {
            reset();
            std::fill_n(out, frames, 0.0f);
            return 0;
        }
        // Normally aim for 30 ms. Keep two packets in reserve when the HAL
        // block itself is large, so a one-packet clock slip won't starve it.
        const auto target = std::max(3 * packet, frames + 2 * packet);
        const auto limit = target + 6 * packet;
        const auto queued = end - cursor_;
        uint64_t trimmed = 0;
        if (queued > limit) {
            // Trim just the excess on network bursts. Jump back to the
            // startup target only when the writer may have lapped the reader.
            trimmed = queued - (queued > capacity - packet ? target : limit);
            cursor_ += trimmed;
            reset();
        }
        if (!playing_) {
            // Start on the nearest whole packet rather than rounding up.
            if (end - cursor_ < target - packet / 2 && waited_ < target &&
                cursor_ >= flushed_.load(std::memory_order_acquire)) {
                waited_ += frames;
                std::fill_n(out, frames, 0.0f);
                return 0;
            }
            // A short utterance may end before reaching the target.
            playing_ = true;
            // Rebase after an underrun. A burst represents new playout delay,
            // not clock drift. Leave two packets of headroom below the drop limit.
            reserve_ = static_cast<uint32_t>(std::min<uint64_t>(end - cursor_, target + 4 * packet));
        }

        // Smooth the occupancy over ~1 s. Ignore ordinary packet jitter, then
        // allow ±500 ppm clock drift with limited headroom for catching up.
        constexpr double maxCorrection = 600e-6;
        const double error = double(end - cursor_) - std::max(target, reserve_);
        level_ += (error - level_) * (double(frames) / sampleRate);
        const double excess = level_ - std::clamp(level_, -320.0, 400.0);
        const double step = 1.0 + std::clamp(excess / (5 * sampleRate), -maxCorrection, maxCorrection);

        const auto first = cursor_;
        uint32_t i = 0;
        for (; i < frames && cursor_ < end; ++i) {
            const float a = sample(cursor_);
            if (fraction_ && cursor_ + 1 < end) {
                out[i] = a + float(fraction_) * (sample(cursor_ + 1) - a);
            } else {
                out[i] = a;
            }
            fraction_ += step;
            const auto consumed = static_cast<uint32_t>(fraction_);
            cursor_ += consumed;
            fraction_ -= consumed;
        }
        if (i < frames || cursor_ > end) {
            std::fill(out + i, out + frames, 0.0f);
            cursor_ = end;
            reset();
        }

        // The writer can lap a delayed callback. Its next, still unpublished
        // packet might already be reusing these slots. Also discard a block
        // cancelled while rendering. Silence instead of retry.
        if (end_.load(std::memory_order_acquire) - first > capacity - packet ||
            start_.load(std::memory_order_acquire) != start) {
            std::fill_n(out, frames, 0.0f);
            reset();
        }
        return trimmed;
    }

private:
    static constexpr uint32_t capacity = maxFrames * 2;
    static_assert(std::atomic<float>::is_always_lock_free);
    static_assert(std::atomic<uint64_t>::is_always_lock_free);

    float sample(uint64_t frame) const noexcept {
        return samples_[frame % capacity].load(std::memory_order_acquire);
    }

    void reset() noexcept {
        waited_ = 0;
        playing_ = false;
        fraction_ = level_ = 0;
    }

    std::array<std::atomic<float>, capacity> samples_{};
    std::atomic<uint64_t> start_{0}, end_{0}, flushed_{0};
    uint64_t currentStart_ = 0, cursor_ = 0;
    uint32_t waited_ = 0;
    uint32_t reserve_ = 0;
    bool playing_ = false;
    double fraction_ = 0, level_ = 0;
};

} // namespace micphone
