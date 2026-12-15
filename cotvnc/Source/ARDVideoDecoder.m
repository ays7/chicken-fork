//
//  ARDVideoDecoder.m
//  Chicken Fork
//
//  VideoToolbox hardware decoder for Apple High Performance HEVC 4:4:4 and H.264 streams.
//

#import "ARDVideoDecoder.h"
#import "debug.h"
#import <CoreMedia/CoreMedia.h>
#import <VideoToolbox/VideoToolbox.h>

@implementation ARDVideoDecoder {
    VTDecompressionSessionRef _session;
    CMVideoFormatDescriptionRef _formatDesc;
    ARDMediaVideoCodec _activeCodec;
    NSArray<NSData *> *_lastParamSets;
}

- (void)dealloc
{
    [self invalidate];
}

- (void)invalidate
{
    if (_session) {
        VTDecompressionSessionWaitForAsynchronousFrames(_session);
        VTDecompressionSessionInvalidate(_session);
        CFRelease(_session);
        _session = NULL;
    }
    if (_formatDesc) {
        CFRelease(_formatDesc);
        _formatDesc = NULL;
    }
    _lastParamSets = nil;
}

- (BOOL)_configureSessionWithFormatDescription:(CMVideoFormatDescriptionRef)desc codec:(ARDMediaVideoCodec)codec
{
    [self invalidate];
    _formatDesc = (CMVideoFormatDescriptionRef)CFRetain(desc);
    _activeCodec = codec;

    NSDictionary *destAttrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };

    OSStatus st = VTDecompressionSessionCreate(kCFAllocatorDefault,
                                               _formatDesc,
                                               NULL,
                                               (__bridge CFDictionaryRef)destAttrs,
                                               NULL,
                                               &_session);
    if (st != noErr || !_session) {
        DiagnosticLog(DiagnosticLogLevelBasic, @"ARDVideoDecoder: VTDecompressionSessionCreate failed (%d)", (int)st);
        [self invalidate];
        return NO;
    }
    VTSessionSetProperty(_session, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
    return YES;
}

- (BOOL)_ensureFormatForAccessUnit:(ARDAccessUnit *)unit
{
    NSMutableArray<NSData *> *paramSets = [NSMutableArray array];
    if (unit.codec == ARDMediaVideoCodecHEVC) {
        for (NSData *nal in unit.nalUnits) {
            if ([nal length] < 2) continue;
            uint8_t t = (((const uint8_t *)[nal bytes])[0] >> 1) & 0x3Fu;
            if (t == 32 || t == 33 || t == 34) {
                [paramSets addObject:nal];
            }
        }
    } else {
        for (NSData *nal in unit.nalUnits) {
            if ([nal length] < 1) continue;
            uint8_t t = ((const uint8_t *)[nal bytes])[0] & 0x1Fu;
            if (t == 7 || t == 8) {
                [paramSets addObject:nal];
            }
        }
    }

    if ([paramSets count] == 0) {
        return (_session != NULL && _formatDesc != NULL && _activeCodec == unit.codec);
    }
    if (_session != NULL && _activeCodec == unit.codec && [_lastParamSets isEqualToArray:paramSets]) {
        return YES;
    }

    NSUInteger count = [paramSets count];
    const uint8_t **ptrs = (const uint8_t **)calloc(count, sizeof(const uint8_t *));
    size_t *sizes = (size_t *)calloc(count, sizeof(size_t));
    if (!ptrs || !sizes) {
        free(ptrs);
        free(sizes);
        return NO;
    }
    for (NSUInteger i = 0; i < count; i++) {
        ptrs[i] = (const uint8_t *)[paramSets[i] bytes];
        sizes[i] = [paramSets[i] length];
    }

    CMVideoFormatDescriptionRef newDesc = NULL;
    OSStatus st = noErr;
    if (unit.codec == ARDMediaVideoCodecHEVC) {
        st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(kCFAllocatorDefault, count, ptrs, sizes, 4, NULL, &newDesc);
    } else {
        st = CMVideoFormatDescriptionCreateFromH264ParameterSets(kCFAllocatorDefault, count, ptrs, sizes, 4, &newDesc);
    }
    free(ptrs);
    free(sizes);

    if (st != noErr || !newDesc) {
        DiagnosticLog(DiagnosticLogLevelBasic, @"ARDVideoDecoder: FormatDescription creation failed (%d)", (int)st);
        return NO;
    }

    BOOL ok = [self _configureSessionWithFormatDescription:newDesc codec:unit.codec];
    CFRelease(newDesc);
    if (ok) {
        _lastParamSets = [paramSets copy];
    }
    return ok;
}

- (BOOL)decodeAccessUnit:(ARDAccessUnit *)unit
{
    if (![self _ensureFormatForAccessUnit:unit]) {
        return NO;
    }

    // Build 4-byte big-endian length-prefixed AVCC/HVCC sample data (excluding parameter sets)
    NSMutableData *sampleBytes = [NSMutableData data];
    for (NSData *nal in unit.nalUnits) {
        NSUInteger nLen = [nal length];
        if (nLen == 0) continue;
        if (unit.codec == ARDMediaVideoCodecHEVC) {
            uint8_t t = (((const uint8_t *)[nal bytes])[0] >> 1) & 0x3Fu;
            if (t == 32 || t == 33 || t == 34) continue;
        } else {
            uint8_t t = ((const uint8_t *)[nal bytes])[0] & 0x1Fu;
            if (t == 7 || t == 8) continue;
        }
        uint32_t lenBE = CFSwapInt32HostToBig((uint32_t)nLen);
        [sampleBytes appendBytes:&lenBE length:4];
        [sampleBytes appendData:nal];
    }

    if ([sampleBytes length] == 0) {
        return YES;
    }

    CMBlockBufferRef blockBuf = NULL;
    OSStatus st = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault,
                                                     NULL,
                                                     [sampleBytes length],
                                                     kCFAllocatorDefault,
                                                     NULL,
                                                     0,
                                                     [sampleBytes length],
                                                     0,
                                                     &blockBuf);
    if (st != kCMBlockBufferNoErr || !blockBuf) {
        return NO;
    }

    st = CMBlockBufferReplaceDataBytes([sampleBytes bytes], blockBuf, 0, [sampleBytes length]);
    if (st != kCMBlockBufferNoErr) {
        CFRelease(blockBuf);
        return NO;
    }

    size_t sampleSize = [sampleBytes length];
    CMSampleTimingInfo timing = {
        .duration = kCMTimeInvalid,
        .presentationTimeStamp = CMTimeMake((int64_t)unit.timestamp, 24000),
        .decodeTimeStamp = kCMTimeInvalid,
    };
    CMSampleBufferRef sampleBuf = NULL;
    st = CMSampleBufferCreateReady(kCFAllocatorDefault,
                                   blockBuf,
                                   _formatDesc,
                                   1,
                                   1,
                                   &timing,
                                   1,
                                   &sampleSize,
                                   &sampleBuf);
    CFRelease(blockBuf);
    if (st != noErr || !sampleBuf) {
        return NO;
    }

    __block BOOL decodedOK = NO;
    uint32_t ts = unit.timestamp;
    void (^callback)(CVPixelBufferRef, uint32_t) = self.onDecodedFrame;

    VTDecodeInfoFlags infoFlags = 0;
    st = VTDecompressionSessionDecodeFrameWithOutputHandler(_session,
                                                            sampleBuf,
                                                            0, // synchronous on decode queue
                                                            &infoFlags,
                                                            ^(OSStatus status, VTDecodeInfoFlags flags, CVImageBufferRef imageBuffer, CMTime pts, CMTime duration) {
        (void)flags; (void)pts; (void)duration;
        if (status == noErr && imageBuffer != NULL) {
            decodedOK = YES;
            if (callback) {
                callback((CVPixelBufferRef)imageBuffer, ts);
            }
        }
    });
    CFRelease(sampleBuf);

    if (st != noErr) {
        DiagnosticLog(DiagnosticLogLevelBasic, @"ARDVideoDecoder: Decode failed (%d)", (int)st);
        return NO;
    }
    return decodedOK;
}

@end
