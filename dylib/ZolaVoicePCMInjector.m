#import "ZolaVoicePCMInjector.h"

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudioTypes.h>
#import <mach/mach_time.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <unistd.h>

#define ZV_PCM_TARGET_RATE 48000.0
#define ZV_PCM_MAX_SECONDS 300.0

// ============================================================================
// Thread-safe PCM & one-shot voice-pack session state
// ============================================================================

static os_unfair_lock gZVPCMLock = OS_UNFAIR_LOCK_INIT;
static float *gZVPCMBuffer = NULL;
static size_t gZVPCMTotalFrames = 0;
static double gZVPCMSourceRate = ZV_PCM_TARGET_RATE;
static double gZVPCMCursor = 0.0;

static _Atomic BOOL gZVInjectorArmed = NO;        // Audio replacement active for next/current recording
static _Atomic BOOL gZVSendInProgress = NO;       // Protects voice pack duration until send completes
static _Atomic BOOL gZVAutoSendActive = NO;       // Current session was triggered programmatically
static _Atomic double gZVActiveEngineRate = ZV_PCM_TARGET_RATE;
static _Atomic uint64_t gZVSessionGeneration = 0;

static os_unfair_lock gZVSessionLock = OS_UNFAIR_LOCK_INIT;
static AVAudioSinkNodeReceiverBlock gZVActiveOrigBlock = nil;
static AudioTimeStamp gZVLastTimestamp = {0};
static AVAudioFrameCount gZVLastFrameCount = 1024;
static UInt32 gZVLastChannels = 1;
static __weak id gZVAutoViewModel = nil;
static __weak UIView *gZVAutoBoardView = nil;
static _Atomic BOOL gZVHasHardwareFrame = NO;
static _Atomic BOOL gZVBursting = NO;
static _Atomic BOOL gZVSessionFlushed = YES;
static _Atomic BOOL gZVAutoStopScheduled = NO;
static _Atomic BOOL gZVEngineStoppedAfterFlush = NO;

static dispatch_queue_t ZVBurstQueue(void) {
    static dispatch_queue_t queue = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("com.fadedrk.zolacn.voice.pcm.burst", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static dispatch_queue_t ZVDecodeQueue(void) {
    static dispatch_queue_t queue = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("com.fadedrk.zolacn.voice.pcm.decode", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

// ============================================================================
// Original IMPs (pure objc/runtime.h, zero Substrate)
// ============================================================================

typedef void * (*ZVOrigInitReceiverIMP)(void *selfPtr, SEL _cmd, AVAudioSinkNodeReceiverBlock receiverBlock);
static ZVOrigInitReceiverIMP gZVOrigInitReceiverBlock = NULL;

typedef BOOL (*ZVOrigStartEngineIMP)(id self, SEL _cmd, NSError * __autoreleasing *outError);
static ZVOrigStartEngineIMP gZVOrigStartEngine = NULL;

typedef void (*ZVOrigStopEngineIMP)(id self, SEL _cmd);
static ZVOrigStopEngineIMP gZVOrigStopEngine = NULL;

typedef void (*ZVOrigVoidIdIMP)(id self, SEL _cmd, id arg0);
static ZVOrigVoidIdIMP gZVOrigLongPress = NULL;
static ZVOrigVoidIdIMP gZVOrigMiddleTap = NULL;
static ZVOrigVoidIdIMP gZVOrigRightTap = NULL;

typedef void (*ZVOrigVoidIMP)(id self, SEL _cmd);
static ZVOrigVoidIMP gZVOrigForceStopSend = NULL;

typedef double (*ZVOrigMinDurationIMP)(id self, SEL _cmd);
static ZVOrigMinDurationIMP gZVOrigMinDuration = NULL;

typedef void (*ZVOrigUploadDoneIMP)(id self, SEL _cmd, id uploader, id cfg, id linkOrError);
static ZVOrigUploadDoneIMP gZVOrigUploadDidFinish = NULL;
static ZVOrigUploadDoneIMP gZVOrigUploadDidFail = NULL;

static BOOL gZVSinkHookInstalled = NO;
static BOOL gZVEngineStartHookInstalled = NO;
static BOOL gZVEngineStopHookInstalled = NO;
static BOOL gZVLongPressHookInstalled = NO;
static BOOL gZVMiddleTapHookInstalled = NO;
static BOOL gZVRightTapHookInstalled = NO;
static BOOL gZVForceStopHookInstalled = NO;
static BOOL gZVMinDurationHookInstalled = NO;
static BOOL gZVUploadFinishHookInstalled = NO;
static BOOL gZVUploadFailHookInstalled = NO;

// ============================================================================
// Internal helpers
// ============================================================================

static Method ZVFindDirectInstanceMethod(Class cls, SEL selector) {
    if (!cls || !selector) return NULL;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    Method found = NULL;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == selector) {
            found = methods[i];
            break;
        }
    }
    free(methods);
    return found;
}

static void ZVDisarmAudioInjectionOnly(void) {
    atomic_store(&gZVInjectorArmed, NO);
    atomic_store(&gZVAutoSendActive, NO);
    atomic_store(&gZVAutoStopScheduled, NO);
    atomic_store(&gZVBursting, NO);
    atomic_store(&gZVSessionFlushed, YES);

    os_unfair_lock_lock(&gZVPCMLock);
    if (gZVPCMBuffer) {
        free(gZVPCMBuffer);
        gZVPCMBuffer = NULL;
    }
    gZVPCMTotalFrames = 0;
    gZVPCMCursor = 0.0;
    os_unfair_lock_unlock(&gZVPCMLock);

    os_unfair_lock_lock(&gZVSessionLock);
    gZVActiveOrigBlock = nil;
    gZVAutoViewModel = nil;
    gZVAutoBoardView = nil;
    os_unfair_lock_unlock(&gZVSessionLock);
}

static void ZVFinishVoicePackLifecycle(uint64_t expectedGen) {
    if (expectedGen != 0 && atomic_load(&gZVSessionGeneration) != expectedGen) {
        return;
    }
    ZVDisarmAudioInjectionOnly();
    atomic_store(&gZVSendInProgress, NO);
}

static uint64_t ZVNanosecondsToHostTicks(double nanoseconds) {
    static mach_timebase_info_data_t tb = {0, 0};
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        mach_timebase_info(&tb);
    });
    if (tb.numer == 0) return 0;
    return (uint64_t)((nanoseconds * (double)tb.denom) / (double)tb.numer);
}

static BOOL ZVFillPCMFloat32(float *outSamples, AVAudioFrameCount frameCount, BOOL allowBlockingLock) {
    if (!outSamples || frameCount == 0) return NO;

    if (allowBlockingLock) {
        os_unfair_lock_lock(&gZVPCMLock);
    } else if (!os_unfair_lock_trylock(&gZVPCMLock)) {
        memset(outSamples, 0, frameCount * sizeof(float));
        return NO;
    }

    if (!gZVPCMBuffer || gZVPCMTotalFrames == 0) {
        os_unfair_lock_unlock(&gZVPCMLock);
        memset(outSamples, 0, frameCount * sizeof(float));
        return NO;
    }

    double engineRate = atomic_load(&gZVActiveEngineRate);
    if (!isfinite(engineRate) || engineRate < 8000.0) engineRate = ZV_PCM_TARGET_RATE;
    double step = gZVPCMSourceRate / engineRate;
    BOOL consumedAny = NO;

    for (AVAudioFrameCount i = 0; i < frameCount; i++) {
        size_t idx = (size_t)gZVPCMCursor;
        if (idx >= gZVPCMTotalFrames) {
            outSamples[i] = 0.0f;
        } else {
            consumedAny = YES;
            if (step == 1.0 || idx + 1 >= gZVPCMTotalFrames) {
                outSamples[i] = gZVPCMBuffer[idx];
            } else {
                double frac = gZVPCMCursor - (double)idx;
                outSamples[i] = (float)(gZVPCMBuffer[idx] * (1.0 - frac) + gZVPCMBuffer[idx + 1] * frac);
            }
            gZVPCMCursor += step;
        }
    }

    os_unfair_lock_unlock(&gZVPCMLock);
    return consumedAny;
}

/// Executes the burst flush loop (MUST be called off the main thread, e.g. on ZVBurstQueue).
static void ZVRunBurstFlushOnCurrentThread(void) {
    if (!atomic_load(&gZVInjectorArmed)) return;

    BOOL expected = NO;
    if (!atomic_compare_exchange_strong(&gZVSessionFlushed, &expected, YES)) {
        return;
    }

    atomic_store(&gZVBursting, YES);
    usleep(5000); // 5ms settle for any in-flight hardware audio callback

    os_unfair_lock_lock(&gZVSessionLock);
    AVAudioSinkNodeReceiverBlock origBlock = gZVActiveOrigBlock;
    AudioTimeStamp ts = gZVLastTimestamp;
    AVAudioFrameCount frameCount = gZVLastFrameCount;
    UInt32 channels = gZVLastChannels;
    os_unfair_lock_unlock(&gZVSessionLock);

    if (!origBlock) {
        atomic_store(&gZVBursting, NO);
        return;
    }

    if (frameCount == 0 || frameCount > 4096) frameCount = 1024;
    if (channels == 0) channels = 1;

    os_unfair_lock_lock(&gZVPCMLock);
    double startCursor = gZVPCMCursor;
    size_t totalFrames = gZVPCMTotalFrames;
    os_unfair_lock_unlock(&gZVPCMLock);

    if (totalFrames == 0 || startCursor >= (double)totalFrames) {
        atomic_store(&gZVBursting, NO);
        return;
    }

    double engineRate = atomic_load(&gZVActiveEngineRate);
    if (!isfinite(engineRate) || engineRate < 8000.0) engineRate = ZV_PCM_TARGET_RATE;

    if (!atomic_load(&gZVHasHardwareFrame)) {
        memset(&ts, 0, sizeof(ts));
        ts.mSampleTime = 0.0;
        ts.mHostTime = mach_absolute_time();
        ts.mRateScalar = 1.0;
        ts.mFlags = kAudioTimeStampSampleTimeValid | kAudioTimeStampHostTimeValid | kAudioTimeStampRateScalarValid;
    }

    double blockDurationNs = ((double)frameCount / engineRate) * 1e9;
    uint64_t hostTickStep = ZVNanosecondsToHostTicks(blockDurationNs);

    float fakeSamples[4096];
    UInt32 burstBlocks = 0;

    while (1) {
        if (!ZVFillPCMFloat32(fakeSamples, frameCount, YES)) {
            break;
        }

        ts.mSampleTime += (double)frameCount;
        if (ts.mFlags & kAudioTimeStampHostTimeValid) {
            ts.mHostTime += hostTickStep;
        }

        AudioBufferList fakeList;
        fakeList.mNumberBuffers = 1;
        fakeList.mBuffers[0].mNumberChannels = channels;
        fakeList.mBuffers[0].mDataByteSize = frameCount * sizeof(float);
        fakeList.mBuffers[0].mData = fakeSamples;

        origBlock(&ts, frameCount, &fakeList);
        burstBlocks++;

        // Pace every 16 blocks (~0.34s of audio) with 3ms sleep so AACAudioEncoder &
        // VoiceContinuousUploader drain smoothly without dropping chunks.
        if ((burstBlocks % 16) == 0) {
            usleep(3000);
        }
    }

    // Allow serial encodingQueue to finish encoding the trailing AAC packets before stop/isEnded
    usleep(150000);
    atomic_store(&gZVBursting, NO);
}

static void ZVTriggerAutoBurstAndStop(uint64_t generation) {
    dispatch_async(ZVBurstQueue(), ^{
        if (atomic_load(&gZVSessionGeneration) != generation || !atomic_load(&gZVInjectorArmed)) {
            return;
        }

        ZVRunBurstFlushOnCurrentThread();
        atomic_store(&gZVEngineStoppedAfterFlush, NO);

        dispatch_async(dispatch_get_main_queue(), ^{
            if (atomic_load(&gZVSessionGeneration) != generation) return;

            os_unfair_lock_lock(&gZVSessionLock);
            id viewModel = gZVAutoViewModel;
            UIView *boardView = gZVAutoBoardView;
            os_unfair_lock_unlock(&gZVSessionLock);

            SEL forceStopSel = sel_registerName("forceStopRecordingByTappingSend");
            if (viewModel && [viewModel respondsToSelector:forceStopSel]) {
                ((void (*)(id, SEL))[viewModel methodForSelector:forceStopSel])(viewModel, forceStopSel);
            }

            // Safety fallback: if forceStopRecordingByTappingSend did not stop the engine
            // within 300ms (e.g. different board state), tap the VoiceBoard send button directly.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(300 * NSEC_PER_MSEC)),
                           dispatch_get_main_queue(), ^{
                if (atomic_load(&gZVSessionGeneration) != generation) return;
                if (atomic_load(&gZVEngineStoppedAfterFlush)) return;

                SEL rightTapSel = sel_registerName("rightButtonTappedWithSender:");
                if (boardView && [boardView respondsToSelector:rightTapSel]) {
                    ((void (*)(id, SEL, id))[boardView methodForSelector:rightTapSel])(boardView, rightTapSel, nil);
                }
            });
        });
    });
}

// ============================================================================
// Pure objc/runtime.h Hook Implementations
// ============================================================================

static BOOL ZVHookStartEngine(id self, SEL _cmd, NSError * __autoreleasing *outError) {
    BOOL ok = gZVOrigStartEngine ? gZVOrigStartEngine(self, _cmd, outError) : NO;
    if (ok && [self isKindOfClass:[AVAudioEngine class]]) {
        AVAudioInputNode *inputNode = ((AVAudioEngine *)self).inputNode;
        AVAudioFormat *outFmt = inputNode ? [inputNode outputFormatForBus:0] : nil;
        if (outFmt && isfinite(outFmt.sampleRate) && outFmt.sampleRate >= 8000.0) {
            atomic_store(&gZVActiveEngineRate, outFmt.sampleRate);
        }
    }
    return ok;
}

static void ZVHookStopEngine(id self, SEL _cmd) {
    if (gZVOrigStopEngine) {
        gZVOrigStopEngine(self, _cmd);
    }

    if (atomic_load(&gZVInjectorArmed) && atomic_load(&gZVHasHardwareFrame) && !atomic_load(&gZVSessionFlushed)) {
        // Fallback: another path stopped the engine without going through our UI hooks
        if ([NSThread isMainThread]) {
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            dispatch_async(ZVBurstQueue(), ^{
                ZVRunBurstFlushOnCurrentThread();
                dispatch_semaphore_signal(sem);
            });
            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)));
        } else {
            ZVRunBurstFlushOnCurrentThread();
        }
    }

    if (atomic_load(&gZVSessionFlushed)) {
        atomic_store(&gZVEngineStoppedAfterFlush, YES);
    }

    // Disarm audio capture immediately after engine stops so next mic tap uses real mic.
    // Keep gZVSendInProgress alive briefly until upload/addSendingVoice finishes (or timeout).
    if (atomic_load(&gZVInjectorArmed)) {
        uint64_t gen = atomic_load(&gZVSessionGeneration);
        ZVDisarmAudioInjectionOnly();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            ZVFinishVoicePackLifecycle(gen);
        });
    }
}

static void *ZVHookInitWithReceiverBlock(void *selfPtr, SEL _cmd, AVAudioSinkNodeReceiverBlock receiverBlock) {
    if (!receiverBlock || !gZVOrigInitReceiverBlock) {
        return gZVOrigInitReceiverBlock ? gZVOrigInitReceiverBlock(selfPtr, _cmd, receiverBlock) : NULL;
    }

    AVAudioSinkNodeReceiverBlock origBlock = [receiverBlock copy];

    // If a voice pack is armed, bind this AVAudioSinkNode session
    if (atomic_load(&gZVInjectorArmed)) {
        os_unfair_lock_lock(&gZVPCMLock);
        gZVPCMCursor = 0.0;
        os_unfair_lock_unlock(&gZVPCMLock);

        os_unfair_lock_lock(&gZVSessionLock);
        gZVActiveOrigBlock = origBlock;
        memset(&gZVLastTimestamp, 0, sizeof(gZVLastTimestamp));
        gZVLastFrameCount = 1024;
        gZVLastChannels = 1;
        os_unfair_lock_unlock(&gZVSessionLock);

        atomic_store(&gZVHasHardwareFrame, NO);
        atomic_store(&gZVBursting, NO);
        atomic_store(&gZVSessionFlushed, NO);
        atomic_store(&gZVAutoStopScheduled, NO);
        atomic_store(&gZVEngineStoppedAfterFlush, NO);
    }

    uint64_t boundGen = atomic_load(&gZVSessionGeneration);

    AVAudioSinkNodeReceiverBlock wrappedBlock = ^OSStatus(const AudioTimeStamp *timestamp,
                                                          AVAudioFrameCount frameCount,
                                                          const AudioBufferList *inputData) {
        if (!atomic_load(&gZVInjectorArmed) || atomic_load(&gZVSessionGeneration) != boundGen) {
            return origBlock(timestamp, frameCount, inputData);
        }

        if (atomic_load(&gZVBursting) || atomic_load(&gZVSessionFlushed)) {
            return noErr;
        }

        if (!inputData || inputData->mNumberBuffers == 0 || frameCount == 0) {
            return origBlock(timestamp, frameCount, inputData);
        }

        UInt32 bytes0 = inputData->mBuffers[0].mDataByteSize;
        if (inputData->mNumberBuffers == 1 && bytes0 == frameCount * sizeof(float) && frameCount <= 4096) {
            if (timestamp && os_unfair_lock_trylock(&gZVSessionLock)) {
                gZVLastTimestamp = *timestamp;
                gZVLastFrameCount = frameCount;
                gZVLastChannels = inputData->mBuffers[0].mNumberChannels;
                os_unfair_lock_unlock(&gZVSessionLock);
            }
            atomic_store(&gZVHasHardwareFrame, YES);

            // If triggered via one-click auto-send, schedule background burst flush ~250ms
            // after the first live frame so VoiceContinuousUploader session is open.
            if (atomic_load(&gZVAutoSendActive)) {
                BOOL expected = NO;
                if (atomic_compare_exchange_strong(&gZVAutoStopScheduled, &expected, YES)) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(250 * NSEC_PER_MSEC)),
                                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                        ZVTriggerAutoBurstAndStop(boundGen);
                    });
                }
            }

            float fakeSamples[4096];
            ZVFillPCMFloat32(fakeSamples, frameCount, NO);

            AudioBufferList fakeList;
            fakeList.mNumberBuffers = 1;
            fakeList.mBuffers[0].mNumberChannels = inputData->mBuffers[0].mNumberChannels;
            fakeList.mBuffers[0].mDataByteSize = bytes0;
            fakeList.mBuffers[0].mData = fakeSamples;

            return origBlock(timestamp, frameCount, &fakeList);
        }

        return origBlock(timestamp, frameCount, inputData);
    };

    return gZVOrigInitReceiverBlock(selfPtr, _cmd, wrappedBlock);
}

static void ZVHookMiddleButtonLongPressed(id self, SEL _cmd, id recognizer) {
    if (atomic_load(&gZVInjectorArmed) && [recognizer isKindOfClass:[UIGestureRecognizer class]]) {
        UIGestureRecognizerState st = ((UIGestureRecognizer *)recognizer).state;
        if (st == UIGestureRecognizerStateEnded && !atomic_load(&gZVSessionFlushed)) {
            // Execute burst flush on background queue while preserving recognizer.state == Ended
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            dispatch_async(ZVBurstQueue(), ^{
                ZVRunBurstFlushOnCurrentThread();
                dispatch_semaphore_signal(sem);
            });
            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)));
        } else if (st == UIGestureRecognizerStateCancelled || st == UIGestureRecognizerStateFailed) {
            ZVFinishVoicePackLifecycle(atomic_load(&gZVSessionGeneration));
        }
    }
    if (gZVOrigLongPress) {
        gZVOrigLongPress(self, _cmd, recognizer);
    }
}

static void ZVHookMiddleButtonTapped(id self, SEL _cmd, id recognizer) {
    if (atomic_load(&gZVInjectorArmed) && atomic_load(&gZVHasHardwareFrame) && !atomic_load(&gZVSessionFlushed)) {
        dispatch_async(ZVBurstQueue(), ^{
            ZVRunBurstFlushOnCurrentThread();
            dispatch_async(dispatch_get_main_queue(), ^{
                if (gZVOrigMiddleTap) gZVOrigMiddleTap(self, _cmd, recognizer);
            });
        });
        return;
    }
    if (gZVOrigMiddleTap) {
        gZVOrigMiddleTap(self, _cmd, recognizer);
    }
}

static void ZVHookRightButtonTapped(id self, SEL _cmd, id sender) {
    if (atomic_load(&gZVInjectorArmed) && atomic_load(&gZVHasHardwareFrame) && !atomic_load(&gZVSessionFlushed)) {
        dispatch_async(ZVBurstQueue(), ^{
            ZVRunBurstFlushOnCurrentThread();
            dispatch_async(dispatch_get_main_queue(), ^{
                if (gZVOrigRightTap) gZVOrigRightTap(self, _cmd, sender);
            });
        });
        return;
    }
    if (gZVOrigRightTap) {
        gZVOrigRightTap(self, _cmd, sender);
    }
}

static void ZVHookForceStopSend(id self, SEL _cmd) {
    if (atomic_load(&gZVInjectorArmed) && atomic_load(&gZVHasHardwareFrame) && !atomic_load(&gZVSessionFlushed)) {
        dispatch_async(ZVBurstQueue(), ^{
            ZVRunBurstFlushOnCurrentThread();
            dispatch_async(dispatch_get_main_queue(), ^{
                if (gZVOrigForceStopSend) gZVOrigForceStopSend(self, _cmd);
            });
        });
        return;
    }
    if (gZVOrigForceStopSend) {
        gZVOrigForceStopSend(self, _cmd);
    }
}

static double ZVHookVoiceRecordMinDuration(id self, SEL _cmd) {
    double orig = gZVOrigMinDuration ? gZVOrigMinDuration(self, _cmd) : 1.0;
    if (atomic_load(&gZVInjectorArmed)) {
        return 0.05;
    }
    return orig;
}

static void ZVHookUploadDidFinish(id self, SEL _cmd, id uploader, id cfg, id fileLink) {
    if (gZVOrigUploadDidFinish) {
        gZVOrigUploadDidFinish(self, _cmd, uploader, cfg, fileLink);
    }
    if (atomic_load(&gZVSendInProgress)) {
        uint64_t gen = atomic_load(&gZVSessionGeneration);
        ZVDisarmAudioInjectionOnly();
        // Keep gZVSendInProgress for 2s so BaseChatTVC addSendingVoice sees it and skips custom duration
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            ZVFinishVoicePackLifecycle(gen);
        });
    }
}

static void ZVHookUploadDidFail(id self, SEL _cmd, id uploader, id cfg, id error) {
    if (gZVOrigUploadDidFail) {
        gZVOrigUploadDidFail(self, _cmd, uploader, cfg, error);
    }
    if (atomic_load(&gZVSendInProgress)) {
        ZVFinishVoicePackLifecycle(atomic_load(&gZVSessionGeneration));
    }
}

// ============================================================================
// Audio Decoder (ExtAudioFile -> 48kHz Mono Float32)
// ============================================================================

static BOOL ZVDecodeFileTo48kFloat32(NSURL *fileURL,
                                     float **samplesOut,
                                     size_t *framesOut,
                                     NSString **errorMessageOut) {
    if (!fileURL.isFileURL || ![[NSFileManager defaultManager] fileExistsAtPath:fileURL.path]) {
        if (errorMessageOut) *errorMessageOut = @"音频文件不存在或不可访问";
        return NO;
    }

    ExtAudioFileRef extFile = NULL;
    OSStatus status = ExtAudioFileOpenURL((__bridge CFURLRef)fileURL, &extFile);
    if (status != noErr || !extFile) {
        if (errorMessageOut) *errorMessageOut = [NSString stringWithFormat:@"无法打开音频文件（%d）", (int)status];
        return NO;
    }

    AudioStreamBasicDescription clientFormat = {0};
    clientFormat.mSampleRate = ZV_PCM_TARGET_RATE;
    clientFormat.mFormatID = kAudioFormatLinearPCM;
    clientFormat.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved;
    clientFormat.mBitsPerChannel = 32;
    clientFormat.mChannelsPerFrame = 1;
    clientFormat.mFramesPerPacket = 1;
    clientFormat.mBytesPerFrame = sizeof(float);
    clientFormat.mBytesPerPacket = sizeof(float);

    status = ExtAudioFileSetProperty(extFile,
                                     kExtAudioFileProperty_ClientDataFormat,
                                     sizeof(clientFormat),
                                     &clientFormat);
    if (status != noErr) {
        ExtAudioFileDispose(extFile);
        if (errorMessageOut) *errorMessageOut = [NSString stringWithFormat:@"音频解码配置失败（%d）", (int)status];
        return NO;
    }

    const UInt32 chunkFrames = 8192;
    const size_t maxFrames = (size_t)(ZV_PCM_TARGET_RATE * ZV_PCM_MAX_SECONDS);
    float *chunkBuf = (float *)malloc(chunkFrames * sizeof(float));
    size_t capacity = (size_t)(ZV_PCM_TARGET_RATE * 10);
    float *accumBuf = (float *)malloc(capacity * sizeof(float));
    size_t totalFrames = 0;
    BOOL exceededLimit = NO;

    if (!chunkBuf || !accumBuf) {
        if (chunkBuf) free(chunkBuf);
        if (accumBuf) free(accumBuf);
        ExtAudioFileDispose(extFile);
        if (errorMessageOut) *errorMessageOut = @"内存不足，无法解码语音包";
        return NO;
    }

    while (1) {
        AudioBufferList abl;
        abl.mNumberBuffers = 1;
        abl.mBuffers[0].mNumberChannels = 1;
        abl.mBuffers[0].mDataByteSize = chunkFrames * sizeof(float);
        abl.mBuffers[0].mData = chunkBuf;

        UInt32 numFrames = chunkFrames;
        status = ExtAudioFileRead(extFile, &numFrames, &abl);
        if (status != noErr || numFrames == 0) break;

        if (totalFrames + numFrames > maxFrames) {
            exceededLimit = YES;
            break;
        }

        if (totalFrames + numFrames > capacity) {
            size_t newCap = MAX(capacity * 2, totalFrames + numFrames + (size_t)ZV_PCM_TARGET_RATE);
            if (newCap > maxFrames) newCap = maxFrames;
            float *resized = (float *)realloc(accumBuf, newCap * sizeof(float));
            if (!resized) {
                status = -108;
                break;
            }
            accumBuf = resized;
            capacity = newCap;
        }

        memcpy(accumBuf + totalFrames, chunkBuf, numFrames * sizeof(float));
        totalFrames += numFrames;
    }

    free(chunkBuf);
    ExtAudioFileDispose(extFile);

    if (exceededLimit) {
        free(accumBuf);
        if (errorMessageOut) *errorMessageOut = @"语音包超过 5 分钟限制，无法发送";
        return NO;
    }

    if (totalFrames == 0) {
        free(accumBuf);
        if (errorMessageOut) *errorMessageOut = [NSString stringWithFormat:@"音频解码失败或内容为空（%d）", (int)status];
        return NO;
    }

    *samplesOut = accumBuf;
    *framesOut = totalFrames;
    return YES;
}

// ============================================================================
// Safe ivar lookup on ZaloTableViewController (ObjC class) for VoiceBoard
// ============================================================================

static id ZVReadObjCIvarObject(id target, const char *ivarName) {
    if (!target || !ivarName) return nil;
    for (Class cls = object_getClass(target); cls && cls != NSObject.class; cls = class_getSuperclass(cls)) {
        Ivar ivar = class_getInstanceVariable(cls, ivarName);
        if (ivar) {
            const char *type = ivar_getTypeEncoding(ivar);
            if (type && type[0] == '@') {
                return object_getIvar(target, ivar);
            }
            return nil;
        }
    }
    return nil;
}

static BOOL ZVTryAutoStartRecordingOnMainThread(UIViewController *chatController, uint64_t generation) {
    if (!chatController) return NO;

    id viewModel = ZVReadObjCIvarObject(chatController, "_voiceBoardViewModel");
    if (!viewModel) {
        SEL setupSel = sel_registerName("setupVoiceBoardView");
        if ([chatController respondsToSelector:setupSel]) {
            ((void (*)(id, SEL))[chatController methodForSelector:setupSel])(chatController, setupSel);
            viewModel = ZVReadObjCIvarObject(chatController, "_voiceBoardViewModel");
        }
    }
    if (!viewModel) return NO;

    UIView *boardView = ZVReadObjCIvarObject(chatController, "_voiceBoardView");
    SEL startSel = sel_registerName("startRecordFromChatBar");
    if (![viewModel respondsToSelector:startSel]) return NO;

    os_unfair_lock_lock(&gZVSessionLock);
    gZVAutoViewModel = viewModel;
    gZVAutoBoardView = [boardView isKindOfClass:[UIView class]] ? boardView : nil;
    os_unfair_lock_unlock(&gZVSessionLock);

    atomic_store(&gZVAutoSendActive, YES);
    ((void (*)(id, SEL))[viewModel methodForSelector:startSel])(viewModel, startSel);
    return YES;
}

// ============================================================================
// Public API
// ============================================================================

@implementation ZVPCMInjector

+ (BOOL)installHooks {
    Class sinkCls = NSClassFromString(@"AVAudioSinkNode");
    if (sinkCls && !gZVSinkHookInstalled) {
        Method m = class_getInstanceMethod(sinkCls, @selector(initWithReceiverBlock:));
        if (m) {
            gZVOrigInitReceiverBlock = (ZVOrigInitReceiverIMP)method_getImplementation(m);
            method_setImplementation(m, (IMP)ZVHookInitWithReceiverBlock);
            gZVSinkHookInstalled = (gZVOrigInitReceiverBlock != NULL);
        }
    }

    Class engineCls = NSClassFromString(@"AVAudioEngine");
    if (engineCls) {
        if (!gZVEngineStartHookInstalled) {
            Method mStart = class_getInstanceMethod(engineCls, @selector(startAndReturnError:));
            if (mStart) {
                gZVOrigStartEngine = (ZVOrigStartEngineIMP)method_getImplementation(mStart);
                method_setImplementation(mStart, (IMP)ZVHookStartEngine);
                gZVEngineStartHookInstalled = (gZVOrigStartEngine != NULL);
            }
        }
        if (!gZVEngineStopHookInstalled) {
            Method mStop = class_getInstanceMethod(engineCls, @selector(stop));
            if (mStop) {
                gZVOrigStopEngine = (ZVOrigStopEngineIMP)method_getImplementation(mStop);
                method_setImplementation(mStop, (IMP)ZVHookStopEngine);
                gZVEngineStopHookInstalled = (gZVOrigStopEngine != NULL);
            }
        }
    }

    Class boardViewCls = NSClassFromString(@"CommFeatureBusiness.VoiceBoardView");
    if (!boardViewCls) boardViewCls = NSClassFromString(@"_TtC19CommFeatureBusiness14VoiceBoardView");
    if (boardViewCls) {
        if (!gZVLongPressHookInstalled) {
            Method m = ZVFindDirectInstanceMethod(boardViewCls, sel_registerName("middleButtonLongPressedWithRecognizer:"));
            if (m) {
                gZVOrigLongPress = (ZVOrigVoidIdIMP)method_getImplementation(m);
                method_setImplementation(m, (IMP)ZVHookMiddleButtonLongPressed);
                gZVLongPressHookInstalled = (gZVOrigLongPress != NULL);
            }
        }
        if (!gZVMiddleTapHookInstalled) {
            Method m = ZVFindDirectInstanceMethod(boardViewCls, sel_registerName("middleButtonTappedWithRecognizer:"));
            if (m) {
                gZVOrigMiddleTap = (ZVOrigVoidIdIMP)method_getImplementation(m);
                method_setImplementation(m, (IMP)ZVHookMiddleButtonTapped);
                gZVMiddleTapHookInstalled = (gZVOrigMiddleTap != NULL);
            }
        }
        if (!gZVRightTapHookInstalled) {
            Method m = ZVFindDirectInstanceMethod(boardViewCls, sel_registerName("rightButtonTappedWithSender:"));
            if (m) {
                gZVOrigRightTap = (ZVOrigVoidIdIMP)method_getImplementation(m);
                method_setImplementation(m, (IMP)ZVHookRightButtonTapped);
                gZVRightTapHookInstalled = (gZVOrigRightTap != NULL);
            }
        }
    }

    Class vmCls = NSClassFromString(@"CommFeatureBusiness.VoiceBoardViewModel");
    if (!vmCls) vmCls = NSClassFromString(@"_TtC19CommFeatureBusiness19VoiceBoardViewModel");
    if (vmCls) {
        if (!gZVForceStopHookInstalled) {
            Method m = ZVFindDirectInstanceMethod(vmCls, sel_registerName("forceStopRecordingByTappingSend"));
            if (m) {
                gZVOrigForceStopSend = (ZVOrigVoidIMP)method_getImplementation(m);
                method_setImplementation(m, (IMP)ZVHookForceStopSend);
                gZVForceStopHookInstalled = (gZVOrigForceStopSend != NULL);
            }
        }
        if (!gZVUploadFinishHookInstalled) {
            Method m = ZVFindDirectInstanceMethod(vmCls, sel_registerName("uploader:sessionConfiguration:didFinishWithFileLink:"));
            if (m) {
                gZVOrigUploadDidFinish = (ZVOrigUploadDoneIMP)method_getImplementation(m);
                method_setImplementation(m, (IMP)ZVHookUploadDidFinish);
                gZVUploadFinishHookInstalled = (gZVOrigUploadDidFinish != NULL);
            }
        }
        if (!gZVUploadFailHookInstalled) {
            Method m = ZVFindDirectInstanceMethod(vmCls, sel_registerName("uploader:sessionConfiguration:didStopWithError:"));
            if (m) {
                gZVOrigUploadDidFail = (ZVOrigUploadDoneIMP)method_getImplementation(m);
                method_setImplementation(m, (IMP)ZVHookUploadDidFail);
                gZVUploadFailHookInstalled = (gZVOrigUploadDidFail != NULL);
            }
        }
    }

    Class cfgCls = NSClassFromString(@"CommFeatureBase.ZCFVoiceConfig");
    if (!cfgCls) cfgCls = NSClassFromString(@"_TtC15CommFeatureBase14ZCFVoiceConfig");
    if (cfgCls && !gZVMinDurationHookInstalled) {
        Method m = class_getClassMethod(cfgCls, sel_registerName("voiceRecordMinDuration"));
        if (m) {
            gZVOrigMinDuration = (ZVOrigMinDurationIMP)method_getImplementation(m);
            method_setImplementation(m, (IMP)ZVHookVoiceRecordMinDuration);
            gZVMinDurationHookInstalled = (gZVOrigMinDuration != NULL);
        }
    }

    return gZVSinkHookInstalled && gZVEngineStartHookInstalled && gZVEngineStopHookInstalled;
}

+ (BOOL)isVoicePackSendInProgress {
    return atomic_load(&gZVSendInProgress) || atomic_load(&gZVInjectorArmed);
}

+ (void)cancelAndReset {
    atomic_fetch_add(&gZVSessionGeneration, 1);
    ZVFinishVoicePackLifecycle(0);
}

+ (void)prepareAndSendVoicePackAtURL:(NSURL *)fileURL
                      chatController:(UIViewController *)chatController
                          completion:(void (^)(BOOL autoTriggered, NSString * _Nullable errorMessage))completion {
    [self installHooks];
    if (!gZVSinkHookInstalled) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(NO, @"音频注入入口尚未就绪，请重启 Zalo 后重试");
            });
        }
        return;
    }

    __weak UIViewController *weakChat = chatController;
    dispatch_async(ZVDecodeQueue(), ^{
        float *samples = NULL;
        size_t totalFrames = 0;
        NSString *errMsg = nil;

        if (!ZVDecodeFileTo48kFloat32(fileURL, &samples, &totalFrames, &errMsg)) {
            if (completion) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(NO, errMsg ?: @"语音包解码失败");
                });
            }
            return;
        }

        uint64_t gen = atomic_fetch_add(&gZVSessionGeneration, 1) + 1;

        os_unfair_lock_lock(&gZVPCMLock);
        if (gZVPCMBuffer) free(gZVPCMBuffer);
        gZVPCMBuffer = samples;
        gZVPCMTotalFrames = totalFrames;
        gZVPCMSourceRate = ZV_PCM_TARGET_RATE;
        gZVPCMCursor = 0.0;
        os_unfair_lock_unlock(&gZVPCMLock);

        atomic_store(&gZVHasHardwareFrame, NO);
        atomic_store(&gZVBursting, NO);
        atomic_store(&gZVSessionFlushed, NO);
        atomic_store(&gZVAutoStopScheduled, NO);
        atomic_store(&gZVAutoSendActive, NO);
        atomic_store(&gZVEngineStoppedAfterFlush, NO);
        atomic_store(&gZVSendInProgress, YES);
        atomic_store(&gZVInjectorArmed, YES);

        // Safety timeout (120s) so an abandoned manual send never sticks mic injection on
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(120 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            if (atomic_load(&gZVSessionGeneration) == gen && atomic_load(&gZVInjectorArmed)) {
                ZVFinishVoicePackLifecycle(gen);
            }
        });

        dispatch_async(dispatch_get_main_queue(), ^{
            UIViewController *strongChat = weakChat;
            BOOL started = ZVTryAutoStartRecordingOnMainThread(strongChat, gen);
            if (!started) {
                if (completion) completion(NO, nil);
                return;
            }

            // Confirm AVAudioSinkNode actually came alive within 1.5s;
            // if not (e.g. mic permission alert or busy state), gracefully fall back to manual short-press.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1500 * NSEC_PER_MSEC)),
                           dispatch_get_main_queue(), ^{
                if (atomic_load(&gZVSessionGeneration) != gen) return;
                BOOL alive = atomic_load(&gZVHasHardwareFrame) || atomic_load(&gZVSessionFlushed);
                if (!alive) {
                    atomic_store(&gZVAutoSendActive, NO);
                }
                if (completion) completion(alive, nil);
            });
        });
    });
}

@end
