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

static const CGFloat kRFBScrollPreciseInitialStep = 12.0;
static const CGFloat kRFBScrollPreciseStep = 28.0;
static const CGFloat kRFBScrollLineStep = 1.0;
static const int kRFBMaxScrollStepsPerEvent = 2;
static const int kRFBMaxLineStepsPerEvent = 1;

static const CGFloat kRDPWheelUnitsPerPoint = 4.0;
static const CGFloat kRDPWheelUnitsPerLine = 120.0;
static const int kRDPMaxWheelChunk = 255;
static const int kRDPMaxWheelEventsPerAxis = 5;
static const uint16_t kScrollWheelRotationMask = 0x01FFu;

static inline int ScrollConsumeDiscreteStepsWithInitial(CGFloat delta,
                                                        bool precise,
                                                        CGFloat preciseInitialStep,
                                                        CGFloat preciseStep,
                                                        CGFloat lineStep,
                                                        int maxSteps,
                                                        CGFloat *accumulator,
                                                        bool *hasEmitted)
{
    if (!accumulator || delta == 0.0 || maxSteps <= 0)
        return 0;

    if ((*accumulator > 0.0 && delta < 0.0) || (*accumulator < 0.0 && delta > 0.0))
    {
        *accumulator = 0.0;
        if (hasEmitted)
            *hasEmitted = false;
    }

    CGFloat repeatStep = precise ? preciseStep : lineStep;
    if (repeatStep <= 0.0)
        return 0;

    CGFloat initialStep = repeatStep;
    if (precise && hasEmitted && preciseInitialStep > 0.0)
        initialStep = preciseInitialStep;

    *accumulator += delta;

    double sign = (*accumulator > 0.0) ? 1.0 : -1.0;
    double mag = fabs((double)(*accumulator));
    bool emitted = (hasEmitted != NULL) ? *hasEmitted : true;
    int steps = 0;

    if (!emitted)
    {
        if (mag < (double)initialStep)
            return 0;
        mag -= (double)initialStep;
        emitted = true;
        steps = 1;
    }

    while (steps < maxSteps && mag >= (double)repeatStep)
    {
        mag -= (double)repeatStep;
        steps++;
    }

    if (steps == 0)
        return 0;

    if (hasEmitted)
        *hasEmitted = emitted;

    if (steps == maxSteps && mag >= (double)repeatStep)
        *accumulator = 0.0;
    else
        *accumulator = (CGFloat)(sign * mag);

    return sign > 0.0 ? steps : -steps;
}

static inline int ScrollConsumeDiscreteSteps(CGFloat delta,
                                             bool precise,
                                             CGFloat preciseStep,
                                             CGFloat lineStep,
                                             int maxSteps,
                                             CGFloat *accumulator)
{
    return ScrollConsumeDiscreteStepsWithInitial(delta,
                                                 precise,
                                                 preciseStep,
                                                 preciseStep,
                                                 lineStep,
                                                 maxSteps,
                                                 accumulator,
                                                 NULL);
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
