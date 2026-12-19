//
//  ScrollWheelMath.h
//  Chicken
//
//  Pure C helpers for converting macOS NSEvent scroll deltas into discrete
//  RFB wheel button clicks and proportional RDP wheel rotation units.
//

#ifndef SCROLL_WHEEL_MATH_H
#define SCROLL_WHEEL_MATH_H

#include <CoreGraphics/CoreGraphics.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>

static const CGFloat kRFBScrollPreciseStep = 10.0;
static const CGFloat kRFBScrollLineStep = 1.0;
static const int kRFBMaxScrollStepsPerEvent = 5;

static const CGFloat kRDPWheelUnitsPerPoint = 4.0;
static const CGFloat kRDPWheelUnitsPerLine = 120.0;
static const int kRDPMaxWheelChunk = 255;
static const int kRDPMaxWheelEventsPerAxis = 5;
static const uint16_t kScrollWheelRotationMask = 0x01FFu;

static inline int ScrollConsumeDiscreteSteps(CGFloat delta,
                                             bool precise,
                                             CGFloat preciseStep,
                                             CGFloat lineStep,
                                             int maxSteps,
                                             CGFloat *accumulator)
{
    if (!accumulator || delta == 0.0 || maxSteps <= 0)
        return 0;

    if ((*accumulator > 0.0 && delta < 0.0) || (*accumulator < 0.0 && delta > 0.0))
        *accumulator = 0.0;

    CGFloat step = precise ? preciseStep : lineStep;
    if (step <= 0.0)
        return 0;

    *accumulator += delta;

    double rawSteps = trunc((double)(*accumulator / step));
    if (rawSteps == 0.0)
        return 0;

    if (rawSteps > (double)maxSteps)
    {
        *accumulator = 0.0;
        return maxSteps;
    }
    if (rawSteps < -(double)maxSteps)
    {
        *accumulator = 0.0;
        return -maxSteps;
    }

    int steps = (int)rawSteps;
    *accumulator -= (CGFloat)steps * step;
    return steps;
}

static inline int ScrollConsumeRDPUnits(CGFloat delta,
                                        bool precise,
                                        CGFloat unitsPerPoint,
                                        CGFloat unitsPerLine,
                                        CGFloat *accumulator)
{
    if (!accumulator || delta == 0.0)
        return 0;

    CGFloat scaled = delta * (precise ? unitsPerPoint : unitsPerLine);
    if (scaled == 0.0)
        return 0;

    if ((*accumulator > 0.0 && scaled < 0.0) || (*accumulator < 0.0 && scaled > 0.0))
        *accumulator = 0.0;

    *accumulator += scaled;

    double rawUnits = trunc((double)(*accumulator));
    if (rawUnits == 0.0)
        return 0;

    int maxTotal = kRDPMaxWheelChunk * kRDPMaxWheelEventsPerAxis;
    if (rawUnits > (double)maxTotal)
    {
        *accumulator = 0.0;
        return maxTotal;
    }
    if (rawUnits < -(double)maxTotal)
    {
        *accumulator = 0.0;
        return -maxTotal;
    }

    int units = (int)rawUnits;
    *accumulator -= (CGFloat)units;
    return units;
}

static inline uint16_t ScrollEncodeRDPWheelFlags(uint16_t axisFlag, int signedChunk)
{
    if (signedChunk > kRDPMaxWheelChunk)
        signedChunk = kRDPMaxWheelChunk;
    else if (signedChunk < -kRDPMaxWheelChunk)
        signedChunk = -kRDPMaxWheelChunk;

    unsigned int encoded = (unsigned int)signedChunk & (unsigned int)kScrollWheelRotationMask;
    return (uint16_t)(axisFlag | (uint16_t)encoded);
}

#endif /* SCROLL_WHEEL_MATH_H */
