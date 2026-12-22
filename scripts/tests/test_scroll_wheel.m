#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdint.h>

#include "ScrollWheelMath.h"
#include "rfbproto.h"
#include <freerdp/input.h>

static int gTestsRun = 0;

static void check_int(const char *name, int actual, int expected)
{
    gTestsRun++;
    if (actual != expected)
    {
        fprintf(stderr, "FAIL: %s: expected %d, got %d\n", name, expected, actual);
        exit(1);
    }
}

static void check_u16(const char *name, uint16_t actual, uint16_t expected)
{
    gTestsRun++;
    if (actual != expected)
    {
        fprintf(stderr, "FAIL: %s: expected 0x%04X, got 0x%04X\n", name, expected, actual);
        exit(1);
    }
}

static void check_double(const char *name, CGFloat actual, CGFloat expected)
{
    gTestsRun++;
    if (fabs((double)(actual - expected)) > 1e-6)
    {
        fprintf(stderr, "FAIL: %s: expected %.6f, got %.6f\n", name, (double)expected, (double)actual);
        exit(1);
    }
}

static void test_rfb_button_masks(void)
{
    check_int("rfbButton4Mask", rfbButton4Mask, 8);
    check_int("rfbButton5Mask", rfbButton5Mask, 16);
    check_int("rfbButton6Mask", rfbButton6Mask, 32);
    check_int("rfbButton7Mask", rfbButton7Mask, 64);
}

static void test_rfb_discrete_accumulation(void)
{
    CGFloat acc = 0.0;
    check_int("rfb sub-threshold 1", ScrollConsumeDiscreteSteps(8.0, true, kRFBScrollPreciseStep, kRFBScrollLineStep, kRFBMaxScrollStepsPerEvent, &acc), 0);
    check_int("rfb sub-threshold 2", ScrollConsumeDiscreteSteps(8.0, true, kRFBScrollPreciseStep, kRFBScrollLineStep, kRFBMaxScrollStepsPerEvent, &acc), 0);
    check_int("rfb crosses threshold", ScrollConsumeDiscreteSteps(5.0, true, kRFBScrollPreciseStep, kRFBScrollLineStep, kRFBMaxScrollStepsPerEvent, &acc), 1);
    check_double("rfb remainder", acc, 1.0);

    // Direction reversal resets remainder
    check_int("rfb reversal negative", ScrollConsumeDiscreteSteps(-19.5, true, kRFBScrollPreciseStep, kRFBScrollLineStep, kRFBMaxScrollStepsPerEvent, &acc), 0);
    check_double("rfb reversal remainder", acc, -19.5);
    check_int("rfb reversal crosses", ScrollConsumeDiscreteSteps(-1.5, true, kRFBScrollPreciseStep, kRFBScrollLineStep, kRFBMaxScrollStepsPerEvent, &acc), -1);
    check_double("rfb reversal final remainder", acc, -1.0);

    // Clamping to max steps and clearing overflow
    check_int("rfb clamp positive", ScrollConsumeDiscreteSteps(120.0, true, kRFBScrollPreciseStep, kRFBScrollLineStep, kRFBMaxScrollStepsPerEvent, &acc), 5);
    check_double("rfb clamp positive clears acc", acc, 0.0);
    check_int("rfb clamp negative", ScrollConsumeDiscreteSteps(-120.0, true, kRFBScrollPreciseStep, kRFBScrollLineStep, kRFBMaxScrollStepsPerEvent, &acc), -5);
    check_double("rfb clamp negative clears acc", acc, 0.0);

    // Non-precise wheel emits 1 click per line immediately
    check_int("rfb line +1", ScrollConsumeDiscreteSteps(1.0, false, kRFBScrollPreciseStep, kRFBScrollLineStep, kRFBMaxScrollStepsPerEvent, &acc), 1);
    check_int("rfb line -2", ScrollConsumeDiscreteSteps(-2.0, false, kRFBScrollPreciseStep, kRFBScrollLineStep, kRFBMaxScrollStepsPerEvent, &acc), -2);
    check_double("rfb line remainder", acc, 0.0);

    // Zero delta leaves accumulator unchanged
    acc = 3.5;
    check_int("rfb zero delta", ScrollConsumeDiscreteSteps(0.0, true, kRFBScrollPreciseStep, kRFBScrollLineStep, kRFBMaxScrollStepsPerEvent, &acc), 0);
    check_double("rfb zero delta keeps acc", acc, 3.5);
}

static void test_rdp_proportional_units(void)
{
    CGFloat acc = 0.0;
    // 30 pt * 4.0 units/pt = 120 units (1 standard notch)
    check_int("rdp 30pt = 120", ScrollConsumeRDPUnits(30.0, true, kRDPWheelUnitsPerPoint, kRDPWheelUnitsPerLine, &acc), 120);
    check_double("rdp 30pt rem", acc, 0.0);

    // 2.5 pt * 4.0 = 10 units
    check_int("rdp 2.5pt = 10", ScrollConsumeRDPUnits(2.5, true, kRDPWheelUnitsPerPoint, kRDPWheelUnitsPerLine, &acc), 10);

    // Sub-unit accumulation: 0.2 pt * 4.0 = 0.8 -> 0, then +0.8 = 1.6 -> 1 (rem 0.6)
    check_int("rdp 0.2pt #1", ScrollConsumeRDPUnits(0.2, true, kRDPWheelUnitsPerPoint, kRDPWheelUnitsPerLine, &acc), 0);
    check_int("rdp 0.2pt #2", ScrollConsumeRDPUnits(0.2, true, kRDPWheelUnitsPerPoint, kRDPWheelUnitsPerLine, &acc), 1);
    check_double("rdp 0.2pt rem", acc, 0.6);

    // Direction reversal discards positive remainder
    check_int("rdp reverse", ScrollConsumeRDPUnits(-0.5, true, kRDPWheelUnitsPerPoint, kRDPWheelUnitsPerLine, &acc), -2);
    check_double("rdp reverse rem", acc, 0.0);

    // Non-precise line wheel: 1 line = 120 units
    check_int("rdp line +1", ScrollConsumeRDPUnits(1.0, false, kRDPWheelUnitsPerPoint, kRDPWheelUnitsPerLine, &acc), 120);
    check_int("rdp line -1", ScrollConsumeRDPUnits(-1.0, false, kRDPWheelUnitsPerPoint, kRDPWheelUnitsPerLine, &acc), -120);

    // Overflow cap: kRDPMaxWheelChunk * kRDPMaxWheelEventsPerAxis
    int maxTotal = kRDPMaxWheelChunk * kRDPMaxWheelEventsPerAxis;
    check_int("rdp cap positive", ScrollConsumeRDPUnits(5000.0, true, kRDPWheelUnitsPerPoint, kRDPWheelUnitsPerLine, &acc), maxTotal);
    check_double("rdp cap clears acc", acc, 0.0);
    check_int("rdp cap negative", ScrollConsumeRDPUnits(-5000.0, true, kRDPWheelUnitsPerPoint, kRDPWheelUnitsPerLine, &acc), -maxTotal);
    check_double("rdp cap neg clears acc", acc, 0.0);
}

static void test_rdp_flag_encoding(void)
{
    check_u16("FreeRDP WheelRotationMask matches", (uint16_t)WheelRotationMask, kScrollWheelRotationMask);

    // Vertical: up (+120), down (-120)
    check_u16("rdp wheel up +120", ScrollEncodeRDPWheelFlags(PTR_FLAGS_WHEEL, 120), 0x0278u);
    check_u16("rdp wheel down -120", ScrollEncodeRDPWheelFlags(PTR_FLAGS_WHEEL, -120), 0x0388u);

    // Horizontal: right (+120), left (-120)
    check_u16("rdp hwheel right +120", ScrollEncodeRDPWheelFlags(PTR_FLAGS_HWHEEL, 120), 0x0478u);
    check_u16("rdp hwheel left -120", ScrollEncodeRDPWheelFlags(PTR_FLAGS_HWHEEL, -120), 0x0588u);

    // Small proportional negative values (verify 9-bit two's complement)
    check_u16("rdp hwheel -30", ScrollEncodeRDPWheelFlags(PTR_FLAGS_HWHEEL, -30), 0x05E2u);
    check_u16("rdp hwheel -1", ScrollEncodeRDPWheelFlags(PTR_FLAGS_HWHEEL, -1), 0x05FFu);
    check_u16("rdp hwheel +1", ScrollEncodeRDPWheelFlags(PTR_FLAGS_HWHEEL, 1), 0x0401u);

    // Clamping to +-255
    check_u16("rdp clamp +300", ScrollEncodeRDPWheelFlags(PTR_FLAGS_HWHEEL, 300), 0x04FFu);
    check_u16("rdp clamp -300", ScrollEncodeRDPWheelFlags(PTR_FLAGS_HWHEEL, -300), 0x0501u);

    // Verify sign-bit semantics
    uint16_t neg120 = ScrollEncodeRDPWheelFlags(PTR_FLAGS_HWHEEL, -120);
    check_int("rdp -120 has PTR_FLAGS_WHEEL_NEGATIVE", (neg120 & PTR_FLAGS_WHEEL_NEGATIVE) != 0, 1);
    int decoded = (int)(neg120 & WheelRotationMask) - 512;
    check_int("rdp -120 decodes to -120", decoded, -120);
}

int main(void)
{
    @autoreleasepool
    {
        test_rfb_button_masks();
        test_rfb_discrete_accumulation();
        test_rdp_proportional_units();
        test_rdp_flag_encoding();
        printf("PASS: %d scroll wheel checks passed.\n", gTestsRun);
    }
    return 0;
}
