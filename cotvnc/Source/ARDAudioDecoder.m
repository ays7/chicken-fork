//
//  ARDAudioDecoder.m
//  Chicken Fork
//
//  AudioToolbox AAC-ELD (48 kHz stereo, 480 samples/frame, no SBR) decoder + AVAudioEngine player.
//

#import "ARDAudioDecoder.h"
#import "debug.h"
#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>

static const double kARDAudioSampleRate = 48000.0;
static const UInt32 kARDAudioChannels = 2;
static const UInt32 kARDAudioFramesPerPacket = 480;
static const NSInteger kARDMaxPendingBuffers = 12; // ~120 ms max latency cushion

typedef struct {
    const void *bytes;
    UInt32 length;
    AudioStreamPacketDescription pktDesc;
    BOOL consumed;
} ARDAACELDInputContext;

static OSStatus ARDAACELDInputDataProc(AudioConverterRef inAudioConverter,
                                       UInt32 *ioNumberDataPackets,
                                       AudioBufferList *ioData,
                                       AudioStreamPacketDescription **outDataPacketDescription,
                                       void *inUserData)
{
    (void)inAudioConverter;
    ARDAACELDInputContext *ctx = (ARDAACELDInputContext *)inUserData;
    if (ctx->consumed || ctx->length == 0) {
        *ioNumberDataPackets = 0;
        return noErr;
    }
    ctx->consumed = YES;
    *ioNumberDataPackets = 1;
    ioData->mNumberBuffers = 1;
    ioData->mBuffers[0].mNumberChannels = kARDAudioChannels;
    ioData->mBuffers[0].mDataByteSize = ctx->length;
    ioData->mBuffers[0].mData = (void *)ctx->bytes;
    if (outDataPacketDescription) {
        ctx->pktDesc.mStartOffset = 0;
        ctx->pktDesc.mVariableFramesInPacket = 0;
        ctx->pktDesc.mDataByteSize = ctx->length;
        *outDataPacketDescription = &ctx->pktDesc;
    }
    return noErr;
}

@implementation ARDAudioDecoder {
    dispatch_queue_t _audioQueue;
    AudioConverterRef _converter;
    AVAudioEngine *_engine;
    AVAudioPlayerNode *_playerNode;
    AVAudioFormat *_pcmFormat;
    NSInteger _pendingBuffers;
    BOOL _muted;
}

- (instancetype)init
{
    self = [super init];
    if (self) {
        _audioQueue = dispatch_queue_create("net.sourceforge.chicken.ard.audio", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)dealloc
{
    [self stop];
}

- (BOOL)isMuted
{
    __block BOOL val = NO;
    dispatch_sync(_audioQueue, ^{
        val = self->_muted;
    });
    return val;
}

- (void)setMuted:(BOOL)muted
{
    dispatch_async(_audioQueue, ^{
        self->_muted = muted;
        if (self->_playerNode) {
            self->_playerNode.volume = muted ? 0.0f : 1.0f;
        }
    });
}

- (BOOL)_ensurePipelineOnQueue
{
    if (_converter && _engine && _playerNode) {
        if (!_engine.isRunning) {
            NSError *err = nil;
            if (![_engine startAndReturnError:&err]) {
                DiagnosticLog(DiagnosticLogLevelBasic, @"ARDAudioDecoder: AVAudioEngine start failed: %@", err);
                return NO;
            }
            [_playerNode play];
        }
        return YES;
    }

    // Input: plain AAC-ELD, 48 kHz, stereo, 480 frames/packet (no SBR)
    AudioStreamBasicDescription inDesc;
    memset(&inDesc, 0, sizeof(inDesc));
    inDesc.mSampleRate = kARDAudioSampleRate;
    inDesc.mFormatID = kAudioFormatMPEG4AAC_ELD;
    inDesc.mChannelsPerFrame = kARDAudioChannels;
    inDesc.mFramesPerPacket = kARDAudioFramesPerPacket;

    // Output: 48 kHz Float32 interleaved stereo PCM
    AudioStreamBasicDescription outDesc;
    memset(&outDesc, 0, sizeof(outDesc));
    outDesc.mSampleRate = kARDAudioSampleRate;
    outDesc.mFormatID = kAudioFormatLinearPCM;
    outDesc.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    outDesc.mBytesPerPacket = sizeof(float) * kARDAudioChannels;
    outDesc.mFramesPerPacket = 1;
    outDesc.mBytesPerFrame = sizeof(float) * kARDAudioChannels;
    outDesc.mChannelsPerFrame = kARDAudioChannels;
    outDesc.mBitsPerChannel = 32;

    OSStatus st = AudioConverterNew(&inDesc, &outDesc, &_converter);
    if (st != noErr || !_converter) {
        DiagnosticLog(DiagnosticLogLevelBasic, @"ARDAudioDecoder: AudioConverterNew(AAC-ELD) failed (%d)", (int)st);
        return NO;
    }

    _pcmFormat = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32
                                                  sampleRate:kARDAudioSampleRate
                                                    channels:kARDAudioChannels
                                                 interleaved:YES];
    _engine = [[AVAudioEngine alloc] init];
    _playerNode = [[AVAudioPlayerNode alloc] init];
    _playerNode.volume = _muted ? 0.0f : 1.0f;

    [_engine attachNode:_playerNode];
    [_engine connect:_playerNode to:_engine.mainMixerNode format:_pcmFormat];

    NSError *err = nil;
    if (![_engine startAndReturnError:&err]) {
        DiagnosticLog(DiagnosticLogLevelBasic, @"ARDAudioDecoder: AVAudioEngine start failed: %@", err);
        [self _tearDownOnQueue];
        return NO;
    }
    [_playerNode play];
    return YES;
}

- (void)_tearDownOnQueue
{
    if (_playerNode) {
        [_playerNode stop];
    }
    if (_engine) {
        [_engine stop];
    }
    _playerNode = nil;
    _engine = nil;
    _pcmFormat = nil;
    _pendingBuffers = 0;
    if (_converter) {
        AudioConverterDispose(_converter);
        _converter = NULL;
    }
}

- (void)enqueueAACELDPayload:(NSData *)payload
{
    if ([payload length] == 0) return;
    NSData *copy = [payload copy];
    dispatch_async(_audioQueue, ^{
        // Ignore 4-byte silent frames before the engine is even started so we don't wake audio hardware unnecessarily.
        if (!self->_engine && [copy length] <= 4) {
            return;
        }
        if (![self _ensurePipelineOnQueue]) {
            return;
        }
        if (self->_pendingBuffers >= kARDMaxPendingBuffers) {
            return; // drop excess backlog to keep latency low
        }

        AVAudioPCMBuffer *pcmBuf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:self->_pcmFormat
                                                                 frameCapacity:kARDAudioFramesPerPacket];
        if (!pcmBuf) return;

        AudioBufferList abl;
        abl.mNumberBuffers = 1;
        abl.mBuffers[0].mNumberChannels = kARDAudioChannels;
        abl.mBuffers[0].mDataByteSize = kARDAudioFramesPerPacket * sizeof(float) * kARDAudioChannels;
        abl.mBuffers[0].mData = pcmBuf.audioBufferList->mBuffers[0].mData;

        ARDAACELDInputContext ctx;
        ctx.bytes = [copy bytes];
        ctx.length = (UInt32)[copy length];
        ctx.consumed = NO;

        UInt32 outFrames = kARDAudioFramesPerPacket;
        OSStatus st = AudioConverterFillComplexBuffer(self->_converter,
                                                      ARDAACELDInputDataProc,
                                                      &ctx,
                                                      &outFrames,
                                                      &abl,
                                                      NULL);
        if (st != noErr || outFrames == 0) {
            return;
        }
        pcmBuf.frameLength = outFrames;
        self->_pendingBuffers += 1;

        __weak ARDAudioDecoder *weakSelf = self;
        [self->_playerNode scheduleBuffer:pcmBuf completionCallbackType:AVAudioPlayerNodeCompletionDataConsumed completionHandler:^(AVAudioPlayerNodeCompletionCallbackType type) {
            (void)type;
            ARDAudioDecoder *strongSelf = weakSelf;
            if (!strongSelf) return;
            dispatch_async(strongSelf->_audioQueue, ^{
                if (strongSelf->_pendingBuffers > 0) {
                    strongSelf->_pendingBuffers -= 1;
                }
            });
        }];
    });
}

- (void)stop
{
    dispatch_sync(_audioQueue, ^{
        [self _tearDownOnQueue];
    });
}

@end
