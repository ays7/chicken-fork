//
//  PowerPacingMath.h
//  Chicken
//
//  Pure C helpers for Low-Power Mode frame-acknowledgement pacing and
//  outbound pointer move/drag coalescing.
//

#ifndef POWER_PACING_MATH_H
#define POWER_PACING_MATH_H

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#define kRDPFrameAckQueueCapacity 64u

static const double kLowPowerPointerMoveIntervalSec = 1.0 / 15.0;

typedef struct {
    uint32_t frameId;
    uint32_t totalFramesDecoded;
    bool isSurfaceMarker;
} RDPPendingFrameAck;

typedef struct {
    RDPPendingFrameAck items[kRDPFrameAckQueueCapacity];
    uint32_t head;
    uint32_t count;
} RDPFrameAckQueue;

static inline void RDPFrameAckQueueReset(RDPFrameAckQueue *queue)
{
    if (!queue)
        return;
    memset(queue, 0, sizeof(*queue));
}

static inline void RDPFrameAckQueuePush(RDPFrameAckQueue *queue,
                                        uint32_t frameId,
                                        uint32_t totalFramesDecoded,
                                        bool isSurfaceMarker)
{
    if (!queue)
        return;

    if (queue->count >= kRDPFrameAckQueueCapacity)
    {
        // Drop oldest entry to keep queue bounded without stalling
        queue->head = (queue->head + 1u) % kRDPFrameAckQueueCapacity;
        queue->count = kRDPFrameAckQueueCapacity - 1u;
    }

    uint32_t tail = (queue->head + queue->count) % kRDPFrameAckQueueCapacity;
    queue->items[tail].frameId = frameId;
    queue->items[tail].totalFramesDecoded = totalFramesDecoded;
    queue->items[tail].isSurfaceMarker = isSurfaceMarker;
    queue->count++;
}

static inline bool RDPFrameAckQueuePop(RDPFrameAckQueue *queue, RDPPendingFrameAck *outItem)
{
    if (!queue || queue->count == 0u)
        return false;

    if (outItem)
        *outItem = queue->items[queue->head];

    queue->head = (queue->head + 1u) % kRDPFrameAckQueueCapacity;
    queue->count--;
    return true;
}

static inline double PowerEffectiveFrameInterval(double configuredInterval,
                                                 bool lowPower,
                                                 double now,
                                                 double boostUntil,
                                                 double boostInterval)
{
    if (configuredInterval <= 0.0)
        return 0.0;

    if (lowPower && boostInterval > 0.0 && now < boostUntil && boostInterval < configuredInterval)
        return boostInterval;

    return configuredInterval;
}

static inline uint32_t RDPFrameAckNextWaitMs(double lastAckTime,
                                             double now,
                                             double targetInterval,
                                             bool hasQueued,
                                             uint32_t idleTimeoutMs)
{
    if (!hasQueued)
        return idleTimeoutMs;

    if (targetInterval <= 0.0 || lastAckTime <= 0.0)
        return 0u;

    double remaining = targetInterval - (now - lastAckTime);
    if (remaining <= 0.001)
        return 0u;

    double ms = ceil(remaining * 1000.0);
    if (ms < 1.0)
        return 1u;
    if (ms > (double)idleTimeoutMs)
        return idleTimeoutMs;
    return (uint32_t)ms;
}

static inline bool PointerMoveShouldSendNow(bool lowPower,
                                            double now,
                                            double lastSentTime,
                                            double minInterval,
                                            double *outDelaySec)
{
    if (outDelaySec)
        *outDelaySec = 0.0;

    if (!lowPower || minInterval <= 0.0 || lastSentTime <= 0.0)
        return true;

    double elapsed = now - lastSentTime;
    if (elapsed >= minInterval - 0.002)
        return true;

    if (outDelaySec)
        *outDelaySec = minInterval - elapsed;
    return false;
}

#endif /* POWER_PACING_MATH_H */
