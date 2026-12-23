//
//  test_power_pacing.m
//  Chicken Fork unit tests for PowerPacingMath.h
//

#import <Foundation/Foundation.h>
#include <stdio.h>
#include "../../cotvnc/Source/PowerPacingMath.h"

static int gFailures = 0;

static void check(bool cond, const char *name)
{
    if (!cond) {
        fprintf(stderr, "FAIL: %s\n", name);
        gFailures++;
    }
}

static void testAckQueueFIFOAndWraparound(void)
{
    RDPFrameAckQueue q;
    RDPFrameAckQueueReset(&q);
    check(q.count == 0u, "initial queue empty");

    RDPPendingFrameAck item;
    check(!RDPFrameAckQueuePop(&q, &item), "pop empty returns false");

    RDPFrameAckQueuePush(&q, 10u, 1u, false);
    RDPFrameAckQueuePush(&q, 11u, 2u, true);
    check(q.count == 2u, "queue count 2");

    check(RDPFrameAckQueuePop(&q, &item), "pop first");
    check(item.frameId == 10u && item.totalFramesDecoded == 1u && !item.isSurfaceMarker, "first item matches");

    check(RDPFrameAckQueuePop(&q, &item), "pop second");
    check(item.frameId == 11u && item.totalFramesDecoded == 2u && item.isSurfaceMarker, "second item matches");
    check(q.count == 0u, "queue empty after pops");

    // Push past capacity to verify bounded drop-oldest wraparound
    for (uint32_t i = 0; i < kRDPFrameAckQueueCapacity + 10u; i++) {
        RDPFrameAckQueuePush(&q, 100u + i, i + 1u, false);
    }
    check(q.count == kRDPFrameAckQueueCapacity, "queue capped at capacity");
    check(RDPFrameAckQueuePop(&q, &item), "pop oldest retained");
    check(item.frameId == 110u, "oldest 10 entries dropped cleanly");
}

static void testEffectiveIntervalAndTypingBoost(void)
{
    double interval15 = 1.0 / 15.0;
    double boost30 = 1.0 / 30.0;

    // Unthrottled stays 0.0
    check(PowerEffectiveFrameInterval(0.0, false, 100.0, 101.0, boost30) == 0.0, "unthrottled normal");
    check(PowerEffectiveFrameInterval(0.0, true, 100.0, 101.0, boost30) == 0.0, "unthrottled lowPower");

    // Low power steady 15 fps when boost expired
    check(fabs(PowerEffectiveFrameInterval(interval15, true, 100.5, 100.0, boost30) - interval15) < 1e-6,
          "low power steady 15 fps");

    // Low power typing boost to 30 fps
    check(fabs(PowerEffectiveFrameInterval(interval15, true, 100.0, 100.25, boost30) - boost30) < 1e-6,
          "low power typing boost 30 fps");

    // Normal mode ignores boost
    check(fabs(PowerEffectiveFrameInterval(0.9, false, 100.0, 100.25, boost30) - 0.9) < 1e-6,
          "normal mode ignores boost");
}

static void testAckNextWaitMs(void)
{
    double interval15 = 1.0 / 15.0; // ~66.67 ms

    // No queued acks -> idle timeout
    check(RDPFrameAckNextWaitMs(100.0, 100.01, interval15, false, 1000u) == 1000u, "idle timeout when empty");

    // Queued ack, 20ms elapsed -> ~47ms remaining
    uint32_t waitMs = RDPFrameAckNextWaitMs(100.0, 100.02, interval15, true, 1000u);
    check(waitMs >= 46u && waitMs <= 48u, "remaining wait ~47ms");

    // Queued ack, interval elapsed -> 0ms (due immediately)
    check(RDPFrameAckNextWaitMs(100.0, 100.07, interval15, true, 1000u) == 0u, "due immediately after interval");

    // Queued ack, unthrottled (0.0) -> 0ms
    check(RDPFrameAckNextWaitMs(100.0, 100.001, 0.0, true, 250u) == 0u, "due immediately when unthrottled");
}

static void testPointerMoveCoalescing(void)
{
    double delay = 0.0;

    // Normal mode always sends immediately
    check(PointerMoveShouldSendNow(false, 10.005, 10.000, kLowPowerPointerMoveIntervalSec, &delay),
          "normal mode sends immediately");

    // Low power: first move sends immediately
    check(PointerMoveShouldSendNow(true, 10.000, 0.0, kLowPowerPointerMoveIntervalSec, &delay),
          "low power first move sends immediately");

    // Low power: 10ms later defers for ~56.7ms
    check(!PointerMoveShouldSendNow(true, 10.010, 10.000, kLowPowerPointerMoveIntervalSec, &delay),
          "low power rapid move coalesced");
    check(delay > 0.050 && delay < 0.060, "low power coalesce delay ~56.7ms");

    // Low power: after 1/15s sends immediately
    check(PointerMoveShouldSendNow(true, 10.067, 10.000, kLowPowerPointerMoveIntervalSec, &delay),
          "low power move after 1/15s sends immediately");
}

int main(void)
{
    @autoreleasepool {
        testAckQueueFIFOAndWraparound();
        testEffectiveIntervalAndTypingBoost();
        testAckNextWaitMs();
        testPointerMoveCoalescing();
    }
    if (gFailures == 0) {
        printf("PASS: test_power_pacing (all checks passed)\n");
        return 0;
    }
    fprintf(stderr, "FAIL: test_power_pacing (%d failures)\n", gFailures);
    return 1;
}
