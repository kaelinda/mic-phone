#pragma once

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Use the management functions and producer serially, outside Core Audio's callback.
typedef struct MPFeed MPFeed;

typedef struct {
    uint64_t frames;       // All frames rendered to the HAL output since MPFeedStart.
    uint64_t signalFrames; // Frames in rendered blocks with RMS >= 0.001 (-60 dBFS).
    uint32_t bufferFrames; // Most recent output block size, zero before the first callback.
    uint64_t trimmedFrames; // Queued source frames skipped to bound playback delay.
} MPFeedStats;

bool MPFeedAvailable(void);
// Same checks, with a UTF-8 result (NUL terminated if capacity > 0).
bool MPFeedInspect(char *description, uint32_t capacity);
MPFeed *MPFeedStart(int32_t *error);
// One 10 ms packet, 480 signed little-endian PCM16 samples at 48 kHz.
void MPFeedPush(MPFeed *feed, const uint8_t *bytes, uint32_t byteCount);
// Play the last short packet(s) without waiting for more input.
void MPFeedFlush(MPFeed *feed);
// Discard queued samples and restart prebuffering without stopping the device.
void MPFeedClear(MPFeed *feed);
// Cumulative across clears. A null feed returns all zeros.
MPFeedStats MPFeedGetStats(MPFeed *feed);
bool MPFeedHealthy(MPFeed *feed);
void MPFeedStop(MPFeed *feed);

#ifdef __cplusplus
}
#endif
