//
//  VideoDecoderRenderer.m
//  Moonlight
//
//  Created by Cameron Gutman on 10/18/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "VideoDecoderRenderer.h"
#include "Limelight-internal.h"
#include "DynamicHdr.h"
#include "DolbyVisionConfiguration.h"
#include <stdatomic.h>
#import "RendererLayerContainer.h"
#import "MLSDRColorSpace.h"
#import "MLFpsMeter.h"
#import "MLAV1SoftwareDecoder.h"

#include "Limelight.h"
#include <math.h>
#include <pthread.h>
#include <dlfcn.h>
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdocumentation"
#include <libavcodec/avcodec.h>
#include <libavcodec/cbs.h>
#include <libavcodec/cbs_av1.h>
#include <libavformat/avio.h>
#include <libavutil/mem.h>
#pragma clang diagnostic pop
#import "MoonlightEnhanced-Swift.h"

@import VideoToolbox;
@import MetalKit;
@import CoreImage;
#import <os/lock.h>

#if __has_include(<MetalFX/MetalFX.h>)
#import <MetalFX/MetalFX.h>
#define ML_HAS_METALFX 1
#else
#define ML_HAS_METALFX 0
@protocol MTLFXSpatialScaler;
@end
#endif

extern int ff_isom_write_av1c(AVIOContext *pb, const uint8_t *buf, int size,
                              int write_seq_header);

typedef struct MLDecodeFrameContext MLDecodeFrameContext;

@interface VideoDecoderRenderer () <MTKViewDelegate>
@property (nonatomic) int frameRate;
- (void)resetVideoParameterSetState;
- (BOOL)loadSharedMetalPipelineForPixelFormat:(MTLPixelFormat)pixelFormat
                                        error:(NSError **)errorOut;
- (BOOL)currentDisplayHasActiveEDRHeadroom;
- (BOOL)currentDisplaySupportsEDRPresentation;
- (void)prewarmEnhancedDrawableIfNeeded;
- (void)refreshEnhancedHDRPresentationIfNeeded;
- (BOOL)applyPendingHostHDRModeIfNeeded;
- (void)resolveHDRTransferState;
- (void)logStaticHDRMetadataSummary:(NSString *)summary;
- (BOOL)updateDecompressionSessionForFormatChange;
- (void)noteHDR10PlusMetadataForImageBuffer:(CVImageBufferRef)imageBuffer;
- (void)handleDecompressionOutput:(CVImageBufferRef)imageBuffer
            presentationTimeStamp:(CMTime)presentationTimeStamp
                         duration:(CMTime)duration
                     frameContext:(const MLDecodeFrameContext *)frameContext;
- (void)recordRenderedFrameSampleAtTimeMs:(uint64_t)renderSampleNowMs
                            enqueueTimeMs:(uint64_t)enqueueTimeMs;
- (void)recordRenderedFrameSampleAtTimeMs:(uint64_t)renderSampleNowMs
                            enqueueTimeMs:(uint64_t)enqueueTimeMs
                 presentationTimeSeconds:(double)presentationTimeSeconds;
- (NSUInteger)desiredEnhancedDrawableDepth;
- (void)teardownFrameInterpolationProcessor;
- (BOOL)ensureFrameInterpolationOutputPoolForConfiguration:(VTLowLatencyFrameInterpolationConfiguration *)configuration
                                         sourcePixelFormat:(OSType)sourcePixelFormat API_AVAILABLE(macos(26.0));
- (void)requestFrameInterpolationWarmupForStreamWidth:(NSInteger)streamWidth
                                         streamHeight:(NSInteger)streamHeight;
- (void)resolveHDRLuminanceFromHostMetadata:(const SS_HDR_METADATA *)hostHdrMetadata
                             hasHostMetadata:(BOOL)hasHostHdrMetadata
                                minLuminance:(float *)minOut
                                maxLuminance:(float *)maxOut
                      maxAverageLuminance:(float *)maxAverageOut;
- (void)copyResolvedHDRStaticMetadataWithHostMetadata:(const SS_HDR_METADATA *)hostHdrMetadata
                                      hasHostMetadata:(BOOL)hasHostHdrMetadata
                                       displayInfoOut:(CFDataRef *)displayInfoOut
                                       contentInfoOut:(CFDataRef *)contentInfoOut
                                         minLuminance:(float *)minOut
                                         maxLuminance:(float *)maxOut
                               maxAverageLuminance:(float *)maxAverageOut;
- (int)submitDecodeBuffer:(unsigned char *)data
                   length:(int)length
               bufferType:(int)bufferType
                frameType:(int)frameType
                      pts:(unsigned int)pts
              frameNumber:(uint32_t)frameNumber
            enqueueTimeMs:(uint64_t)enqueueTimeMs;
- (int)submitDecodeBuffer:(unsigned char *)data
                   length:(int)length
               bufferType:(int)bufferType
                frameType:(int)frameType
                      pts:(unsigned int)pts
              frameNumber:(uint32_t)frameNumber
            enqueueTimeMs:(uint64_t)enqueueTimeMs
              blockSource:(CMBlockBufferCustomBlockSource *)blockSource;

@end

typedef struct {
    vector_float4 offset;
    vector_float4 scale;
    matrix_float3x3 matrix;
    vector_float4 hdrMetadata;
    vector_float4 hdrControls;
    vector_float4 hdrLuminance;
} MLYCbCrConversionParameters;

struct MLDecodeFrameContext {
    uint64_t enqueueTimeMs;
    uint32_t frameNumber;
};

enum {
    // About 30 s at 120 fps, so a single slow frame does not swing the lows.
    kMLRenderIntervalSampleCapacity = 3600,
    kMLEnhancedStartupPacingWindowMs = 350,
    kMLEnhancedStartupPacingPresentThreshold = 8,
};

typedef NS_ENUM(NSInteger, MLRequestedVideoRendererMode) {
    MLRequestedVideoRendererModeAuto = 0,
    MLRequestedVideoRendererModeEnhanced = 1,
    MLRequestedVideoRendererModeNative = 2,
    MLRequestedVideoRendererModeCompatibility = 3,
};

typedef NS_ENUM(NSInteger, MLActiveVideoRendererMode) {
    MLActiveVideoRendererModeUnknown = 0,
    MLActiveVideoRendererModeEnhanced = 1,
    MLActiveVideoRendererModeNative = 2,
    MLActiveVideoRendererModeCompatibility = 3,
};

typedef NS_ENUM(NSInteger, MLRequestedVideoEnhancementMode) {
    MLRequestedVideoEnhancementModeOff = 0,
    MLRequestedVideoEnhancementModeMetalFXQuality = 1,
    MLRequestedVideoEnhancementModeMetalFXPerformance = 2,
    MLRequestedVideoEnhancementModeVTLowLatencySuperResolution = 3,
    MLRequestedVideoEnhancementModeVTQualitySuperResolution = 4,
    MLRequestedVideoEnhancementModeBasicScaling = 5,
    MLRequestedVideoEnhancementModeAuto = 6,
};

typedef NS_ENUM(NSInteger, MLActiveVideoEnhancementEngine) {
    MLActiveVideoEnhancementEngineNone = 0,
    MLActiveVideoEnhancementEngineBasicScaling = 1,
    MLActiveVideoEnhancementEngineMetalFXQuality = 2,
    MLActiveVideoEnhancementEngineMetalFXPerformance = 3,
    MLActiveVideoEnhancementEngineVTLowLatencySuperResolution = 4,
    MLActiveVideoEnhancementEngineVTQualitySuperResolution = 5,
};

typedef NS_ENUM(NSInteger, MLRequestedVideoFrameInterpolationMode) {
    MLRequestedVideoFrameInterpolationModeOff = 0,
    MLRequestedVideoFrameInterpolationModeVTLowLatency = 1,
};

typedef NS_ENUM(NSInteger, MLActiveVideoFrameInterpolationEngine) {
    MLActiveVideoFrameInterpolationEngineNone = 0,
    MLActiveVideoFrameInterpolationEngineVTLowLatency = 1,
};

typedef NS_ENUM(NSUInteger, MLHDRTransferMode) {
    MLHDRTransferModeSDR = 0,
    MLHDRTransferModePQ = 1,
    MLHDRTransferModeHLG = 2,
};

typedef NS_ENUM(NSInteger, MLHDRMetadataSourceMode) {
    MLHDRMetadataSourceModeHost = 0,
    MLHDRMetadataSourceModeClientOverride = 1,
    MLHDRMetadataSourceModeHybrid = 2,
};

typedef NS_ENUM(NSInteger, MLHDRClientDisplayProfileMode) {
    MLHDRClientDisplayProfileModeAuto = 0,
    MLHDRClientDisplayProfileModeManual = 1,
};

typedef NS_ENUM(NSInteger, MLHDRHLGViewingEnvironment) {
    MLHDRHLGViewingEnvironmentAuto = 0,
    MLHDRHLGViewingEnvironmentReference = 1,
    MLHDRHLGViewingEnvironmentDimRoom = 2,
    MLHDRHLGViewingEnvironmentOffice = 3,
    MLHDRHLGViewingEnvironmentBrightRoom = 4,
};

typedef NS_ENUM(NSInteger, MLHDREDRStrategy) {
    MLHDREDRStrategyAuto = 0,
    MLHDREDRStrategyConservative = 1,
    MLHDREDRStrategyBalanced = 2,
    MLHDREDRStrategyPeak = 3,
};

typedef NS_ENUM(NSInteger, MLHDRToneMappingPolicy) {
    MLHDRToneMappingPolicyAuto = 0,
    MLHDRToneMappingPolicyPreserveHighlights = 1,
    MLHDRToneMappingPolicyPreserveMidtones = 2,
    MLHDRToneMappingPolicyPreserveShadows = 3,
    MLHDRToneMappingPolicyReference = 4,
};

typedef NS_ENUM(NSInteger, MLDisplaySyncMode) {
    MLDisplaySyncModeAuto = 0,
    MLDisplaySyncModeOn = 1,
    MLDisplaySyncModeOff = 2,
};

typedef NS_ENUM(NSInteger, MLAllowDrawableTimeoutMode) {
    MLAllowDrawableTimeoutModeAuto = 0,
    MLAllowDrawableTimeoutModeOn = 1,
    MLAllowDrawableTimeoutModeOff = 2,
};

static id<MTLDevice> MLSharedMetalDevice(void);
static void MLPrewarmSharedMetalPipelines(void);
static BOOL MLGetSharedMetalPipelines(MTLPixelFormat pixelFormat,
                                      id<MTLDevice> *deviceOut,
                                      id<MTLComputePipelineState> *computePipelineOut,
                                      id<MTLRenderPipelineState> *blitPipelineOut,
                                      NSError **errorOut);
static BOOL MLHDRTransferColorSpaceSupported(MLHDRTransferMode mode);

static NSString *MLVideoRuntimeSummaryKey(MLActiveVideoRendererMode mode)
{
    switch (mode) {
        case MLActiveVideoRendererModeEnhanced:
            return @"Video Runtime Path Enhanced Active";
        case MLActiveVideoRendererModeNative:
            return @"Video Runtime Path Native Active";
        case MLActiveVideoRendererModeCompatibility:
            return @"Video Runtime Path Compatibility Active";
        default:
            return @"Video Runtime Path Idle";
    }
}

static NSString *MLVideoEnhancementEngineName(MLActiveVideoEnhancementEngine engine)
{
    switch (engine) {
        case MLActiveVideoEnhancementEngineBasicScaling:
            return @"Basic Scaling";
        case MLActiveVideoEnhancementEngineMetalFXQuality:
            return @"MetalFX Spatial (Quality)";
        case MLActiveVideoEnhancementEngineMetalFXPerformance:
            return @"MetalFX Spatial (Performance)";
        case MLActiveVideoEnhancementEngineVTLowLatencySuperResolution:
            return @"VT Low-Latency Super Resolution";
        case MLActiveVideoEnhancementEngineVTQualitySuperResolution:
            return @"VT Quality Super Resolution";
        case MLActiveVideoEnhancementEngineNone:
        default:
            return @"Off";
    }
}

static NSString *MLVideoFrameInterpolationEngineName(MLActiveVideoFrameInterpolationEngine engine)
{
    switch (engine) {
        case MLActiveVideoFrameInterpolationEngineVTLowLatency:
            return @"VT Low-Latency Frame Interpolation";
        case MLActiveVideoFrameInterpolationEngineNone:
        default:
            return @"Off";
    }
}

static int MLCompareDoubleAscending(const void *lhs, const void *rhs)
{
    double a = *(const double *)lhs;
    double b = *(const double *)rhs;
    if (a < b) {
        return -1;
    }
    if (a > b) {
        return 1;
    }
    return 0;
}

static void MLLogDynamicHDRImageAttachments(CVImageBufferRef imageBuffer,
                                             BOOL *hdr10PlusObserved,
                                             BOOL *dolbyObserved)
{
    if (imageBuffer == NULL || hdr10PlusObserved == NULL || dolbyObserved == NULL) {
        return;
    }

    CFDictionaryRef attachments = CVBufferGetAttachments(
        imageBuffer, kCVAttachmentMode_ShouldPropagate);
    if (attachments == NULL) {
        return;
    }

    CFIndex count = CFDictionaryGetCount(attachments);
    if (count <= 0) {
        return;
    }

    const void **keys = calloc((size_t)count, sizeof(void *));
    const void **values = calloc((size_t)count, sizeof(void *));
    if (keys == NULL || values == NULL) {
        free(keys);
        free(values);
        return;
    }
    CFDictionaryGetKeysAndValues(attachments, keys, values);
    for (CFIndex index = 0; index < count; index++) {
        if (CFGetTypeID(keys[index]) != CFStringGetTypeID()) {
            continue;
        }
        CFStringRef key = (CFStringRef)keys[index];
        char keyName[256] = {0};
        if (!CFStringGetCString(key, keyName, sizeof(keyName), kCFStringEncodingUTF8)) {
            continue;
        }
        NSString *name = [NSString stringWithUTF8String:keyName];
        NSString *lowerName = name.lowercaseString;
        if (!*hdr10PlusObserved &&
            ([lowerName containsString:@"hdr10+"] ||
             [lowerName containsString:@"hdr10plus"])) {
            *hdr10PlusObserved = YES;
            Log(LOG_I, @"[video] Apple propagated HDR10+ per-frame metadata attachment: %@", name);
        }
        if (!*dolbyObserved &&
            ([lowerName containsString:@"dolby"] ||
             [lowerName containsString:@"rpu"])) {
            *dolbyObserved = YES;
            Log(LOG_I, @"[video] Apple propagated Dolby/RPU metadata attachment: %@", name);
        }
    }
    free(keys);
    free(values);
}

static NSString *MLFourCCString(FourCharCode code)
{
    char chars[5] = {
        (char)((code >> 24) & 0xFF),
        (char)((code >> 16) & 0xFF),
        (char)((code >> 8) & 0xFF),
        (char)(code & 0xFF),
        0,
    };
    for (int index = 0; index < 4; index++) {
        if (chars[index] < 32 || chars[index] > 126) {
            return [NSString stringWithFormat:@"0x%08X", (unsigned int)code];
        }
    }
    return [NSString stringWithUTF8String:chars] ?: @"?";
}

// One-line summary of the colour-related extensions a format description
// carries. These come from the bitstream VUI for the base HEVC description.
static NSString *MLFormatDescriptionSummary(CMFormatDescriptionRef desc)
{
    if (desc == NULL) {
        return @"none";
    }

    CFTypeRef primaries = CMFormatDescriptionGetExtension(desc, kCMFormatDescriptionExtension_ColorPrimaries);
    CFTypeRef transfer = CMFormatDescriptionGetExtension(desc, kCMFormatDescriptionExtension_TransferFunction);
    CFTypeRef matrix = CMFormatDescriptionGetExtension(desc, kCMFormatDescriptionExtension_YCbCrMatrix);
    CFTypeRef fullRange = CMFormatDescriptionGetExtension(desc, kCMFormatDescriptionExtension_FullRangeVideo);
    CFTypeRef atoms = CMFormatDescriptionGetExtension(desc, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);
    NSString *atomNames = @"none";
    if (atoms != NULL && CFGetTypeID(atoms) == CFDictionaryGetTypeID()) {
        NSArray *keys = [(__bridge NSDictionary *)atoms allKeys];
        atomNames = keys.count > 0 ? [keys componentsJoinedByString:@","] : @"none";
    }

    return [NSString stringWithFormat:@"codec=%@ primaries=%@ transfer=%@ matrix=%@ fullRange=%@ atoms=[%@]",
            MLFourCCString(CMFormatDescriptionGetMediaSubType(desc)),
            primaries ? (__bridge id)primaries : @"missing",
            transfer ? (__bridge id)transfer : @"missing",
            matrix ? (__bridge id)matrix : @"missing",
            fullRange ? (__bridge id)fullRange : @"missing",
            atomNames];
}

// Logs what VideoToolbox produced: the delivered pixel format and every
// propagating attachment key. Call before any attachment is rewritten.
static void MLLogDecodedBufferAttachments(CVImageBufferRef imageBuffer)
{
    if (imageBuffer == NULL) {
        return;
    }

    NSString *keyList = @"none";
    CFDictionaryRef attachments = CVBufferCopyAttachments(imageBuffer, kCVAttachmentMode_ShouldPropagate);
    if (attachments != NULL) {
        NSArray *keys = [(__bridge NSDictionary *)attachments allKeys];
        NSMutableArray<NSString *> *names = [NSMutableArray arrayWithCapacity:keys.count];
        for (id key in keys) {
            [names addObject:[key description]];
        }
        [names sortUsingSelector:@selector(compare:)];
        if (names.count > 0) {
            keyList = [names componentsJoinedByString:@","];
        }
        CFRelease(attachments);
    }
    Log(LOG_I, @"[hdr] First decoded buffer from VideoToolbox: pixelFormat=%@ attachments=[%@]",
        MLFourCCString(CVPixelBufferGetPixelFormatType(imageBuffer)),
        keyList);
}

// VideoToolbox parses HDR10+ T.35 SEI NAL units and publishes the result as an
// image buffer attachment. The key is not in the public headers, so resolve it
// once and fall back to the name scan above when it is unavailable.
static CFStringRef MLHDR10PlusImageBufferKey(void)
{
    static CFStringRef key = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        CFStringRef *symbol = (CFStringRef *)dlsym(RTLD_DEFAULT, "kCVImageBufferHDR10PlusDataKey");
        if (symbol != NULL && *symbol != NULL) {
            key = *symbol;
        }
    });
    return key;
}

typedef struct {
    float onePercentLowFps;
    float pacingJitterMs;
    float p99IntervalMs;
    float maxIntervalMs;
    uint32_t stallCount;
    uint32_t sourceGapCount;
} MLRenderPacingMetrics;

// Each render interval is paired with the arrival interval of the same frame.
// Gaps already present on arrival (the host idling on a static screen, or a
// frame lost on the network) are counted as source gaps and kept out of the
// client figures: 1% low covers frames that arrived on time, and pacing jitter
// is the spread of (render interval - arrival interval), i.e. what the client
// added. p99/max/stalls stay on the raw render intervals the viewer saw.
static MLRenderPacingMetrics MLComputeRenderPacingMetrics(const double *render,
                                                          const double *arrival,
                                                          NSUInteger count,
                                                          double nominalIntervalMs)
{
    MLRenderPacingMetrics metrics = {0};
    if (render == NULL || arrival == NULL || count < 100 || count > kMLRenderIntervalSampleCapacity) {
        return metrics;
    }

    // Arrival times have 1 ms resolution, hence the absolute floor.
    double sourceGapThresholdMs = MAX(nominalIntervalMs * 1.5, nominalIntervalMs + 2.0);
    double *clientIntervals = malloc(count * sizeof(double));
    double *sortedIntervals = malloc(count * sizeof(double));
    if (clientIntervals == NULL || sortedIntervals == NULL) {
        free(clientIntervals);
        free(sortedIntervals);
        return metrics;
    }
    NSUInteger clientCount = 0;
    double errorSum = 0.0;
    for (NSUInteger idx = 0; idx < count; idx++) {
        double interval = render[idx];
        sortedIntervals[idx] = interval;
        errorSum += interval - arrival[idx];
        if (interval > 100.0) {
            metrics.stallCount++;
        }
        if (arrival[idx] > sourceGapThresholdMs) {
            metrics.sourceGapCount++;
        } else {
            clientIntervals[clientCount++] = interval;
        }
    }

    double errorMean = errorSum / (double)count;
    double squaredError = 0.0;
    for (NSUInteger idx = 0; idx < count; idx++) {
        double delta = (render[idx] - arrival[idx]) - errorMean;
        squaredError += delta * delta;
    }
    metrics.pacingJitterMs = (float)sqrt(squaredError / (double)count);

    qsort(sortedIntervals, count, sizeof(double), MLCompareDoubleAscending);
    metrics.p99IntervalMs = (float)sortedIntervals[MIN(count - 1, (NSUInteger)ceil((double)count * 0.99) - 1)];
    metrics.maxIntervalMs = (float)sortedIntervals[count - 1];

    if (clientCount >= 100) {
        qsort(clientIntervals, clientCount, sizeof(double), MLCompareDoubleAscending);
        NSUInteger worstCount = MAX((NSUInteger)1, (NSUInteger)ceil((double)clientCount * 0.01));
        double worstTotalMs = 0.0;
        for (NSUInteger idx = clientCount - worstCount; idx < clientCount; idx++) {
            worstTotalMs += clientIntervals[idx];
        }
        if (worstTotalMs > 0.0) {
            metrics.onePercentLowFps = (float)(1000.0 * (double)worstCount / worstTotalMs);
        }
    }
    free(clientIntervals);
    free(sortedIntervals);
    return metrics;
}

static BOOL MLMetalFXIsSupported(void)
{
#if ML_HAS_METALFX
    if (@available(macOS 13.0, *)) {
        // If MetalFX is weak-linked on older systems, class lookup will be nil.
        return NSClassFromString(@"MTLFXSpatialScalerDescriptor") != nil;
    }
#endif
    return NO;
}

// Apple documents MTLViewport as a pixel-space clipping rectangle whose
// origin is the upper-left corner. Keep the aspect calculation in pixels so
// the same fit is used for the direct blit and the MetalFX output texture.
static void MLAspectFitPixelSize(NSUInteger sourceWidth,
                                 NSUInteger sourceHeight,
                                 NSUInteger targetWidth,
                                 NSUInteger targetHeight,
                                 NSUInteger *fitWidth,
                                 NSUInteger *fitHeight) {
    if (fitWidth == NULL || fitHeight == NULL || sourceWidth == 0 || sourceHeight == 0 ||
        targetWidth == 0 || targetHeight == 0) {
        return;
    }

    double sourceAspect = (double)sourceWidth / (double)sourceHeight;
    double targetAspect = (double)targetWidth / (double)targetHeight;
    if (sourceAspect > targetAspect) {
        *fitWidth = targetWidth;
        *fitHeight = MAX((NSUInteger)1, MIN(targetHeight,
                                            (NSUInteger)llround((double)targetWidth / sourceAspect)));
    } else {
        *fitHeight = targetHeight;
        *fitWidth = MAX((NSUInteger)1, MIN(targetWidth,
                                           (NSUInteger)llround((double)targetHeight * sourceAspect)));
    }
}

static MLHDRTransferMode MLResolveHDRTransferMode(BOOL hdrEnabled, NSInteger hdrTransferFunction)
{
    if (!hdrEnabled) {
        return MLHDRTransferModeSDR;
    }

    switch (hdrTransferFunction) {
        case 1:
            return MLHDRTransferModePQ;
        case 2:
            return MLHDRTransferModeHLG;
        case 0:
        default:
            // Match automatic negotiation in Connection.m. Output support for
            // HLG does not mean the incoming signal is HLG.
            return MLHDRTransferModePQ;
    }
}

static NSString *MLHDRTransferModeName(MLHDRTransferMode mode)
{
    switch (mode) {
        case MLHDRTransferModeHLG:
            return @"HLG";
        case MLHDRTransferModePQ:
            return @"PQ";
        case MLHDRTransferModeSDR:
        default:
            return @"SDR";
    }
}

static BOOL MLHDRTransferColorSpaceSupported(MLHDRTransferMode mode)
{
    CGColorSpaceRef colorSpace = nil;
    switch (mode) {
        case MLHDRTransferModeHLG:
            colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceITUR_2100_HLG);
            break;
        case MLHDRTransferModePQ:
            colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceITUR_2100_PQ);
            break;
        case MLHDRTransferModeSDR:
        default:
            return YES;
    }

    if (colorSpace != nil) {
        CGColorSpaceRelease(colorSpace);
        return YES;
    }

    return NO;
}

static float MLResolvedOpticalOutputScaleForTransfer(MLHDRTransferMode transferMode,
                                                     MLHDRHLGViewingEnvironment viewingEnvironment,
                                                     float baseScale)
{
    float resolved = fmaxf(baseScale, 1.0f);
    if (transferMode != MLHDRTransferModeHLG) {
        return resolved;
    }

    switch (viewingEnvironment) {
        case MLHDRHLGViewingEnvironmentReference:
            resolved *= 0.95f;
            break;
        case MLHDRHLGViewingEnvironmentDimRoom:
            resolved *= 1.00f;
            break;
        case MLHDRHLGViewingEnvironmentOffice:
            resolved *= 1.08f;
            break;
        case MLHDRHLGViewingEnvironmentBrightRoom:
            resolved *= 1.16f;
            break;
        case MLHDRHLGViewingEnvironmentAuto:
        default:
            resolved *= 1.04f;
            break;
    }

    return resolved;
}

static float MLSystemPQReferenceWhite(void)
{
    static float referenceWhite = 203.0f;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // Ask ColorSync for the reference of Apple's extended-linear BT.2020,
        // using a known 100-nit ST 2084 neutral sample. This is a unit conversion,
        // not a display-brightness heuristic or a per-frame exposure adjustment.
        double l = pow(100.0 / 10000.0, 2610.0 / 16384.0);
        CGFloat pqValue = pow((3424.0 / 4096.0 + (2413.0 / 128.0) * l) /
                              (1.0 + (2392.0 / 128.0) * l), 2523.0 / 32.0);
        CGColorSpaceRef pq = CGColorSpaceCreateWithName(kCGColorSpaceITUR_2100_PQ);
        CGColorSpaceRef linear = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearITUR_2020);
        if (pq != NULL && linear != NULL) {
            CGFloat components[] = {pqValue, pqValue, pqValue, 1.0};
            CGColorRef input = CGColorCreate(pq, components);
            CGColorRef output = input != NULL ? CGColorCreateCopyByMatchingToColorSpace(
                linear, kCGRenderingIntentAbsoluteColorimetric, input, NULL) : NULL;
            if (output != NULL) {
                CGFloat value = CGColorGetComponents(output)[0];
                if (isfinite(value) && value > 0.0) referenceWhite = (float)(100.0 / value);
                CGColorRelease(output);
            }
            if (input != NULL) CGColorRelease(input);
        }
        if (pq != NULL) CGColorSpaceRelease(pq);
        if (linear != NULL) CGColorSpaceRelease(linear);
    });
    return referenceWhite;
}

static float MLResolvedEDRHeadroomForStrategy(MLHDREDRStrategy strategy,
                                              float currentEDR,
                                              float potentialEDR)
{
    float safeCurrent = fmaxf(currentEDR, 1.0f);
    float safePotential = fmaxf(potentialEDR, safeCurrent);

    switch (strategy) {
        case MLHDREDRStrategyConservative:
            return MIN(safePotential, 1.25f);
        case MLHDREDRStrategyBalanced:
            return MIN(safePotential, 1.75f);
        case MLHDREDRStrategyPeak:
            return safePotential;
        case MLHDREDRStrategyAuto:
        default:
            // Apple exposes the display's usable peak through
            // maximumPotentialExtendedDynamicRangeColorComponentValue.
            // Auto follows that capability instead of applying a fixed
            // 1.55x cap that can under-drive HDR displays.
            return safePotential;
    }
}

static BOOL MLBoolForDisplaySyncMode(MLDisplaySyncMode mode, BOOL legacyVsync)
{
    switch (mode) {
        case MLDisplaySyncModeOn:
            return YES;
        case MLDisplaySyncModeOff:
            return NO;
        case MLDisplaySyncModeAuto:
        default:
            return legacyVsync;
    }
}

static BOOL MLBoolForDrawableTimeoutMode(MLAllowDrawableTimeoutMode mode,
                                         BOOL hdrEnabled,
                                         MLActiveVideoRendererMode activeMode)
{
    switch (mode) {
        case MLAllowDrawableTimeoutModeOn:
            return YES;
        case MLAllowDrawableTimeoutModeOff:
            return NO;
        case MLAllowDrawableTimeoutModeAuto:
        default:
            return hdrEnabled && activeMode == MLActiveVideoRendererModeEnhanced;
    }
}

static BOOL MLEnhancedHDRPresentationIsSupported(void)
{
    return MLSharedMetalDevice() != nil;
}

static CFDataRef MLCreateMasteringDisplayColorVolumeData(const SS_HDR_METADATA *hdrMetadata)
{
    if (hdrMetadata == NULL ||
        hdrMetadata->displayPrimaries[0].x == 0 ||
        hdrMetadata->displayPrimaries[1].x == 0 ||
        hdrMetadata->displayPrimaries[2].x == 0 ||
        hdrMetadata->maxDisplayLuminance == 0) {
        return NULL;
    }

    struct {
        vector_ushort2 primaries[3];
        vector_ushort2 whitePoint;
        uint32_t luminanceMax;
        uint32_t luminanceMin;
    } __attribute__((packed, aligned(4))) mdcv;

    mdcv.primaries[0].x = __builtin_bswap16(hdrMetadata->displayPrimaries[1].x);
    mdcv.primaries[0].y = __builtin_bswap16(hdrMetadata->displayPrimaries[1].y);
    mdcv.primaries[1].x = __builtin_bswap16(hdrMetadata->displayPrimaries[2].x);
    mdcv.primaries[1].y = __builtin_bswap16(hdrMetadata->displayPrimaries[2].y);
    mdcv.primaries[2].x = __builtin_bswap16(hdrMetadata->displayPrimaries[0].x);
    mdcv.primaries[2].y = __builtin_bswap16(hdrMetadata->displayPrimaries[0].y);
    mdcv.whitePoint.x = __builtin_bswap16(hdrMetadata->whitePoint.x);
    mdcv.whitePoint.y = __builtin_bswap16(hdrMetadata->whitePoint.y);
    mdcv.luminanceMax = __builtin_bswap32((uint32_t)hdrMetadata->maxDisplayLuminance * 10000U);
    mdcv.luminanceMin = __builtin_bswap32((uint32_t)hdrMetadata->minDisplayLuminance);

    return CFDataCreate(kCFAllocatorDefault, (const UInt8 *)&mdcv, sizeof(mdcv));
}

static CFDataRef MLCreateContentLightLevelInfoData(const SS_HDR_METADATA *hdrMetadata)
{
    if (hdrMetadata == NULL ||
        hdrMetadata->maxContentLightLevel == 0 ||
        hdrMetadata->maxFrameAverageLightLevel == 0) {
        return NULL;
    }

    struct {
        uint16_t maxContentLightLevel;
        uint16_t maxFrameAverageLightLevel;
    } __attribute__((packed, aligned(2))) cll;

    cll.maxContentLightLevel = __builtin_bswap16(hdrMetadata->maxContentLightLevel);
    cll.maxFrameAverageLightLevel = __builtin_bswap16(hdrMetadata->maxFrameAverageLightLevel);

    return CFDataCreate(kCFAllocatorDefault, (const UInt8 *)&cll, sizeof(cll));
}

static CFDataRef MLCreateMasteringDisplayColorVolumeDataFromLuminance(float minLuminanceNits,
                                                                      float maxLuminanceNits)
{
    const uint16_t redX = 35400;
    const uint16_t redY = 14600;
    const uint16_t greenX = 8500;
    const uint16_t greenY = 39850;
    const uint16_t blueX = 6550;
    const uint16_t blueY = 2300;
    const uint16_t whiteX = 15635;
    const uint16_t whiteY = 16450;

    struct {
        vector_ushort2 primaries[3];
        vector_ushort2 whitePoint;
        uint32_t luminanceMax;
        uint32_t luminanceMin;
    } __attribute__((packed, aligned(4))) mdcv;

    mdcv.primaries[0].x = __builtin_bswap16(greenX);
    mdcv.primaries[0].y = __builtin_bswap16(greenY);
    mdcv.primaries[1].x = __builtin_bswap16(blueX);
    mdcv.primaries[1].y = __builtin_bswap16(blueY);
    mdcv.primaries[2].x = __builtin_bswap16(redX);
    mdcv.primaries[2].y = __builtin_bswap16(redY);
    mdcv.whitePoint.x = __builtin_bswap16(whiteX);
    mdcv.whitePoint.y = __builtin_bswap16(whiteY);
    mdcv.luminanceMax = __builtin_bswap32((uint32_t)llroundf(fmaxf(maxLuminanceNits, 100.0f) * 10000.0f));
    mdcv.luminanceMin = __builtin_bswap32((uint32_t)llroundf(fmaxf(minLuminanceNits, 0.0001f) * 10000.0f));

    return CFDataCreate(kCFAllocatorDefault, (const UInt8 *)&mdcv, sizeof(mdcv));
}

static CFDataRef MLCreateContentLightLevelInfoDataFromLuminance(float maxContentLightLevel,
                                                                float maxFrameAverageLightLevel)
{
    struct {
        uint16_t maxContentLightLevel;
        uint16_t maxFrameAverageLightLevel;
    } __attribute__((packed, aligned(2))) cll;

    cll.maxContentLightLevel = __builtin_bswap16((uint16_t)llroundf(fmaxf(maxContentLightLevel, 1.0f)));
    cll.maxFrameAverageLightLevel = __builtin_bswap16((uint16_t)llroundf(fmaxf(maxFrameAverageLightLevel, 1.0f)));

    return CFDataCreate(kCFAllocatorDefault, (const UInt8 *)&cll, sizeof(cll));
}

static CGColorSpaceRef MLCreateTransferColorSpace(MLHDRTransferMode mode)
{
    switch (mode) {
        case MLHDRTransferModeHLG:
            return CGColorSpaceCreateWithName(kCGColorSpaceITUR_2100_HLG);
        case MLHDRTransferModePQ:
            return CGColorSpaceCreateWithName(kCGColorSpaceITUR_2100_PQ);
        case MLHDRTransferModeSDR:
        default:
            // The host's SDR desktop is sRGB-encoded; see MLSDRColorSpace.h.
            return MLCreateSDRStreamColorSpace();
    }
}

// Colorspace the SDR Metal drawable is tagged with. The native renderer tags
// its pixel buffers with the same space (see prepareNativePresentationResources),
// so ColorSync maps both renderers' SDR output through the same transform.
// An untagged layer skips colour matching and shows the code values through
// the display's own curve instead.
static CGColorSpaceRef MLSDRPresentationColorSpace(void)
{
    static CGColorSpaceRef colorSpace = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        colorSpace = MLCreateTransferColorSpace(MLHDRTransferModeSDR);
        if (colorSpace == NULL) {
            colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        }
    });
    return colorSpace;
}

static CFDataRef MLCreateHLGAmbientViewingEnvironmentData(MLHDRHLGViewingEnvironment viewingEnvironment)
{
    uint32_t ambientIlluminanceScaled = 3140000;
    switch (viewingEnvironment) {
        case MLHDRHLGViewingEnvironmentReference:
            ambientIlluminanceScaled = 50000;
            break;
        case MLHDRHLGViewingEnvironmentDimRoom:
            ambientIlluminanceScaled = 200000;
            break;
        case MLHDRHLGViewingEnvironmentOffice:
            ambientIlluminanceScaled = 1000000;
            break;
        case MLHDRHLGViewingEnvironmentBrightRoom:
            ambientIlluminanceScaled = 3000000;
            break;
        case MLHDRHLGViewingEnvironmentAuto:
        default:
            ambientIlluminanceScaled = 3140000;
            break;
    }

    struct {
        uint32_t ambientIlluminance;
        uint16_t ambientLightX;
        uint16_t ambientLightY;
    } __attribute__((packed, aligned(4))) ambient;

    ambient.ambientIlluminance = __builtin_bswap32(ambientIlluminanceScaled);
    ambient.ambientLightX = __builtin_bswap16(15635);
    ambient.ambientLightY = __builtin_bswap16(16450);

    return CFDataCreate(kCFAllocatorDefault, (const UInt8 *)&ambient, sizeof(ambient));
}

static int MLClampInt(int value, int minValue, int maxValue)
{
    if (value < minValue) {
        return minValue;
    }
    if (value > maxValue) {
        return maxValue;
    }
    return value;
}

static BOOL MLPixelFormatIsVideoRange(OSType pixelFormat)
{
    switch (pixelFormat) {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange:
            return YES;
        default:
            return NO;
    }
}

static MLYCbCrConversionParameters MLYCbCrConversionParametersForPixelFormat(OSType pixelFormat,
                                                                             MLHDRTransferMode hdrTransferMode,
                                                                             float opticalOutputScale,
                                                                             BOOL useEDR,
                                                                             BOOL toneMapToSDR,
                                                                             MLHDRToneMappingPolicy toneMappingPolicy,
                                                                             float minLuminance,
                                                                             float maxLuminance,
                                                                             float maxAverageLuminance)
{
    const BOOL videoRange = MLPixelFormatIsVideoRange(pixelFormat);
    vector_float4 offset = { 0.0f, 0.5f, 0.5f, 0.0f };
    vector_float4 scale = { 1.0f, 1.0f, 1.0f, 1.0f };

    switch (pixelFormat) {
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange:
            // 10-bit samples sit in the top bits of 16-bit words, so a code
            // value c reads back from the R16/RG16 views as c * 64 / 65535.
            offset = (vector_float4){ 64.0f * 64.0f / 65535.0f, 512.0f * 64.0f / 65535.0f, 512.0f * 64.0f / 65535.0f, 0.0f };
            scale = (vector_float4){ 65535.0f / (876.0f * 64.0f), 65535.0f / (896.0f * 64.0f), 65535.0f / (896.0f * 64.0f), 1.0f };
            break;
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
        case kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
        case kCVPixelFormatType_444YpCbCr10BiPlanarFullRange:
            offset = (vector_float4){ 0.0f, 512.0f * 64.0f / 65535.0f, 512.0f * 64.0f / 65535.0f, 0.0f };
            scale = (vector_float4){ 65535.0f / (1023.0f * 64.0f), 65535.0f / (1023.0f * 64.0f), 65535.0f / (1023.0f * 64.0f), 1.0f };
            break;
        case kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange:
            offset = (vector_float4){ 4096.0f / 65535.0f, 32768.0f / 65535.0f, 32768.0f / 65535.0f, 0.0f };
            scale = (vector_float4){ 65535.0f / 56064.0f, 65535.0f / 57344.0f, 65535.0f / 57344.0f, 1.0f };
            break;
        default:
            if (videoRange) {
                offset = (vector_float4){ 16.0f / 255.0f, 128.0f / 255.0f, 128.0f / 255.0f, 0.0f };
                scale = (vector_float4){ 255.0f / 219.0f, 255.0f / 224.0f, 255.0f / 224.0f, 1.0f };
            }
            break;
    }

    matrix_float3x3 matrix;
    if (hdrTransferMode != MLHDRTransferModeSDR) {
        matrix.columns[0] = (vector_float3){ 1.0f, 1.0f, 1.0f };
        matrix.columns[1] = (vector_float3){ 0.0f, -0.164553f, 1.8814f };
        matrix.columns[2] = (vector_float3){ 1.4746f, -0.571353f, 0.0f };
    } else {
        matrix.columns[0] = (vector_float3){ 1.0f, 1.0f, 1.0f };
        matrix.columns[1] = (vector_float3){ 0.0f, -0.187324f, 1.8556f };
        matrix.columns[2] = (vector_float3){ 1.5748f, -0.468124f, 0.0f };
    }

    MLYCbCrConversionParameters params;
    params.offset = offset;
    params.scale = scale;
    params.matrix = matrix;
    params.hdrMetadata = (vector_float4){
        (float)hdrTransferMode,
        toneMapToSDR ? -fmaxf(fabsf(opticalOutputScale), 1.0f) : fmaxf(opticalOutputScale, 1.0f),
        useEDR ? 1.0f : 0.0f,
        toneMapToSDR ? 1.0f : 0.0f,
    };
    params.hdrControls = (vector_float4){
        (float)toneMappingPolicy,
        0.0f,
        0.0f,
        0.0f,
    };
    params.hdrLuminance = (vector_float4){
        fmaxf(minLuminance, 0.0001f),
        fmaxf(maxLuminance, 100.0f),
        fmaxf(maxAverageLuminance, 1.0f),
        0.0f,
    };
    return params;
}

static NSString *const kMetalShaderSource = @"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct RasterizerData {\n"
"    float4 position [[position]];\n"
"    float2 texCoord;\n"
"};\n"
"vertex RasterizerData fullscreenVertex(uint vertexID [[vertex_id]]) {\n"
"    float2 positions[4] = { float2(-1.0, -1.0), float2(1.0, -1.0), float2(-1.0, 1.0), float2(1.0, 1.0) };\n"
"    float2 texCoords[4] = { float2(0.0, 1.0), float2(1.0, 1.0), float2(0.0, 0.0), float2(1.0, 0.0) };\n"
"    RasterizerData out;\n"
"    out.position = float4(positions[vertexID], 0.0, 1.0);\n"
"    out.texCoord = texCoords[vertexID];\n"
"    return out;\n"
"}\n"
"fragment float4 textureBlitFragment(RasterizerData in [[stage_in]], texture2d<float> colorTexture [[texture(0)]]) {\n"
"    constexpr sampler textureSampler(mag_filter::linear, min_filter::linear, address::clamp_to_edge);\n"
"    return colorTexture.sample(textureSampler, in.texCoord);\n"
"}\n"
"struct YCbCrConversionParameters {\n"
"    float4 offset;\n"
"    float4 scale;\n"
"    float3x3 matrix;\n"
"    float4 hdrMetadata;\n"
"    float4 hdrControls;\n"
"    float4 hdrLuminance;\n"
"};\n"
"float hlgInverseOETF(float value) {\n"
"    constexpr float a = 0.17883277;\n"
"    constexpr float b = 0.28466892;\n"
"    constexpr float c = 0.55991073;\n"
"    value = clamp(value, 0.0, 1.0);\n"
"    if (value <= 0.5) {\n"
"        return (value * value) / 3.0;\n"
"    }\n"
"    return (exp((value - c) / a) + b) / 12.0;\n"
"}\n"
"float pqInverseEOTF(float value) {\n"
"    constexpr float m1 = 0.1593017578125;\n"
"    constexpr float m2 = 78.84375;\n"
"    constexpr float c1 = 0.8359375;\n"
"    constexpr float c2 = 18.8515625;\n"
"    constexpr float c3 = 18.6875;\n"
"    value = clamp(value, 0.0, 1.0);\n"
"    float p = pow(value, 1.0 / m2);\n"
"    float numerator = max(p - c1, 0.0);\n"
"    float denominator = max(c2 - c3 * p, 1e-6);\n"
"    return pow(numerator / denominator, 1.0 / m1);\n"
"}\n"
"float3 hdrLinearize(float3 rgb, uint hdrMode, float opticalOutputScale) {\n"
"    rgb = clamp(rgb, 0.0, 1.0);\n"
"    if (hdrMode == 1) {\n"
"        float3 pqLinear = float3(pqInverseEOTF(rgb.r), pqInverseEOTF(rgb.g), pqInverseEOTF(rgb.b));\n"
"        return pqLinear * (10000.0 / max(opticalOutputScale, 0.001));\n"
"    }\n"
"    if (hdrMode == 2) {\n"
"        return float3(hlgInverseOETF(rgb.r), hlgInverseOETF(rgb.g), hlgInverseOETF(rgb.b)) * 12.0;\n"
"    }\n"
"    return saturate(rgb);\n"
"}\n"
"float3 gammaEncodeSDR(float3 linear) {\n"
"    return pow(clamp(linear, 0.0, 1.0), float3(1.0 / 2.2));\n"
"}\n"
"float rec709EncodeChannel(float value) {\n"
"    value = clamp(value, 0.0, 1.0);\n"
"    if (value < 0.018) {\n"
"        return 4.5 * value;\n"
"    }\n"
"    return 1.099 * pow(value, 0.45) - 0.099;\n"
"}\n"
"float3 rec709Encode(float3 linear) {\n"
"    return float3(rec709EncodeChannel(linear.r), rec709EncodeChannel(linear.g), rec709EncodeChannel(linear.b));\n"
"}\n"
"float3 bt2020ToRec709(float3 color) {\n"
"    const float3x3 transform = float3x3(\n"
"        float3(1.6605, -0.1246, -0.0182),\n"
"        float3(-0.5876, 1.1329, -0.1006),\n"
"        float3(-0.0728, -0.0083, 1.1187)\n"
"    );\n"
"    return max(transform * color, float3(0.0));\n"
"}\n"
"float3 acesToneMap(float3 color) {\n"
"    const float a = 2.51;\n"
"    const float b = 0.03;\n"
"    const float c = 2.43;\n"
"    const float d = 0.59;\n"
"    const float e = 0.14;\n"
"    return saturate((color * (a * color + b)) / (color * (c * color + d) + e));\n"
"}\n"
"float3 toneMapHdrToSdr(float3 rgb, uint hdrMode, float opticalOutputScale, uint tonePolicy, float4 hdrLuminance) {\n"
"    float3 linear = hdrLinearize(rgb, hdrMode, opticalOutputScale);\n"
"    linear = bt2020ToRec709(linear);\n"
"    // Transfer functions and EDR metadata establish reference white.\n"
"    float exposure = 1.0;\n"
"    float minLuminance = max(hdrLuminance.x, 0.0001);\n"
"    float maxLuminance = max(hdrLuminance.y, 100.0);\n"
"    float maxAverageLuminance = clamp(hdrLuminance.z, minLuminance, maxLuminance);\n"
"    float peakNormalization = clamp(1000.0 / maxLuminance, 0.28, 2.8);\n"
"    float averageNormalization = clamp(203.0 / max(maxAverageLuminance, 40.0), 0.40, 3.0);\n"
"    float contentNormalization = mix(peakNormalization, averageNormalization, 0.45);\n"
"    if (tonePolicy == 1) {\n"
"        exposure *= 0.72;\n"
"    } else if (tonePolicy == 2) {\n"
"        exposure *= 0.92;\n"
"    } else if (tonePolicy == 3) {\n"
"        exposure *= 1.16;\n"
"    } else if (tonePolicy == 4) {\n"
"        exposure *= 0.88;\n"
"    }\n"
"    float blackCompensation = clamp(log2(1.0 + minLuminance * 10000.0) * 0.0025, 0.0, 0.06);\n"
"    float3 mapped = acesToneMap(linear * exposure * contentNormalization);\n"
"    if (tonePolicy == 1) {\n"
"        mapped = pow(mapped, float3(1.06));\n"
"    } else if (tonePolicy == 2) {\n"
"        mapped = pow(mapped, float3(0.98));\n"
"    } else if (tonePolicy == 3) {\n"
"        mapped = min(pow(mapped, float3(0.90)) * 1.02, float3(1.0));\n"
"    }\n"
"    if (blackCompensation > 0.0) {\n"
"        mapped = clamp((mapped - blackCompensation) / max(1.0 - blackCompensation, 0.001), 0.0, 1.0);\n"
"    }\n"
"    return rec709Encode(mapped);\n"
"}\n"
"float3 processHdr(float3 rgb, uint hdrMode, float opticalOutputScale, bool useEDR, uint tonePolicy, float4 hdrLuminance) {\n"
"    rgb = clamp(rgb, 0.0, 1.0);\n"
"    if (hdrMode == 0) {\n"
"        return rgb;\n"
"    }\n"
"    if (!useEDR && opticalOutputScale < 0.0) {\n"
"        return toneMapHdrToSdr(rgb, hdrMode, -opticalOutputScale, tonePolicy, hdrLuminance);\n"
"    }\n"
"    if (useEDR) {\n"
"        return hdrLinearize(rgb, hdrMode, opticalOutputScale);\n"
"    }\n"
"    return rgb;\n"
"}\n"
"kernel void ycbcrToRgb(texture2d<float, access::read> textureY [[texture(0)]],\n"
"                       texture2d<float, access::read> textureCbCr [[texture(1)]],\n"
"                       texture2d<float, access::write> textureRGB [[texture(2)]],\n"
"                       constant YCbCrConversionParameters& params [[buffer(0)]],\n"
"                       uint2 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= textureRGB.get_width() || gid.y >= textureRGB.get_height()) return;\n"
"    float y = textureY.read(gid).r;\n"
"    uint chromaWidth = max((uint)1, textureCbCr.get_width());\n"
"    uint chromaHeight = max((uint)1, textureCbCr.get_height());\n"
"    uint2 chromaCoord = uint2(\n"
"        min((gid.x * chromaWidth) / max((uint)1, textureRGB.get_width()), chromaWidth - 1),\n"
"        min((gid.y * chromaHeight) / max((uint)1, textureRGB.get_height()), chromaHeight - 1)\n"
"    );\n"
"    float2 cbcr = textureCbCr.read(chromaCoord).rg;\n"
"    float3 ycbcr = (float3(y, cbcr.x, cbcr.y) - params.offset.xyz) * params.scale.xyz;\n"
"    float3 rgb = params.matrix * ycbcr;\n"
"    rgb = processHdr(rgb,\n"
"                     (uint)(params.hdrMetadata.x + 0.5),\n"
"                     params.hdrMetadata.y,\n"
"                     params.hdrMetadata.z > 0.5,\n"
"                     (uint)(params.hdrControls.x + 0.5),\n"
"                     params.hdrLuminance);\n"
"    textureRGB.write(float4(rgb, 1.0), gid);\n"
"}\n";

static id<MTLDevice> MLSharedMetalDevice(void)
{
    static id<MTLDevice> sharedDevice = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedDevice = MTLCreateSystemDefaultDevice();
    });
    return sharedDevice;
}

static dispatch_queue_t MLSharedMetalPipelineQueue(void)
{
    static dispatch_queue_t queue = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("std.skyhua.moonlight.video.metal-pipeline", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static dispatch_group_t MLSharedMetalPipelineWarmupGroup(void)
{
    static dispatch_group_t group = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        group = dispatch_group_create();
    });
    return group;
}

static id<MTLLibrary> sSharedMetalLibrary = nil;
static id<MTLComputePipelineState> sSharedComputePipelineState = nil;
static NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *sSharedBlitPipelineStates = nil;
static NSError *sSharedMetalPipelineError = nil;

static id<MTLRenderPipelineState> MLCreateBlitPipelineState(id<MTLDevice> device,
                                                            id<MTLLibrary> library,
                                                            MTLPixelFormat pixelFormat,
                                                            NSError **errorOut)
{
    if (device == nil || library == nil) {
        return nil;
    }

    id<MTLFunction> vertexFunction = [library newFunctionWithName:@"fullscreenVertex"];
    id<MTLFunction> fragmentFunction = [library newFunctionWithName:@"textureBlitFragment"];
    if (vertexFunction == nil || fragmentFunction == nil) {
        return nil;
    }

    MTLRenderPipelineDescriptor *renderDescriptor = [[MTLRenderPipelineDescriptor alloc] init];
    renderDescriptor.vertexFunction = vertexFunction;
    renderDescriptor.fragmentFunction = fragmentFunction;
    renderDescriptor.colorAttachments[0].pixelFormat = pixelFormat;
    return [device newRenderPipelineStateWithDescriptor:renderDescriptor error:errorOut];
}

static void MLPrewarmSharedMetalPipelines(void)
{
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dispatch_group_enter(MLSharedMetalPipelineWarmupGroup());
        dispatch_async(MLSharedMetalPipelineQueue(), ^{
            @autoreleasepool {
                id<MTLDevice> device = MLSharedMetalDevice();
                if (device == nil) {
                    sSharedMetalPipelineError = [NSError errorWithDomain:@"Moonlight.VideoRenderer"
                                                                    code:-1
                                                                userInfo:@{NSLocalizedDescriptionKey: @"Metal device unavailable"}];
                    dispatch_group_leave(MLSharedMetalPipelineWarmupGroup());
                    return;
                }

                NSError *error = nil;
                id<MTLLibrary> library = [device newLibraryWithSource:kMetalShaderSource options:nil error:&error];
                if (library == nil) {
                    sSharedMetalPipelineError = error;
                    dispatch_group_leave(MLSharedMetalPipelineWarmupGroup());
                    return;
                }

                id<MTLFunction> computeFunction = [library newFunctionWithName:@"ycbcrToRgb"];
                id<MTLComputePipelineState> computePipeline = [device newComputePipelineStateWithFunction:computeFunction error:&error];
                if (computePipeline == nil) {
                    sSharedMetalPipelineError = error;
                    dispatch_group_leave(MLSharedMetalPipelineWarmupGroup());
                    return;
                }

                NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *blitPipelines = [NSMutableDictionary dictionary];
                NSArray<NSNumber *> *pixelFormats = @[
                    @(MTLPixelFormatBGRA8Unorm),
                    @(MTLPixelFormatBGR10A2Unorm),
                    @(MTLPixelFormatRGBA16Float),
                ];
                for (NSNumber *pixelFormatNumber in pixelFormats) {
                    MTLPixelFormat pixelFormat = (MTLPixelFormat)pixelFormatNumber.unsignedIntegerValue;
                    id<MTLRenderPipelineState> pipeline = MLCreateBlitPipelineState(device, library, pixelFormat, &error);
                    if (pipeline == nil) {
                        sSharedMetalPipelineError = error;
                        dispatch_group_leave(MLSharedMetalPipelineWarmupGroup());
                        return;
                    }
                    blitPipelines[pixelFormatNumber] = pipeline;
                }

                sSharedMetalLibrary = library;
                sSharedComputePipelineState = computePipeline;
                sSharedBlitPipelineStates = blitPipelines;
            }

            dispatch_group_leave(MLSharedMetalPipelineWarmupGroup());
        });
    });
}

static BOOL MLGetSharedMetalPipelines(MTLPixelFormat pixelFormat,
                                      id<MTLDevice> *deviceOut,
                                      id<MTLComputePipelineState> *computePipelineOut,
                                      id<MTLRenderPipelineState> *blitPipelineOut,
                                      NSError **errorOut)
{
    MLPrewarmSharedMetalPipelines();
    dispatch_group_wait(MLSharedMetalPipelineWarmupGroup(), DISPATCH_TIME_FOREVER);

    id<MTLRenderPipelineState> blitPipeline = sSharedBlitPipelineStates[@(pixelFormat)];
    BOOL success = (sSharedComputePipelineState != nil && blitPipeline != nil);
    if (deviceOut != NULL) {
        *deviceOut = MLSharedMetalDevice();
    }
    if (computePipelineOut != NULL) {
        *computePipelineOut = sSharedComputePipelineState;
    }
    if (blitPipelineOut != NULL) {
        *blitPipelineOut = blitPipeline;
    }
    if (!success && errorOut != NULL) {
        *errorOut = sSharedMetalPipelineError;
    }

    return success;
}

@implementation VideoDecoderRenderer {
    OSView *_view;

    // AVSampleBufferDisplayLayer (Legacy)
    AVSampleBufferDisplayLayer* displayLayer;
    RendererLayerContainer *layerContainer;

    // Metal (Modern)
    MTKView *_metalView;
    id<MTLDevice> _device;
    id<MTLCommandQueue> _commandQueue;
    CIContext *_hdrColorConversionContext;
    CVMetalTextureCacheRef _textureCache;
    id _spatialScaler;
    id<MTLTexture> _upscaledTexture;
    id<MTLTexture> _intermediateTexture;
    id<MTLComputePipelineState> _computePipelineState;
    id<MTLRenderPipelineState> _blitRenderPipelineState;
    MTLPixelFormat _blitRenderPipelinePixelFormat;
    CAEDRMetadata *_hdrEDRMetadata;
    CGColorSpaceRef _hdrLinearColorSpace;
    CGColorSpaceRef _hdrTransferColorSpace;
    CGColorSpaceRef _hdrSDROutputColorSpace;
    CGColorSpaceRef _nativeDisplayColorSpace;
    NSInteger _nativeColorSpaceKind;
    BOOL _loggedNativeColorTags;
    BOOL _loggedMetalColorTags;
    BOOL _loggedDecodedBufferAttachments;
    NSInteger _lastLoggedMetalConversionPath;
    NSUInteger _lastLoggedStaticMetadataHash;
    CFDataRef _nativeMasteringDisplayColorVolume;
    CFDataRef _nativeContentLightLevelInfo;

    // Common
    Boolean waitingForSps, waitingForPps, waitingForVps;

    int videoFormat;
    NSInteger _streamWidth;
    NSInteger _streamHeight;

    NSData *spsData, *ppsData, *vpsData;
    NSData *_configuredVPSData, *_configuredSPSData, *_configuredPPSData;
    int _configuredVideoFormat, _configuredDynamicHdr;
    CMVideoFormatDescriptionRef _imageFormatDesc;
    CMVideoFormatDescriptionRef formatDesc;
    CMVideoFormatDescriptionRef _baseHEVCFormatDesc;
    CMVideoFormatDescriptionRef _nativeImageFormatDesc;

    CVDisplayLinkRef _displayLink;

    VideoStats _activeWndVideoStats;
    int _lastFrameNumber;

    NSString *_runtimeHostKey;
    MLRequestedVideoRendererMode _requestedRendererMode;
    MLActiveVideoRendererMode _activeRendererMode;
    int _upscalingMode;
    MLRequestedVideoEnhancementMode _requestedEnhancementMode;
    MLActiveVideoEnhancementEngine _activeEnhancementEngine;
    MLActiveVideoEnhancementEngine _lastLoggedEnhancementEngine;
    MLRequestedVideoFrameInterpolationMode _requestedFrameInterpolationMode;
    MLActiveVideoFrameInterpolationEngine _activeFrameInterpolationEngine;
    MLActiveVideoFrameInterpolationEngine _lastLoggedFrameInterpolationEngine;
    VTDecompressionSessionRef _decompressionSession;
    // AV1 on a Mac without an AV1 hardware decoder. Decode thread only.
    MLAV1SoftwareDecoder *_av1SoftwareDecoder;
    uint64_t _av1SoftwareDecodeFailures;
    // With several frames decoded at a time a picture comes out after later frames went in:
    // what was known about each frame waits here under its tag.
    MLDecodeFrameContext _av1PendingContexts[16];
    int64_t _av1NextTag;
    BOOL _av1FrameDelayLogged;
    CVImageBufferRef _currentFrame;
    CMTime _currentFramePresentationTimeStamp;
    uint64_t _currentFrameEnqueueTimeMs;
    uint32_t _currentFrameNumber;
    uint64_t _currentFrameSequence;
    uint64_t _lastPresentedFrameSequence;
    id _frameProcessor;
    id _frameProcessorConfiguration;
    CVPixelBufferPoolRef _frameProcessorOutputPool;
    MLActiveVideoEnhancementEngine _frameProcessorEngine;
    NSInteger _frameProcessorInputWidth;
    NSInteger _frameProcessorInputHeight;
    float _frameProcessorScaleFactor;
    BOOL _enhancementWarmupInFlight;
    NSUInteger _enhancementWarmupGeneration;
    NSInteger _enhancementWarmupWidth;
    NSInteger _enhancementWarmupHeight;
    float _enhancementWarmupScaleFactor;
    MLActiveVideoEnhancementEngine _enhancementWarmupEngine;
    CVImageBufferRef _previousEnhancedSourceFrame;
    CVImageBufferRef _previousEnhancedOutputFrame;
    id _frameInterpolationProcessor;
    id _frameInterpolationConfiguration;
    CVPixelBufferPoolRef _frameInterpolationOutputPool;
    NSInteger _frameInterpolationInputWidth;
    NSInteger _frameInterpolationInputHeight;
    OSType _frameInterpolationSourcePixelFormat;
    dispatch_queue_t _vtWarmupQueue;
    BOOL _frameInterpolationWarmupInFlight;
    NSUInteger _frameInterpolationWarmupGeneration;
    NSInteger _frameInterpolationWarmupWidth;
    NSInteger _frameInterpolationWarmupHeight;
    CVImageBufferRef _previousInterpolationSourceFrame;
    CVImageBufferRef _pendingInterpolatedFrame;
    uint64_t _pendingInterpolatedEnqueueTimeMs;
    uint32_t _pendingInterpolatedFrameNumber;
    uint64_t _pendingInterpolatedForSourceSequence;
    BOOL _pendingInterpolatedPresented;
    uint64_t _deferredCurrentSourceSequence;
    double _lastDisplayRefreshRate;

    // Stats helpers
    uint64_t _lastFrameReceiveTimeMs;
    unsigned int _lastFramePresentationTimeMs;
    float _jitterMsEstimate;
    double _renderIntervalSamples[kMLRenderIntervalSampleCapacity];
    double _arrivalIntervalSamples[kMLRenderIntervalSampleCapacity];
    NSUInteger _renderIntervalSampleCount;
    NSUInteger _renderIntervalSampleIndex;
    uint32_t _renderClientStallTotal;
    uint64_t _lastRenderedEnqueueTimeMs;
    MLRenderPacingMetrics _cachedPacingMetrics;
    double _cachedPacingMetricsAtMs;
    double _lastRenderedSampleTimeMs;
    BOOL _presentationSuspended;
    uint64_t _lastDequeuedFrameMs;
    uint64_t _lastIdleLogMs;
    NSUInteger _remainingDequeuedFrameLogCount;
    NSInteger _framePacingMode;
    NSInteger _smoothnessLatencyMode;
    NSInteger _timingBufferLevel;
    BOOL _timingEnableVsync;
    BOOL _timingPrioritizeResponsiveness;
    BOOL _timingCompatibilityMode;
    BOOL _timingSdrCompatibilityWorkaround;
    NSInteger _lastLoggedPendingTarget;
    MLDisplaySyncMode _displaySyncMode;
    NSInteger _frameQueueTargetOverride;
    NSInteger _timingResponsivenessBias;
    MLAllowDrawableTimeoutMode _allowDrawableTimeoutMode;
    // _requestedHdr is the stream configuration; _enableHdr is what the host
    // is actually delivering. The host can switch the encode colorspace
    // mid-stream (display HDR toggle), so _enableHdr follows _hostHdrState.
    BOOL _requestedHdr;
    BOOL _enableHdr;
    float _hdrRequestedOpticalOutputScale;
    atomic_int _hostHdrState; // -1 unknown, 0 SDR, 1 HDR
    atomic_bool _hostHdrModeChanged;
    BOOL _enable10BitSdr;
    NSInteger _hdrTransferFunctionPreference;
    MLHDRMetadataSourceMode _hdrMetadataSourceMode;
    MLHDRClientDisplayProfileMode _hdrClientDisplayProfileMode;
    MLHDRHLGViewingEnvironment _hdrHlgViewingEnvironment;
    MLHDREDRStrategy _hdrEdrStrategy;
    MLHDRToneMappingPolicy _hdrToneMappingPolicy;
    BOOL _hdrBrightnessOverrideEnabled;
    SS_HDR_METADATA _hostHDRMetadata;
    BOOL _hasHostHDRMetadata;
    atomic_bool _hostHDRMetadataChanged;
    atomic_bool _enhancedHDRMetadataChanged;
    MLHDRTransferMode _hdrTransferMode;
    float _hdrOpticalOutputScale;
    float _hdrMinLuminance;
    float _hdrMaxLuminance;
    float _hdrMaxAverageLuminance;
    BOOL _hdrOutputUsesEDR;
    BOOL _hdrToneMapToSDR;
    BOOL _hdrUsesTransferMetadataPresentation;
    float _hdrDisplayHeadroom;
    BOOL _preparedHDRDisplayStateValid;
    BOOL _preparedHDRDisplayHasEDRHeadroom;
    BOOL _preparedHDRDisplaySupportsEDRPresentation;
    CGDirectDisplayID _preparedHDRDisplayID;
    BOOL _metalDrawScheduled;

    // Held for a whole decode submission and by -stop while it tears the decoder down. The stream
    // library calls -stop before it has joined the thread that submits frames, so without this a
    // frame could still be inside VideoToolbox when the session is invalidated.
    NSRecursiveLock *_decodeSubmitLock;
    // Set by -stop under the lock; frames that arrive afterwards are dropped.
    BOOL _decoderStopped;
    NSUInteger _lastLoggedDrawableWidth;
    NSUInteger _lastLoggedDrawableHeight;
    OSType _lastLoggedDecodedPixelFormat;
    size_t _lastLoggedDecodedPlaneCount;
    BOOL _hdr10PlusMetadataObserved;
    BOOL _hdr10PlusMetadataOutputObserved;
    uint64_t _hdr10PlusFramesWithMetadata;
    uint64_t _hdr10PlusFramesDecoded;
    uint64_t _hdr10PlusLoggedFrames;
    uint64_t _hdr10PlusLastLogMs;
    BOOL _hdr10PlusMissingLogged;
    BOOL _dolbyMetadataObserved;
    BOOL _dynamicDolbyVision;
    BOOL _dolbyVisionBaseLayerFallback;
    int _dolbyVisionNalLogBudget;
    // The host attaches the Dolby Vision RPU only after its luminance analysis has
    // warmed up, so a stream starts on the HDR10 base layer and switches decoders
    // at the first key frame after an RPU has been seen.
    BOOL _dolbyVisionAwaitingRpu;
    BOOL _dolbyVisionRpuObserved;
    BOOL _dolbyVisionSwitchPending;
    uint64_t _dolbyVisionFramesBeforeRpu;
    BOOL _hdr10PlusEvidencePersisted;
    atomic_int _decompressionOutputError;
    int _streamBitrateKbps;
    int _dynamicDolbyVisionProfile;
    BOOL _dolbyVisionGeneratedMetadata;
    CFTypeRef _dolbyVisionMetadataSession;
    uint64_t _lastNativeDisplayBackpressureLogMs;
    NSUInteger _nativeDisplayBackpressureCount;
    uint64_t _nativeDisplayBackpressureWindowStartMs;
    NSUInteger _nativeDisplayBackpressureBurstCount;
    BOOL _nativeFallbackScheduled;
    uint64_t _rendererStartTimeMs;
    uint64_t _enhancedStartupPacingUntilMs;
    NSUInteger _enhancedStartupPresentedFrameCount;
    NSUInteger _metalStartupGeneration;
    uint64_t _firstMetalCompletionMs;
    BOOL _didLogEnhancedStartupPacing;
    NSUInteger _metalInflightLimit;
    uint64_t _lastDrawableUnavailableLogMs;
    NSUInteger _drawableUnavailableCount;
    uint64_t _lastInflightBackpressureLogMs;
    NSUInteger _inflightBackpressureCount;
    dispatch_semaphore_t _metalInflightSemaphore;
    size_t _lastDecodedWidth;
    size_t _lastDecodedHeight;
    // Kept for the next stream's loading backdrop; both guarded by _frameStoreLock.
    CVPixelBufferRef _lastDecodedImageBuffer;
    BOOL _stretchToFillValue;
    os_unfair_lock _frameStoreLock;
    // Frames per second over the last second for the three counters of VideoStats (MLFpsMeter.h), guarded by _fpsLock.
    os_unfair_lock _fpsLock;
    MLFpsMeter _fpsReceived;
    MLFpsMeter _fpsDecoded;
    MLFpsMeter _fpsRendered;
    // The last statistics window, as before; the videoStats getter below puts the frame rates on a copy of it.
    VideoStats _videoStats;
}

- (void)noteFrameForMeter:(MLFpsMeter *)meter {
    uint64_t now = LiGetMillis();
    os_unfair_lock_lock(&_fpsLock);
    MLFpsMeterNote(meter, now);
    os_unfair_lock_unlock(&_fpsLock);
}

- (void)noteReceivedFrameFps { [self noteFrameForMeter:&_fpsReceived]; }
- (void)noteDecodedFrameFps { [self noteFrameForMeter:&_fpsDecoded]; }
- (void)noteRenderedFrameFps { [self noteFrameForMeter:&_fpsRendered]; }

- (void)resetFrameRateMeters {
    os_unfair_lock_lock(&_fpsLock);
    MLFpsMeterReset(&_fpsReceived);
    MLFpsMeterReset(&_fpsDecoded);
    MLFpsMeterReset(&_fpsRendered);
    os_unfair_lock_unlock(&_fpsLock);
}

// The statistics window is a count that restarts every second, and every rendered frame stores the window that is
// still open (its *Fps fields are 0 there). Frame rates are read from the meters at the moment of the read instead, so
// that the overlay, the [perf] line and the diagnostics snapshot never divide a few frames by a few milliseconds.
- (VideoStats)videoStats {
    VideoStats stats;
    @synchronized (self) { stats = _videoStats; }
    os_unfair_lock_lock(&_fpsLock);
    // The clock is read under the lock: every note counted below was made at or before this moment.
    uint64_t now = LiGetMillis();
    stats.receivedFps = (float)MLFpsMeterRate(&_fpsReceived, now);
    stats.decodedFps = (float)MLFpsMeterRate(&_fpsDecoded, now);
    stats.renderedFps = (float)MLFpsMeterRate(&_fpsRendered, now);
    os_unfair_lock_unlock(&_fpsLock);
    return stats;
}

- (BOOL)stretchToFill {
    os_unfair_lock_lock(&_frameStoreLock);
    BOOL value = _stretchToFillValue;
    os_unfair_lock_unlock(&_frameStoreLock);
    return value;
}

- (void)setStretchToFill:(BOOL)stretchToFill {
    os_unfair_lock_lock(&_frameStoreLock);
    BOOL changed = _stretchToFillValue != stretchToFill;
    _stretchToFillValue = stretchToFill;
    os_unfair_lock_unlock(&_frameStoreLock);
    if (!changed) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        self->displayLayer.videoGravity = stretchToFill ? AVLayerVideoGravityResize : AVLayerVideoGravityResizeAspect;
    });
}

@synthesize videoFormat;

- (BOOL)canDismissMetalStartupOverlay
{
    // Give the normal presentation callback priority. Some Sidecar displays
    // report a zero presentedTime even when video is visible.
    const uint64_t graceMs = 500;
    @synchronized (self) {
        return _activeRendererMode == MLActiveVideoRendererModeEnhanced &&
            _firstMetalCompletionMs != 0 && LiGetMillis() >= _firstMetalCompletionMs + graceMs;
    }
}

- (BOOL)hasPresentedVideo
{
    if (_activeRendererMode == MLActiveVideoRendererModeEnhanced) {
        return _videoStats.renderedFrames > 0;
    }
    return [self displayLayerReadyForDisplay] &&
        [self sampleBufferRenderingStatus] != AVQueuedSampleBufferRenderingStatusFailed;
}

// -readyForDisplay on the layer needs macOS 14.4. Older systems only report
// the rendering status, which turns to Rendering once frames are shown.
- (BOOL)displayLayerReadyForDisplay
{
    if (displayLayer == nil) {
        return NO;
    }
    if (@available(macOS 14.4, *)) {
        return displayLayer.readyForDisplay;
    }
    return [self sampleBufferRenderingStatus] == AVQueuedSampleBufferRenderingStatusRendering;
}

- (AVQueuedSampleBufferRenderingStatus)sampleBufferRenderingStatus
{
    if (@available(macOS 14.0, *)) {
        return displayLayer.sampleBufferRenderer.status;
    }
    return displayLayer.status;
}

- (BOOL)sampleBufferRendererReadyForMoreMediaData
{
    if (@available(macOS 14.0, *)) {
        return displayLayer.sampleBufferRenderer.readyForMoreMediaData;
    }
    return displayLayer.readyForMoreMediaData;
}

- (NSError *)sampleBufferRendererError
{
    if (@available(macOS 14.0, *)) {
        return displayLayer.sampleBufferRenderer.error;
    }
    return displayLayer.error;
}

- (void)enqueueSampleBufferForDisplay:(CMSampleBufferRef)sampleBuffer
{
    if (@available(macOS 14.0, *)) {
        [displayLayer.sampleBufferRenderer enqueueSampleBuffer:sampleBuffer];
    } else {
        [displayLayer enqueueSampleBuffer:sampleBuffer];
    }
}

- (void)flushSampleBufferRendererRemovingImage:(BOOL)removeImage
{
    if (@available(macOS 14.0, *)) {
        [displayLayer.sampleBufferRenderer flushWithRemovalOfDisplayedImage:removeImage completionHandler:nil];
    } else if (removeImage) {
        [displayLayer flushAndRemoveImage];
    } else {
        [displayLayer flush];
    }
}

- (void)reinitializeDisplayLayer
{
    if (displayLayer != nil) {
        [self flushSampleBufferRendererRemovingImage:YES];
    }

    if (_nativeImageFormatDesc != NULL) {
        CFRelease(_nativeImageFormatDesc);
        _nativeImageFormatDesc = NULL;
    }

    if (_baseHEVCFormatDesc != NULL) {
        CFRelease(_baseHEVCFormatDesc);
        _baseHEVCFormatDesc = NULL;
    }

    if (_metalView) {
        [_metalView removeFromSuperview];
        _metalView = nil;
    }

    [layerContainer removeFromSuperview];
    layerContainer = [[RendererLayerContainer alloc] init];
    layerContainer.frame = _view.bounds;
    layerContainer.autoresizingMask = UIViewAutoresizingFlexibleHeight | UIViewAutoresizingFlexibleWidth;
    [_view addSubview:layerContainer];

    displayLayer = (AVSampleBufferDisplayLayer *)layerContainer.layer;
    displayLayer.backgroundColor = [OSColor blackColor].CGColor;
    displayLayer.videoGravity = self.stretchToFill ? AVLayerVideoGravityResize : AVLayerVideoGravityResizeAspect;
    displayLayer.opaque = YES;
    [self prepareNativePresentationResources];

    [self resetVideoParameterSetState];

    if (formatDesc != nil) {
        CFRelease(formatDesc);
        formatDesc = nil;
    }
}

static CGDirectDisplayID getDisplayID(NSScreen* screen)
{
    NSNumber *screenNumber = [screen deviceDescription][@"NSScreenNumber"];
    return [screenNumber unsignedIntValue];
}

- (id)initWithView:(OSView *)view
{
    self = [super init];

    _decodeSubmitLock = [[NSRecursiveLock alloc] init];
    atomic_init(&_decompressionOutputError, noErr);
    atomic_init(&_hostHDRMetadataChanged, false);
    atomic_init(&_hostHdrState, -1);
    atomic_init(&_hostHdrModeChanged, false);
    atomic_init(&_enhancedHDRMetadataChanged, false);
    _view = view;
    [self resetVideoParameterSetState];
    _device = MLSharedMetalDevice();
    if (_device != nil) {
        MLPrewarmSharedMetalPipelines();
    }
    _vtWarmupQueue = dispatch_queue_create("std.skyhua.moonlight.video.vt-warmup", DISPATCH_QUEUE_SERIAL);

    return self;
}

- (void)updateHostHDRMetadata:(const SS_HDR_METADATA *)metadata
{
    @synchronized (self) {
        _hasHostHDRMetadata = metadata != NULL;
        _hostHDRMetadata = metadata != NULL ? *metadata : (SS_HDR_METADATA){0};
    }
    atomic_store(&_hostHDRMetadataChanged, true);
    atomic_store(&_enhancedHDRMetadataChanged, true);
    if (metadata != NULL) {
        Log(LOG_I, @"[hdr] Session mastering metadata received: max=%u minScaled=%u MaxCLL=%u MaxFALL=%u",
            metadata->maxDisplayLuminance, metadata->minDisplayLuminance,
            metadata->maxContentLightLevel, metadata->maxFrameAverageLightLevel);
        // Primaries are in 0.00002 units. Index order is the host's R, G, B.
        Log(LOG_I, @"[hdr] Session mastering primaries: R=(%u,%u) G=(%u,%u) B=(%u,%u) white=(%u,%u) maxFullFrame=%u",
            (unsigned int)metadata->displayPrimaries[0].x, (unsigned int)metadata->displayPrimaries[0].y,
            (unsigned int)metadata->displayPrimaries[1].x, (unsigned int)metadata->displayPrimaries[1].y,
            (unsigned int)metadata->displayPrimaries[2].x, (unsigned int)metadata->displayPrimaries[2].y,
            (unsigned int)metadata->whitePoint.x, (unsigned int)metadata->whitePoint.y,
            (unsigned int)metadata->maxFullFrameLuminance);
    }
}

- (void)updateHostHDRMode:(BOOL)enabled metadata:(const SS_HDR_METADATA *)metadata
{
    int previous = atomic_exchange(&_hostHdrState, enabled ? 1 : 0);
    Log(LOG_I, @"[hdr] Host HDR mode update: enabled=%d previous=%@ requested=%d metadata=%d",
        enabled ? 1 : 0,
        previous < 0 ? @"unknown" : (previous ? @"hdr" : @"sdr"),
        _requestedHdr ? 1 : 0,
        metadata != NULL ? 1 : 0);
    [self updateHostHDRMetadata:enabled ? metadata : NULL];
    if (_requestedHdr && previous != (enabled ? 1 : 0)) {
        atomic_store(&_hostHdrModeChanged, true);
    }
}

- (BOOL)applyPendingHostHDRModeIfNeeded
{
    if (!atomic_exchange(&_hostHdrModeChanged, false)) {
        return NO;
    }

    BOOL effective = _requestedHdr && atomic_load(&_hostHdrState) != 0;
    if (effective == _enableHdr) {
        return NO;
    }

    BOOL wasHdr = _enableHdr;
    _enableHdr = effective;
    [self resolveHDRTransferState];
    _loggedNativeColorTags = NO;
    _loggedDecodedBufferAttachments = NO;
    _lastLoggedMetalConversionPath = 0;
    _lastLoggedStaticMetadataHash = 0;
    _hdrColorConversionContext = nil;
    atomic_store(&_hostHDRMetadataChanged, true);
    atomic_store(&_enhancedHDRMetadataChanged, true);
    Log(LOG_I, @"[hdr] Renderer HDR state changed: %@ -> %@ transfer=%@ renderer=%@ scale=%.1f",
        wasHdr ? @"hdr" : @"sdr",
        effective ? @"hdr" : @"sdr",
        MLHDRTransferModeName(_hdrTransferMode),
        [self activeRendererModeName:_activeRendererMode],
        _hdrOpticalOutputScale);
    return YES;
}

- (void)resolveHDRTransferState
{
    _hdrTransferMode = MLResolveHDRTransferMode(_enableHdr, _hdrTransferFunctionPreference);
    float scale = _hdrRequestedOpticalOutputScale;
    if (_hdrTransferMode == MLHDRTransferModePQ &&
        _hdrEdrStrategy == MLHDREDRStrategyAuto &&
        _hdrToneMappingPolicy == MLHDRToneMappingPolicyAuto &&
        fabsf(scale - 100.0f) < 0.001f) {
        scale = MLSystemPQReferenceWhite();
    }
    _hdrOpticalOutputScale = MLResolvedOpticalOutputScaleForTransfer(_hdrTransferMode,
                                                                     _hdrHlgViewingEnvironment,
                                                                     scale);
}

// macOS does not expose absolute display luminance, but extended-linear 1.0 is
// pinned to the display's SDR white. The presenter maps _hdrOpticalOutputScale
// nits (203 for PQ unless overridden, scaled by the HLG viewing environment) to
// that 1.0, so this value is the SDR white the stream is actually shown at.
// Screens without EDR capability are tone mapped to SDR and use the Rec.709
// reference of 100 nits. The EDR headroom is reported so the caller can
// re-evaluate when the window moves between displays or the headroom changes.
- (BOOL)copyClientSdrWhite:(MLClientSdrWhite *)sdrWhite
{
    if (sdrWhite == NULL || !_enableHdr) {
        return NO;
    }

    NSScreen *screen = _view.window.screen ?: NSScreen.mainScreen;
    CGFloat currentEDR = 1.0;
    CGFloat potentialEDR = 1.0;
    if (screen != nil) {
        if (@available(macOS 10.15, *)) {
            currentEDR = screen.maximumExtendedDynamicRangeColorComponentValue;
            potentialEDR = screen.maximumPotentialExtendedDynamicRangeColorComponentValue;
        } else if (@available(macOS 10.11, *)) {
            currentEDR = screen.maximumExtendedDynamicRangeColorComponentValue;
            potentialEDR = currentEDR;
        }
    }

    BOOL edrCapable = [self currentDisplaySupportsEDRPresentation];
    float nits = edrCapable ? _hdrOpticalOutputScale : 100.0f;
    sdrWhite->nits = fminf(fmaxf(nits, 50.0f), 1000.0f);
    sdrWhite->displayId = screen != nil ? (uint32_t)getDisplayID(screen) : 0;
    sdrWhite->currentEDR = (float)currentEDR;
    sdrWhite->potentialEDR = (float)potentialEDR;
    sdrWhite->edrCapable = edrCapable;
    return YES;
}

- (BOOL)copyHostHDRMetadata:(SS_HDR_METADATA *)metadata
{
    @synchronized (self) {
        *metadata = _hostHDRMetadata;
        return _hasHostHDRMetadata;
    }
}

- (void)prewarmPresentationForStreamConfig:(StreamConfiguration *)streamConfig
{
    if (streamConfig == nil) {
        return;
    }
    self.stretchToFill = streamConfig.stretchToFill;

    void (^warmBlock)(void) = ^{
        uint64_t warmStartMs = LiGetMillis();
        [self setupWithVideoFormat:self->videoFormat
                         frameRate:streamConfig.frameRate
                     upscalingMode:streamConfig.upscalingMode
                      streamConfig:streamConfig];
        Log(LOG_I, @"[video] Presentation prewarm finished in %llums requested=%@ active=%@ hdr=%d",
            (unsigned long long)(LiGetMillis() - warmStartMs),
            [self requestedRendererModeName:self->_requestedRendererMode],
            [self activeRendererModeName:self->_activeRendererMode],
            streamConfig.enableHdr ? 1 : 0);

        if (self->_activeRendererMode == MLActiveVideoRendererModeEnhanced &&
            !self->_enableHdr &&
            streamConfig.width > 0 &&
            streamConfig.height > 0 &&
            self->_metalView != nil &&
            self->_metalView.drawableSize.width > 0.0 &&
            self->_metalView.drawableSize.height > 0.0) {
            float prewarmScaleFactor = 1.0f;
            NSString *prewarmReason = nil;
            MLActiveVideoEnhancementEngine prewarmEngine =
                [self resolveEnhancementEngineForSourceWidth:streamConfig.width
                                                sourceHeight:streamConfig.height
                                                 targetWidth:(NSUInteger)llround(self->_metalView.drawableSize.width)
                                                targetHeight:(NSUInteger)llround(self->_metalView.drawableSize.height)
                                                 scaleFactor:&prewarmScaleFactor
                                                      reason:&prewarmReason];
            if (prewarmEngine == MLActiveVideoEnhancementEngineVTLowLatencySuperResolution ||
                prewarmEngine == MLActiveVideoEnhancementEngineVTQualitySuperResolution) {
                [self requestEnhancementWarmupForEngine:prewarmEngine
                                            sourceWidth:streamConfig.width
                                           sourceHeight:streamConfig.height
                                            scaleFactor:prewarmScaleFactor];
            }
        }

        if (self->_requestedFrameInterpolationMode == MLRequestedVideoFrameInterpolationModeVTLowLatency &&
            self->_activeRendererMode == MLActiveVideoRendererModeEnhanced &&
            !self->_enableHdr) {
            [self requestFrameInterpolationWarmupForStreamWidth:streamConfig.width
                                                   streamHeight:streamConfig.height];
        }
    };

    if ([NSThread isMainThread]) {
        warmBlock();
    } else {
        dispatch_sync(dispatch_get_main_queue(), warmBlock);
    }
}

- (void)resetVideoParameterSetState
{
    waitingForSps = true;
    spsData = nil;
    waitingForPps = true;
    ppsData = nil;
    waitingForVps = true;
    vpsData = nil;
}

- (BOOL)usesDecompressionSession
{
    // Decode explicitly so unsupported Dolby samples cannot silently queue
    // forever. Present the decoded IOSurface and propagated HDR metadata on
    // Apple's sample-buffer display surface.
    if (_dolbyVisionGeneratedMetadata) {
        return YES;
    }
    if (_dynamicDolbyVision) {
        return YES;
    }
    return _activeRendererMode == MLActiveVideoRendererModeEnhanced ||
           _activeRendererMode == MLActiveVideoRendererModeNative;
}

- (NSString *)requestedRendererModeName:(MLRequestedVideoRendererMode)mode
{
    switch (mode) {
        case MLRequestedVideoRendererModeAuto:
            return @"Auto";
        case MLRequestedVideoRendererModeEnhanced:
            return @"Enhanced";
        case MLRequestedVideoRendererModeNative:
            return @"Native";
        case MLRequestedVideoRendererModeCompatibility:
            return @"Compatibility";
    }
}

- (NSString *)activeRendererModeName:(MLActiveVideoRendererMode)mode
{
    switch (mode) {
        case MLActiveVideoRendererModeEnhanced:
            return @"Enhanced";
        case MLActiveVideoRendererModeNative:
            return @"Native";
        case MLActiveVideoRendererModeCompatibility:
            return @"Compatibility";
        case MLActiveVideoRendererModeUnknown:
        default:
            return @"Unknown";
    }
}

- (void)teardownDecompressionSession
{
    if (_decompressionSession) {
        VTDecompressionSessionInvalidate(_decompressionSession);
        CFRelease(_decompressionSession);
        _decompressionSession = NULL;
    }
}

- (void)teardownDolbyVisionMetadataSession
{
    if (_dolbyVisionMetadataSession != NULL) {
        CFRelease(_dolbyVisionMetadataSession);
        _dolbyVisionMetadataSession = NULL;
    }
    _dolbyVisionGeneratedMetadata = NO;
}

- (void)clearCurrentFrame
{
    @synchronized(self) {
        if (_currentFrame) {
            CVBufferRelease(_currentFrame);
            _currentFrame = NULL;
        }
        _currentFramePresentationTimeStamp = kCMTimeInvalid;
        _currentFrameEnqueueTimeMs = 0;
        _currentFrameNumber = 0;
        _currentFrameSequence = 0;
        _lastPresentedFrameSequence = 0;
        _deferredCurrentSourceSequence = 0;
        _pendingInterpolatedPresented = NO;
        _pendingInterpolatedForSourceSequence = 0;
        _pendingInterpolatedEnqueueTimeMs = 0;
        _pendingInterpolatedFrameNumber = 0;
        if (_pendingInterpolatedFrame) {
            CVBufferRelease(_pendingInterpolatedFrame);
            _pendingInterpolatedFrame = NULL;
        }
        if (_previousInterpolationSourceFrame) {
            CVBufferRelease(_previousInterpolationSourceFrame);
            _previousInterpolationSourceFrame = NULL;
        }
    }
}

- (void)recordRenderedFrameSampleAtTimeMs:(uint64_t)renderSampleNowMs
                            enqueueTimeMs:(uint64_t)enqueueTimeMs
{
    [self recordRenderedFrameSampleAtTimeMs:renderSampleNowMs enqueueTimeMs:enqueueTimeMs
                     presentationTimeSeconds:CACurrentMediaTime()];
}

- (void)setPresentationSuspended:(BOOL)suspended {
    @synchronized (self) {
        if (_presentationSuspended == suspended) return;
        _presentationSuspended = suspended;
        _lastRenderedSampleTimeMs = 0;
        _lastRenderedEnqueueTimeMs = 0;
        _renderIntervalSampleCount = _renderIntervalSampleIndex = 0;
        _cachedPacingMetrics = (MLRenderPacingMetrics){0};
        _cachedPacingMetricsAtMs = 0;
    }
}

// Sorting the window on every frame is wasteful at 120 fps; four refreshes a
// second are plenty for the overlay and the [perf] log.
- (MLRenderPacingMetrics)renderPacingMetricsAtMs:(double)nowMs {
    @synchronized (self) {
        if (_cachedPacingMetricsAtMs == 0 || nowMs - _cachedPacingMetricsAtMs >= 250.0 || nowMs < _cachedPacingMetricsAtMs) {
            double nominal = self.frameRate > 0 ? 1000.0 / (double)self.frameRate : 1000.0 / 60.0;
            _cachedPacingMetrics = MLComputeRenderPacingMetrics(_renderIntervalSamples, _arrivalIntervalSamples,
                                                                _renderIntervalSampleCount, nominal);
            _cachedPacingMetricsAtMs = nowMs;
        }
        return _cachedPacingMetrics;
    }
}

- (void)applyRenderPacingMetricsToStats:(VideoStats *)stats {
    MLRenderPacingMetrics metrics = [self renderPacingMetricsAtMs:CACurrentMediaTime() * 1000.0];
    stats->renderedFpsOnePercentLow = metrics.onePercentLowFps;
    stats->renderFramePacingJitterMs = metrics.pacingJitterMs;
    stats->renderIntervalP99Ms = metrics.p99IntervalMs;
    stats->renderIntervalMaxMs = metrics.maxIntervalMs;
    stats->renderStallCount = metrics.stallCount;
    stats->renderSourceGapCount = metrics.sourceGapCount;
}
- (BOOL)presentationSuspended {
    @synchronized (self) { return _presentationSuspended; }
}

- (void)recordRenderedFrameSampleAtTimeMs:(uint64_t)renderSampleNowMs
                            enqueueTimeMs:(uint64_t)enqueueTimeMs
                 presentationTimeSeconds:(double)presentationTimeSeconds
{
    void (^firstFrameHandler)(void) = nil;
    @synchronized (self) {
    if (_presentationSuspended || !isfinite(presentationTimeSeconds) || presentationTimeSeconds <= 0) return;
    double preciseNowMs = presentationTimeSeconds * 1000.0;
    if (_lastRenderedSampleTimeMs != 0 && preciseNowMs > _lastRenderedSampleTimeMs) {
        double renderInterval = preciseNowMs - _lastRenderedSampleTimeMs;
        // Without both arrival times, treat the frame as arriving on cadence.
        double arrivalInterval = (enqueueTimeMs != 0 && _lastRenderedEnqueueTimeMs != 0 &&
                                  enqueueTimeMs >= _lastRenderedEnqueueTimeMs)
            ? (double)(enqueueTimeMs - _lastRenderedEnqueueTimeMs) : renderInterval;
        if (renderInterval > 100.0 && renderInterval - arrivalInterval > 50.0) _renderClientStallTotal++;
        _renderIntervalSamples[_renderIntervalSampleIndex] = renderInterval;
        _arrivalIntervalSamples[_renderIntervalSampleIndex] = arrivalInterval;
        _renderIntervalSampleIndex = (_renderIntervalSampleIndex + 1) % kMLRenderIntervalSampleCapacity;
        if (_renderIntervalSampleCount < kMLRenderIntervalSampleCapacity) _renderIntervalSampleCount++;
    }
    if (preciseNowMs > _lastRenderedSampleTimeMs) _lastRenderedSampleTimeMs = preciseNowMs;
    if (enqueueTimeMs != 0) _lastRenderedEnqueueTimeMs = enqueueTimeMs;

    _activeWndVideoStats.renderedFrames++;
    [self noteRenderedFrameFps];
    if (enqueueTimeMs != 0 && renderSampleNowMs >= enqueueTimeMs) {
        _activeWndVideoStats.totalRenderTime += renderSampleNowMs - enqueueTimeMs;
    }

    VideoStats snapshotStats = _activeWndVideoStats;
    snapshotStats.jitterMs = _jitterMsEstimate;
    [self applyRenderPacingMetricsToStats:&snapshotStats];
    snapshotStats.renderClientStallTotal = _renderClientStallTotal;
    snapshotStats.lastUpdatedTimestamp = renderSampleNowMs;
    _videoStats = snapshotStats;

    if (_firstFramePresentedMs == 0) {
        // Same moment hasPresentedVideo turns true: the enhanced path counts frames only
        // once the drawable was presented, the other paths only once the layer is ready.
        _firstFramePresentedMs = LiGetMillis();
        firstFrameHandler = self.firstFramePresentedHandler;
        self.firstFramePresentedHandler = nil;
    }
    }
    if (firstFrameHandler != nil) {
        firstFrameHandler();
    }
}

- (void)releasePreviousEnhancedFrames
{
    if (_previousEnhancedSourceFrame) {
        CVBufferRelease(_previousEnhancedSourceFrame);
        _previousEnhancedSourceFrame = NULL;
    }
    if (_previousEnhancedOutputFrame) {
        CVBufferRelease(_previousEnhancedOutputFrame);
        _previousEnhancedOutputFrame = NULL;
    }
}

- (void)releaseFrameInterpolationFrames
{
    @synchronized(self) {
        if (_previousInterpolationSourceFrame) {
            CVBufferRelease(_previousInterpolationSourceFrame);
            _previousInterpolationSourceFrame = NULL;
        }
        if (_pendingInterpolatedFrame) {
            CVBufferRelease(_pendingInterpolatedFrame);
            _pendingInterpolatedFrame = NULL;
        }
        _pendingInterpolatedPresented = NO;
        _pendingInterpolatedForSourceSequence = 0;
        _pendingInterpolatedEnqueueTimeMs = 0;
        _pendingInterpolatedFrameNumber = 0;
        _deferredCurrentSourceSequence = 0;
    }
}

- (void)teardownEnhancementProcessor
{
    _enhancementWarmupGeneration += 1;
    _enhancementWarmupInFlight = NO;
    _enhancementWarmupWidth = 0;
    _enhancementWarmupHeight = 0;
    _enhancementWarmupScaleFactor = 0.0f;
    _enhancementWarmupEngine = MLActiveVideoEnhancementEngineNone;
    if (_frameProcessor != nil && [_frameProcessor respondsToSelector:@selector(endSession)]) {
        [_frameProcessor endSession];
    }
    _frameProcessor = nil;
    _frameProcessorConfiguration = nil;
    _frameProcessorEngine = MLActiveVideoEnhancementEngineNone;
    _frameProcessorInputWidth = 0;
    _frameProcessorInputHeight = 0;
    _frameProcessorScaleFactor = 0.0f;

    if (_frameProcessorOutputPool != NULL) {
        CFRelease(_frameProcessorOutputPool);
        _frameProcessorOutputPool = NULL;
    }

    [self releasePreviousEnhancedFrames];
    _activeEnhancementEngine = MLActiveVideoEnhancementEngineNone;
    _lastLoggedEnhancementEngine = MLActiveVideoEnhancementEngineNone;
    [self publishVideoEnhancementRuntimeStatusSummary:MLVideoEnhancementEngineName(MLActiveVideoEnhancementEngineNone)
                                               detail:@"Video Enhancement Runtime Detail Off"];
}

- (void)teardownFrameInterpolationProcessor
{
    _frameInterpolationWarmupGeneration += 1;
    _frameInterpolationWarmupInFlight = NO;
    _frameInterpolationWarmupWidth = 0;
    _frameInterpolationWarmupHeight = 0;
    if (_frameInterpolationProcessor != nil &&
        [_frameInterpolationProcessor respondsToSelector:@selector(endSession)]) {
        [_frameInterpolationProcessor endSession];
    }
    _frameInterpolationProcessor = nil;
    _frameInterpolationConfiguration = nil;
    _frameInterpolationInputWidth = 0;
    _frameInterpolationInputHeight = 0;
    _frameInterpolationSourcePixelFormat = 0;
    _activeFrameInterpolationEngine = MLActiveVideoFrameInterpolationEngineNone;
    _lastLoggedFrameInterpolationEngine = MLActiveVideoFrameInterpolationEngineNone;
    [self publishVideoFrameInterpolationRuntimeStatusSummary:MLVideoFrameInterpolationEngineName(MLActiveVideoFrameInterpolationEngineNone)
                                                      detail:@"Video Frame Interpolation Runtime Detail Off"];

    if (_frameInterpolationOutputPool != NULL) {
        CFRelease(_frameInterpolationOutputPool);
        _frameInterpolationOutputPool = NULL;
    }

    [self releaseFrameInterpolationFrames];
}

- (void)teardownHDRPresentationResources
{
    _hdrEDRMetadata = nil;
    _hdrOutputUsesEDR = NO;
    _hdrToneMapToSDR = NO;
    _hdrUsesTransferMetadataPresentation = NO;
    _hdrDisplayHeadroom = 1.0f;
    _preparedHDRDisplayStateValid = NO;
    _preparedHDRDisplayHasEDRHeadroom = NO;
    _preparedHDRDisplaySupportsEDRPresentation = NO;
    _preparedHDRDisplayID = 0;
    if (_hdrLinearColorSpace != NULL) {
        CGColorSpaceRelease(_hdrLinearColorSpace);
        _hdrLinearColorSpace = NULL;
    }
    if (_hdrTransferColorSpace != NULL) {
        CGColorSpaceRelease(_hdrTransferColorSpace);
        _hdrTransferColorSpace = NULL;
    }
    if (_hdrSDROutputColorSpace != NULL) {
        CGColorSpaceRelease(_hdrSDROutputColorSpace);
        _hdrSDROutputColorSpace = NULL;
    }
}

- (void)teardownNativePresentationResources
{
    if (_nativeDisplayColorSpace != NULL) {
        CGColorSpaceRelease(_nativeDisplayColorSpace);
        _nativeDisplayColorSpace = NULL;
    }
    if (_nativeMasteringDisplayColorVolume != NULL) {
        CFRelease(_nativeMasteringDisplayColorVolume);
        _nativeMasteringDisplayColorVolume = NULL;
    }
    if (_nativeContentLightLevelInfo != NULL) {
        CFRelease(_nativeContentLightLevelInfo);
        _nativeContentLightLevelInfo = NULL;
    }
    if (_nativeImageFormatDesc != NULL) {
        CFRelease(_nativeImageFormatDesc);
        _nativeImageFormatDesc = NULL;
    }
}

- (void)prepareNativePresentationResources
{
    [self teardownNativePresentationResources];

    _nativeDisplayColorSpace = MLCreateTransferColorSpace(_enableHdr ? _hdrTransferMode : MLHDRTransferModeSDR);
    _nativeColorSpaceKind = !_enableHdr ? 3 : (_hdrTransferMode == MLHDRTransferModeHLG ? 2 : 1);
    if (_nativeDisplayColorSpace == NULL && _enableHdr) {
        _nativeDisplayColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceITUR_2020);
    }
    if (_nativeDisplayColorSpace == NULL) {
        _nativeDisplayColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    }

    if (!_enableHdr) {
        return;
    }

    SS_HDR_METADATA hostHdrMetadata;
    BOOL hasHostHdrMetadata = [self copyHostHDRMetadata:&hostHdrMetadata];
    float resolvedMinLuminance = _hdrMinLuminance;
    float resolvedMaxLuminance = _hdrMaxLuminance;
    float resolvedMaxAverageLuminance = _hdrMaxAverageLuminance;
    // Native output must describe source content, not invent a mastering
    // display from the destination screen. Overrides remain explicit.
    if (!hasHostHdrMetadata && !_hdrBrightnessOverrideEnabled &&
        _hdrMetadataSourceMode != MLHDRMetadataSourceModeClientOverride) {
        [self logStaticHDRMetadataSummary:[NSString stringWithFormat:
            @"source=none-skipped (no host metadata, no client override; decoder MDCV/CLLI left untouched) metadataSourceMode=%ld profileMode=%ld",
            (long)_hdrMetadataSourceMode, (long)_hdrClientDisplayProfileMode]];
        return;
    }
    [self copyResolvedHDRStaticMetadataWithHostMetadata:&hostHdrMetadata
                                        hasHostMetadata:hasHostHdrMetadata
                                         displayInfoOut:&_nativeMasteringDisplayColorVolume
                                         contentInfoOut:&_nativeContentLightLevelInfo
                                           minLuminance:&resolvedMinLuminance
                                           maxLuminance:&resolvedMaxLuminance
                                 maxAverageLuminance:&resolvedMaxAverageLuminance];
}

- (void)applyNativePresentationAttachmentsToImageBuffer:(CVImageBufferRef)imageBuffer
{
    if (imageBuffer == NULL) {
        return;
    }

    if (_nativeDisplayColorSpace == NULL || atomic_exchange(&_hostHDRMetadataChanged, false)) {
        [self prepareNativePresentationResources];
    }

    CFDictionaryRef source = CVBufferCopyAttachments(imageBuffer, kCVAttachmentMode_ShouldPropagate);
    CFTypeRef transfer = source ? CFDictionaryGetValue(source, kCVImageBufferTransferFunctionKey) : NULL;
    CFTypeRef primaries = source ? CFDictionaryGetValue(source, kCVImageBufferColorPrimariesKey) : NULL;
    CFTypeRef matrix = source ? CFDictionaryGetValue(source, kCVImageBufferYCbCrMatrixKey) : NULL;
    CFTypeRef sourceSpace = source ? CFDictionaryGetValue(source, kCVImageBufferCGColorSpaceKey) : NULL;
    NSInteger sourceKind = 0;
    if (transfer && CFEqual(transfer, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ)) sourceKind = 1;
    else if (transfer && CFEqual(transfer, kCVImageBufferTransferFunction_ITU_R_2100_HLG)) sourceKind = 2;
    else if ((primaries && CFEqual(primaries, kCVImageBufferColorPrimaries_ITU_R_709_2)) ||
             (transfer && CFEqual(transfer, kCVImageBufferTransferFunction_ITU_R_709_2))) sourceKind = 3;
    if (_hdrTransferFunctionPreference != 0 && _enableHdr) sourceKind = _hdrTransferMode == MLHDRTransferModeHLG ? 2 : 1;
    if (sourceKind != 0 && sourceKind != _nativeColorSpaceKind) {
        CGColorSpaceRef resolved = MLCreateTransferColorSpace(sourceKind == 1 ? MLHDRTransferModePQ :
            sourceKind == 2 ? MLHDRTransferModeHLG : MLHDRTransferModeSDR);
        if (resolved != NULL) {
            if (_nativeDisplayColorSpace != NULL) CGColorSpaceRelease(_nativeDisplayColorSpace);
            _nativeDisplayColorSpace = resolved;
            _nativeColorSpaceKind = sourceKind;
        }
    }
    if (!_loggedNativeColorTags) {
        _loggedNativeColorTags = YES;
        Log(LOG_I, @"[hdr] Native decoded color tags: primaries=%@ transfer=%@ matrix=%@ sourceKind=%ld hostMetadata=%d",
            primaries ? (__bridge id)primaries : @"missing", transfer ? (__bridge id)transfer : @"missing",
            matrix ? (__bridge id)matrix : @"missing", (long)sourceKind, _hasHostHDRMetadata);
    }
    if (_nativeDisplayColorSpace != NULL && (sourceKind != 0 || sourceSpace == NULL)) {
        CVBufferSetAttachment(imageBuffer,
                              kCVImageBufferCGColorSpaceKey,
                              _nativeDisplayColorSpace,
                              kCVAttachmentMode_ShouldPropagate);
    }

    if (!_enableHdr) {
        if (source != NULL) CFRelease(source);
        return;
    }

    if (primaries == NULL) {
    CVBufferSetAttachment(imageBuffer,
                          kCVImageBufferColorPrimariesKey,
                          kCVImageBufferColorPrimaries_ITU_R_2020,
                          kCVAttachmentMode_ShouldPropagate);
    }
    if (matrix == NULL) {
    CVBufferSetAttachment(imageBuffer,
                          kCVImageBufferYCbCrMatrixKey,
                          sourceKind == 3 ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_2020,
                          kCVAttachmentMode_ShouldPropagate);
    }
    if (transfer == NULL || _hdrTransferFunctionPreference != 0) {
    CVBufferSetAttachment(imageBuffer,
                          kCVImageBufferTransferFunctionKey,
                          _hdrTransferMode == MLHDRTransferModeHLG
                            ? kCVImageBufferTransferFunction_ITU_R_2100_HLG
                            : kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
                          kCVAttachmentMode_ShouldPropagate);
    }

    if (_nativeMasteringDisplayColorVolume != NULL) {
        CVBufferSetAttachment(imageBuffer,
                              kCVImageBufferMasteringDisplayColorVolumeKey,
                              _nativeMasteringDisplayColorVolume,
                              kCVAttachmentMode_ShouldPropagate);
    }
    if (_nativeContentLightLevelInfo != NULL) {
        CVBufferSetAttachment(imageBuffer,
                              kCVImageBufferContentLightLevelInfoKey,
                              _nativeContentLightLevelInfo,
                              kCVAttachmentMode_ShouldPropagate);
    }
    if (source != NULL) CFRelease(source);
}

- (BOOL)prepareHDRPresentationResources
{
    [self teardownHDRPresentationResources];

    if (!_enableHdr) {
        return YES;
    }

    SS_HDR_METADATA hostHdrMetadata;
    BOOL hasHostHdrMetadata = [self copyHostHDRMetadata:&hostHdrMetadata];
    CFDataRef resolvedDisplayInfo = NULL;
    CFDataRef resolvedContentInfo = NULL;
    [self copyResolvedHDRStaticMetadataWithHostMetadata:&hostHdrMetadata
                                        hasHostMetadata:hasHostHdrMetadata
                                         displayInfoOut:&resolvedDisplayInfo
                                         contentInfoOut:&resolvedContentInfo
                                           minLuminance:&_hdrMinLuminance
                                           maxLuminance:&_hdrMaxLuminance
                                 maxAverageLuminance:&_hdrMaxAverageLuminance];

    _hdrTransferColorSpace = MLCreateTransferColorSpace(_hdrTransferMode);
    if (_hdrTransferColorSpace == NULL && _enableHdr) {
        _hdrTransferColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceITUR_2020);
    }
    if (_hdrTransferColorSpace == NULL) {
        Log(LOG_E, @"[video] Failed to create HDR transfer output colorspace for transfer=%@",
            MLHDRTransferModeName(_hdrTransferMode));
        if (resolvedDisplayInfo != NULL) {
            CFRelease(resolvedDisplayInfo);
        }
        if (resolvedContentInfo != NULL) {
            CFRelease(resolvedContentInfo);
        }
        return NO;
    }

    NSScreen *screen = _view.window.screen ?: NSScreen.mainScreen;
    CGFloat potentialEDR = 1.0;
    CGFloat currentEDR = 1.0;
    CGFloat referenceEDR = 0.0;
    CGDirectDisplayID displayId = screen != nil ? getDisplayID(screen) : 0;
    if (screen != nil) {
        if (@available(macOS 10.15, *)) {
            potentialEDR = screen.maximumPotentialExtendedDynamicRangeColorComponentValue;
            currentEDR = screen.maximumExtendedDynamicRangeColorComponentValue;
            referenceEDR = screen.maximumReferenceExtendedDynamicRangeColorComponentValue;
        } else if (@available(macOS 10.11, *)) {
            currentEDR = screen.maximumExtendedDynamicRangeColorComponentValue;
            potentialEDR = currentEDR;
        }
    }

    const BOOL screenHasActiveEDRHeadroom = (currentEDR > 1.05f);
    const BOOL screenSupportsEDRPresentation = (potentialEDR > 1.05f) || (referenceEDR > 0.0f);
    const float targetEDRHeadroom = screenSupportsEDRPresentation
        ? MLResolvedEDRHeadroomForStrategy(_hdrEdrStrategy, (float)currentEDR, (float)potentialEDR)
        : fmaxf((float)currentEDR, 1.0f);
    _hdrDisplayHeadroom = targetEDRHeadroom;
    _preparedHDRDisplayStateValid = YES;
    _preparedHDRDisplayHasEDRHeadroom = screenSupportsEDRPresentation;
    _preparedHDRDisplaySupportsEDRPresentation = screenSupportsEDRPresentation;
    _preparedHDRDisplayID = displayId;

    // Use the display capability, not the currently-active headroom, to decide whether
    // we should build the true EDR presentation path. `currentEDR` only rises after a
    // layer already requests HDR/EDR, so treating it as a capability check traps us in
    // the transfer-only path on HDR displays.
    _hdrOutputUsesEDR = screenSupportsEDRPresentation;
    _hdrUsesTransferMetadataPresentation = NO;
    _hdrToneMapToSDR = !screenSupportsEDRPresentation;

    if (_hdrToneMapToSDR) {
        _hdrSDROutputColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceITUR_709);
        if (_hdrSDROutputColorSpace == NULL) {
            _hdrSDROutputColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        }
        if (_hdrSDROutputColorSpace == NULL) {
            Log(LOG_E, @"[video] Failed to create SDR output colorspace for HDR tone mapping");
            return NO;
        }

        Log(LOG_I, @"[video] Enhanced HDR output is using explicit SDR tone mapping: screen=%@ potentialEDR=%.2f currentEDR=%.2f referenceEDR=%.2f transfer=%@ metadataSource=%ld tonePolicy=%ld",
            screen.localizedName ?: @"Unknown",
            potentialEDR,
            currentEDR,
            referenceEDR,
            MLHDRTransferModeName(_hdrTransferMode),
            (long)_hdrMetadataSourceMode,
            (long)_hdrToneMappingPolicy);
        return YES;
    }

    if (_hdrUsesTransferMetadataPresentation) {
        if (resolvedDisplayInfo != NULL) CFRelease(resolvedDisplayInfo);
        if (resolvedContentInfo != NULL) CFRelease(resolvedContentInfo);
        Log(LOG_I, @"[video] Enhanced HDR output is using system-managed normalized transfer presentation: screen=%@ potentialEDR=%.2f currentEDR=%.2f referenceEDR=%.2f transfer=%@",
            screen.localizedName ?: @"Unknown",
            potentialEDR,
            currentEDR,
            referenceEDR,
            MLHDRTransferModeName(_hdrTransferMode));
        return YES;
    }

    if (!_hdrOutputUsesEDR) {
        Log(LOG_I, @"[video] Enhanced HDR output is using transfer-colorspace presentation: screen=%@ potentialEDR=%.2f currentEDR=%.2f referenceEDR=%.2f transfer=%@",
            screen.localizedName ?: @"Unknown",
            potentialEDR,
            currentEDR,
            referenceEDR,
            MLHDRTransferModeName(_hdrTransferMode));
        return YES;
    }

    if (!MLEnhancedHDRPresentationIsSupported()) {
        return NO;
    }

    _hdrLinearColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearITUR_2020);
    if (_hdrLinearColorSpace == NULL) {
        _hdrLinearColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearDisplayP3);
    }
    if (_hdrLinearColorSpace == NULL) {
        Log(LOG_E, @"[video] Failed to create an HDR-capable linear output colorspace");
        return NO;
    }

    if (_hdrTransferMode == MLHDRTransferModeHLG) {
        if (@available(macOS 10.15, *)) {
            if (@available(macOS 14.0, *)) {
                CFDataRef ambientViewingEnvironment = MLCreateHLGAmbientViewingEnvironmentData(_hdrHlgViewingEnvironment);
                if (ambientViewingEnvironment != NULL) {
                    _hdrEDRMetadata = [CAEDRMetadata HLGMetadataWithAmbientViewingEnvironment:(__bridge NSData *)ambientViewingEnvironment];
                    CFRelease(ambientViewingEnvironment);
                }
            }
            if (_hdrEDRMetadata == nil) {
                _hdrEDRMetadata = CAEDRMetadata.HLGMetadata;
            }
        }
    } else {
        if (@available(macOS 10.15, *)) {
            if (resolvedDisplayInfo != NULL || resolvedContentInfo != NULL) {
                _hdrEDRMetadata = [CAEDRMetadata HDR10MetadataWithDisplayInfo:(__bridge NSData *)resolvedDisplayInfo
                                                                  contentInfo:(__bridge NSData *)resolvedContentInfo
                                                           opticalOutputScale:fmaxf(_hdrOpticalOutputScale, 1.0f)];
            }
            if (_hdrEDRMetadata == nil) {
                _hdrEDRMetadata = [CAEDRMetadata HDR10MetadataWithMinLuminance:fmaxf(_hdrMinLuminance, 0.0f)
                                                                  maxLuminance:fmaxf(_hdrMaxLuminance, 100.0f)
                                                            opticalOutputScale:fmaxf(_hdrOpticalOutputScale, 1.0f)];
            }
        }
    }

    if (resolvedDisplayInfo != NULL) {
        CFRelease(resolvedDisplayInfo);
    }
    if (resolvedContentInfo != NULL) {
        CFRelease(resolvedContentInfo);
    }

    if (_hdrEDRMetadata == nil) {
        Log(LOG_E, @"[video] Failed to create HDR EDR metadata for transfer=%@",
            MLHDRTransferModeName(_hdrTransferMode));
        return NO;
    }

    Log(LOG_I, @"[video] Enhanced HDR EDR presentation armed: transfer=%@ scale=%.2f min=%.4f max=%.2f maxAvg=%.2f targetHeadroom=%.2f currentEDR=%.2f potentialEDR=%.2f referenceEDR=%.2f activeBeforeArm=%d metadataSource=%ld edrStrategy=%ld tonePolicy=%ld",
        MLHDRTransferModeName(_hdrTransferMode),
        _hdrOpticalOutputScale,
        _hdrMinLuminance,
        _hdrMaxLuminance,
        _hdrMaxAverageLuminance,
        _hdrDisplayHeadroom,
        currentEDR,
        potentialEDR,
        referenceEDR,
        screenHasActiveEDRHeadroom ? 1 : 0,
        (long)_hdrMetadataSourceMode,
        (long)_hdrEdrStrategy,
        (long)_hdrToneMappingPolicy);
    return YES;
}

- (BOOL)currentDisplayHasActiveEDRHeadroom
{
    NSScreen *screen = _view.window.screen ?: NSScreen.mainScreen;
    CGFloat currentEDR = 1.0;
    if (screen != nil) {
        if (@available(macOS 10.15, *)) {
            currentEDR = screen.maximumExtendedDynamicRangeColorComponentValue;
        } else if (@available(macOS 10.11, *)) {
            currentEDR = screen.maximumExtendedDynamicRangeColorComponentValue;
        }
    }

    return currentEDR > 1.05;
}

- (BOOL)currentDisplaySupportsEDRPresentation
{
    NSScreen *screen = _view.window.screen ?: NSScreen.mainScreen;
    CGFloat potentialEDR = 1.0;
    CGFloat referenceEDR = 0.0;
    if (screen != nil) {
        if (@available(macOS 10.15, *)) {
            potentialEDR = screen.maximumPotentialExtendedDynamicRangeColorComponentValue;
            referenceEDR = screen.maximumReferenceExtendedDynamicRangeColorComponentValue;
        } else if (@available(macOS 10.11, *)) {
            potentialEDR = screen.maximumExtendedDynamicRangeColorComponentValue;
        }
    }

    return potentialEDR > 1.05 || referenceEDR > 0.0;
}

- (void)applyHDRPresentationStateToMetalLayer:(CAMetalLayer *)metalLayer
{
    if (metalLayer == nil) {
        return;
    }

    if (@available(macOS 26.0, *)) {
        if (_enableHdr && _hdrOutputUsesEDR) {
            metalLayer.preferredDynamicRange = CADynamicRangeHigh;
            // CAEDRMetadata describes the absolute luminance. Display capacity
            // is not content headroom; do not tag it as the drawable's peak.
            metalLayer.contentsHeadroom = 0.0f;
        } else if (_enableHdr && _hdrUsesTransferMetadataPresentation) {
            metalLayer.preferredDynamicRange = CADynamicRangeHigh;
            metalLayer.contentsHeadroom = 0.0f;
        } else {
            metalLayer.preferredDynamicRange = CADynamicRangeStandard;
            metalLayer.contentsHeadroom = 0.0f;
        }
    }

    if (@available(macOS 15.0, *)) {
        metalLayer.toneMapMode = CAToneMapModeAutomatic;
    }

    if (_enableHdr && _hdrToneMapToSDR) {
        metalLayer.wantsExtendedDynamicRangeContent = NO;
        metalLayer.colorspace = _hdrSDROutputColorSpace;
        if (@available(macOS 10.15, *)) {
            metalLayer.EDRMetadata = nil;
        }
    } else if (_enableHdr && _hdrUsesTransferMetadataPresentation) {
        metalLayer.wantsExtendedDynamicRangeContent = YES;
        metalLayer.colorspace = _hdrTransferColorSpace;
        if (@available(macOS 10.15, *)) {
            metalLayer.EDRMetadata = _hdrEDRMetadata;
        }
    } else if (_enableHdr && _hdrOutputUsesEDR) {
        metalLayer.wantsExtendedDynamicRangeContent = YES;
        metalLayer.colorspace = _hdrLinearColorSpace;
        if (@available(macOS 10.15, *)) {
            metalLayer.EDRMetadata = _hdrEDRMetadata;
        }
    } else if (_enableHdr) {
        const BOOL nonEDRHLGPresentation = (_hdrTransferMode == MLHDRTransferModeHLG &&
                                            !_preparedHDRDisplayHasEDRHeadroom);
        metalLayer.wantsExtendedDynamicRangeContent = nonEDRHLGPresentation ? NO : YES;
        metalLayer.colorspace = _hdrTransferColorSpace;
        if (@available(macOS 10.15, *)) {
            metalLayer.EDRMetadata = nil;
        }
    } else {
        metalLayer.wantsExtendedDynamicRangeContent = NO;
        metalLayer.colorspace = MLSDRPresentationColorSpace();
        if (@available(macOS 10.15, *)) {
            metalLayer.EDRMetadata = nil;
        }
    }
}

- (CGSize)updatePreferredEnhancedDrawableSizeForView:(MTKView *)view
                                         sourceWidth:(NSUInteger)sourceWidth
                                        sourceHeight:(NSUInteger)sourceHeight
{
    CGSize currentSize = view.drawableSize;
    CGFloat maxWidth = MAX(currentSize.width, 1.0);
    CGFloat maxHeight = MAX(currentSize.height, 1.0);
    if (!_enableHdr || sourceWidth == 0 || sourceHeight == 0) {
        return CGSizeMake(maxWidth, maxHeight);
    }

    CGFloat scale = MIN(maxWidth / (CGFloat)sourceWidth, maxHeight / (CGFloat)sourceHeight);
    if (!isfinite(scale) || scale <= 0.0) {
        scale = 1.0;
    }
    scale = MIN(scale, 1.0);

    NSUInteger desiredWidth = MAX((NSUInteger)1, (NSUInteger)floor((CGFloat)sourceWidth * scale));
    NSUInteger desiredHeight = MAX((NSUInteger)1, (NSUInteger)floor((CGFloat)sourceHeight * scale));
    CGSize desiredSize = CGSizeMake((CGFloat)desiredWidth, (CGFloat)desiredHeight);

    if (fabs(currentSize.width - desiredSize.width) > 0.5 ||
        fabs(currentSize.height - desiredSize.height) > 0.5) {
        view.drawableSize = desiredSize;
        currentSize = view.drawableSize;
    }

    NSUInteger actualWidth = MAX((NSUInteger)1, (NSUInteger)llround(currentSize.width));
    NSUInteger actualHeight = MAX((NSUInteger)1, (NSUInteger)llround(currentSize.height));
    if (actualWidth != _lastLoggedDrawableWidth || actualHeight != _lastLoggedDrawableHeight) {
        Log(LOG_I, @"[video] Enhanced drawable size=%zux%zu source=%zux%zu view=%0.fx%0.f hdr=%d",
            actualWidth,
            actualHeight,
            sourceWidth,
            sourceHeight,
            maxWidth,
            maxHeight,
            _enableHdr ? 1 : 0);
        _lastLoggedDrawableWidth = actualWidth;
        _lastLoggedDrawableHeight = actualHeight;
    }

    return CGSizeMake((CGFloat)actualWidth, (CGFloat)actualHeight);
}

- (id<MTLTexture>)intermediateTextureForWidth:(NSUInteger)width
                                       height:(NSUInteger)height
                                  pixelFormat:(MTLPixelFormat)pixelFormat
{
    if (_intermediateTexture != nil &&
        _intermediateTexture.width == width &&
        _intermediateTexture.height == height &&
        _intermediateTexture.pixelFormat == pixelFormat) {
        return _intermediateTexture;
    }

    MTLTextureDescriptor *desc =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pixelFormat
                                                          width:width
                                                         height:height
                                                      mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
    desc.storageMode = MTLStorageModePrivate;
    _intermediateTexture = [_device newTextureWithDescriptor:desc];
    return _intermediateTexture;
}

- (NSString *)requestedEnhancementModeName:(MLRequestedVideoEnhancementMode)mode
{
    switch (mode) {
        case MLRequestedVideoEnhancementModeAuto:
            return @"Auto";
        case MLRequestedVideoEnhancementModeVTLowLatencySuperResolution:
            return @"VT Low-Latency Super Resolution";
        case MLRequestedVideoEnhancementModeVTQualitySuperResolution:
            return @"VT Quality Super Resolution";
        case MLRequestedVideoEnhancementModeMetalFXQuality:
            return @"MetalFX Spatial (Quality)";
        case MLRequestedVideoEnhancementModeMetalFXPerformance:
            return @"MetalFX Spatial (Performance)";
        case MLRequestedVideoEnhancementModeBasicScaling:
            return @"Basic Scaling";
        case MLRequestedVideoEnhancementModeOff:
        default:
            return @"Off";
    }
}

- (void)logActiveEnhancementEngine:(MLActiveVideoEnhancementEngine)engine
                            reason:(NSString *)reason
{
    [self publishVideoEnhancementRuntimeStatusSummary:MLVideoEnhancementEngineName(engine)
                                               detail:[self runtimeDetailKeyForEnhancementEngine:engine
                                                                                       reason:reason]];

    if (_lastLoggedEnhancementEngine == engine) {
        return;
    }

    _lastLoggedEnhancementEngine = engine;
    Log(LOG_I, @"[video] enhancement requested=%@ active=%@ reason=%@",
        [self requestedEnhancementModeName:_requestedEnhancementMode],
        MLVideoEnhancementEngineName(engine),
        reason ?: @"");
}

- (NSString *)requestedFrameInterpolationModeName:(MLRequestedVideoFrameInterpolationMode)mode
{
    switch (mode) {
        case MLRequestedVideoFrameInterpolationModeVTLowLatency:
            return @"VT Low-Latency Frame Interpolation";
        case MLRequestedVideoFrameInterpolationModeOff:
        default:
            return @"Off";
    }
}

- (void)logActiveFrameInterpolationEngine:(MLActiveVideoFrameInterpolationEngine)engine
                                   reason:(NSString *)reason
{
    [self publishVideoFrameInterpolationRuntimeStatusSummary:MLVideoFrameInterpolationEngineName(engine)
                                                      detail:[self runtimeDetailKeyForFrameInterpolationEngine:engine
                                                                                                       reason:reason]];

    if (_lastLoggedFrameInterpolationEngine == engine) {
        return;
    }

    _lastLoggedFrameInterpolationEngine = engine;
    Log(LOG_I, @"[video] frame interpolation requested=%@ active=%@ reason=%@",
        [self requestedFrameInterpolationModeName:_requestedFrameInterpolationMode],
        MLVideoFrameInterpolationEngineName(engine),
        reason ?: @"");
}

- (void)requestEnhancedDraw
{
    if (_activeRendererMode != MLActiveVideoRendererModeEnhanced || _metalView == nil) {
        return;
    }

    if (!_metalView.isPaused) {
        return;
    }

    @synchronized(self) {
        if (_metalDrawScheduled) {
            return;
        }
        _metalDrawScheduled = YES;
    }

    void (^drawBlock)(void) = ^{
        @synchronized(self) {
            self->_metalDrawScheduled = NO;
        }

        if (self->_activeRendererMode == MLActiveVideoRendererModeEnhanced && self->_metalView != nil) {
            [self->_metalView draw];
        }
    };

    if ([NSThread isMainThread]) {
        drawBlock();
        return;
    }

    CFRunLoopRef mainRunLoop = CFRunLoopGetMain();
    if (mainRunLoop != NULL) {
        CFRunLoopPerformBlock(mainRunLoop, kCFRunLoopCommonModes, drawBlock);
        CFRunLoopWakeUp(mainRunLoop);
    } else {
        dispatch_async(dispatch_get_main_queue(), drawBlock);
    }
}

- (void)publishVideoRuntimeStatusSummary:(NSString *)summaryKey
                                  detail:(NSString *)detailKey
{
    NSString *hostKey = _runtimeHostKey ?: @"__global__";
    [SettingsClass updateVideoRuntimeStatusFor:hostKey summaryKey:summaryKey detailKey:detailKey];
}

- (void)publishVideoEnhancementRuntimeStatusSummary:(NSString *)summaryKey
                                             detail:(NSString *)detailKey
{
    NSString *hostKey = _runtimeHostKey ?: @"__global__";
    [SettingsClass updateVideoEnhancementRuntimeStatusFor:hostKey summaryKey:summaryKey detailKey:detailKey];
}

- (void)publishVideoFrameInterpolationRuntimeStatusSummary:(NSString *)summaryKey
                                                    detail:(NSString *)detailKey
{
    NSString *hostKey = _runtimeHostKey ?: @"__global__";
    [SettingsClass updateVideoFrameInterpolationRuntimeStatusFor:hostKey summaryKey:summaryKey detailKey:detailKey];
}

- (NSString *)runtimeDetailKeyForEnhancementEngine:(MLActiveVideoEnhancementEngine)engine
                                            reason:(NSString *)reason
{
    NSString *normalizedReason = reason.lowercaseString ?: @"";
    if ([normalizedReason containsString:@"warmup in progress"]) {
        return @"Video Enhancement Runtime Detail Warmup";
    }
    if (engine == MLActiveVideoEnhancementEngineNone) {
        return @"Video Enhancement Runtime Detail Off";
    }
    if ([normalizedReason containsString:@"fell back"] ||
        [normalizedReason containsString:@"fallback"] ||
        [normalizedReason containsString:@"temporarily using"]) {
        return @"Video Enhancement Runtime Detail Fallback";
    }
    return @"Video Enhancement Runtime Detail Active";
}

- (NSString *)runtimeDetailKeyForFrameInterpolationEngine:(MLActiveVideoFrameInterpolationEngine)engine
                                                    reason:(NSString *)reason
{
    NSString *normalizedReason = reason.lowercaseString ?: @"";
    if ([normalizedReason containsString:@"warmup in progress"]) {
        return @"Video Frame Interpolation Runtime Detail Warmup";
    }
    if (engine == MLActiveVideoFrameInterpolationEngineNone) {
        return @"Video Frame Interpolation Runtime Detail Off";
    }
    if ([normalizedReason containsString:@"fell back"] ||
        [normalizedReason containsString:@"unavailable"]) {
        return @"Video Frame Interpolation Runtime Detail Fallback";
    }
    return @"Video Frame Interpolation Runtime Detail Active";
}

- (NSString *)runtimeDetailKeyForActiveMode:(MLActiveVideoRendererMode)mode
                              requestedMode:(MLRequestedVideoRendererMode)requestedMode
{
    switch (requestedMode) {
        case MLRequestedVideoRendererModeAuto:
            switch (mode) {
                case MLActiveVideoRendererModeEnhanced:
                    return @"Video Runtime Detail Auto Enhanced";
                case MLActiveVideoRendererModeNative:
                    return @"Video Runtime Detail Auto Native Fallback";
                case MLActiveVideoRendererModeCompatibility:
                    return @"Video Runtime Detail Auto Compatibility Fallback";
                default:
                    return @"Video Runtime Path Idle";
            }
        case MLRequestedVideoRendererModeEnhanced:
            switch (mode) {
                case MLActiveVideoRendererModeEnhanced:
                    return @"Video Runtime Detail Enhanced Forced";
                case MLActiveVideoRendererModeNative:
                    return @"Video Runtime Detail Enhanced Native Fallback";
                case MLActiveVideoRendererModeCompatibility:
                    return @"Video Runtime Detail Enhanced Compatibility Fallback";
                default:
                    return @"Video Runtime Path Idle";
            }
        case MLRequestedVideoRendererModeNative:
            switch (mode) {
                case MLActiveVideoRendererModeNative:
                    return @"Video Runtime Detail Native Forced";
                case MLActiveVideoRendererModeCompatibility:
                    return @"Video Runtime Detail Native Compatibility Fallback";
                default:
                    return @"Video Runtime Path Idle";
            }
        case MLRequestedVideoRendererModeCompatibility:
            return @"Video Runtime Detail Compatibility Forced";
    }
}

- (BOOL)activatePresentationPathForMode:(MLActiveVideoRendererMode)mode
{
    __block BOOL success = YES;
    void (^activateBlock)(void) = ^{
        switch (mode) {
            case MLActiveVideoRendererModeEnhanced:
                success = [self setupMetalRenderer];
                break;
            case MLActiveVideoRendererModeNative:
            case MLActiveVideoRendererModeCompatibility:
                if (self->_metalView) {
                    [self->_metalView removeFromSuperview];
                    self->_metalView.delegate = nil;
                    self->_metalView = nil;
                }
                [self reinitializeDisplayLayer];
                success = (self->displayLayer != nil);
                break;
            default:
                success = NO;
                break;
        }
    };

    if ([NSThread isMainThread]) {
        activateBlock();
    } else {
        dispatch_sync(dispatch_get_main_queue(), activateBlock);
    }

    return success;
}

- (void)resolveActiveRendererModeForStreamConfig:(StreamConfiguration *)streamConfig
{
    _runtimeHostKey = streamConfig.hostUUID.length > 0 ? streamConfig.hostUUID : @"__global__";
    _requestedRendererMode = (MLRequestedVideoRendererMode)MAX(0, MIN(streamConfig.videoRendererMode, MLRequestedVideoRendererModeCompatibility));

    const BOOL metalAvailable = (MLSharedMetalDevice() != nil);
    const BOOL enhancedSupported = metalAvailable && (!_enableHdr || MLEnhancedHDRPresentationIsSupported());
    MLActiveVideoRendererMode resolvedMode = MLActiveVideoRendererModeCompatibility;
    NSString *resolutionReason = @"compatibility requested";
    MLActiveVideoRendererMode candidateModes[3] = {
        MLActiveVideoRendererModeCompatibility,
        MLActiveVideoRendererModeCompatibility,
        MLActiveVideoRendererModeCompatibility,
    };
    NSUInteger candidateCount = 0;

    switch (_requestedRendererMode) {
        case MLRequestedVideoRendererModeEnhanced:
            candidateModes[candidateCount++] = MLActiveVideoRendererModeEnhanced;
            candidateModes[candidateCount++] = MLActiveVideoRendererModeCompatibility;
            break;
        case MLRequestedVideoRendererModeNative:
            candidateModes[candidateCount++] = MLActiveVideoRendererModeNative;
            candidateModes[candidateCount++] = MLActiveVideoRendererModeCompatibility;
            break;
        case MLRequestedVideoRendererModeCompatibility:
            candidateModes[candidateCount++] = MLActiveVideoRendererModeCompatibility;
            break;
        case MLRequestedVideoRendererModeAuto:
        default:
            candidateModes[candidateCount++] = MLActiveVideoRendererModeNative;
            candidateModes[candidateCount++] = MLActiveVideoRendererModeCompatibility;
            break;
    }

    for (NSUInteger index = 0; index < candidateCount; index++) {
        MLActiveVideoRendererMode candidate = candidateModes[index];
        if (candidate == MLActiveVideoRendererModeEnhanced && !enhancedSupported) {
            continue;
        }
        if ([self activatePresentationPathForMode:candidate]) {
            resolvedMode = candidate;
            break;
        }
    }

    switch (_requestedRendererMode) {
        case MLRequestedVideoRendererModeAuto:
            if (resolvedMode == MLActiveVideoRendererModeNative) {
                resolutionReason = @"Auto selected Native";
            } else {
                resolutionReason = @"Auto fell back to Compatibility";
            }
            break;
        case MLRequestedVideoRendererModeEnhanced:
            if (resolvedMode == MLActiveVideoRendererModeEnhanced) {
                resolutionReason = @"Metal renderer requested";
            } else {
                resolutionReason = @"Metal renderer unavailable; using Compatibility";
            }
            break;
        case MLRequestedVideoRendererModeNative:
            if (resolvedMode == MLActiveVideoRendererModeNative) {
                resolutionReason = @"Native renderer requested";
            } else {
                resolutionReason = @"Native renderer unavailable; using Compatibility";
            }
            break;
        case MLRequestedVideoRendererModeCompatibility:
        default:
            resolutionReason = @"compatibility requested";
            break;
    }

    _activeRendererMode = resolvedMode;
    Log(LOG_I, @"[video] renderer requested=%@ active=%@ reason=%@",
        [self requestedRendererModeName:_requestedRendererMode],
        [self activeRendererModeName:_activeRendererMode],
        resolutionReason);
    [self publishVideoRuntimeStatusSummary:MLVideoRuntimeSummaryKey(_activeRendererMode)
                                    detail:[self runtimeDetailKeyForActiveMode:_activeRendererMode requestedMode:_requestedRendererMode]];
}

- (void)fallbackToCompatibilityRendererWithReason:(NSString *)reason
{
    if (_activeRendererMode == MLActiveVideoRendererModeCompatibility) {
        return;
    }

    if (![self activatePresentationPathForMode:MLActiveVideoRendererModeCompatibility]) {
        return;
    }

    [self teardownDecompressionSession];
    [self clearCurrentFrame];
    [self teardownEnhancementProcessor];
    [self teardownFrameInterpolationProcessor];
    _activeRendererMode = MLActiveVideoRendererModeCompatibility;
    _nativeDisplayBackpressureWindowStartMs = 0;
    _nativeDisplayBackpressureBurstCount = 0;
    _nativeFallbackScheduled = NO;
    Log(LOG_W, @"[video] Falling back to Compatibility renderer%@", reason.length > 0 ? [NSString stringWithFormat:@": %@", reason] : @"");
    [self publishVideoRuntimeStatusSummary:MLVideoRuntimeSummaryKey(_activeRendererMode)
                                    detail:[self runtimeDetailKeyForActiveMode:_activeRendererMode requestedMode:_requestedRendererMode]];
}

- (void)fallbackToCompatibilityRenderer
{
    [self fallbackToCompatibilityRendererWithReason:nil];
}

- (void)updateLiveStreamFrameRate:(int)frameRate bitrateKbps:(int)bitrateKbps
{
    if (frameRate > 0) {
        self.frameRate = frameRate;
    }
    if (bitrateKbps > 0) {
        _streamBitrateKbps = bitrateKbps;
    }
}

- (void)setupWithVideoFormat:(int)videoFormat
                   frameRate:(int)frameRate
               upscalingMode:(int)upscalingMode
                streamConfig:(StreamConfiguration *)streamConfig
{
    [_decodeSubmitLock lock];
    _decoderStopped = NO;
    [_decodeSubmitLock unlock];
    self->videoFormat = videoFormat;
    self.frameRate = frameRate;
    _streamWidth = streamConfig ? streamConfig.width : 0;
    _streamHeight = streamConfig ? streamConfig.height : 0;
    _streamBitrateKbps = streamConfig ? streamConfig.bitRate : 0;
    _loggedNativeColorTags = NO;
    _loggedMetalColorTags = NO;
    _loggedDecodedBufferAttachments = NO;
    _lastLoggedMetalConversionPath = 0;
    _lastLoggedStaticMetadataHash = 0;
    _dolbyVisionBaseLayerFallback = NO;
    _dolbyVisionAwaitingRpu = NO;
    _dolbyVisionRpuObserved = NO;
    _dolbyVisionSwitchPending = NO;
    _dolbyVisionFramesBeforeRpu = 0;
    atomic_store(&_decompressionOutputError, noErr);
    _framePacingMode = streamConfig ? streamConfig.framePacingMode : 1;
    _smoothnessLatencyMode = streamConfig ? streamConfig.smoothnessLatencyMode : 1;
    _timingBufferLevel = streamConfig ? streamConfig.timingBufferLevel : 1;
    _timingEnableVsync = streamConfig ? streamConfig.enableVsync : NO;
    _timingPrioritizeResponsiveness = streamConfig ? streamConfig.timingPrioritizeResponsiveness : NO;
    _timingCompatibilityMode = streamConfig ? streamConfig.timingCompatibilityMode : NO;
    _timingSdrCompatibilityWorkaround = streamConfig ? streamConfig.timingSdrCompatibilityWorkaround : NO;
    _displaySyncMode = streamConfig ? (MLDisplaySyncMode)streamConfig.displaySyncMode : MLDisplaySyncModeAuto;
    _frameQueueTargetOverride = streamConfig ? streamConfig.frameQueueTarget : -1;
    _timingResponsivenessBias = streamConfig ? streamConfig.timingResponsivenessBias : (_timingPrioritizeResponsiveness ? 1 : 0);
    _allowDrawableTimeoutMode = streamConfig ? (MLAllowDrawableTimeoutMode)streamConfig.allowDrawableTimeoutMode : MLAllowDrawableTimeoutModeAuto;
    _requestedHdr = streamConfig ? streamConfig.enableHdr : NO;
    _enableHdr = _requestedHdr && atomic_load(&_hostHdrState) != 0;
    atomic_store(&_hostHdrModeChanged, false);
    _enable10BitSdr = streamConfig ? streamConfig.enable10BitSdr : NO;
    _hdrTransferFunctionPreference = streamConfig ? streamConfig.hdrTransferFunction : 0;
    _hdrMetadataSourceMode = streamConfig ? (MLHDRMetadataSourceMode)streamConfig.hdrMetadataSource : MLHDRMetadataSourceModeHybrid;
    _hdrClientDisplayProfileMode = streamConfig ? (MLHDRClientDisplayProfileMode)streamConfig.hdrClientDisplayProfile : MLHDRClientDisplayProfileModeAuto;
    _hdrHlgViewingEnvironment = streamConfig ? (MLHDRHLGViewingEnvironment)streamConfig.hdrHlgViewingEnvironment : MLHDRHLGViewingEnvironmentAuto;
    _hdrEdrStrategy = streamConfig ? (MLHDREDRStrategy)streamConfig.hdrEdrStrategy : MLHDREDRStrategyAuto;
    _hdrToneMappingPolicy = streamConfig ? (MLHDRToneMappingPolicy)streamConfig.hdrToneMappingPolicy : MLHDRToneMappingPolicyAuto;
    _hdr10PlusMetadataObserved = NO;
    _hdr10PlusMetadataOutputObserved = NO;
    _hdr10PlusFramesWithMetadata = 0;
    _hdr10PlusFramesDecoded = 0;
    _hdr10PlusLoggedFrames = 0;
    _hdr10PlusLastLogMs = 0;
    _hdr10PlusMissingLogged = NO;
    _dolbyMetadataObserved = NO;
    _dynamicDolbyVision = NO;
    _dynamicDolbyVisionProfile = 0;
    [self teardownDolbyVisionMetadataSession];
    if (_baseHEVCFormatDesc != NULL) {
        CFRelease(_baseHEVCFormatDesc);
        _baseHEVCFormatDesc = NULL;
    }
    _hdrBrightnessOverrideEnabled = streamConfig
        ? streamConfig.hdrClientDisplayProfile == MLHDRClientDisplayProfileModeManual
        : NO;
    _hdrRequestedOpticalOutputScale = streamConfig ? fmaxf((float)streamConfig.hdrOpticalOutputScale, 1.0f) : 100.0f;
    _hdrMinLuminance = streamConfig ? fmaxf((float)streamConfig.hdrManualMinBrightness, 0.0001f) : 0.001f;
    _hdrMaxLuminance = streamConfig ? fmaxf((float)streamConfig.hdrManualMaxBrightness, 100.0f) : 1000.0f;
    _hdrMaxAverageLuminance = streamConfig ? fmaxf((float)streamConfig.hdrManualMaxAverageBrightness, 1.0f) : 1000.0f;
    [self resolveHDRTransferState];
    _lastLoggedPendingTarget = NSIntegerMin;
    _metalDrawScheduled = NO;
    _lastLoggedDrawableWidth = 0;
    _lastLoggedDrawableHeight = 0;
    _requestedEnhancementMode = (MLRequestedVideoEnhancementMode)MAX(0, MIN(upscalingMode, MLRequestedVideoEnhancementModeAuto));
    _activeEnhancementEngine = MLActiveVideoEnhancementEngineNone;
    _lastLoggedEnhancementEngine = MLActiveVideoEnhancementEngineNone;
    _requestedFrameInterpolationMode = streamConfig
        ? (MLRequestedVideoFrameInterpolationMode)MAX(0, MIN(streamConfig.frameInterpolationMode, MLRequestedVideoFrameInterpolationModeVTLowLatency))
        : MLRequestedVideoFrameInterpolationModeOff;
    _activeFrameInterpolationEngine = MLActiveVideoFrameInterpolationEngineNone;
    _lastLoggedFrameInterpolationEngine = MLActiveVideoFrameInterpolationEngineNone;
    _lastDisplayRefreshRate = 0.0;
    [self teardownFrameInterpolationProcessor];

    // MetalFX is macOS 13+. If user selected it on a newer OS but runs on an older
    self->_upscalingMode = upscalingMode;
    memset(&_activeWndVideoStats, 0, sizeof(_activeWndVideoStats));
    _lastFrameNumber = 0;
    _videoStats = (VideoStats){0};
    [self resetFrameRateMeters];

    _lastFrameReceiveTimeMs = 0;
    _lastFramePresentationTimeMs = 0;
    _jitterMsEstimate = 0;
    _renderIntervalSampleCount = 0;
    _renderIntervalSampleIndex = 0;
    _renderClientStallTotal = 0;
    _lastRenderedSampleTimeMs = 0;
    _lastRenderedEnqueueTimeMs = 0;
    _cachedPacingMetrics = (MLRenderPacingMetrics){0};
    _cachedPacingMetricsAtMs = 0;
    _lastDequeuedFrameMs = 0;
    _lastIdleLogMs = 0;
    _remainingDequeuedFrameLogCount = 8;
    memset(_renderIntervalSamples, 0, sizeof(_renderIntervalSamples));
    memset(_arrivalIntervalSamples, 0, sizeof(_arrivalIntervalSamples));
    _requestedRendererMode = MLRequestedVideoRendererModeAuto;
    _activeRendererMode = MLActiveVideoRendererModeUnknown;
    _lastLoggedDecodedPixelFormat = 0;
    _lastLoggedDecodedPlaneCount = 0;
    _lastNativeDisplayBackpressureLogMs = 0;
    _nativeDisplayBackpressureCount = 0;
    _nativeDisplayBackpressureWindowStartMs = 0;
    _nativeDisplayBackpressureBurstCount = 0;
    _nativeFallbackScheduled = NO;
    _rendererStartTimeMs = 0;
    _enhancedStartupPacingUntilMs = 0;
    @synchronized (self) {
        _enhancedStartupPresentedFrameCount = 0;
        _metalStartupGeneration++;
        _firstMetalCompletionMs = 0;
    }
    _didLogEnhancedStartupPacing = NO;
    _metalInflightLimit = 0;
    _lastDrawableUnavailableLogMs = 0;
    _drawableUnavailableCount = 0;
    _lastInflightBackpressureLogMs = 0;
    _inflightBackpressureCount = 0;

    [self clearCurrentFrame];
    [self teardownEnhancementProcessor];

    [self resolveActiveRendererModeForStreamConfig:streamConfig];
}

- (int)desiredPendingFramesForDisplayRefreshRate:(double)displayRefreshRate
{
    if (_frameQueueTargetOverride >= 0) {
        return MLClampInt((int)_frameQueueTargetOverride, 0, 3);
    }

    int target = 1;
    switch (_timingBufferLevel) {
        case 0:
            target = 0;
            break;
        case 2:
            target = 2;
            break;
        default:
            target = 1;
            break;
    }

    if (_framePacingMode == 0) {
        target = MIN(target, 1);
        if (_smoothnessLatencyMode == 0) {
            target = 0;
        }
    }

    if (_timingResponsivenessBias >= 2) {
        target -= 2;
    } else if (_timingResponsivenessBias >= 1 || _timingPrioritizeResponsiveness) {
        target -= 1;
    }

    if (_timingEnableVsync) {
        target = MAX(target, 1);
    }

    if (_timingCompatibilityMode) {
        target = MAX(target, 1);
    }

    if (_timingSdrCompatibilityWorkaround && !(videoFormat & VIDEO_FORMAT_MASK_10BIT)) {
        target += 1;
    }

    if (_activeRendererMode == MLActiveVideoRendererModeEnhanced &&
        !_timingEnableVsync &&
        !_timingCompatibilityMode) {
        target -= 1;
    }

    if (displayRefreshRate > 0 && displayRefreshRate < (double)self.frameRate * 0.90) {
        if (_timingCompatibilityMode || _timingEnableVsync) {
            target = MAX(target, 1);
        } else {
            target -= 1;
        }
    }

    if (_activeRendererMode == MLActiveVideoRendererModeEnhanced &&
        !_timingEnableVsync &&
        !_timingCompatibilityMode &&
        _enhancedStartupPresentedFrameCount < kMLEnhancedStartupPacingPresentThreshold &&
        _enhancedStartupPacingUntilMs != 0 &&
        LiGetMillis() < _enhancedStartupPacingUntilMs) {
        if (!_didLogEnhancedStartupPacing) {
            _didLogEnhancedStartupPacing = YES;
            Log(LOG_I, @"[video] Enhanced startup pacing enabled: pending=0 window=%dms",
                (int)kMLEnhancedStartupPacingWindowMs);
        }
        target = 0;
    }

    return MLClampInt(target, 0, 3);
}

- (NSUInteger)desiredEnhancedDrawableDepth
{
    if (_timingEnableVsync || _timingCompatibilityMode || _timingBufferLevel >= 2 || _smoothnessLatencyMode >= 2) {
        return 3;
    }

    return 2;
}

- (NSUInteger)desiredEnhancedInflightLimit
{
    NSUInteger drawableDepth = [self desiredEnhancedDrawableDepth];
    if (_timingEnableVsync || _timingCompatibilityMode || _timingBufferLevel >= 2 || _smoothnessLatencyMode >= 2) {
        return drawableDepth;
    }

    if (_enableHdr) {
        return MIN(drawableDepth, (NSUInteger)2);
    }

    return 1;
}

- (BOOL)setupMetalRenderer {
    // Tear down AVSBDL
    [layerContainer removeFromSuperview];
    layerContainer = nil;
    displayLayer = nil;

    if (_device == nil) {
        _device = MLSharedMetalDevice();
    }
    if (!_device) {
        Log(LOG_E, @"Failed to create Metal device");
        return NO;
    }

    if (![self prepareHDRPresentationResources]) {
        return NO;
    }

    if (_metalView == nil) {
        _metalView = [[MTKView alloc] initWithFrame:_view.bounds device:_device];
        [_view addSubview:_metalView];
    } else if (_metalView.superview != _view) {
        [_view addSubview:_metalView];
    }

    _metalView.frame = _view.bounds;
    _metalView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _metalView.device = _device;
    _metalView.delegate = self;
    _metalView.paused = YES;
    _metalView.enableSetNeedsDisplay = NO;
    _metalView.framebufferOnly = NO;
    if ([_metalView respondsToSelector:@selector(setPreferredFramesPerSecond:)]) {
        _metalView.preferredFramesPerSecond = MAX(self.frameRate, 60);
    }

    MTLPixelFormat desiredPixelFormat = MTLPixelFormatBGRA8Unorm;
    if (_enableHdr && _hdrOutputUsesEDR) {
        desiredPixelFormat = MTLPixelFormatRGBA16Float;
    } else if ((_enableHdr && !_hdrToneMapToSDR) || _enable10BitSdr) {
        desiredPixelFormat = MTLPixelFormatBGR10A2Unorm;
    }
    BOOL outputFormatChanged = (_metalView.colorPixelFormat != desiredPixelFormat);
    NSUInteger desiredDrawableDepth = [self desiredEnhancedDrawableDepth];
    NSUInteger desiredInflightLimit = [self desiredEnhancedInflightLimit];
    _metalView.colorPixelFormat = desiredPixelFormat;
    _metalView.colorspace = (_enableHdr && _hdrToneMapToSDR)
        ? _hdrSDROutputColorSpace
        : ((_enableHdr && _hdrOutputUsesEDR)
            ? _hdrLinearColorSpace
            : (_enableHdr ? _hdrTransferColorSpace : MLSDRPresentationColorSpace()));

    CAMetalLayer *metalLayer = (CAMetalLayer *)_metalView.layer;
    if ([metalLayer isKindOfClass:[CAMetalLayer class]]) {
        metalLayer.device = _device;
        metalLayer.presentsWithTransaction = NO;
        if (@available(macOS 10.13, *)) {
            metalLayer.allowsNextDrawableTimeout = MLBoolForDrawableTimeoutMode(_allowDrawableTimeoutMode,
                                                                               _enableHdr,
                                                                               MLActiveVideoRendererModeEnhanced);
            metalLayer.displaySyncEnabled = MLBoolForDisplaySyncMode(_displaySyncMode, _timingEnableVsync);
        }
        if (@available(macOS 10.15, *)) {
            metalLayer.maximumDrawableCount = desiredDrawableDepth;
        }
        [self applyHDRPresentationStateToMetalLayer:metalLayer];
    }

    if (_commandQueue == nil) {
        _commandQueue = [_device newCommandQueue];
    }
    if (!_commandQueue) {
        Log(LOG_E, @"Failed to create Metal command queue");
        [_metalView removeFromSuperview];
        _metalView = nil;
        return NO;
    }

    if (_textureCache == NULL) {
        CVReturn err = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, _device, nil, &_textureCache);
        if (err != kCVReturnSuccess) {
            Log(LOG_E, @"Failed to create texture cache: %d", err);
            [_metalView removeFromSuperview];
            _metalView = nil;
            _commandQueue = nil;
            return NO;
        }
    }

    if (_metalInflightSemaphore == nil || _metalInflightLimit != desiredInflightLimit) {
        _metalInflightSemaphore = dispatch_semaphore_create((long)desiredInflightLimit);
        _metalInflightLimit = desiredInflightLimit;
        Log(LOG_I, @"[video] Enhanced drawable depth=%lu inflight=%lu vsync=%d compatibility=%d buffer=%ld smoothness=%ld",
            (unsigned long)desiredDrawableDepth,
            (unsigned long)desiredInflightLimit,
            _timingEnableVsync ? 1 : 0,
            _timingCompatibilityMode ? 1 : 0,
            (long)_timingBufferLevel,
            (long)_smoothnessLatencyMode);
    }

    if (outputFormatChanged) {
        _blitRenderPipelineState = nil;
        _intermediateTexture = nil;
    }

    if (!_computePipelineState || !_blitRenderPipelineState || _blitRenderPipelinePixelFormat != desiredPixelFormat) {
        NSError *sharedPipelineError = nil;
        if (![self loadSharedMetalPipelineForPixelFormat:desiredPixelFormat error:&sharedPipelineError]) {
            if (sharedPipelineError != nil) {
                Log(LOG_W, @"[video] Shared Metal pipeline cache unavailable; compiling locally: %@", sharedPipelineError);
            }
            [self setupMetalPipeline];
        }
    }

    Log(LOG_I, @"Metal renderer initialized with upscaling mode: %d hdr=%d transfer=%@ outputFormat=%lu",
        _upscalingMode,
        _enableHdr ? 1 : 0,
        MLHDRTransferModeName(_hdrTransferMode),
        (unsigned long)desiredPixelFormat);

    if (_rendererStartTimeMs == 0) {
        [self prewarmEnhancedDrawableIfNeeded];
    }

    return YES;
}

- (void)prewarmEnhancedDrawableIfNeeded
{
    if (_metalView == nil || _commandQueue == nil) {
        return;
    }

    CAMetalLayer *metalLayer = (CAMetalLayer *)_metalView.layer;
    if (![metalLayer isKindOfClass:[CAMetalLayer class]]) {
        return;
    }

    if (_metalView.window == nil || NSIsEmptyRect(_metalView.bounds)) {
        return;
    }

    [self applyHDRPresentationStateToMetalLayer:metalLayer];
    [_metalView layoutSubtreeIfNeeded];

    id<CAMetalDrawable> drawable = [_metalView currentDrawable];
    if (drawable == nil) {
        Log(LOG_D, @"[startup] Enhanced drawable prewarm skipped because no drawable is available yet");
        return;
    }

    id<MTLCommandBuffer> commandBuffer = [_commandQueue commandBuffer];
    if (commandBuffer == nil) {
        return;
    }

    MTLRenderPassDescriptor *passDescriptor = [MTLRenderPassDescriptor renderPassDescriptor];
    passDescriptor.colorAttachments[0].texture = drawable.texture;
    passDescriptor.colorAttachments[0].loadAction = MTLLoadActionClear;
    passDescriptor.colorAttachments[0].storeAction = MTLStoreActionStore;
    passDescriptor.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);

    id<MTLRenderCommandEncoder> renderEncoder = [commandBuffer renderCommandEncoderWithDescriptor:passDescriptor];
    [renderEncoder endEncoding];
    [commandBuffer presentDrawable:drawable];
    [commandBuffer commit];

    Log(LOG_D, @"[startup] Enhanced drawable prewarm committed");
}

- (void)refreshEnhancedHDRPresentationIfNeeded
{
    if (_activeRendererMode != MLActiveVideoRendererModeEnhanced || !_enableHdr) {
        return;
    }

    NSScreen *screen = _view.window.screen ?: NSScreen.mainScreen;
    CGDirectDisplayID displayId = screen != nil ? getDisplayID(screen) : 0;
    BOOL screenSupportsEDRPresentation = [self currentDisplaySupportsEDRPresentation];
    BOOL metadataChanged = atomic_exchange(&_enhancedHDRMetadataChanged, false);
    if (_preparedHDRDisplayStateValid &&
        screenSupportsEDRPresentation == _preparedHDRDisplayHasEDRHeadroom &&
        displayId == _preparedHDRDisplayID) {
        if (metadataChanged) {
            [self prepareHDRPresentationResources];
            [self applyHDRPresentationStateToMetalLayer:(CAMetalLayer *)_metalView.layer];
        }
        return;
    }

    Log(LOG_I, @"[video] Enhanced HDR display state changed; rebuilding presentation state oldDisplay=%u newDisplay=%u oldSupportsEDR=%d newSupportsEDR=%d",
        (unsigned int)_preparedHDRDisplayID,
        (unsigned int)displayId,
        _preparedHDRDisplayHasEDRHeadroom ? 1 : 0,
        screenSupportsEDRPresentation ? 1 : 0);
    [self setupMetalRenderer];
}

- (BOOL)loadSharedMetalPipelineForPixelFormat:(MTLPixelFormat)pixelFormat
                                        error:(NSError **)errorOut
{
    id<MTLDevice> sharedDevice = nil;
    id<MTLComputePipelineState> sharedComputePipeline = nil;
    id<MTLRenderPipelineState> sharedBlitPipeline = nil;
    if (!MLGetSharedMetalPipelines(pixelFormat,
                                   &sharedDevice,
                                   &sharedComputePipeline,
                                   &sharedBlitPipeline,
                                   errorOut)) {
        return NO;
    }

    _device = sharedDevice;
    _computePipelineState = sharedComputePipeline;
    _blitRenderPipelineState = sharedBlitPipeline;
    _blitRenderPipelinePixelFormat = pixelFormat;
    return YES;
}

- (void)setupMetalPipeline {
    NSError *error = nil;
    id<MTLLibrary> library = [_device newLibraryWithSource:kMetalShaderSource options:nil error:&error];
    if (!library) {
        Log(LOG_E, @"Failed to create metal library: %@", error);
        return;
    }

    id<MTLFunction> fn = [library newFunctionWithName:@"ycbcrToRgb"];
    _computePipelineState = [_device newComputePipelineStateWithFunction:fn error:&error];
    if (!_computePipelineState) {
        Log(LOG_E, @"Failed to create pipeline state: %@", error);
    }

    id<MTLFunction> vertexFunction = [library newFunctionWithName:@"fullscreenVertex"];
    id<MTLFunction> fragmentFunction = [library newFunctionWithName:@"textureBlitFragment"];
    MTLRenderPipelineDescriptor *renderDescriptor = [[MTLRenderPipelineDescriptor alloc] init];
    renderDescriptor.vertexFunction = vertexFunction;
    renderDescriptor.fragmentFunction = fragmentFunction;
    renderDescriptor.colorAttachments[0].pixelFormat = _metalView.colorPixelFormat;
    _blitRenderPipelineState = [_device newRenderPipelineStateWithDescriptor:renderDescriptor error:&error];
    if (!_blitRenderPipelineState) {
        Log(LOG_E, @"Failed to create blit render pipeline state: %@", error);
    } else {
        _blitRenderPipelinePixelFormat = _metalView.colorPixelFormat;
    }
}

void decompressionOutputCallback(void *decompressionOutputRefCon, void *sourceFrameRefCon, OSStatus status, VTDecodeInfoFlags infoFlags, CVImageBufferRef imageBuffer, CMTime presentationTimeStamp, CMTime presentationDuration) {
    VideoDecoderRenderer *self = (__bridge VideoDecoderRenderer *)decompressionOutputRefCon;
    MLDecodeFrameContext *frameContext = (MLDecodeFrameContext *)sourceFrameRefCon;
    if (status == noErr && imageBuffer) {
        @synchronized (self) { self->_activeWndVideoStats.decodedFrames++; }
        [self noteDecodedFrameFps];
        [self handleDecompressionOutput:imageBuffer
                   presentationTimeStamp:presentationTimeStamp
                                duration:presentationDuration
                            frameContext:frameContext];
    } else if (status != noErr) {
        atomic_store(&self->_decompressionOutputError, status);
    }
    if (frameContext != NULL) {
        free(frameContext);
    }
}

- (void)enqueueDecodedImageBuffer:(CVImageBufferRef)imageBuffer
            presentationTimeStamp:(CMTime)presentationTimeStamp
                         duration:(CMTime)duration
                     frameContext:(const MLDecodeFrameContext *)frameContext
{
    (void)presentationTimeStamp;
    (void)duration;

    if (displayLayer == nil) {
        return;
    }

    if (_activeRendererMode == MLActiveVideoRendererModeNative &&
        [self sampleBufferRenderingStatus] == AVQueuedSampleBufferRenderingStatusFailed) {
        Log(LOG_W, @"[video] Native display layer entered failed state; flushing and resuming");
        [self flushSampleBufferRendererRemovingImage:YES];
    }

    if (_activeRendererMode == MLActiveVideoRendererModeNative && ![self sampleBufferRendererReadyForMoreMediaData]) {
        _nativeDisplayBackpressureCount += 1;
        uint64_t nowMs = LiGetMillis();
        if (_nativeDisplayBackpressureWindowStartMs == 0 || nowMs - _nativeDisplayBackpressureWindowStartMs > 1000) {
            _nativeDisplayBackpressureWindowStartMs = nowMs;
            _nativeDisplayBackpressureBurstCount = 0;
            _nativeFallbackScheduled = NO;
        }
        _nativeDisplayBackpressureBurstCount += 1;
        if (_lastNativeDisplayBackpressureLogMs == 0 || nowMs - _lastNativeDisplayBackpressureLogMs >= 1000) {
            _lastNativeDisplayBackpressureLogMs = nowMs;
            Log(LOG_W, @"[video] Native display layer backpressure detected; dropping decoded frame count=%lu",
                (unsigned long)_nativeDisplayBackpressureCount);
            _nativeDisplayBackpressureCount = 0;
        }

        if (_nativeDisplayBackpressureBurstCount >= 8 && !_nativeFallbackScheduled) {
            _nativeFallbackScheduled = YES;
            Log(LOG_W, @"[video] Native display layer appears stalled under backpressure; flushing queued samples to recover");
            [self flushSampleBufferRendererRemovingImage:NO];
        }
        return;
    }

    _nativeDisplayBackpressureCount = 0;
    _nativeDisplayBackpressureWindowStartMs = 0;
    _nativeDisplayBackpressureBurstCount = 0;
    _nativeFallbackScheduled = NO;

    [self applyNativePresentationAttachmentsToImageBuffer:imageBuffer];

    if (_nativeImageFormatDesc == NULL ||
        !CMVideoFormatDescriptionMatchesImageBuffer(_nativeImageFormatDesc, imageBuffer)) {
        if (_nativeImageFormatDesc != NULL) {
            CFRelease(_nativeImageFormatDesc);
            _nativeImageFormatDesc = NULL;
        }

        OSStatus formatStatus = CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault,
                                                                             imageBuffer,
                                                                             &_nativeImageFormatDesc);
        if (formatStatus != noErr || _nativeImageFormatDesc == NULL) {
            Log(LOG_E, @"CMVideoFormatDescriptionCreateForImageBuffer failed: %d", (int)formatStatus);
            return;
        }
    }

    CMSampleTimingInfo timing = {
        .duration = kCMTimeInvalid,
        .presentationTimeStamp = CMClockGetTime(CMClockGetHostTimeClock()),
        .decodeTimeStamp = kCMTimeInvalid,
    };

    CMSampleBufferRef sampleBuffer = NULL;
    OSStatus status = CMSampleBufferCreateReadyWithImageBuffer(
        kCFAllocatorDefault,
        imageBuffer,
        _nativeImageFormatDesc,
        &timing,
        &sampleBuffer);
    if (status != noErr || sampleBuffer == NULL) {
        Log(LOG_E, @"CMSampleBufferCreateReadyWithImageBuffer failed: %d", (int)status);
        return;
    }

    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, YES);
    if (attachments != NULL && CFArrayGetCount(attachments) > 0) {
        CFMutableDictionaryRef dict = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
        if (dict != NULL) {
            CFDictionarySetValue(dict, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
        }
    }

    [self enqueueSampleBufferForDisplay:sampleBuffer];
    if ([self displayLayerReadyForDisplay] && [self sampleBufferRenderingStatus] != AVQueuedSampleBufferRenderingStatusFailed) {
        [self recordRenderedFrameSampleAtTimeMs:LiGetMillis()
                                 enqueueTimeMs:frameContext != NULL ? frameContext->enqueueTimeMs : 0];
    }

    CFRelease(sampleBuffer);
}

- (void)noteHDR10PlusMetadataForImageBuffer:(CVImageBufferRef)imageBuffer
{
    if (!_enableHdr || _configuredDynamicHdr != DYNAMIC_HDR_FORMAT_HDR10_PLUS) {
        return;
    }

    _hdr10PlusFramesDecoded++;
    CFStringRef key = MLHDR10PlusImageBufferKey();
    CFTypeRef metadata = key != NULL ? CVBufferGetAttachment(imageBuffer, key, NULL) : NULL;
    size_t payloadBytes = 0;
    if (metadata != NULL) {
        if (_hdr10PlusFramesWithMetadata == 0) {
            // Settings reports HDR10+ as available only after a stream proved
            // the per-frame metadata reaches the decoder output.
            [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"MLHDR10PlusMetadataObserved"];
        }
        _hdr10PlusFramesWithMetadata++;
        if (CFGetTypeID(metadata) == CFDataGetTypeID()) {
            payloadBytes = (size_t)CFDataGetLength((CFDataRef)metadata);
        }
    }

    uint64_t nowMs = LiGetMillis();
    if (_hdr10PlusFramesWithMetadata > _hdr10PlusLoggedFrames && nowMs - _hdr10PlusLastLogMs >= 5000) {
        Log(LOG_I, @"[hdr] HDR10+ dynamic metadata observed frames=%llu/%llu payload=%zuB",
            (unsigned long long)_hdr10PlusFramesWithMetadata,
            (unsigned long long)_hdr10PlusFramesDecoded,
            payloadBytes);
        _hdr10PlusLoggedFrames = _hdr10PlusFramesWithMetadata;
        _hdr10PlusLastLogMs = nowMs;
    } else if (!_hdr10PlusMissingLogged && _hdr10PlusFramesWithMetadata == 0 && _hdr10PlusFramesDecoded >= 600) {
        _hdr10PlusMissingLogged = YES;
        Log(LOG_I, @"[hdr] HDR10+ negotiated but no per-frame metadata reached the decoder output after %llu frames (key=%@, host may not be sending T.35 SEI)",
            (unsigned long long)_hdr10PlusFramesDecoded,
            key != NULL ? @"resolved" : @"unavailable");
    }
}

- (void)handleDecompressionOutput:(CVImageBufferRef)imageBuffer
             presentationTimeStamp:(CMTime)presentationTimeStamp
                          duration:(CMTime)duration
                      frameContext:(const MLDecodeFrameContext *)frameContext
{
    OSType pixelFormat = CVPixelBufferGetPixelFormatType(imageBuffer);
    size_t planeCount = CVPixelBufferGetPlaneCount(imageBuffer);
    if (_lastLoggedDecodedPixelFormat != pixelFormat || _lastLoggedDecodedPlaneCount != planeCount) {
        _lastLoggedDecodedPixelFormat = pixelFormat;
        _lastLoggedDecodedPlaneCount = planeCount;
        Log(LOG_I, @"[video] Decoded image buffer format=0x%X planes=%zu renderer=%@ hdr=%d",
            (unsigned int)pixelFormat,
            planeCount,
            [self activeRendererModeName:_activeRendererMode],
            _enableHdr ? 1 : 0);
    }

    os_unfair_lock_lock(&_frameStoreLock);
    if (_lastDecodedImageBuffer != imageBuffer) {
        CVPixelBufferRelease(_lastDecodedImageBuffer);
        _lastDecodedImageBuffer = CVPixelBufferRetain(imageBuffer);
    }
    os_unfair_lock_unlock(&_frameStoreLock);

    size_t decodedWidth = CVPixelBufferGetWidth(imageBuffer);
    size_t decodedHeight = CVPixelBufferGetHeight(imageBuffer);
    if (decodedWidth != _lastDecodedWidth || decodedHeight != _lastDecodedHeight) {
        _lastDecodedWidth = decodedWidth;
        _lastDecodedHeight = decodedHeight;
        void (^sizeHandler)(CGSize) = self.decodedSizeChangedHandler;
        if (sizeHandler != nil) {
            CGSize size = CGSizeMake(decodedWidth, decodedHeight);
            dispatch_async(dispatch_get_main_queue(), ^{
                sizeHandler(size);
            });
        }
    }

    if (_dolbyVisionGeneratedMetadata && _dolbyVisionMetadataSession != NULL) {
        if (@available(macOS 15.0, *)) {
            OSStatus metadataStatus = VTHDRPerFrameMetadataGenerationSessionAttachMetadata(
                (VTHDRPerFrameMetadataGenerationSessionRef)_dolbyVisionMetadataSession,
                (CVPixelBufferRef)imageBuffer,
                false);
            if (metadataStatus != noErr) {
                Log(LOG_W, @"[video] Dolby Vision per-frame metadata attachment failed: %d; presenting base HEVC", (int)metadataStatus);
            } else if (!_dolbyMetadataObserved) {
                _dolbyMetadataObserved = YES;
                Log(LOG_I, @"[video] Dolby Vision per-frame metadata attached by Apple to decoded IOSurface");
            }
        }
    }

    // Before anything below rewrites attachments, record what VideoToolbox gave us.
    if (!_loggedDecodedBufferAttachments) {
        _loggedDecodedBufferAttachments = YES;
        MLLogDecodedBufferAttachments(imageBuffer);
    }

    MLLogDynamicHDRImageAttachments(imageBuffer,
                                    &_hdr10PlusMetadataOutputObserved,
                                    &_dolbyMetadataObserved);
    if (_hdr10PlusMetadataOutputObserved && !_hdr10PlusEvidencePersisted) {
        // The decoder delivered HDR10+ per-frame metadata on this Mac, whatever
        // dynamic format was negotiated. That is the evidence the capability
        // list waits for.
        _hdr10PlusEvidencePersisted = YES;
        [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"MLHDR10PlusMetadataObserved"];
    }
    [self noteHDR10PlusMetadataForImageBuffer:imageBuffer];
    if (_activeRendererMode != MLActiveVideoRendererModeEnhanced) {
        // The Metal presenter applies host HDR mode changes on its draw
        // thread; the native presenter has no draw loop, so do it here.
        [self applyPendingHostHDRModeIfNeeded];
    }

    if (_activeRendererMode == MLActiveVideoRendererModeNative || _dolbyVisionGeneratedMetadata) {
        [self enqueueDecodedImageBuffer:imageBuffer
                   presentationTimeStamp:presentationTimeStamp
                                duration:duration
                            frameContext:frameContext];
        return;
    }

    CVImageBufferRef previousInterpolationSourceFrame = NULL;
    if (_enableHdr && _hdrTransferMode == MLHDRTransferModePQ) {
        [self applyNativePresentationAttachmentsToImageBuffer:imageBuffer];
    }
    uint64_t sourceSequence = 0;
    @synchronized(self) {
        if (_currentFrame) {
            CVBufferRelease(_currentFrame);
        }
        if (_pendingInterpolatedFrame) {
            CVBufferRelease(_pendingInterpolatedFrame);
            _pendingInterpolatedFrame = NULL;
        }
        _pendingInterpolatedPresented = NO;
        _pendingInterpolatedForSourceSequence = 0;
        _pendingInterpolatedEnqueueTimeMs = 0;
        _pendingInterpolatedFrameNumber = 0;
        _deferredCurrentSourceSequence = 0;
        if (_previousInterpolationSourceFrame) {
            previousInterpolationSourceFrame = CVBufferRetain(_previousInterpolationSourceFrame);
        }
        _currentFrame = CVBufferRetain(imageBuffer);
        _currentFramePresentationTimeStamp = presentationTimeStamp;
        _currentFrameEnqueueTimeMs = frameContext != NULL ? frameContext->enqueueTimeMs : 0;
        _currentFrameNumber = frameContext != NULL ? frameContext->frameNumber : 0;
        _currentFrameSequence += 1;
        sourceSequence = _currentFrameSequence;
    }

    if (_requestedFrameInterpolationMode != MLRequestedVideoFrameInterpolationModeOff &&
        previousInterpolationSourceFrame != NULL) {
        [self stageInterpolatedFrameFromPreviousSource:previousInterpolationSourceFrame
                                              toSource:imageBuffer
                                         frameSequence:sourceSequence
                                         enqueueTimeMs:(frameContext != NULL ? frameContext->enqueueTimeMs : 0)
                                          frameNumber:(frameContext != NULL ? frameContext->frameNumber : 0)
                                    displayRefreshRate:_lastDisplayRefreshRate];
        CVBufferRelease(previousInterpolationSourceFrame);
    } else if (previousInterpolationSourceFrame != NULL) {
        CVBufferRelease(previousInterpolationSourceFrame);
    } else if (_requestedFrameInterpolationMode != MLRequestedVideoFrameInterpolationModeOff) {
        _activeFrameInterpolationEngine = MLActiveVideoFrameInterpolationEngineNone;
        [self logActiveFrameInterpolationEngine:_activeFrameInterpolationEngine
                                         reason:@"waiting for a previously presented source frame"];
    }

    [self requestEnhancedDraw];
}

- (BOOL)useDolbyVisionBaseLayerWithReason:(NSString *)reason {
    if (_baseHEVCFormatDesc == NULL) return NO;
    if (formatDesc != NULL) CFRelease(formatDesc);
    formatDesc = (CMVideoFormatDescriptionRef)CFRetain(_baseHEVCFormatDesc);
    _dynamicDolbyVision = NO;
    _dynamicDolbyVisionProfile = 0;
    _dolbyVisionBaseLayerFallback = YES;
    [self teardownDolbyVisionMetadataSession];
    Log(LOG_W, @"[video] Dolby Vision output unavailable (%@); using compatible HEVC HDR base layer", reason);
    return YES;
}

- (BOOL)updateDecompressionSessionForFormatChange {
    // Error recovery deliberately still calls createDecompressionSession.
    if (_decompressionSession != NULL && formatDesc != NULL &&
        VTDecompressionSessionCanAcceptFormatDescription(_decompressionSession, formatDesc)) return YES;
    return [self createDecompressionSession];
}

- (BOOL)createDecompressionSession {
    [self teardownDecompressionSession];
    _loggedDecodedBufferAttachments = NO;

    VTDecompressionOutputCallbackRecord callbackRecord;
    callbackRecord.decompressionOutputCallback = decompressionOutputCallback;
    callbackRecord.decompressionOutputRefCon = (__bridge void *)self;

    NSMutableDictionary *destinationImageBufferAttributes = [@{
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    } mutableCopy];

    if (_activeRendererMode == MLActiveVideoRendererModeEnhanced) {
        // Ask for the range the bitstream signals so VT does not rescale it;
        // the Metal shader derives offsets from the delivered pixel format.
        CFTypeRef fullRangeExtension = formatDesc != NULL
            ? CMFormatDescriptionGetExtension(formatDesc, kCMFormatDescriptionExtension_FullRangeVideo)
            : NULL;
        const BOOL signalsFullRange = fullRangeExtension != NULL &&
            CFGetTypeID(fullRangeExtension) == CFBooleanGetTypeID() &&
            CFBooleanGetValue((CFBooleanRef)fullRangeExtension);
        OSType requestedFormat;
        if ((videoFormat & VIDEO_FORMAT_MASK_YUV444) && (videoFormat & VIDEO_FORMAT_MASK_10BIT)) {
            requestedFormat = signalsFullRange ? kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
                                               : kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange;
        } else if (videoFormat & VIDEO_FORMAT_MASK_YUV444) {
            requestedFormat = signalsFullRange ? kCVPixelFormatType_444YpCbCr8BiPlanarFullRange
                                               : kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange;
        } else if (videoFormat & VIDEO_FORMAT_MASK_10BIT) {
            requestedFormat = signalsFullRange ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
                                               : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
        } else {
            requestedFormat = signalsFullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                                               : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
        }
        destinationImageBufferAttributes[(id)kCVPixelBufferPixelFormatTypeKey] = @(requestedFormat);
    }

    OSStatus status = VTDecompressionSessionCreate(kCFAllocatorDefault,
                                                   formatDesc,
                                                   NULL,
                                                   (__bridge CFDictionaryRef)destinationImageBufferAttributes,
                                                   &callbackRecord,
                                                   &_decompressionSession);
    if (status != noErr) {
        if (_dynamicDolbyVision && [self useDolbyVisionBaseLayerWithReason:[NSString stringWithFormat:@"decoder creation %d", (int)status]]) {
            return [self createDecompressionSession];
        }
        Log(LOG_E, @"VTDecompressionSessionCreate failed: %d", (int)status);
        return NO;
    }

    status = VTSessionSetProperty(_decompressionSession,
                                  kVTDecompressionPropertyKey_RealTime,
                                  kCFBooleanTrue);
    if (status != noErr) {
        Log(LOG_W, @"Failed to enable VT realtime decode: %d", (int)status);
    }

    if (@available(macOS 11.0, *)) {
        status = VTSessionSetProperty(_decompressionSession,
                                      kVTDecompressionPropertyKey_PropagatePerFrameHDRDisplayMetadata,
                                      kCFBooleanTrue);
        if (status != noErr) {
            Log(LOG_W, @"Failed to enable per-frame HDR metadata propagation: %d", (int)status);
        }
    }

    CFTypeRef hardwareDecodeValue = NULL;
    status = VTSessionCopyProperty(_decompressionSession,
                                   kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                                   NULL,
                                   &hardwareDecodeValue);
    if (status == noErr && hardwareDecodeValue != NULL && CFGetTypeID(hardwareDecodeValue) == CFBooleanGetTypeID()) {
        Log(LOG_I, @"[video] VT decode session ready: hardware=%d hdr=%d renderer=%@",
            CFBooleanGetValue(hardwareDecodeValue) ? 1 : 0,
            _enableHdr ? 1 : 0,
            [self activeRendererModeName:_activeRendererMode]);
        CFRelease(hardwareDecodeValue);
    } else {
        Log(LOG_I, @"[video] VT decode session ready: hardware=unknown hdr=%d renderer=%@ status=%d",
            _enableHdr ? 1 : 0,
            [self activeRendererModeName:_activeRendererMode],
            (int)status);
    }

    return YES;
}

- (float)requestedScaleFactorForSourceWidth:(NSUInteger)sourceWidth
                                 sourceHeight:(NSUInteger)sourceHeight
                                  targetWidth:(NSUInteger)targetWidth
                                 targetHeight:(NSUInteger)targetHeight
{
    if (sourceWidth == 0 || sourceHeight == 0 || targetWidth == 0 || targetHeight == 0) {
        return 1.0f;
    }

    float scaleX = (float)targetWidth / (float)sourceWidth;
    float scaleY = (float)targetHeight / (float)sourceHeight;
    if (fabsf(scaleX - scaleY) > 0.02f) {
        return 0.0f;
    }

    return scaleX;
}

- (BOOL)floatScaleFactor:(float)scaleFactor isSupportedByValues:(NSArray<NSNumber *> *)values
{
    for (NSNumber *value in values) {
        if (fabsf(value.floatValue - scaleFactor) < 0.02f) {
            return YES;
        }
    }
    return NO;
}

- (MLActiveVideoEnhancementEngine)resolveEnhancementEngineForSourceWidth:(NSUInteger)sourceWidth
                                                             sourceHeight:(NSUInteger)sourceHeight
                                                              targetWidth:(NSUInteger)targetWidth
                                                             targetHeight:(NSUInteger)targetHeight
                                                              scaleFactor:(float *)scaleFactorOut
                                                                   reason:(NSString **)reasonOut
{
    float requestedScaleFactor = [self requestedScaleFactorForSourceWidth:sourceWidth
                                                              sourceHeight:sourceHeight
                                                               targetWidth:targetWidth
                                                              targetHeight:targetHeight];
    if (scaleFactorOut != NULL) {
        *scaleFactorOut = requestedScaleFactor;
    }

    if (_requestedEnhancementMode == MLRequestedVideoEnhancementModeOff) {
        if (reasonOut != NULL) {
            *reasonOut = @"enhancement disabled";
        }
        return MLActiveVideoEnhancementEngineNone;
    }

    if (_enableHdr) {
        if (reasonOut != NULL) {
            *reasonOut = requestedScaleFactor > 1.0f
                ? @"HDR stream uses direct Metal scaling to preserve HDR output"
                : @"HDR stream bypasses post-processing to preserve HDR output";
        }
        return requestedScaleFactor > 1.0f ? MLActiveVideoEnhancementEngineBasicScaling
                                           : MLActiveVideoEnhancementEngineNone;
    }

    if (requestedScaleFactor <= 1.0f && _requestedEnhancementMode != MLRequestedVideoEnhancementModeBasicScaling) {
        if (reasonOut != NULL) {
            *reasonOut = @"target size does not require upscale";
        }
        return MLActiveVideoEnhancementEngineNone;
    }

    BOOL vtLowLatencySupported = NO;
    BOOL vtQualitySupported = NO;
    if (@available(macOS 26.0, *)) {
        vtLowLatencySupported = VTLowLatencySuperResolutionScalerConfiguration.isSupported &&
            [self floatScaleFactor:requestedScaleFactor
                 isSupportedByValues:[VTLowLatencySuperResolutionScalerConfiguration supportedScaleFactorsForFrameWidth:(NSInteger)sourceWidth
                                                                                                             frameHeight:(NSInteger)sourceHeight]];
        vtQualitySupported = VTSuperResolutionScalerConfiguration.isSupported &&
            [self floatScaleFactor:requestedScaleFactor
                 isSupportedByValues:VTSuperResolutionScalerConfiguration.supportedScaleFactors];
    }

    BOOL metalFXSupported = MLMetalFXIsSupported();

    switch (_requestedEnhancementMode) {
        case MLRequestedVideoEnhancementModeAuto:
            if (vtLowLatencySupported) {
                if (reasonOut != NULL) {
                    *reasonOut = @"Auto selected VT low-latency super resolution";
                }
                return MLActiveVideoEnhancementEngineVTLowLatencySuperResolution;
            }
            if (metalFXSupported) {
                if (reasonOut != NULL) {
                    *reasonOut = @"Auto selected MetalFX";
                }
                return MLActiveVideoEnhancementEngineMetalFXQuality;
            }
            if (reasonOut != NULL) {
                *reasonOut = @"Auto fell back to basic scaling";
            }
            return MLActiveVideoEnhancementEngineBasicScaling;
        case MLRequestedVideoEnhancementModeVTLowLatencySuperResolution:
            if (vtLowLatencySupported) {
                if (reasonOut != NULL) {
                    *reasonOut = @"VT low-latency super resolution requested";
                }
                return MLActiveVideoEnhancementEngineVTLowLatencySuperResolution;
            }
            if (metalFXSupported) {
                if (reasonOut != NULL) {
                    *reasonOut = @"VT low-latency super resolution unavailable; fell back to MetalFX";
                }
                return MLActiveVideoEnhancementEngineMetalFXQuality;
            }
            if (reasonOut != NULL) {
                *reasonOut = @"VT low-latency super resolution unavailable; fell back to basic scaling";
            }
            return MLActiveVideoEnhancementEngineBasicScaling;
        case MLRequestedVideoEnhancementModeVTQualitySuperResolution:
            if (vtQualitySupported) {
                if (reasonOut != NULL) {
                    *reasonOut = @"VT quality super resolution requested";
                }
                return MLActiveVideoEnhancementEngineVTQualitySuperResolution;
            }
            if (vtLowLatencySupported) {
                if (reasonOut != NULL) {
                    *reasonOut = @"VT quality super resolution unavailable; fell back to VT low-latency super resolution";
                }
                return MLActiveVideoEnhancementEngineVTLowLatencySuperResolution;
            }
            if (metalFXSupported) {
                if (reasonOut != NULL) {
                    *reasonOut = @"VT quality super resolution unavailable; fell back to MetalFX";
                }
                return MLActiveVideoEnhancementEngineMetalFXQuality;
            }
            if (reasonOut != NULL) {
                *reasonOut = @"VT quality super resolution unavailable; fell back to basic scaling";
            }
            return MLActiveVideoEnhancementEngineBasicScaling;
        case MLRequestedVideoEnhancementModeMetalFXQuality:
            if (metalFXSupported) {
                if (reasonOut != NULL) {
                    *reasonOut = @"MetalFX quality requested";
                }
                return MLActiveVideoEnhancementEngineMetalFXQuality;
            }
            if (reasonOut != NULL) {
                *reasonOut = @"MetalFX quality unavailable; fell back to basic scaling";
            }
            return MLActiveVideoEnhancementEngineBasicScaling;
        case MLRequestedVideoEnhancementModeMetalFXPerformance:
            if (metalFXSupported) {
                if (reasonOut != NULL) {
                    *reasonOut = @"MetalFX performance requested";
                }
                return MLActiveVideoEnhancementEngineMetalFXPerformance;
            }
            if (reasonOut != NULL) {
                *reasonOut = @"MetalFX performance unavailable; fell back to basic scaling";
            }
            return MLActiveVideoEnhancementEngineBasicScaling;
        case MLRequestedVideoEnhancementModeBasicScaling:
            if (reasonOut != NULL) {
                *reasonOut = @"basic scaling requested";
            }
            return MLActiveVideoEnhancementEngineBasicScaling;
        case MLRequestedVideoEnhancementModeOff:
        default:
            if (reasonOut != NULL) {
                *reasonOut = @"enhancement disabled";
            }
            return MLActiveVideoEnhancementEngineNone;
    }
}

- (NSDictionary *)resolvedFrameProcessorAttributesWithPreferredPixelFormat:(OSType)preferredPixelFormat
                                                             baseAttributes:(NSDictionary *)baseAttributes
{
    NSDictionary *preferredAttributes = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(preferredPixelFormat),
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };

    CFDictionaryRef resolved = NULL;
    CVReturn status = CVPixelBufferCreateResolvedAttributesDictionary(kCFAllocatorDefault,
                                                                      (__bridge CFArrayRef)@[preferredAttributes, baseAttributes ?: @{}],
                                                                      &resolved);
    if (status != kCVReturnSuccess || resolved == NULL) {
        return preferredAttributes;
    }

    return CFBridgingRelease(resolved);
}

- (BOOL)shouldUseFrameInterpolationForDisplayRefreshRate:(double)displayRefreshRate
                                                  reason:(NSString **)reasonOut
{
    if (_requestedFrameInterpolationMode == MLRequestedVideoFrameInterpolationModeOff) {
        if (reasonOut != NULL) {
            *reasonOut = @"frame interpolation disabled";
        }
        return NO;
    }

    if (_activeRendererMode != MLActiveVideoRendererModeEnhanced) {
        if (reasonOut != NULL) {
            *reasonOut = @"frame interpolation is only available in Metal Renderer";
        }
        return NO;
    }

    if (_enableHdr) {
        if (reasonOut != NULL) {
            *reasonOut = @"HDR stream keeps native Metal present path; frame interpolation stays disabled";
        }
        return NO;
    }

    if (displayRefreshRate <= 0.0) {
        if (reasonOut != NULL) {
            *reasonOut = @"display refresh rate unavailable";
        }
        return NO;
    }

    double minimumRefreshRate = MAX((double)self.frameRate * 1.5, (double)self.frameRate + 12.0);
    if (displayRefreshRate < minimumRefreshRate) {
        if (reasonOut != NULL) {
            *reasonOut = [NSString stringWithFormat:@"display %.2fHz does not have cadence headroom over stream %d FPS",
                          displayRefreshRate,
                          self.frameRate];
        }
        return NO;
    }

    return YES;
}

- (BOOL)frameInterpolationConfiguration:(VTLowLatencyFrameInterpolationConfiguration *)configuration
                 supportsSourcePixelFormat:(OSType)pixelFormat API_AVAILABLE(macos(26.0))
{
    for (NSNumber *value in configuration.frameSupportedPixelFormats) {
        if ((OSType)value.unsignedIntValue == pixelFormat) {
            return YES;
        }
    }
    return NO;
}

- (BOOL)prepareFrameInterpolationProcessorForSourceFrame:(CVImageBufferRef)sourceFrame
{
    if (sourceFrame == NULL) {
        return NO;
    }

    if (@available(macOS 26.0, *)) {
        const NSInteger sourceWidth = (NSInteger)CVPixelBufferGetWidth(sourceFrame);
        const NSInteger sourceHeight = (NSInteger)CVPixelBufferGetHeight(sourceFrame);
        const OSType sourcePixelFormat = CVPixelBufferGetPixelFormatType(sourceFrame);

        if (_frameInterpolationProcessor != nil &&
            _frameInterpolationInputWidth == sourceWidth &&
            _frameInterpolationInputHeight == sourceHeight &&
            _frameInterpolationSourcePixelFormat == sourcePixelFormat) {
            return YES;
        }

        if (_frameInterpolationProcessor != nil &&
            _frameInterpolationInputWidth == sourceWidth &&
            _frameInterpolationInputHeight == sourceHeight &&
            _frameInterpolationSourcePixelFormat == 0 &&
            [self ensureFrameInterpolationOutputPoolForConfiguration:(VTLowLatencyFrameInterpolationConfiguration *)_frameInterpolationConfiguration
                                                   sourcePixelFormat:sourcePixelFormat]) {
            return YES;
        }

        [self requestFrameInterpolationWarmupForStreamWidth:sourceWidth
                                               streamHeight:sourceHeight];
        return NO;
    }

    return NO;
}

- (BOOL)ensureFrameInterpolationOutputPoolForConfiguration:(VTLowLatencyFrameInterpolationConfiguration *)configuration
                                         sourcePixelFormat:(OSType)sourcePixelFormat API_AVAILABLE(macos(26.0))
{
    if (configuration == nil || _frameInterpolationProcessor == nil) {
        return NO;
    }

    if (![self frameInterpolationConfiguration:configuration
                        supportsSourcePixelFormat:sourcePixelFormat]) {
        Log(LOG_W, @"[video] VT frame interpolation doesn't support source pixel format 0x%X",
            (unsigned int)sourcePixelFormat);
        return NO;
    }

    if (_frameInterpolationOutputPool != NULL &&
        _frameInterpolationSourcePixelFormat == sourcePixelFormat) {
        return YES;
    }

    if (_frameInterpolationOutputPool != NULL) {
        CFRelease(_frameInterpolationOutputPool);
        _frameInterpolationOutputPool = NULL;
    }

    NSDictionary *outputAttributes =
        [self resolvedFrameProcessorAttributesWithPreferredPixelFormat:kCVPixelFormatType_32BGRA
                                                        baseAttributes:configuration.destinationPixelBufferAttributes];
    CVPixelBufferPoolRef pool = NULL;
    CVReturn poolStatus = CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                                  NULL,
                                                  (__bridge CFDictionaryRef)outputAttributes,
                                                  &pool);
    if (poolStatus != kCVReturnSuccess || pool == NULL) {
        Log(LOG_W, @"[video] Failed to create VT frame interpolation output pool: %d", (int)poolStatus);
        return NO;
    }

    _frameInterpolationOutputPool = pool;
    _frameInterpolationSourcePixelFormat = sourcePixelFormat;
    return YES;
}

- (void)requestFrameInterpolationWarmupForStreamWidth:(NSInteger)streamWidth
                                         streamHeight:(NSInteger)streamHeight
{
    if (_requestedFrameInterpolationMode != MLRequestedVideoFrameInterpolationModeVTLowLatency ||
        _activeRendererMode != MLActiveVideoRendererModeEnhanced ||
        _enableHdr ||
        streamWidth <= 0 ||
        streamHeight <= 0) {
        return;
    }

    if (@available(macOS 26.0, *)) {
        if (_frameInterpolationProcessor != nil &&
            _frameInterpolationInputWidth == streamWidth &&
            _frameInterpolationInputHeight == streamHeight) {
            return;
        }

        if (_frameInterpolationWarmupInFlight &&
            _frameInterpolationWarmupWidth == streamWidth &&
            _frameInterpolationWarmupHeight == streamHeight) {
            return;
        }

        _frameInterpolationWarmupInFlight = YES;
        _frameInterpolationWarmupWidth = streamWidth;
        _frameInterpolationWarmupHeight = streamHeight;
        NSUInteger warmupGeneration = ++_frameInterpolationWarmupGeneration;

        dispatch_async(_vtWarmupQueue, ^{
            VTLowLatencyFrameInterpolationConfiguration *configuration =
                [[VTLowLatencyFrameInterpolationConfiguration alloc] initWithFrameWidth:streamWidth
                                                                            frameHeight:streamHeight
                                                                numberOfInterpolatedFrames:1];
            if (configuration == nil) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (warmupGeneration != self->_frameInterpolationWarmupGeneration) {
                        return;
                    }
                    self->_frameInterpolationWarmupInFlight = NO;
                });
                return;
            }

            VTFrameProcessor *processor = [[VTFrameProcessor alloc] init];
            NSError *error = nil;
            BOOL started = [processor startSessionWithConfiguration:configuration error:&error];

            dispatch_async(dispatch_get_main_queue(), ^{
                if (warmupGeneration != self->_frameInterpolationWarmupGeneration) {
                    if (started) {
                        [processor endSession];
                    }
                    return;
                }

                self->_frameInterpolationWarmupInFlight = NO;
                if (!started) {
                    Log(LOG_W, @"[video] Failed to prewarm VT frame interpolation session: %@", error);
                    return;
                }

                if (self->_frameInterpolationProcessor != nil &&
                    self->_frameInterpolationInputWidth == streamWidth &&
                    self->_frameInterpolationInputHeight == streamHeight) {
                    [processor endSession];
                    return;
                }

                NSUInteger preservedWarmupGeneration = self->_frameInterpolationWarmupGeneration;
                [self teardownFrameInterpolationProcessor];
                self->_frameInterpolationWarmupGeneration = preservedWarmupGeneration;
                self->_frameInterpolationWarmupInFlight = NO;
                self->_frameInterpolationWarmupWidth = streamWidth;
                self->_frameInterpolationWarmupHeight = streamHeight;
                self->_frameInterpolationProcessor = processor;
                self->_frameInterpolationConfiguration = configuration;
                self->_frameInterpolationInputWidth = streamWidth;
                self->_frameInterpolationInputHeight = streamHeight;
                self->_frameInterpolationSourcePixelFormat = 0;
                Log(LOG_I, @"[video] VT frame interpolation prewarmed for %ldx%ld",
                    (long)streamWidth,
                    (long)streamHeight);
            });
        });
    }
}

- (void)resolveHDRLuminanceFromHostMetadata:(const SS_HDR_METADATA *)hostHdrMetadata
                             hasHostMetadata:(BOOL)hasHostHdrMetadata
                                minLuminance:(float *)minOut
                                maxLuminance:(float *)maxOut
                      maxAverageLuminance:(float *)maxAverageOut
{
    float resolvedMinLuminance = fmaxf(_hdrMinLuminance, 0.0001f);
    float resolvedMaxLuminance = fmaxf(_hdrMaxLuminance, 100.0f);
    float resolvedMaxAverageLuminance = fmaxf(_hdrMaxAverageLuminance, 1.0f);
    const BOOL manualMetadataConfigured =
        _hdrClientDisplayProfileMode == MLHDRClientDisplayProfileModeManual;

    if (hasHostHdrMetadata &&
        hostHdrMetadata != NULL &&
        _hdrMetadataSourceMode != MLHDRMetadataSourceModeClientOverride) {
        if (hostHdrMetadata->minDisplayLuminance != 0) {
            resolvedMinLuminance = fmaxf((float)hostHdrMetadata->minDisplayLuminance / 10000.0f, 0.0001f);
        }
        if (hostHdrMetadata->maxDisplayLuminance != 0) {
            resolvedMaxLuminance = fmaxf((float)hostHdrMetadata->maxDisplayLuminance, 100.0f);
        }
        if (hostHdrMetadata->maxFrameAverageLightLevel != 0) {
            resolvedMaxAverageLuminance = fmaxf((float)hostHdrMetadata->maxFrameAverageLightLevel, 1.0f);
        } else if (hostHdrMetadata->maxFullFrameLuminance != 0) {
            resolvedMaxAverageLuminance = fmaxf((float)hostHdrMetadata->maxFullFrameLuminance, 1.0f);
        }
    }

    if (_hdrMetadataSourceMode == MLHDRMetadataSourceModeClientOverride ||
        (_hdrMetadataSourceMode == MLHDRMetadataSourceModeHybrid && manualMetadataConfigured) ||
        (!hasHostHdrMetadata && manualMetadataConfigured)) {
        resolvedMinLuminance = fmaxf(_hdrMinLuminance, 0.0001f);
        resolvedMaxLuminance = fmaxf(_hdrMaxLuminance, 100.0f);
        resolvedMaxAverageLuminance = fmaxf(_hdrMaxAverageLuminance, 1.0f);
    }

    if (minOut != NULL) {
        *minOut = resolvedMinLuminance;
    }
    if (maxOut != NULL) {
        *maxOut = resolvedMaxLuminance;
    }
    if (maxAverageOut != NULL) {
        *maxAverageOut = resolvedMaxAverageLuminance;
    }
}

- (void)copyResolvedHDRStaticMetadataWithHostMetadata:(const SS_HDR_METADATA *)hostHdrMetadata
                                      hasHostMetadata:(BOOL)hasHostHdrMetadata
                                       displayInfoOut:(CFDataRef *)displayInfoOut
                                       contentInfoOut:(CFDataRef *)contentInfoOut
                                         minLuminance:(float *)minOut
                                         maxLuminance:(float *)maxOut
                               maxAverageLuminance:(float *)maxAverageOut
{
    float resolvedMinLuminance = 0.0001f;
    float resolvedMaxLuminance = 1000.0f;
    float resolvedMaxAverageLuminance = 1000.0f;
    [self resolveHDRLuminanceFromHostMetadata:hostHdrMetadata
                               hasHostMetadata:hasHostHdrMetadata
                                  minLuminance:&resolvedMinLuminance
                                  maxLuminance:&resolvedMaxLuminance
                        maxAverageLuminance:&resolvedMaxAverageLuminance];

    if (minOut != NULL) {
        *minOut = resolvedMinLuminance;
    }
    if (maxOut != NULL) {
        *maxOut = resolvedMaxLuminance;
    }
    if (maxAverageOut != NULL) {
        *maxAverageOut = resolvedMaxAverageLuminance;
    }

    const BOOL manualMetadataConfigured =
        _hdrClientDisplayProfileMode == MLHDRClientDisplayProfileModeManual;
    const BOOL shouldUseHostStaticMetadata =
        hasHostHdrMetadata &&
        hostHdrMetadata != NULL &&
        _hdrMetadataSourceMode != MLHDRMetadataSourceModeClientOverride &&
        !(_hdrMetadataSourceMode == MLHDRMetadataSourceModeHybrid && manualMetadataConfigured);

    if (displayInfoOut != NULL) {
        *displayInfoOut = shouldUseHostStaticMetadata
            ? MLCreateMasteringDisplayColorVolumeData(hostHdrMetadata)
            : MLCreateMasteringDisplayColorVolumeDataFromLuminance(resolvedMinLuminance, resolvedMaxLuminance);
    }
    if (contentInfoOut != NULL) {
        *contentInfoOut = shouldUseHostStaticMetadata
            ? MLCreateContentLightLevelInfoData(hostHdrMetadata)
            : MLCreateContentLightLevelInfoDataFromLuminance(resolvedMaxLuminance, resolvedMaxAverageLuminance);
    }

    NSString *sourceName = @"client-defaults";
    if (shouldUseHostStaticMetadata) {
        sourceName = @"host";
    } else if (_hdrMetadataSourceMode == MLHDRMetadataSourceModeClientOverride) {
        sourceName = @"client-override";
    } else if (manualMetadataConfigured) {
        sourceName = _hdrMetadataSourceMode == MLHDRMetadataSourceModeHybrid ? @"hybrid-manual" : @"manual";
    }
    double attachedMax = shouldUseHostStaticMetadata
        ? (double)hostHdrMetadata->maxDisplayLuminance : (double)fmaxf(resolvedMaxLuminance, 100.0f);
    double attachedMin = shouldUseHostStaticMetadata
        ? (double)hostHdrMetadata->minDisplayLuminance / 10000.0 : (double)fmaxf(resolvedMinLuminance, 0.0001f);
    double attachedMaxCll = shouldUseHostStaticMetadata
        ? (double)hostHdrMetadata->maxContentLightLevel : (double)fmaxf(resolvedMaxLuminance, 1.0f);
    double attachedMaxFall = shouldUseHostStaticMetadata
        ? (double)hostHdrMetadata->maxFrameAverageLightLevel : (double)fmaxf(resolvedMaxAverageLuminance, 1.0f);
    [self logStaticHDRMetadataSummary:[NSString stringWithFormat:
        @"source=%@ metadataSourceMode=%ld profileMode=%ld hostMetadata=%d mdcv=%d clli=%d max=%.2f min=%.5f MaxCLL=%.0f MaxFALL=%.0f",
        sourceName,
        (long)_hdrMetadataSourceMode,
        (long)_hdrClientDisplayProfileMode,
        hasHostHdrMetadata ? 1 : 0,
        (displayInfoOut != NULL && *displayInfoOut != NULL) ? 1 : 0,
        (contentInfoOut != NULL && *contentInfoOut != NULL) ? 1 : 0,
        attachedMax, attachedMin, attachedMaxCll, attachedMaxFall]];
}

- (void)logStaticHDRMetadataSummary:(NSString *)summary
{
    // Compared by hash so the decode and render threads never race on an object ivar.
    if (summary == nil || summary.hash == _lastLoggedStaticMetadataHash) {
        return;
    }
    _lastLoggedStaticMetadataHash = summary.hash;
    Log(LOG_I, @"[hdr] Static HDR metadata: %@", summary);
}

- (CVImageBufferRef)copyInterpolatedFrameFromPreviousSource:(CVImageBufferRef)previousSourceFrame
                                                   toSource:(CVImageBufferRef)sourceFrame
{
    if (previousSourceFrame == NULL || sourceFrame == NULL) {
        return NULL;
    }

    if (![self prepareFrameInterpolationProcessorForSourceFrame:sourceFrame]) {
        return NULL;
    }

    if (_frameInterpolationOutputPool == NULL || _frameInterpolationProcessor == nil) {
        return NULL;
    }

    CVPixelBufferRef destinationBuffer = NULL;
    CVReturn createStatus = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault,
                                                               _frameInterpolationOutputPool,
                                                               &destinationBuffer);
    if (createStatus != kCVReturnSuccess || destinationBuffer == NULL) {
        Log(LOG_W, @"[video] Failed to allocate VT frame interpolation output buffer: %d", (int)createStatus);
        return NULL;
    }

    if (@available(macOS 26.0, *)) {
        CMTime presentationTimestamp = CMTIME_IS_VALID(_currentFramePresentationTimeStamp)
            ? _currentFramePresentationTimeStamp
            : kCMTimeZero;
        VTFrameProcessorFrame *sourceProcessorFrame =
            [[VTFrameProcessorFrame alloc] initWithBuffer:sourceFrame
                                    presentationTimeStamp:presentationTimestamp];
        VTFrameProcessorFrame *previousProcessorFrame =
            [[VTFrameProcessorFrame alloc] initWithBuffer:previousSourceFrame
                                    presentationTimeStamp:kCMTimeZero];
        VTFrameProcessorFrame *destinationProcessorFrame =
            [[VTFrameProcessorFrame alloc] initWithBuffer:destinationBuffer
                                    presentationTimeStamp:presentationTimestamp];
        if (sourceProcessorFrame == nil || previousProcessorFrame == nil || destinationProcessorFrame == nil) {
            CVBufferRelease(destinationBuffer);
            return NULL;
        }

        NSError *error = nil;
        VTLowLatencyFrameInterpolationParameters *parameters =
            [[VTLowLatencyFrameInterpolationParameters alloc] initWithSourceFrame:sourceProcessorFrame
                                                                    previousFrame:previousProcessorFrame
                                                               interpolationPhase:@[@0.5f]
                                                                destinationFrames:@[destinationProcessorFrame]];
        BOOL processed = parameters != nil &&
            [(VTFrameProcessor *)_frameInterpolationProcessor processWithParameters:parameters error:&error];
        if (!processed) {
            Log(LOG_W, @"[video] VT frame interpolation failed: %@", error);
            CVBufferRelease(destinationBuffer);
            return NULL;
        }

        return destinationBuffer;
    }

    CVBufferRelease(destinationBuffer);
    return NULL;
}

- (BOOL)stageInterpolatedFrameFromPreviousSource:(CVImageBufferRef)previousSourceFrame
                                        toSource:(CVImageBufferRef)sourceFrame
                                   frameSequence:(uint64_t)sourceSequence
                                   enqueueTimeMs:(uint64_t)enqueueTimeMs
                                     frameNumber:(uint32_t)frameNumber
                              displayRefreshRate:(double)displayRefreshRate
{
    NSString *reason = nil;
    if (![self shouldUseFrameInterpolationForDisplayRefreshRate:displayRefreshRate reason:&reason]) {
        _activeFrameInterpolationEngine = MLActiveVideoFrameInterpolationEngineNone;
        [self logActiveFrameInterpolationEngine:_activeFrameInterpolationEngine reason:reason];
        return NO;
    }

    CVImageBufferRef interpolatedFrame =
        [self copyInterpolatedFrameFromPreviousSource:previousSourceFrame toSource:sourceFrame];
    if (interpolatedFrame == NULL) {
        NSString *runtimeReason = _frameInterpolationWarmupInFlight
            ? @"VT frame interpolation warmup in progress"
            : @"VT frame interpolation unavailable at runtime";
        if (!_frameInterpolationWarmupInFlight && _frameInterpolationProcessor != nil) {
            [self teardownFrameInterpolationProcessor];
        }
        _activeFrameInterpolationEngine = MLActiveVideoFrameInterpolationEngineNone;
        [self logActiveFrameInterpolationEngine:_activeFrameInterpolationEngine
                                         reason:runtimeReason];
        return NO;
    }

    @synchronized(self) {
        if (_pendingInterpolatedFrame) {
            CVBufferRelease(_pendingInterpolatedFrame);
        }
        _pendingInterpolatedFrame = interpolatedFrame;
        _pendingInterpolatedEnqueueTimeMs = enqueueTimeMs;
        _pendingInterpolatedFrameNumber = frameNumber;
        _pendingInterpolatedForSourceSequence = sourceSequence;
        _pendingInterpolatedPresented = NO;
        _deferredCurrentSourceSequence = sourceSequence;
    }

    _activeFrameInterpolationEngine = MLActiveVideoFrameInterpolationEngineVTLowLatency;
    [self logActiveFrameInterpolationEngine:_activeFrameInterpolationEngine
                                     reason:[NSString stringWithFormat:@"display %.2fHz provides cadence headroom over %d FPS stream",
                                             displayRefreshRate,
                                             self.frameRate]];
    return YES;
}

- (void)cachePresentedInterpolationSourceFrame:(CVImageBufferRef)sourceFrame
{
    if (sourceFrame == NULL) {
        return;
    }

    @synchronized(self) {
        if (_previousInterpolationSourceFrame) {
            CVBufferRelease(_previousInterpolationSourceFrame);
        }
        _previousInterpolationSourceFrame = CVBufferRetain(sourceFrame);
    }
}

- (BOOL)prepareFrameProcessorForEngine:(MLActiveVideoEnhancementEngine)engine
                           sourceWidth:(NSUInteger)sourceWidth
                          sourceHeight:(NSUInteger)sourceHeight
                           scaleFactor:(float)scaleFactor
                         warmupPending:(BOOL *)warmupPending
{
    if (warmupPending != NULL) {
        *warmupPending = NO;
    }

    if (engine != MLActiveVideoEnhancementEngineVTLowLatencySuperResolution &&
        engine != MLActiveVideoEnhancementEngineVTQualitySuperResolution) {
        [self teardownEnhancementProcessor];
        return NO;
    }

    if (@available(macOS 26.0, *)) {
        if (_frameProcessor != nil &&
            _frameProcessorEngine == engine &&
            _frameProcessorInputWidth == (NSInteger)sourceWidth &&
            _frameProcessorInputHeight == (NSInteger)sourceHeight &&
            fabsf(_frameProcessorScaleFactor - scaleFactor) < 0.02f) {
            return YES;
        }

        if (_enhancementWarmupInFlight &&
            _enhancementWarmupEngine == engine &&
            _enhancementWarmupWidth == (NSInteger)sourceWidth &&
            _enhancementWarmupHeight == (NSInteger)sourceHeight &&
            fabsf(_enhancementWarmupScaleFactor - scaleFactor) < 0.02f) {
            if (warmupPending != NULL) {
                *warmupPending = YES;
            }
            return NO;
        }

        [self requestEnhancementWarmupForEngine:engine
                                    sourceWidth:sourceWidth
                                   sourceHeight:sourceHeight
                                    scaleFactor:scaleFactor];
        if (_enhancementWarmupInFlight &&
            _enhancementWarmupEngine == engine &&
            _enhancementWarmupWidth == (NSInteger)sourceWidth &&
            _enhancementWarmupHeight == (NSInteger)sourceHeight &&
            fabsf(_enhancementWarmupScaleFactor - scaleFactor) < 0.02f) {
            if (warmupPending != NULL) {
                *warmupPending = YES;
            }
        }
        return NO;
    }

    return NO;
}

- (void)requestEnhancementWarmupForEngine:(MLActiveVideoEnhancementEngine)engine
                              sourceWidth:(NSInteger)sourceWidth
                             sourceHeight:(NSInteger)sourceHeight
                              scaleFactor:(float)scaleFactor
{
    if ((engine != MLActiveVideoEnhancementEngineVTLowLatencySuperResolution &&
         engine != MLActiveVideoEnhancementEngineVTQualitySuperResolution) ||
        sourceWidth <= 0 ||
        sourceHeight <= 0 ||
        scaleFactor <= 1.0f) {
        return;
    }

    if (@available(macOS 26.0, *)) {
        if (_frameProcessor != nil &&
            _frameProcessorEngine == engine &&
            _frameProcessorInputWidth == sourceWidth &&
            _frameProcessorInputHeight == sourceHeight &&
            fabsf(_frameProcessorScaleFactor - scaleFactor) < 0.02f) {
            return;
        }

        if (_enhancementWarmupInFlight &&
            _enhancementWarmupEngine == engine &&
            _enhancementWarmupWidth == sourceWidth &&
            _enhancementWarmupHeight == sourceHeight &&
            fabsf(_enhancementWarmupScaleFactor - scaleFactor) < 0.02f) {
            return;
        }

        _enhancementWarmupInFlight = YES;
        _enhancementWarmupWidth = sourceWidth;
        _enhancementWarmupHeight = sourceHeight;
        _enhancementWarmupScaleFactor = scaleFactor;
        _enhancementWarmupEngine = engine;
        NSUInteger warmupGeneration = ++_enhancementWarmupGeneration;

        dispatch_async(_vtWarmupQueue, ^{
            id configuration = nil;
            if (engine == MLActiveVideoEnhancementEngineVTLowLatencySuperResolution) {
                configuration =
                    [[VTLowLatencySuperResolutionScalerConfiguration alloc] initWithFrameWidth:sourceWidth
                                                                                   frameHeight:sourceHeight
                                                                                   scaleFactor:scaleFactor];
            } else {
                configuration =
                    [[VTSuperResolutionScalerConfiguration alloc] initWithFrameWidth:sourceWidth
                                                                         frameHeight:sourceHeight
                                                                         scaleFactor:(NSInteger)lroundf(scaleFactor)
                                                                           inputType:VTSuperResolutionScalerConfigurationInputTypeVideo
                                                                  usePrecomputedFlow:NO
                                                               qualityPrioritization:VTSuperResolutionScalerConfigurationQualityPrioritizationNormal
                                                                            revision:VTSuperResolutionScalerConfiguration.defaultRevision];
                if ([configuration respondsToSelector:@selector(configurationModelStatus)]) {
                    NSInteger modelStatus = (NSInteger)[configuration configurationModelStatus];
                    if (modelStatus != 2) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            if (warmupGeneration != self->_enhancementWarmupGeneration) {
                                return;
                            }
                            self->_enhancementWarmupInFlight = NO;
                            Log(LOG_W, @"[video] VT quality super-resolution model not ready (status=%ld)", (long)modelStatus);
                        });
                        return;
                    }
                }
            }

            if (configuration == nil) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (warmupGeneration != self->_enhancementWarmupGeneration) {
                        return;
                    }
                    self->_enhancementWarmupInFlight = NO;
                });
                return;
            }

            VTFrameProcessor *processor = [[VTFrameProcessor alloc] init];
            NSError *error = nil;
            BOOL started = [processor startSessionWithConfiguration:configuration error:&error];
            CVPixelBufferPoolRef pool = NULL;
            CVReturn poolStatus = kCVReturnError;

            if (started) {
                NSDictionary *outputAttributes =
                    [self resolvedFrameProcessorAttributesWithPreferredPixelFormat:kCVPixelFormatType_32BGRA
                                                                    baseAttributes:[configuration destinationPixelBufferAttributes]];
                poolStatus = CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                                     NULL,
                                                     (__bridge CFDictionaryRef)outputAttributes,
                                                     &pool);
                if (poolStatus != kCVReturnSuccess || pool == NULL) {
                    [processor endSession];
                    started = NO;
                }
            }

            dispatch_async(dispatch_get_main_queue(), ^{
                if (warmupGeneration != self->_enhancementWarmupGeneration) {
                    if (started) {
                        [processor endSession];
                    }
                    if (pool != NULL) {
                        CFRelease(pool);
                    }
                    return;
                }

                self->_enhancementWarmupInFlight = NO;
                if (!started) {
                    if (poolStatus != kCVReturnSuccess && pool == NULL) {
                        Log(LOG_W, @"[video] Failed to prewarm VT frame processor output pool: %d", (int)poolStatus);
                    } else {
                        Log(LOG_W, @"[video] Failed to prewarm VT frame processor session: %@", error);
                    }
                    return;
                }

                if (self->_frameProcessor != nil &&
                    self->_frameProcessorEngine == engine &&
                    self->_frameProcessorInputWidth == sourceWidth &&
                    self->_frameProcessorInputHeight == sourceHeight &&
                    fabsf(self->_frameProcessorScaleFactor - scaleFactor) < 0.02f) {
                    [processor endSession];
                    if (pool != NULL) {
                        CFRelease(pool);
                    }
                    return;
                }

                NSUInteger preservedWarmupGeneration = self->_enhancementWarmupGeneration;
                [self teardownEnhancementProcessor];
                self->_enhancementWarmupGeneration = preservedWarmupGeneration;
                self->_enhancementWarmupInFlight = NO;
                self->_enhancementWarmupWidth = sourceWidth;
                self->_enhancementWarmupHeight = sourceHeight;
                self->_enhancementWarmupScaleFactor = scaleFactor;
                self->_enhancementWarmupEngine = engine;
                self->_frameProcessor = processor;
                self->_frameProcessorConfiguration = configuration;
                self->_frameProcessorOutputPool = pool;
                self->_frameProcessorEngine = engine;
                self->_frameProcessorInputWidth = sourceWidth;
                self->_frameProcessorInputHeight = sourceHeight;
                self->_frameProcessorScaleFactor = scaleFactor;
                Log(LOG_I, @"[video] %@ prewarmed for %ldx%ld scale=%.2f",
                    MLVideoEnhancementEngineName(engine),
                    (long)sourceWidth,
                    (long)sourceHeight,
                    scaleFactor);
            });
        });
    }
}

- (CVImageBufferRef)copyFrameUsingFrameProcessorIfNeeded:(CVImageBufferRef)sourceFrame
                                         activeEnhancement:(MLActiveVideoEnhancementEngine)engine
                                              scaleFactor:(float)scaleFactor
                                            warmupPending:(BOOL *)warmupPending
{
    if (warmupPending != NULL) {
        *warmupPending = NO;
    }

    if (sourceFrame == NULL) {
        return NULL;
    }

    if (engine != MLActiveVideoEnhancementEngineVTLowLatencySuperResolution &&
        engine != MLActiveVideoEnhancementEngineVTQualitySuperResolution) {
        return NULL;
    }

    if (![self prepareFrameProcessorForEngine:engine
                                  sourceWidth:CVPixelBufferGetWidth(sourceFrame)
                                 sourceHeight:CVPixelBufferGetHeight(sourceFrame)
                                  scaleFactor:scaleFactor
                                warmupPending:warmupPending]) {
        return NULL;
    }

    if (_frameProcessorOutputPool == NULL || _frameProcessor == nil) {
        return NULL;
    }

    CVPixelBufferRef destinationBuffer = NULL;
    CVReturn createStatus = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault,
                                                               _frameProcessorOutputPool,
                                                               &destinationBuffer);
    if (createStatus != kCVReturnSuccess || destinationBuffer == NULL) {
        Log(LOG_W, @"[video] Failed to allocate VT frame processor output buffer: %d", (int)createStatus);
        return NULL;
    }

    if (@available(macOS 26.0, *)) {
        VTFrameProcessorFrame *sourceProcessorFrame =
            [[VTFrameProcessorFrame alloc] initWithBuffer:sourceFrame
                                    presentationTimeStamp:CMTIME_IS_VALID(_currentFramePresentationTimeStamp) ? _currentFramePresentationTimeStamp : kCMTimeZero];
        VTFrameProcessorFrame *destinationProcessorFrame =
            [[VTFrameProcessorFrame alloc] initWithBuffer:destinationBuffer
                                    presentationTimeStamp:CMTIME_IS_VALID(_currentFramePresentationTimeStamp) ? _currentFramePresentationTimeStamp : kCMTimeZero];
        if (sourceProcessorFrame == nil || destinationProcessorFrame == nil) {
            CVBufferRelease(destinationBuffer);
            return NULL;
        }

        NSError *error = nil;
        BOOL processed = NO;
        if (engine == MLActiveVideoEnhancementEngineVTLowLatencySuperResolution) {
            VTLowLatencySuperResolutionScalerParameters *parameters =
                [[VTLowLatencySuperResolutionScalerParameters alloc] initWithSourceFrame:sourceProcessorFrame
                                                                         destinationFrame:destinationProcessorFrame];
            processed = parameters != nil && [(VTFrameProcessor *)_frameProcessor processWithParameters:parameters error:&error];
        } else {
            VTFrameProcessorFrame *previousSourceFrame = nil;
            VTFrameProcessorFrame *previousOutputFrame = nil;
            VTSuperResolutionScalerParametersSubmissionMode submissionMode =
                VTSuperResolutionScalerParametersSubmissionModeRandom;

            if (_previousEnhancedSourceFrame != NULL) {
                previousSourceFrame =
                    [[VTFrameProcessorFrame alloc] initWithBuffer:_previousEnhancedSourceFrame
                                            presentationTimeStamp:kCMTimeZero];
            }
            if (_previousEnhancedOutputFrame != NULL) {
                previousOutputFrame =
                    [[VTFrameProcessorFrame alloc] initWithBuffer:_previousEnhancedOutputFrame
                                            presentationTimeStamp:kCMTimeZero];
            }
            if (previousSourceFrame != nil && previousOutputFrame != nil) {
                submissionMode = VTSuperResolutionScalerParametersSubmissionModeSequential;
            }

            VTSuperResolutionScalerParameters *parameters =
                [[VTSuperResolutionScalerParameters alloc] initWithSourceFrame:sourceProcessorFrame
                                                                 previousFrame:previousSourceFrame
                                                           previousOutputFrame:previousOutputFrame
                                                                   opticalFlow:nil
                                                                submissionMode:submissionMode
                                                              destinationFrame:destinationProcessorFrame];
            processed = parameters != nil && [(VTFrameProcessor *)_frameProcessor processWithParameters:parameters error:&error];
        }

        if (!processed) {
            Log(LOG_W, @"[video] VT frame processor failed: %@", error);
            CVBufferRelease(destinationBuffer);
            return NULL;
        }

        if (engine == MLActiveVideoEnhancementEngineVTQualitySuperResolution) {
            [self releasePreviousEnhancedFrames];
            _previousEnhancedSourceFrame = CVBufferRetain(sourceFrame);
            _previousEnhancedOutputFrame = CVBufferRetain(destinationBuffer);
        }

        return destinationBuffer;
    }

    CVBufferRelease(destinationBuffer);
    return NULL;
}

- (MTLPixelFormat)metalLumaPlaneFormatForPixelBuffer:(CVPixelBufferRef)pixelBuffer
{
    OSType pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer);
    switch (pixelFormat) {
        case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
        case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr10BiPlanarFullRange:
        case kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange:
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            return MTLPixelFormatR16Unorm;
        case kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_422YpCbCr8BiPlanarFullRange:
        case kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr8BiPlanarFullRange:
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
        default:
            return MTLPixelFormatR8Unorm;
    }
}

- (MTLPixelFormat)metalChromaPlaneFormatForPixelBuffer:(CVPixelBufferRef)pixelBuffer
{
    OSType pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer);
    switch (pixelFormat) {
        case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
        case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr10BiPlanarFullRange:
        case kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange:
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            return MTLPixelFormatRG16Unorm;
        case kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_422YpCbCr8BiPlanarFullRange:
        case kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr8BiPlanarFullRange:
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
        default:
            return MTLPixelFormatRG8Unorm;
    }
}

- (BOOL)encodePresentFromTexture:(id<MTLTexture>)sourceTexture
                    toDrawable:(id<CAMetalDrawable>)drawable
                  commandBuffer:(id<MTLCommandBuffer>)commandBuffer
{
    if (sourceTexture == nil || drawable == nil || commandBuffer == nil || _blitRenderPipelineState == nil) {
        return NO;
    }

    MTLRenderPassDescriptor *passDescriptor = [MTLRenderPassDescriptor renderPassDescriptor];
    passDescriptor.colorAttachments[0].texture = drawable.texture;
    passDescriptor.colorAttachments[0].loadAction = MTLLoadActionClear;
    passDescriptor.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
    passDescriptor.colorAttachments[0].storeAction = MTLStoreActionStore;

    id<MTLRenderCommandEncoder> renderEncoder = [commandBuffer renderCommandEncoderWithDescriptor:passDescriptor];
    if (renderEncoder == nil) {
        return NO;
    }

    [renderEncoder setRenderPipelineState:_blitRenderPipelineState];
    [renderEncoder setFragmentTexture:sourceTexture atIndex:0];
    NSUInteger fitWidth = drawable.texture.width;
    NSUInteger fitHeight = drawable.texture.height;
    if (!self.stretchToFill) {
        MLAspectFitPixelSize(sourceTexture.width, sourceTexture.height,
                             drawable.texture.width, drawable.texture.height,
                             &fitWidth, &fitHeight);
    }
    MTLViewport viewport = {
        .originX = ((double)drawable.texture.width - (double)fitWidth) * 0.5,
        .originY = ((double)drawable.texture.height - (double)fitHeight) * 0.5,
        .width = (double)fitWidth,
        .height = (double)fitHeight,
        .znear = 0.0,
        .zfar = 1.0,
    };
    [renderEncoder setViewport:viewport];
    [renderEncoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [renderEncoder endEncoding];
    return YES;
}

- (BOOL)encodeMetalFXScalingFromTexture:(id<MTLTexture>)sourceTexture
                              engine:(MLActiveVideoEnhancementEngine)engine
                              toView:(MTKView *)view
                        commandBuffer:(id<MTLCommandBuffer>)commandBuffer
                            drawable:(id<CAMetalDrawable>)drawable
{
    if (sourceTexture == nil || view == nil || commandBuffer == nil || drawable == nil) {
        return NO;
    }

    if (!MLMetalFXIsSupported()) {
        return NO;
    }

#if ML_HAS_METALFX
    if (@available(macOS 13.0, *)) {
        MTLFXSpatialScalerColorProcessingMode colorMode =
            _enableHdr ? MTLFXSpatialScalerColorProcessingModeHDR : MTLFXSpatialScalerColorProcessingModePerceptual;

        NSUInteger fitWidth = drawable.texture.width;
        NSUInteger fitHeight = drawable.texture.height;
        if (!self.stretchToFill) {
            MLAspectFitPixelSize(sourceTexture.width, sourceTexture.height,
                                 drawable.texture.width, drawable.texture.height,
                                 &fitWidth, &fitHeight);
        }
        // MetalFX is an upscaler. When the drawable is smaller than the
        // source, fall back to the direct aspect-fit renderer instead of
        // asking the scaler to downscale or changing the requested stream.
        if (fitWidth < sourceTexture.width || fitHeight < sourceTexture.height) {
            return NO;
        }
        BOOL outputMatchesDrawable = fitWidth == drawable.texture.width &&
                                     fitHeight == drawable.texture.height;

        if (_spatialScaler
            && ([_spatialScaler inputWidth] != sourceTexture.width
                || [_spatialScaler inputHeight] != sourceTexture.height
                || [_spatialScaler outputWidth] != fitWidth
                || [_spatialScaler outputHeight] != fitHeight
                || [_spatialScaler colorTextureFormat] != sourceTexture.pixelFormat
                || [_spatialScaler outputTextureFormat] != view.colorPixelFormat
                || [_spatialScaler colorProcessingMode] != colorMode)) {
            _spatialScaler = nil;
        }

        if (!_spatialScaler) {
            MTLFXSpatialScalerDescriptor *scalerDesc = [[MTLFXSpatialScalerDescriptor alloc] init];
            scalerDesc.inputWidth = sourceTexture.width;
            scalerDesc.inputHeight = sourceTexture.height;
            scalerDesc.outputWidth = fitWidth;
            scalerDesc.outputHeight = fitHeight;
            scalerDesc.colorTextureFormat = sourceTexture.pixelFormat;
            scalerDesc.outputTextureFormat = view.colorPixelFormat;
            scalerDesc.colorProcessingMode = colorMode;
            _spatialScaler = [scalerDesc newSpatialScalerWithDevice:_device];
        }

        if (!_spatialScaler) {
            return NO;
        }

        id<MTLTexture> targetTexture = drawable.texture;
        if (!outputMatchesDrawable || drawable.texture.storageMode != MTLStorageModePrivate) {
            if (!_upscaledTexture || _upscaledTexture.width != fitWidth
                || _upscaledTexture.height != fitHeight
                || _upscaledTexture.pixelFormat != view.colorPixelFormat) {
                MTLTextureDescriptor *upscaledDesc =
                    [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:view.colorPixelFormat
                                                                      width:fitWidth
                                                                     height:fitHeight
                                                                  mipmapped:NO];
                upscaledDesc.storageMode = MTLStorageModePrivate;
                upscaledDesc.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
                _upscaledTexture = [_device newTextureWithDescriptor:upscaledDesc];
            }
            targetTexture = _upscaledTexture;
        }

        [_spatialScaler setColorTexture:sourceTexture];
        [_spatialScaler setInputContentWidth:sourceTexture.width];
        [_spatialScaler setInputContentHeight:sourceTexture.height];
        [_spatialScaler setOutputTexture:targetTexture];
        [_spatialScaler encodeToCommandBuffer:commandBuffer];

        if (targetTexture != drawable.texture) {
            return [self encodePresentFromTexture:targetTexture toDrawable:drawable commandBuffer:commandBuffer];
        }

        return YES;
    }
#endif

    return NO;
}

- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {
}

- (void)drawInMTKView:(MTKView *)view {
    if (_activeRendererMode != MLActiveVideoRendererModeEnhanced) {
        return;
    }

    if ([self applyPendingHostHDRModeIfNeeded]) {
        // The host switched the encode colorspace; rebuild the layer, pixel
        // format and EDR metadata for the new state before drawing.
        [self setupMetalRenderer];
    }
    if (_enableHdr) {
        [self refreshEnhancedHDRPresentationIfNeeded];
    }

    CVImageBufferRef frame = NULL;
    CVImageBufferRef interpolatedFrame = NULL;
    uint64_t frameEnqueueTimeMs = 0;
    uint32_t frameNumber = 0;
    uint64_t frameSequence = 0;
    BOOL presentingInterpolatedFrame = NO;
    @synchronized(self) {
        if (_currentFrame) {
            frame = CVBufferRetain(_currentFrame);
            frameEnqueueTimeMs = _currentFrameEnqueueTimeMs;
            frameNumber = _currentFrameNumber;
            frameSequence = _currentFrameSequence;
        }
        if (_pendingInterpolatedFrame != NULL &&
            _pendingInterpolatedForSourceSequence != 0 &&
            _pendingInterpolatedForSourceSequence == _deferredCurrentSourceSequence &&
            !_pendingInterpolatedPresented) {
            interpolatedFrame = CVBufferRetain(_pendingInterpolatedFrame);
            frameEnqueueTimeMs = _pendingInterpolatedEnqueueTimeMs;
            frameNumber = _pendingInterpolatedFrameNumber;
            presentingInterpolatedFrame = YES;
        }
    }

    CVImageBufferRef presentationFrame = interpolatedFrame != NULL ? interpolatedFrame : frame;
    if (!presentationFrame) {
        return;
    }

    // Lazy init pipeline
    if (!_computePipelineState) {
        [self setupMetalPipeline];
    }
    if (!_computePipelineState || !_textureCache) {
        if (interpolatedFrame) {
            CVBufferRelease(interpolatedFrame);
        }
        if (frame) {
            CVBufferRelease(frame);
        }
        return;
    }

    const NSUInteger sourceWidth = CVPixelBufferGetWidth(presentationFrame);
    const NSUInteger sourceHeight = CVPixelBufferGetHeight(presentationFrame);
    const NSUInteger targetWidth = MAX((NSUInteger)1, (NSUInteger)llround(view.drawableSize.width));
    const NSUInteger targetHeight = MAX((NSUInteger)1, (NSUInteger)llround(view.drawableSize.height));
    float resolvedScaleFactor = 1.0f;
    NSString *enhancementReason = nil;
    MLActiveVideoEnhancementEngine resolvedEngine =
        [self resolveEnhancementEngineForSourceWidth:sourceWidth
                                        sourceHeight:sourceHeight
                                         targetWidth:targetWidth
                                        targetHeight:targetHeight
                                         scaleFactor:&resolvedScaleFactor
                                              reason:&enhancementReason];
    _activeEnhancementEngine = resolvedEngine;
    [self logActiveEnhancementEngine:_activeEnhancementEngine reason:enhancementReason];

    BOOL enhancementWarmupPending = NO;
    CVImageBufferRef processedFrame = [self copyFrameUsingFrameProcessorIfNeeded:presentationFrame
                                                               activeEnhancement:_activeEnhancementEngine
                                                                    scaleFactor:resolvedScaleFactor
                                                                  warmupPending:&enhancementWarmupPending];
    if (processedFrame == NULL &&
        (_activeEnhancementEngine == MLActiveVideoEnhancementEngineVTLowLatencySuperResolution ||
         _activeEnhancementEngine == MLActiveVideoEnhancementEngineVTQualitySuperResolution)) {
        if (!enhancementWarmupPending) {
            [self teardownEnhancementProcessor];
        }
        _activeEnhancementEngine = MLMetalFXIsSupported()
            ? MLActiveVideoEnhancementEngineMetalFXQuality
            : MLActiveVideoEnhancementEngineBasicScaling;
        [self logActiveEnhancementEngine:_activeEnhancementEngine
                                  reason:enhancementWarmupPending
            ? (_activeEnhancementEngine == MLActiveVideoEnhancementEngineMetalFXQuality
                ? @"VT enhancement warmup in progress; temporarily using MetalFX"
                : @"VT enhancement warmup in progress; temporarily using basic scaling")
            : @"VT enhancement unavailable at runtime; fell back"];
    }

    CVImageBufferRef workingFrame = processedFrame != NULL ? processedFrame : presentationFrame;
    const OSType pixelFormat = CVPixelBufferGetPixelFormatType(workingFrame);
    const size_t workingWidth = CVPixelBufferGetWidth(workingFrame);
    if (!_loggedMetalColorTags) {
        _loggedMetalColorTags = YES;
        CFTypeRef tagMatrix = CVBufferCopyAttachment(workingFrame, kCVImageBufferYCbCrMatrixKey, NULL);
        CFTypeRef tagTransfer = CVBufferCopyAttachment(workingFrame, kCVImageBufferTransferFunctionKey, NULL);
        CFTypeRef tagPrimaries = CVBufferCopyAttachment(workingFrame, kCVImageBufferColorPrimariesKey, NULL);
        Log(LOG_I, @"[hdr] Metal decoded color tags: pixelFormat=0x%x videoRange=%d primaries=%@ transfer=%@ matrix=%@ shaderMatrix=%@ sdrTagged=%d",
            (unsigned)pixelFormat,
            MLPixelFormatIsVideoRange(pixelFormat) ? 1 : 0,
            tagPrimaries ? (__bridge id)tagPrimaries : @"missing",
            tagTransfer ? (__bridge id)tagTransfer : @"missing",
            tagMatrix ? (__bridge id)tagMatrix : @"missing",
            _hdrTransferMode != MLHDRTransferModeSDR ? @"BT.2020" : @"BT.709",
            (!_enableHdr && MLSDRPresentationColorSpace() != NULL) ? 1 : 0);
        if (tagMatrix) CFRelease(tagMatrix);
        if (tagTransfer) CFRelease(tagTransfer);
        if (tagPrimaries) CFRelease(tagPrimaries);
    }
    const size_t workingHeight = CVPixelBufferGetHeight(workingFrame);
    const size_t planeCount = CVPixelBufferGetPlaneCount(workingFrame);

    id<MTLCommandBuffer> commandBuffer = [_commandQueue commandBuffer];
    if (commandBuffer == nil) {
        if (processedFrame) {
            CVBufferRelease(processedFrame);
        }
        if (interpolatedFrame) {
            CVBufferRelease(interpolatedFrame);
        }
        if (frame) {
            CVBufferRelease(frame);
        }
        return;
    }

    id<MTLTexture> sourceRGBTexture = nil;
    BOOL nativePQConversion = _enableHdr && _hdrOutputUsesEDR &&
        _hdrTransferMode == MLHDRTransferModePQ && planeCount >= 2;
    {
        NSInteger conversionPath = nativePQConversion ? 1 : (planeCount >= 2 ? 2 : 3);
        if (conversionPath != _lastLoggedMetalConversionPath) {
            _lastLoggedMetalConversionPath = conversionPath;
            NSString *conversionName = conversionPath == 1
                ? @"CoreImage PQ (matrix and range from buffer tags)"
                : (conversionPath == 2 ? @"compute shader (fixed BT.2020 matrix when HDR, BT.709 when SDR)"
                                       : @"direct RGB texture");
            Log(LOG_I, @"[hdr] Metal conversion path: %@ transfer=%@ hdr=%d edr=%d toneMapToSDR=%d pixelFormat=%@ planes=%zu",
                conversionName,
                MLHDRTransferModeName(_hdrTransferMode),
                _enableHdr ? 1 : 0,
                _hdrOutputUsesEDR ? 1 : 0,
                _hdrToneMapToSDR ? 1 : 0,
                MLFourCCString(pixelFormat),
                (size_t)planeCount);
        }
    }
    CVMetalTextureRef primaryTextureRef = NULL;
    CVMetalTextureRef secondaryTextureRef = NULL;

    if (nativePQConversion) {
        // Apple's GPU color management interprets the CV plane packing and
        // color attachments. Share the existing queue/buffer: no CPU readback,
        // second GPU submission, or intermediate 8/10-bit RGB quantization.
        if (_hdrColorConversionContext == nil) {
            _hdrColorConversionContext = [CIContext contextWithMTLCommandQueue:_commandQueue options:@{
                kCIContextWorkingColorSpace: (__bridge id)_hdrLinearColorSpace,
                kCIContextWorkingFormat: @(kCIFormatRGBAh),
                kCIContextCacheIntermediates: @NO
            }];
        }
        CIImage *image = [CIImage imageWithCVPixelBuffer:workingFrame options:@{
            kCIImageColorSpace: (__bridge id)_hdrTransferColorSpace
        }];
        float scale = MLSystemPQReferenceWhite() / _hdrOpticalOutputScale;
        if (fabsf(scale - 1.0f) > 0.001f) {
            image = [image imageByApplyingFilter:@"CIColorMatrix" withInputParameters:@{
                @"inputRVector": [CIVector vectorWithX:scale Y:0 Z:0 W:0],
                @"inputGVector": [CIVector vectorWithX:0 Y:scale Z:0 W:0],
                @"inputBVector": [CIVector vectorWithX:0 Y:0 Z:scale W:0]
            }];
        }
        // CI uses a bottom-left image origin; the existing Metal presenter
        // samples row zero as the video's top row. Fuse the origin conversion.
        image = [image imageByApplyingTransform:CGAffineTransformMake(1, 0, 0, -1, 0, workingHeight)];
        sourceRGBTexture = [self intermediateTextureForWidth:workingWidth height:workingHeight
                                                pixelFormat:MTLPixelFormatRGBA16Float];
        [_hdrColorConversionContext render:image toMTLTexture:sourceRGBTexture
                             commandBuffer:commandBuffer
                                    bounds:CGRectMake(0, 0, workingWidth, workingHeight)
                                colorSpace:_hdrLinearColorSpace];
    } else if (planeCount >= 2) {
        const size_t lumaWidth = CVPixelBufferGetWidthOfPlane(workingFrame, 0);
        const size_t lumaHeight = CVPixelBufferGetHeightOfPlane(workingFrame, 0);
        const size_t chromaWidth = CVPixelBufferGetWidthOfPlane(workingFrame, 1);
        const size_t chromaHeight = CVPixelBufferGetHeightOfPlane(workingFrame, 1);
        CVReturn yStatus = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,
                                                                     _textureCache,
                                                                     workingFrame,
                                                                     nil,
                                                                     [self metalLumaPlaneFormatForPixelBuffer:workingFrame],
                                                                     lumaWidth,
                                                                     lumaHeight,
                                                                     0,
                                                                     &primaryTextureRef);
        CVReturn uvStatus = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,
                                                                      _textureCache,
                                                                      workingFrame,
                                                                      nil,
                                                                      [self metalChromaPlaneFormatForPixelBuffer:workingFrame],
                                                                      chromaWidth,
                                                                      chromaHeight,
                                                                      1,
                                                                      &secondaryTextureRef);
        if (yStatus == kCVReturnSuccess && uvStatus == kCVReturnSuccess && primaryTextureRef != NULL && secondaryTextureRef != NULL) {
            id<MTLTexture> yTexture = CVMetalTextureGetTexture(primaryTextureRef);
            id<MTLTexture> uvTexture = CVMetalTextureGetTexture(secondaryTextureRef);
            MLYCbCrConversionParameters conversionParams =
                MLYCbCrConversionParametersForPixelFormat(pixelFormat,
                                                         _hdrTransferMode,
                                                         _hdrToneMapToSDR ? -_hdrOpticalOutputScale : _hdrOpticalOutputScale,
                                                         _hdrOutputUsesEDR,
                                                         _hdrToneMapToSDR,
                                                         _hdrToneMappingPolicy,
                                                         _hdrMinLuminance,
                                                         _hdrMaxLuminance,
                                                         _hdrMaxAverageLuminance);
            MTLPixelFormat intermediatePixelFormat = MTLPixelFormatBGRA8Unorm;
            if (_enableHdr && _hdrOutputUsesEDR) {
                intermediatePixelFormat = MTLPixelFormatRGBA16Float;
            } else if ((_enableHdr && !_hdrToneMapToSDR) || _enable10BitSdr) {
                intermediatePixelFormat = MTLPixelFormatBGR10A2Unorm;
            }
            id<MTLTexture> intermediateTexture = [self intermediateTextureForWidth:workingWidth
                                                                            height:workingHeight
                                                                       pixelFormat:intermediatePixelFormat];

            id<MTLComputeCommandEncoder> computeEncoder = [commandBuffer computeCommandEncoder];
            [computeEncoder setComputePipelineState:_computePipelineState];
            [computeEncoder setTexture:yTexture atIndex:0];
            [computeEncoder setTexture:uvTexture atIndex:1];
            [computeEncoder setTexture:intermediateTexture atIndex:2];
            [computeEncoder setBytes:&conversionParams length:sizeof(conversionParams) atIndex:0];

            NSUInteger w = _computePipelineState.threadExecutionWidth;
            NSUInteger h = MAX((NSUInteger)1, _computePipelineState.maxTotalThreadsPerThreadgroup / w);
            MTLSize threadsPerThreadgroup = MTLSizeMake(w, h, 1);
            MTLSize threadgroups = MTLSizeMake((workingWidth + w - 1) / w, (workingHeight + h - 1) / h, 1);
            [computeEncoder dispatchThreadgroups:threadgroups threadsPerThreadgroup:threadsPerThreadgroup];
            [computeEncoder endEncoding];
            sourceRGBTexture = intermediateTexture;
        }
    } else if (pixelFormat == kCVPixelFormatType_32BGRA) {
        CVReturn textureStatus = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,
                                                                           _textureCache,
                                                                           workingFrame,
                                                                           nil,
                                                                           MTLPixelFormatBGRA8Unorm,
                                                                           workingWidth,
                                                                           workingHeight,
                                                                           0,
                                                                           &primaryTextureRef);
        if (textureStatus == kCVReturnSuccess && primaryTextureRef != NULL) {
            sourceRGBTexture = CVMetalTextureGetTexture(primaryTextureRef);
        }
    } else {
        Log(LOG_W, @"[video] Unsupported enhanced pixel format: 0x%X planes=%zu", (unsigned int)pixelFormat, planeCount);
    }

    if (sourceRGBTexture != nil) {
        CAMetalLayer *metalLayer = (CAMetalLayer *)view.layer;
        if ([metalLayer isKindOfClass:[CAMetalLayer class]]) {
            [self applyHDRPresentationStateToMetalLayer:metalLayer];
        }

        BOOL acquiredInflightSlot = NO;
        if (_metalInflightSemaphore != nil) {
            // The in-flight limit is the latency budget, so it stays. When the
            // GPU is only slightly late, wait up to half a frame for its slot
            // instead of discarding a frame that has already been decoded.
            double frameIntervalMs = self.frameRate > 0 ? 1000.0 / (double)self.frameRate : 1000.0 / 60.0;
            int64_t waitNs = (int64_t)(MIN(4.0, frameIntervalMs * 0.5) * NSEC_PER_MSEC);
            if (dispatch_semaphore_wait(_metalInflightSemaphore, dispatch_time(DISPATCH_TIME_NOW, waitNs)) != 0) {
                _inflightBackpressureCount += 1;
                uint64_t nowMs = LiGetMillis();
                if (_lastInflightBackpressureLogMs == 0 || nowMs - _lastInflightBackpressureLogMs >= 1000) {
                    Log(LOG_W, @"[video] Enhanced inflight backpressure count=%lu depth=%lu",
                        (unsigned long)_inflightBackpressureCount,
                        (unsigned long)_metalInflightLimit);
                    _lastInflightBackpressureLogMs = nowMs;
                    _inflightBackpressureCount = 0;
                }
                if (primaryTextureRef) CFRelease(primaryTextureRef);
                if (secondaryTextureRef) CFRelease(secondaryTextureRef);
                if (processedFrame) {
                    CVBufferRelease(processedFrame);
                }
                if (interpolatedFrame) {
                    CVBufferRelease(interpolatedFrame);
                }
                if (frame) {
                    CVBufferRelease(frame);
                }
                return;
            }
            acquiredInflightSlot = YES;
            [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> _) {
                dispatch_semaphore_signal(self->_metalInflightSemaphore);
            }];
        }

        id<CAMetalDrawable> drawable = view.currentDrawable;
        if (drawable == nil) {
            _drawableUnavailableCount += 1;
            uint64_t nowMs = LiGetMillis();
            if (_lastDrawableUnavailableLogMs == 0 || nowMs - _lastDrawableUnavailableLogMs >= 1000) {
                Log(LOG_W, @"[video] Enhanced drawable unavailable count=%lu windowVisible=%d occluded=%d",
                    (unsigned long)_drawableUnavailableCount,
                    (_view.window != nil && _view.window.isVisible) ? 1 : 0,
                    (_view.window != nil && ((_view.window.occlusionState & NSWindowOcclusionStateVisible) != 0)) ? 0 : 1);
                _lastDrawableUnavailableLogMs = nowMs;
                _drawableUnavailableCount = 0;
            }
            if (acquiredInflightSlot) {
                dispatch_semaphore_signal(_metalInflightSemaphore);
            }
            if (primaryTextureRef) CFRelease(primaryTextureRef);
            if (secondaryTextureRef) CFRelease(secondaryTextureRef);
            if (processedFrame) {
                CVBufferRelease(processedFrame);
            }
            if (interpolatedFrame) {
                CVBufferRelease(interpolatedFrame);
            }
            if (frame) {
                CVBufferRelease(frame);
            }
            return;
        }

        BOOL usedMetalFX = NO;
        if (_activeEnhancementEngine == MLActiveVideoEnhancementEngineMetalFXQuality ||
            _activeEnhancementEngine == MLActiveVideoEnhancementEngineMetalFXPerformance) {
            usedMetalFX = [self encodeMetalFXScalingFromTexture:sourceRGBTexture
                                                         engine:_activeEnhancementEngine
                                                         toView:view
                                                   commandBuffer:commandBuffer
                                                       drawable:drawable];
            if (!usedMetalFX) {
                _activeEnhancementEngine = MLActiveVideoEnhancementEngineBasicScaling;
                [self logActiveEnhancementEngine:_activeEnhancementEngine
                                          reason:@"MetalFX unavailable at runtime; fell back to basic scaling"];
            }
        }

        if (!usedMetalFX) {
            [self encodePresentFromTexture:sourceRGBTexture
                                toDrawable:drawable
                              commandBuffer:commandBuffer];
        }

        NSUInteger presentedCount = 0;
        NSUInteger startupGeneration = 0;
        if (!presentingInterpolatedFrame && frameSequence != 0) {
            @synchronized(self) {
                if (frameSequence != _lastPresentedFrameSequence) {
                    _lastPresentedFrameSequence = frameSequence;
                    _enhancedStartupPresentedFrameCount += 1;
                    presentedCount = _enhancedStartupPresentedFrameCount;
                    startupGeneration = _metalStartupGeneration;
                }
            }
        }

        if (nativePQConversion) {
            CVImageBufferRef retainedBuffer = CVBufferRetain(workingFrame);
            [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> completed) {
                CVBufferRelease(retainedBuffer);
            }];
        }
        if (presentedCount > 0) {
            __weak VideoDecoderRenderer *weakSelf = self;
            // Observe only the first few distinct source frames, so a failed
            // first buffer can recover without ongoing per-frame overhead.
            if (presentedCount <= 3) {
                [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> completed) {
                    VideoDecoderRenderer *renderer = weakSelf;
                    if (!renderer || completed.status != MTLCommandBufferStatusCompleted) {
                        return;
                    }
                    @synchronized (renderer) {
                        if (renderer->_metalStartupGeneration == startupGeneration &&
                            renderer->_firstMetalCompletionMs == 0) {
                            renderer->_firstMetalCompletionMs = LiGetMillis();
                        }
                    }
                }];
            }
            [drawable addPresentedHandler:^(id<MTLDrawable> presentedDrawable) {
                VideoDecoderRenderer *renderer = weakSelf;
                if (presentedDrawable.presentedTime > 0) {
                    [renderer recordRenderedFrameSampleAtTimeMs:LiGetMillis() enqueueTimeMs:frameEnqueueTimeMs
                                       presentationTimeSeconds:presentedDrawable.presentedTime];
                }
            }];
        }
        [commandBuffer presentDrawable:drawable];
        [commandBuffer commit];

        if (presentingInterpolatedFrame) {
            @synchronized(self) {
                if (_pendingInterpolatedForSourceSequence == frameSequence) {
                    _pendingInterpolatedPresented = YES;
                }
            }
        } else if (frame != NULL) {
            [self cachePresentedInterpolationSourceFrame:frame];
            @synchronized(self) {
                if (_deferredCurrentSourceSequence == frameSequence) {
                    _deferredCurrentSourceSequence = 0;
                    if (_pendingInterpolatedFrame) {
                        CVBufferRelease(_pendingInterpolatedFrame);
                        _pendingInterpolatedFrame = NULL;
                    }
                    _pendingInterpolatedPresented = NO;
                    _pendingInterpolatedForSourceSequence = 0;
                    _pendingInterpolatedEnqueueTimeMs = 0;
                    _pendingInterpolatedFrameNumber = 0;
                }
            }
        }

        if (presentedCount > 0) {
            uint64_t presentMs = LiGetMillis();
            if (presentedCount == 1) {
                unsigned long long startupMs = (_rendererStartTimeMs != 0 && presentMs >= _rendererStartTimeMs)
                    ? (unsigned long long)(presentMs - _rendererStartTimeMs)
                    : 0;
                unsigned long long queueAgeMs = (frameEnqueueTimeMs != 0 && presentMs >= frameEnqueueTimeMs)
                    ? (unsigned long long)(presentMs - frameEnqueueTimeMs)
                    : 0;
                Log(LOG_I, @"[video] Enhanced first present startup=%llums queueAge=%llums frame=%u",
                    startupMs,
                    queueAgeMs,
                    (unsigned int)frameNumber);
            }
        }
    }

    if (primaryTextureRef) CFRelease(primaryTextureRef);
    if (secondaryTextureRef) CFRelease(secondaryTextureRef);
    if (processedFrame) {
        CVBufferRelease(processedFrame);
    }
    if (interpolatedFrame) {
        CVBufferRelease(interpolatedFrame);
    }
    if (frame) {
        CVBufferRelease(frame);
    }
}

- (void)start
{
    _rendererStartTimeMs = LiGetMillis();
    _enhancedStartupPacingUntilMs = _rendererStartTimeMs + kMLEnhancedStartupPacingWindowMs;
    @synchronized (self) {
        _enhancedStartupPresentedFrameCount = 0;
        _metalStartupGeneration++;
        _firstMetalCompletionMs = 0;
    }
    _didLogEnhancedStartupPacing = NO;
    if (self.directSubmission) {
        // common-c owns the receive-thread lifecycle. VideoToolbox decodes
        // asynchronously and AVSampleBufferDisplayLayer owns presentation.
        Log(LOG_I, @"[video] Native direct submission enabled; frames no longer wait for the display-link decode tick");
        return;
    }

    void (^startBlock)(void) = ^{
        NSScreen *screen = self->_view.window.screen;
        CVReturn status = kCVReturnError;
        if (screen != nil) {
            CGDirectDisplayID displayId = getDisplayID(screen);
            status = CVDisplayLinkCreateWithCGDisplay(displayId, &self->_displayLink);
        } else {
            status = CVDisplayLinkCreateWithActiveCGDisplays(&self->_displayLink);
        }
        if (status != kCVReturnSuccess) {
            status = CVDisplayLinkCreateWithActiveCGDisplays(&self->_displayLink);
        }
        if (status != kCVReturnSuccess) {
            Log(LOG_E, @"Failed to create CVDisplayLink: %d", status);
        }

        status = CVDisplayLinkSetOutputCallback(self->_displayLink, displayLinkCallback, (__bridge void * _Nullable)(self));
        if (status != kCVReturnSuccess) {
            Log(LOG_E, @"CVDisplayLinkSetOutputCallback() failed: %d", status);
        }

        status = CVDisplayLinkStart(self->_displayLink);
        if (status != kCVReturnSuccess) {
            Log(LOG_E, @"CVDisplayLinkStart() failed: %d", status);
        } else {
            unsigned long long startupMs = (unsigned long long)(LiGetMillis() - self->_rendererStartTimeMs);
            Log(LOG_I, @"[video] Display link started in %llums renderer=%@",
                startupMs,
                [self activeRendererModeName:self->_activeRendererMode]);
        }
    };

    if ([NSThread isMainThread]) {
        startBlock();
    } else {
        dispatch_sync(dispatch_get_main_queue(), startBlock);
    }
}

// TODO: Refactor this
int DrSubmitDecodeUnit(PDECODE_UNIT decodeUnit);

static CVReturn displayLinkCallback(CVDisplayLinkRef displayLink,
                                          const CVTimeStamp *inNow,
                                          const CVTimeStamp *inOutputTime,
                                          CVOptionFlags flagsIn,
                                          CVOptionFlags *flagsOut,
                                          void *displayLinkContext)
{
    VideoDecoderRenderer *self = (__bridge VideoDecoderRenderer *)displayLinkContext;
    PML_DEPACKETIZER_CONTEXT depacketizerCtx = (PML_DEPACKETIZER_CONTEXT)self.depacketizerContext;
    if (depacketizerCtx == NULL) {
        return kCVReturnSuccess;
    }
    if (depacketizerCtx->connectionContext != NULL) {
        LiSetThreadConnectionContext(depacketizerCtx->connectionContext);
    }

    VIDEO_FRAME_HANDLE handle;
    PDECODE_UNIT du;
    BOOL dequeuedAny = NO;
    double displayRefreshRate = 0.0;
    if (self->_displayLink != NULL) {
        double refreshPeriod = CVDisplayLinkGetActualOutputVideoRefreshPeriod(self->_displayLink);
        if (refreshPeriod > 0.0) {
            displayRefreshRate = 1.0 / refreshPeriod;
        }
    }
    self->_lastDisplayRefreshRate = displayRefreshRate;
    int desiredPendingFrames = [self desiredPendingFramesForDisplayRefreshRate:displayRefreshRate];
    if (self->_lastLoggedPendingTarget != desiredPendingFrames) {
        self->_lastLoggedPendingTarget = desiredPendingFrames;
        Log(LOG_I, @"[diag] Renderer pacing target updated: pending=%d framePacing=%ld mode=%ld buffer=%ld responsiveness=%d compatibility=%d vsync=%d sdrCompat=%d display=%.2fHz stream=%d",
            desiredPendingFrames,
            (long)self->_framePacingMode,
            (long)self->_smoothnessLatencyMode,
            (long)self->_timingBufferLevel,
            self->_timingPrioritizeResponsiveness ? 1 : 0,
            self->_timingCompatibilityMode ? 1 : 0,
            self->_timingEnableVsync ? 1 : 0,
            self->_timingSdrCompatibilityWorkaround ? 1 : 0,
            displayRefreshRate,
            self.frameRate);
    }

    while (LiPollNextVideoFrameCtx(depacketizerCtx, &handle, &du)) {
        dequeuedAny = YES;

        // Cache fields before LiCompleteVideoFrame() frees the decode unit.
        const uint64_t enqueueTimeMs = du->enqueueTimeMs;
        const uint64_t receiveTimeMs = du->receiveTimeMs;
        const unsigned int presentationTimeMs = du->presentationTimeMs;
        const int fullLengthBytes = du->fullLength;
        const uint64_t nowMs = LiGetMillis();

        if (self->_remainingDequeuedFrameLogCount > 0) {
            Log(LOG_D, @"[diag] Pull renderer dequeued frame=%d len=%d pending=%d enqueueAge=%llums",
                du->frameNumber,
                fullLengthBytes,
                LiGetPendingVideoFramesCtx(depacketizerCtx),
                (unsigned long long)(enqueueTimeMs != 0 && nowMs >= enqueueTimeMs ? nowMs - enqueueTimeMs : 0));
            self->_remainingDequeuedFrameLogCount -= 1;
        }
        self->_lastDequeuedFrameMs = nowMs;
        self->_lastIdleLogMs = 0;

        if (!self->_lastFrameNumber) {
            self->_activeWndVideoStats.measurementStartTimestamp = nowMs;
            self->_lastFrameNumber = du->frameNumber;
        } else {
            self->_activeWndVideoStats.networkDroppedFrames += du->frameNumber - (self->_lastFrameNumber + 1);
            self->_activeWndVideoStats.totalFrames += du->frameNumber - (self->_lastFrameNumber + 1);
            self->_lastFrameNumber = du->frameNumber;
        }

        uint64_t now = nowMs;
        if (now - self->_activeWndVideoStats.measurementStartTimestamp >= 1000) {
            self->_activeWndVideoStats.totalFps = (float)self->_activeWndVideoStats.totalFrames;
            self->_activeWndVideoStats.receivedFps = (float)self->_activeWndVideoStats.receivedFrames;
            self->_activeWndVideoStats.decodedFps = (float)self->_activeWndVideoStats.decodedFrames;
            self->_activeWndVideoStats.renderedFps = (float)self->_activeWndVideoStats.renderedFrames;

            self->_activeWndVideoStats.jitterMs = self->_jitterMsEstimate;
            [self applyRenderPacingMetricsToStats:&self->_activeWndVideoStats];

            VideoStats completedStats = self->_activeWndVideoStats;
            completedStats.lastUpdatedTimestamp = now;
            self->_videoStats = completedStats;

            memset(&self->_activeWndVideoStats, 0, sizeof(VideoStats));
            self->_activeWndVideoStats.measurementStartTimestamp = now;
        }

        self->_activeWndVideoStats.receivedFrames++;
        [self noteReceivedFrameFps];
        self->_activeWndVideoStats.totalFrames++;

        if (fullLengthBytes > 0) {
            self->_activeWndVideoStats.receivedBytes += (uint64_t)fullLengthBytes;
        }

        // RFC3550-style jitter estimate using frame timing deltas.
        if (self->_lastFrameReceiveTimeMs != 0 && self->_lastFramePresentationTimeMs != 0) {
            int64_t arrivalDelta = (int64_t)(receiveTimeMs - self->_lastFrameReceiveTimeMs);
            int64_t nominalDelta = (int64_t)((int64_t)presentationTimeMs - (int64_t)self->_lastFramePresentationTimeMs);
            int64_t d = arrivalDelta - nominalDelta;
            if (d < 0) d = -d;
            self->_jitterMsEstimate += ((float)d - self->_jitterMsEstimate) / 16.0f;
        }
        self->_lastFrameReceiveTimeMs = receiveTimeMs;
        self->_lastFramePresentationTimeMs = presentationTimeMs;

        if (du->frameHostProcessingLatency != 0) {
            self->_activeWndVideoStats.totalHostProcessingLatency += du->frameHostProcessingLatency;
            self->_activeWndVideoStats.framesWithHostProcessingLatency++;
        }

        uint64_t decodeStart = LiGetMillis();
        int ret = DrSubmitDecodeUnit(du);
        LiCompleteVideoFrameCtx(depacketizerCtx, handle, ret);

        if (ret == DR_OK) {
            uint64_t renderSampleNowMs = LiGetMillis();
            if (![self usesDecompressionSession]) {
                self->_activeWndVideoStats.decodedFrames++;
                // Software AV1 notes its own frame when a picture comes back (the AV1 submit path), not on every DR_OK.
                if (self->_av1SoftwareDecoder == nil) [self noteDecodedFrameFps];
            }
            self->_activeWndVideoStats.totalDecodeTime += LiGetMillis() - decodeStart;
            if (self->_activeRendererMode == MLActiveVideoRendererModeCompatibility && [self displayLayerReadyForDisplay]) {
                [self recordRenderedFrameSampleAtTimeMs:renderSampleNowMs
                                          enqueueTimeMs:enqueueTimeMs];
            }

            if (depacketizerCtx->connectionContext != NULL) {
                PML_INPUT_STREAM_CONTEXT inputCtx = &depacketizerCtx->connectionContext->inputContext;
                if (LiIsScrollTraceDiagnosticsEnabledCtx(inputCtx) &&
                    LiIsScrollTraceAwaitingRenderCtx(inputCtx) &&
                    LiGetScrollTraceIdCtx(inputCtx) != 0) {
                    uint64_t traceId = LiGetScrollTraceIdCtx(inputCtx);
                    uint64_t startMs = LiGetScrollTraceStartMsCtx(inputCtx);
                    uint64_t localDispatchMs = LiGetScrollTraceLocalDispatchMsCtx(inputCtx);
                    uint64_t sendMs = LiGetScrollTraceSentMsCtx(inputCtx);
                    short amount = LiGetScrollTraceLastDispatchAmountCtx(inputCtx);
                    BOOL horizontal = LiGetScrollTraceLastDispatchHorizontalCtx(inputCtx) ? YES : NO;
                    BOOL highRes = LiGetScrollTraceLastDispatchHighResCtx(inputCtx) ? YES : NO;
                    unsigned long long startAgeMs = startMs != 0 && renderSampleNowMs >= startMs ? renderSampleNowMs - startMs : 0;
                    unsigned long long localAgeMs = localDispatchMs != 0 && renderSampleNowMs >= localDispatchMs ? renderSampleNowMs - localDispatchMs : 0;
                    unsigned long long sendAgeMs = sendMs != 0 && renderSampleNowMs >= sendMs ? renderSampleNowMs - sendMs : 0;

                    if (amount != 0 && localDispatchMs != 0 && sendMs != 0) {
                        Log(LOG_D, @"[inputdiag] scroll-trace render trace=%llu axis=%@ amount=%d highRes=%d frame=%d startAge=%llums localAge=%llums sendAge=%llums pending=%d",
                            (unsigned long long)traceId,
                            horizontal ? @"H" : @"V",
                            (int)amount,
                            highRes ? 1 : 0,
                            du->frameNumber,
                            startAgeMs,
                            localAgeMs,
                            sendAgeMs,
                            LiGetPendingVideoFramesCtx(depacketizerCtx));
                    }
                    LiCompleteScrollTraceRenderCtx(inputCtx);
                }
            }
        }

        VideoStats snapshotStats = self->_activeWndVideoStats;
        snapshotStats.jitterMs = self->_jitterMsEstimate;
        [self applyRenderPacingMetricsToStats:&snapshotStats];
        snapshotStats.lastUpdatedTimestamp = LiGetMillis();
        self->_videoStats = snapshotStats;

        int pendingFrames = LiGetPendingVideoFramesCtx(depacketizerCtx);
        if (pendingFrames <= desiredPendingFrames) {
            break;
        }
    }

    if (!dequeuedAny && self->_lastDequeuedFrameMs != 0) {
        uint64_t idleMs = LiGetMillis() - self->_lastDequeuedFrameMs;
        if (idleMs >= 2000 &&
            (self->_lastIdleLogMs == 0 || LiGetMillis() - self->_lastIdleLogMs >= 5000)) {
            self->_lastIdleLogMs = LiGetMillis();
            Log(LOG_W, @"[diag] Pull renderer idle for %llums pending=%d",
                (unsigned long long)idleMs,
                LiGetPendingVideoFramesCtx(depacketizerCtx));
        }
    }

    BOOL shouldPresentDeferredSourceFrame = NO;
    @synchronized(self) {
        shouldPresentDeferredSourceFrame =
            (self->_deferredCurrentSourceSequence != 0 && self->_pendingInterpolatedPresented);
    }
    if (shouldPresentDeferredSourceFrame) {
        [self requestEnhancedDraw];
    }

    return kCVReturnSuccess;
}

- (void)stop
{
    if (_displayLink != NULL) {
        CVDisplayLinkStop(_displayLink);
        CVDisplayLinkRelease(_displayLink);
        _displayLink = NULL;
    }

    // Taken only after the display link is stopped: its callback submits frames in pull mode, and
    // stopping it waits for that callback. A frame already being decoded finishes first.
    [_decodeSubmitLock lock];
    _decoderStopped = YES;
    [self clearCurrentFrame];
    [self teardownDecompressionSession];
    [self teardownDolbyVisionMetadataSession];
    // The software decoder goes with the stream, like the session above: its threads and
    // picture memory are not left to whenever this renderer is released.
    _av1SoftwareDecoder = nil;
    _av1NextTag = 0;
    _av1FrameDelayLogged = NO;
    if (_baseHEVCFormatDesc != NULL) {
        CFRelease(_baseHEVCFormatDesc);
        _baseHEVCFormatDesc = NULL;
    }
    [_decodeSubmitLock unlock];
    [self teardownEnhancementProcessor];
    [self teardownFrameInterpolationProcessor];
    [self teardownHDRPresentationResources];
    [self teardownNativePresentationResources];
    _intermediateTexture = nil;
    _metalDrawScheduled = NO;
    _lastLoggedDrawableWidth = 0;
    _lastLoggedDrawableHeight = 0;
    _rendererStartTimeMs = 0;
    _enhancedStartupPacingUntilMs = 0;
    @synchronized (self) {
        _enhancedStartupPresentedFrameCount = 0;
        _metalStartupGeneration++;
        _firstMetalCompletionMs = 0;
    }
    _didLogEnhancedStartupPacing = NO;
    _metalInflightLimit = 0;
    _lastDrawableUnavailableLogMs = 0;
    _drawableUnavailableCount = 0;
    _lastInflightBackpressureLogMs = 0;
    _inflightBackpressureCount = 0;
}

- (void)dealloc
{
    [self stop];
    CVPixelBufferRelease(_lastDecodedImageBuffer);
}

- (CGImageRef)copyLastFrameImageWithMaxWidth:(CGFloat)maxWidth {
    os_unfair_lock_lock(&_frameStoreLock);
    CVPixelBufferRef buffer = CVPixelBufferRetain(_lastDecodedImageBuffer);
    os_unfair_lock_unlock(&_frameStoreLock);
    if (buffer == NULL) {
        return NULL;
    }
    CIImage *image = [CIImage imageWithCVPixelBuffer:buffer];
    CVPixelBufferRelease(buffer);
    CGFloat width = image.extent.size.width;
    if (width <= 0) {
        return NULL;
    }
    if (maxWidth > 0 && width > maxWidth) {
        CGFloat scale = maxWidth / width;
        image = [image imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
    }
    static CIContext *context;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        context = [CIContext contextWithOptions:nil];
    });
    return [context createCGImage:image fromRect:CGRectIntegral(image.extent)];
}

#define FRAME_START_PREFIX_SIZE 4
#define NALU_START_PREFIX_SIZE 3
#define NAL_LENGTH_PREFIX_SIZE 4

- (Boolean)readyForPictureData
{
    if (videoFormat & VIDEO_FORMAT_MASK_AV1) {
        return true;
    }
    if (videoFormat & VIDEO_FORMAT_MASK_H264) {
        return !waitingForSps && !waitingForPps;
    }
    else {
        // H.265 requires VPS in addition to SPS and PPS
        return !waitingForVps && !waitingForSps && !waitingForPps;
    }
}

- (NSData *)av1CodecConfigurationBoxForFrame:(NSData *)frameData
{
    AVIOContext *ioctx = NULL;
    int err = avio_open_dyn_buf(&ioctx);
    if (err < 0) {
        Log(LOG_E, @"avio_open_dyn_buf() failed: %d", err);
        return nil;
    }

    err = ff_isom_write_av1c(ioctx, (uint8_t *)frameData.bytes, (int)frameData.length, 1);
    if (err < 0) {
        Log(LOG_E, @"ff_isom_write_av1c() failed: %d", err);
    }

    uint8_t *av1cBuf = NULL;
    int av1cBufLen = avio_close_dyn_buf(ioctx, &av1cBuf);
    NSData *data = nil;
    if (err >= 0 && av1cBufLen > 0) {
        data = [NSData dataWithBytes:av1cBuf length:av1cBufLen];
    }

    av_free(av1cBuf);
    return data;
}

- (CMVideoFormatDescriptionRef)createAV1FormatDescriptionForIDRFrame:(NSData *)frameData
{
    NSMutableDictionary *extensions = [[NSMutableDictionary alloc] init];

    CodedBitstreamContext *cbsCtx = NULL;
    int err = ff_cbs_init(&cbsCtx, AV_CODEC_ID_AV1, NULL);
    if (err < 0) {
        Log(LOG_E, @"ff_cbs_init() failed: %d", err);
        return nil;
    }

    AVPacket avPacket = {};
    avPacket.data = (uint8_t *)frameData.bytes;
    avPacket.size = (int)frameData.length;

    CodedBitstreamFragment cbsFrag = {};
    err = ff_cbs_read_packet(cbsCtx, &cbsFrag, &avPacket);
    if (err < 0) {
        Log(LOG_E, @"ff_cbs_read_packet() failed: %d", err);
        ff_cbs_close(&cbsCtx);
        return nil;
    }

#define SET_CFSTR_EXTENSION(key, value) extensions[(__bridge NSString*)key] = (__bridge NSString*)(value)
#define SET_EXTENSION(key, value) extensions[(__bridge NSString*)key] = (value)

    SET_EXTENSION(kCMFormatDescriptionExtension_FormatName, @"av01");
    SET_EXTENSION(kCMFormatDescriptionExtension_Depth, @24);

    CodedBitstreamAV1Context *bitstreamCtx = (CodedBitstreamAV1Context *)cbsCtx->priv_data;
    AV1RawSequenceHeader *seqHeader = bitstreamCtx->sequence_header;
    if (seqHeader == NULL) {
        Log(LOG_E, @"AV1 sequence header not found in IDR frame");
        ff_cbs_fragment_free(&cbsFrag);
        ff_cbs_close(&cbsCtx);
        return nil;
    }

    switch (seqHeader->color_config.color_primaries) {
        case 1:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_ColorPrimaries,
                                kCMFormatDescriptionColorPrimaries_ITU_R_709_2);
            break;
        case 6:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_ColorPrimaries,
                                kCMFormatDescriptionColorPrimaries_SMPTE_C);
            break;
        case 9:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_ColorPrimaries,
                                kCMFormatDescriptionColorPrimaries_ITU_R_2020);
            break;
        default:
            break;
    }

    switch (seqHeader->color_config.transfer_characteristics) {
        case 1:
        case 6:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_ITU_R_709_2);
            break;
        case 7:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_SMPTE_240M_1995);
            break;
        case 8:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_Linear);
            break;
        case 14:
        case 15:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_ITU_R_2020);
            break;
        case 16:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ);
            break;
        case 17:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG);
            break;
        default:
            break;
    }

    switch (seqHeader->color_config.matrix_coefficients) {
        case 1:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_YCbCrMatrix,
                                kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2);
            break;
        case 6:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_YCbCrMatrix,
                                kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4);
            break;
        case 7:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_YCbCrMatrix,
                                kCMFormatDescriptionYCbCrMatrix_SMPTE_240M_1995);
            break;
        case 9:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_YCbCrMatrix,
                                kCMFormatDescriptionYCbCrMatrix_ITU_R_2020);
            break;
        default:
            break;
    }

    SET_EXTENSION(kCMFormatDescriptionExtension_FullRangeVideo, @(seqHeader->color_config.color_range == 1));
    SET_EXTENSION(kCMFormatDescriptionExtension_FieldCount, @(1));

    switch (seqHeader->color_config.chroma_sample_position) {
        case 1:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_ChromaLocationTopField,
                                kCMFormatDescriptionChromaLocation_Left);
            break;
        case 2:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_ChromaLocationTopField,
                                kCMFormatDescriptionChromaLocation_TopLeft);
            break;
        default:
            break;
    }

    NSData *av1Config = [self av1CodecConfigurationBoxForFrame:frameData];
    if (av1Config != nil) {
        extensions[(__bridge NSString *)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = @{
            @"av1C": av1Config,
        };
    }
    extensions[@"BitsPerComponent"] = @(bitstreamCtx->bit_depth);

    CMVideoFormatDescriptionRef av1FormatDesc = NULL;
    OSStatus status = CMVideoFormatDescriptionCreate(kCFAllocatorDefault,
                                                     kCMVideoCodecType_AV1,
                                                     bitstreamCtx->frame_width,
                                                     bitstreamCtx->frame_height,
                                                     (__bridge CFDictionaryRef)extensions,
                                                     &av1FormatDesc);
    if (status != noErr) {
        Log(LOG_E, @"Failed to create AV1 format description: %d", (int)status);
        av1FormatDesc = NULL;
    }

#undef SET_EXTENSION
#undef SET_CFSTR_EXTENSION

    ff_cbs_fragment_free(&cbsFrag);
    ff_cbs_close(&cbsCtx);
    return av1FormatDesc;
}

- (void)updateBufferForRange:(CMBlockBufferRef)frameBuffer dataBlock:(CMBlockBufferRef)dataBuffer offset:(int)offset length:(int)nalLength
{
    OSStatus status;

    if ((_dolbyVisionGeneratedMetadata || _dolbyVisionBaseLayerFallback || _dolbyVisionAwaitingRpu) &&
        (videoFormat & VIDEO_FORMAT_MASK_H265)) {
        // Profile 8.x RPU is an HEVC UNSPEC 62 NAL. The base HEVC decoder
        // must not be handed that NAL when Apple is generating metadata from
        // the decoded IOSurface instead of consuming the compressed dvh1 path.
        uint8_t nalHeader[2] = { 0, 0 };
        if (nalLength >= NALU_START_PREFIX_SIZE + sizeof(nalHeader) &&
            CMBlockBufferCopyDataBytes(dataBuffer,
                                       offset + NALU_START_PREFIX_SIZE,
                                       sizeof(nalHeader),
                                       nalHeader) == noErr &&
            ((nalHeader[0] >> 1) & 0x3F) == 62) {
            if (_dolbyVisionAwaitingRpu && !_dolbyVisionRpuObserved) {
                _dolbyVisionRpuObserved = YES;
            }
            return;
        }
    }

    if (_dynamicDolbyVision && (videoFormat & VIDEO_FORMAT_MASK_H265)) {
        // A NAL unit never ends in a zero byte: zeros before the next start code
        // belong to the byte stream (a four-byte start code leaves one behind).
        // The Dolby Vision decoder reads the RPU relative to the end of its NAL,
        // so do not hand it that padding.
        int trimmedZeros = 0;
        while (nalLength - trimmedZeros > NALU_START_PREFIX_SIZE + 2) {
            uint8_t lastByte = 0xFF;
            if (CMBlockBufferCopyDataBytes(dataBuffer, offset + nalLength - trimmedZeros - 1, 1, &lastByte) != noErr ||
                lastByte != 0) {
                break;
            }
            trimmedZeros++;
        }
        nalLength -= trimmedZeros;

        if (_dolbyVisionNalLogBudget > 0) {
            _dolbyVisionNalLogBudget--;
            const int payloadLength = nalLength - NALU_START_PREFIX_SIZE;
            uint8_t head[6] = { 0 };
            uint8_t tail[4] = { 0 };
            const int headLength = payloadLength < 6 ? payloadLength : 6;
            const int tailLength = payloadLength < 4 ? payloadLength : 4;
            if (headLength > 0) {
                CMBlockBufferCopyDataBytes(dataBuffer, offset + NALU_START_PREFIX_SIZE, headLength, head);
            }
            if (tailLength > 0) {
                CMBlockBufferCopyDataBytes(dataBuffer, offset + nalLength - tailLength, tailLength, tail);
            }
            Log(LOG_I, @"[hdr] Dolby Vision sample NAL: type=%d length=%d trimmedZeros=%d head=%02x%02x%02x%02x%02x%02x tail=%02x%02x%02x%02x",
                (head[0] >> 1) & 0x3F, payloadLength, trimmedZeros,
                head[0], head[1], head[2], head[3], head[4], head[5],
                tail[0], tail[1], tail[2], tail[3]);
        }
    }

    size_t oldOffset = CMBlockBufferGetDataLength(frameBuffer);

    // Append a 4 byte buffer to the frame block for the length prefix
    status = CMBlockBufferAppendMemoryBlock(frameBuffer, NULL,
                                            NAL_LENGTH_PREFIX_SIZE,
                                            kCFAllocatorDefault, NULL, 0,
                                            NAL_LENGTH_PREFIX_SIZE, 0);
    if (status != noErr) {
        Log(LOG_E, @"CMBlockBufferAppendMemoryBlock failed: %d", (int)status);
        return;
    }

    // Write the length prefix to the new buffer
    const int dataLength = nalLength - NALU_START_PREFIX_SIZE;
    const uint8_t lengthBytes[] = {(uint8_t)(dataLength >> 24), (uint8_t)(dataLength >> 16),
        (uint8_t)(dataLength >> 8), (uint8_t)dataLength};
    status = CMBlockBufferReplaceDataBytes(lengthBytes, frameBuffer,
                                           oldOffset, NAL_LENGTH_PREFIX_SIZE);
    if (status != noErr) {
        Log(LOG_E, @"CMBlockBufferReplaceDataBytes failed: %d", (int)status);
        return;
    }

    // Attach the data buffer to the frame buffer by reference
    status = CMBlockBufferAppendBufferReference(frameBuffer, dataBuffer, offset + NALU_START_PREFIX_SIZE, dataLength, 0);
    if (status != noErr) {
        Log(LOG_E, @"CMBlockBufferAppendBufferReference failed: %d", (int)status);
        return;
    }
}

- (int)submitDecodeUnit:(void *)du_void {
    [_decodeSubmitLock lock];
    // After -stop there is no decoder to feed; the frame is simply dropped.
    int result = _decoderStopped ? DR_OK : [self submitDecodeUnitLocked:du_void];
    [_decodeSubmitLock unlock];
    return result;
}

- (int)submitDecodeUnitLocked:(void *)du_void {
    if (_firstDecodeInputMs == 0) _firstDecodeInputMs = LiGetMillis();
    PDECODE_UNIT unit = (PDECODE_UNIT)du_void;
    if (!self.directSubmission || unit == NULL) return [self submitDecodeUnitPayload:du_void];
    const uint64_t now = LiGetMillis();
    @synchronized (self) {
        if (_activeWndVideoStats.measurementStartTimestamp == 0) _activeWndVideoStats.measurementStartTimestamp = now;
        if (now - _activeWndVideoStats.measurementStartTimestamp >= 1000) {
            double seconds = (double)(now - _activeWndVideoStats.measurementStartTimestamp) / 1000.0;
            _activeWndVideoStats.totalFps = _activeWndVideoStats.totalFrames / seconds;
            _activeWndVideoStats.receivedFps = _activeWndVideoStats.receivedFrames / seconds;
            _activeWndVideoStats.decodedFps = _activeWndVideoStats.decodedFrames / seconds;
            _activeWndVideoStats.renderedFps = _activeWndVideoStats.renderedFrames / seconds;
            _activeWndVideoStats.jitterMs = _jitterMsEstimate;
            [self applyRenderPacingMetricsToStats:&_activeWndVideoStats];
            _activeWndVideoStats.lastUpdatedTimestamp = now;
            _videoStats = _activeWndVideoStats;
            memset(&_activeWndVideoStats, 0, sizeof(_activeWndVideoStats));
            _activeWndVideoStats.measurementStartTimestamp = now;
        }
        if (_lastFrameNumber != 0 && unit->frameNumber > _lastFrameNumber + 1) {
            unsigned missing = unit->frameNumber - _lastFrameNumber - 1;
            _activeWndVideoStats.networkDroppedFrames += missing;
            _activeWndVideoStats.totalFrames += missing;
        }
        _lastFrameNumber = unit->frameNumber;
        _activeWndVideoStats.receivedFrames++;
        [self noteReceivedFrameFps];
        _activeWndVideoStats.totalFrames++;
        _activeWndVideoStats.receivedBytes += unit->fullLength > 0 ? unit->fullLength : 0;
        if (_lastFrameReceiveTimeMs != 0 && _lastFramePresentationTimeMs != 0) {
            int64_t arrival = (int64_t)(unit->receiveTimeMs - _lastFrameReceiveTimeMs);
            int64_t nominal = (int64_t)unit->presentationTimeMs - (int64_t)_lastFramePresentationTimeMs;
            _jitterMsEstimate += ((float)llabs(arrival - nominal) - _jitterMsEstimate) / 16.0f;
        }
        _lastFrameReceiveTimeMs = unit->receiveTimeMs;
        _lastFramePresentationTimeMs = unit->presentationTimeMs;
        if (unit->frameHostProcessingLatency != 0) {
            _activeWndVideoStats.totalHostProcessingLatency += unit->frameHostProcessingLatency;
            _activeWndVideoStats.framesWithHostProcessingLatency++;
        }
    }
    int result = [self submitDecodeUnitPayload:du_void];
    @synchronized (self) {
        _activeWndVideoStats.totalDecodeTime += LiGetMillis() - now;
        if (result == DR_OK && ![self usesDecompressionSession]) {
            _activeWndVideoStats.decodedFrames++;
            if (_av1SoftwareDecoder == nil) [self noteDecodedFrameFps];
            if ([self displayLayerReadyForDisplay]) [self recordRenderedFrameSampleAtTimeMs:LiGetMillis() enqueueTimeMs:unit->enqueueTimeMs];
        }
    }
    return result;
}

- (int)submitDecodeUnitPayload:(void *)du_void {
    PDECODE_UNIT decodeUnit = (PDECODE_UNIT)du_void;
    int offset = 0;
    int ret;

    // Fallback to standard malloc to avoid potential pool/locking issues
    unsigned char* data = (unsigned char*) malloc(decodeUnit->fullLength);
    if (data == NULL) {
        return DR_NEED_IDR;
    }

    PLENTRY entry = decodeUnit->bufferList;
    while (entry != NULL) {
        if (entry->bufferType != BUFFER_TYPE_PICDATA) {
            ret = [self submitDecodeBuffer:(unsigned char*)entry->data
                                    length:entry->length
                                bufferType:entry->bufferType
                                 frameType:decodeUnit->frameType
                                       pts:decodeUnit->presentationTimeMs
                               frameNumber:decodeUnit->frameNumber
                            enqueueTimeMs:decodeUnit->enqueueTimeMs];
            if (ret != DR_OK) {
                free(data);
                return ret;
            }
        }
        else {
            memcpy(&data[offset], entry->data, entry->length);
            offset += entry->length;
        }

        entry = entry->next;
    }

    // Standard submission - renderer takes ownership and will free()
    return [self submitDecodeBuffer:data
                             length:offset
                         bufferType:BUFFER_TYPE_PICDATA
                          frameType:decodeUnit->frameType
                                pts:decodeUnit->presentationTimeMs
                        frameNumber:decodeUnit->frameNumber
                     enqueueTimeMs:decodeUnit->enqueueTimeMs];
}

// Legacy entry point
- (int)submitDecodeBuffer:(unsigned char *)data length:(int)length bufferType:(int)bufferType frameType:(int)frameType pts:(unsigned int)pts {
    return [self submitDecodeBuffer:data
                             length:length
                         bufferType:bufferType
                          frameType:frameType
                                pts:pts
                        frameNumber:0
                     enqueueTimeMs:0
                        blockSource:NULL];
}

- (int)submitDecodeBuffer:(unsigned char *)data
                   length:(int)length
               bufferType:(int)bufferType
                frameType:(int)frameType
                      pts:(unsigned int)pts
              frameNumber:(uint32_t)frameNumber
            enqueueTimeMs:(uint64_t)enqueueTimeMs
{
    return [self submitDecodeBuffer:data
                             length:length
                         bufferType:bufferType
                          frameType:frameType
                                pts:pts
                        frameNumber:frameNumber
                     enqueueTimeMs:enqueueTimeMs
                        blockSource:NULL];
}

// This function must free data for bufferType == BUFFER_TYPE_PICDATA (if blockSource is NULL)
// AV1 without a hardware decoder: the frame is decoded here, on the thread that delivers it,
// and the picture goes the way a hardware decoded one does. Takes ownership of data, like the
// caller.
- (int)submitAV1FrameToSoftwareDecoder:(unsigned char *)data
                                length:(int)length
                           frameNumber:(uint32_t)frameNumber
                         enqueueTimeMs:(uint64_t)enqueueTimeMs
                           blockSource:(CMBlockBufferCustomBlockSource *)blockSource
{
    if (_av1SoftwareDecoder == nil) {
        _av1SoftwareDecoder = [[MLAV1SoftwareDecoder alloc] initWithFrameRate:self.frameRate];
        _av1FrameDelayLogged = NO;
    }

    const int64_t tag = _av1NextTag++;
    _av1PendingContexts[tag % 16] = (MLDecodeFrameContext){ .enqueueTimeMs = enqueueTimeMs, .frameNumber = frameNumber };

    int decodeError = 0;
    int64_t shownTag = tag;
    CVPixelBufferRef frame = [_av1SoftwareDecoder copyDecodedFrame:data
                                                            length:(size_t)length
                                                               tag:tag
                                                            tagOut:&shownTag
                                                             error:&decodeError];
    if (blockSource != NULL && blockSource->FreeBlock != NULL) {
        blockSource->FreeBlock(blockSource->refCon, data, length);
    } else {
        free(data);
    }
    if (!_av1FrameDelayLogged && _av1SoftwareDecoder.frameDelay > 0) {
        _av1FrameDelayLogged = YES;
        Log(LOG_I, @"[video] AV1 is decoded in software: dav1d %@, %d threads (this Mac has no AV1 hardware decoder)",
            MLAV1SoftwareDecoder.libraryVersion, _av1SoftwareDecoder.threadCount);
    }

    if (frame == NULL) {
        if (decodeError == 0) {
            // No picture ready yet: with several frames at a time the first ones come later.
            return DR_OK;
        }
        _av1SoftwareDecodeFailures++;
        if (_av1SoftwareDecodeFailures <= 5 || (_av1SoftwareDecodeFailures % 100) == 0) {
            Log(LOG_W, @"[video] AV1 software decoding failed: %d (failures=%llu); asking for a key frame",
                decodeError, (unsigned long long)_av1SoftwareDecodeFailures);
        }
        // A new decoder for the key frame: it sizes itself by what the stream is then.
        _av1SoftwareDecoder = nil;
        return DR_NEED_IDR;
    }

    @synchronized (self) { self->_activeWndVideoStats.decodedFrames++; }
    [self noteDecodedFrameFps];
    MLDecodeFrameContext frameContext = _av1PendingContexts[((shownTag % 16) + 16) % 16];
    if (_activeRendererMode == MLActiveVideoRendererModeEnhanced || _activeRendererMode == MLActiveVideoRendererModeNative) {
        [self handleDecompressionOutput:frame
                   presentationTimeStamp:kCMTimeInvalid
                                duration:kCMTimeInvalid
                            frameContext:&frameContext];
    } else {
        // The mode that hands compressed frames to the display layer: here it gets pictures.
        [self enqueueDecodedImageBuffer:frame
                   presentationTimeStamp:kCMTimeInvalid
                                duration:kCMTimeInvalid
                            frameContext:&frameContext];
    }
    CVPixelBufferRelease(frame);
    return DR_OK;
}

- (int)submitDecodeBuffer:(unsigned char *)data
                   length:(int)length
               bufferType:(int)bufferType
                frameType:(int)frameType
                      pts:(unsigned int)pts
              frameNumber:(uint32_t)frameNumber
           enqueueTimeMs:(uint64_t)enqueueTimeMs
              blockSource:(CMBlockBufferCustomBlockSource *)blockSource
{
    OSStatus status;

    if (_firstDecodeInputMs == 0) _firstDecodeInputMs = LiGetMillis();
    if (bufferType != BUFFER_TYPE_PICDATA) {
        if (bufferType == BUFFER_TYPE_VPS) {
            Log(LOG_D, @"Got VPS");
            vpsData = [NSData dataWithBytes:&data[FRAME_START_PREFIX_SIZE] length:length - FRAME_START_PREFIX_SIZE];
            waitingForVps = false;

            // We got a new VPS so wait for a new SPS to match it
            waitingForSps = true;
        }
        else if (bufferType == BUFFER_TYPE_SPS) {
            Log(LOG_D, @"Got SPS");
            spsData = [NSData dataWithBytes:&data[FRAME_START_PREFIX_SIZE] length:length - FRAME_START_PREFIX_SIZE];
            waitingForSps = false;

            // We got a new SPS so wait for a new PPS to match it
            waitingForPps = true;
        } else if (bufferType == BUFFER_TYPE_PPS) {
            Log(LOG_D, @"Got PPS");
            ppsData = [NSData dataWithBytes:&data[FRAME_START_PREFIX_SIZE] length:length - FRAME_START_PREFIX_SIZE];
            waitingForPps = false;
        }

        // See if we've got all the parameter sets we need for our video format
        if ([self readyForPictureData]) {
            int dynamicHdr = LiGetNegotiatedDynamicHdrFormat();
            if (formatDesc != NULL && videoFormat == _configuredVideoFormat && dynamicHdr == _configuredDynamicHdr &&
                !_dolbyVisionSwitchPending &&
                (_configuredVPSData == vpsData || [_configuredVPSData isEqualToData:vpsData]) &&
                [_configuredSPSData isEqualToData:spsData] && [_configuredPPSData isEqualToData:ppsData]) return DR_OK;

            if (formatDesc != nil) {
                CFRelease(formatDesc);
                formatDesc = nil;
            }
            if (_baseHEVCFormatDesc != NULL) {
                CFRelease(_baseHEVCFormatDesc);
                _baseHEVCFormatDesc = NULL;
            }
            _dynamicDolbyVision = NO;
            _dynamicDolbyVisionProfile = 0;
            [self teardownDolbyVisionMetadataSession];

            if (videoFormat & VIDEO_FORMAT_MASK_H264) {
                const uint8_t* const parameterSetPointers[] = { [spsData bytes], [ppsData bytes] };
                const size_t parameterSetSizes[] = { [spsData length], [ppsData length] };

                Log(LOG_D, @"Constructing new H264 format description");
                status = CMVideoFormatDescriptionCreateFromH264ParameterSets(kCFAllocatorDefault,
                                                                             2, /* count of parameter sets */
                                                                             parameterSetPointers,
                                                                             parameterSetSizes,
                                                                             NAL_LENGTH_PREFIX_SIZE,
                                                                             &formatDesc);
                if (status != noErr) {
                    Log(LOG_E, @"Failed to create H264 format description: %d", (int)status);
                    formatDesc = NULL;
                }
            }
            else {
                const uint8_t* const parameterSetPointers[] = { [vpsData bytes], [spsData bytes], [ppsData bytes] };
                const size_t parameterSetSizes[] = { [vpsData length], [spsData length], [ppsData length] };

                Log(LOG_I, @"Constructing new HEVC format description");

                // Always build the ordinary HEVC description first. It contains
                // the legal hvcC decoder configuration record that must also be
                // present in a Dolby Vision dvh1 description.
                status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(kCFAllocatorDefault,
                                                                             3,
                                                                             parameterSetPointers,
                                                                             parameterSetSizes,
                                                                             NAL_LENGTH_PREFIX_SIZE,
                                                                             nil,
                                                                             &_baseHEVCFormatDesc);
                if (status == noErr && _baseHEVCFormatDesc != NULL) {
                    formatDesc = (CMVideoFormatDescriptionRef)CFRetain(_baseHEVCFormatDesc);
                } else {
                    Log(LOG_E, @"Failed to create base HEVC format description: %d", (int)status);
                    _baseHEVCFormatDesc = NULL;
                    formatDesc = NULL;
                }

                int negotiatedDynamicHdr = LiGetNegotiatedDynamicHdrFormat();
                BOOL wantsDolbyVision = negotiatedDynamicHdr == DYNAMIC_HDR_FORMAT_DOLBY_VISION_PROFILE_81 ||
                                        negotiatedDynamicHdr == DYNAMIC_HDR_FORMAT_DOLBY_VISION_PROFILE_84;
                if (formatDesc != NULL && wantsDolbyVision && !_dolbyVisionBaseLayerFallback && !_dolbyVisionRpuObserved) {
                    // No RPU yet: the Dolby Vision decoder rejects pictures without
                    // one, so decode the HDR10 base layer until the host starts
                    // sending it.
                    if (!_dolbyVisionAwaitingRpu) {
                        _dolbyVisionAwaitingRpu = YES;
                        _dolbyVisionFramesBeforeRpu = 0;
                        Log(LOG_I, @"[hdr] Dolby Vision negotiated; starting on the HDR10 base layer until the host sends the first RPU");
                    }
                } else {
                    _dolbyVisionAwaitingRpu = NO;
                }
                _dolbyVisionSwitchPending = NO;
                if (formatDesc != NULL && wantsDolbyVision && !_dolbyVisionBaseLayerFallback && _dolbyVisionRpuObserved) {
                    if (@available(macOS 15.0, *)) {
                        // The dvcC record identifies the single-layer profile:
                        // 8.1 uses a PQ base layer and 8.4 uses an HLG base
                        // layer. The hvcC record is copied from the base HEVC
                        // description above; omitting it makes Core Media reject
                        // the otherwise syntactically valid dvh1 description.
                        CFDictionaryRef baseExtensions = CMFormatDescriptionGetExtensions(_baseHEVCFormatDesc);
                        CFDictionaryRef baseAtoms = baseExtensions
                            ? CFDictionaryGetValue(baseExtensions, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
                            : NULL;
                        CFTypeRef hvcC = baseAtoms ? CFDictionaryGetValue(baseAtoms, CFSTR("hvcC")) : NULL;
                        CMVideoDimensions dimensions = CMVideoFormatDescriptionGetDimensions(_baseHEVCFormatDesc);
                        uint8_t dvcCBytes[24];
                        uint8_t compatibility = negotiatedDynamicHdr == DYNAMIC_HDR_FORMAT_DOLBY_VISION_PROFILE_84 ? 4 : 1;
                        if (hvcC != NULL && DVBuildProfile8Configuration(dimensions.width, dimensions.height,
                                                                        self.frameRate, _streamBitrateKbps,
                                                                        compatibility, dvcCBytes)) {
                            NSDictionary *sampleDescriptionAtoms = @{
                                @"hvcC": (__bridge id)hvcC,
                                // Profiles 8 to 10 carry the record in a dvvC box; dvcC is for profiles up to 7.
                                @"dvvC": [NSData dataWithBytes:dvcCBytes length:sizeof(dvcCBytes)]
                            };
                            NSMutableDictionary *extensions = [NSMutableDictionary dictionary];
                            if (baseExtensions != NULL) {
                                NSArray<NSString *> *preservedKeys = @[
                                    (__bridge NSString *)kCMFormatDescriptionExtension_ColorPrimaries,
                                    (__bridge NSString *)kCMFormatDescriptionExtension_TransferFunction,
                                    (__bridge NSString *)kCMFormatDescriptionExtension_YCbCrMatrix,
                                    (__bridge NSString *)kCMFormatDescriptionExtension_FullRangeVideo,
                                    (__bridge NSString *)kCMFormatDescriptionExtension_FieldCount,
                                    (__bridge NSString *)kCMFormatDescriptionExtension_ChromaLocationTopField,
                                    (__bridge NSString *)kCMFormatDescriptionExtension_ChromaLocationBottomField,
                                ];
                                for (NSString *key in preservedKeys) {
                                    CFTypeRef value = CFDictionaryGetValue(baseExtensions, (__bridge CFStringRef)key);
                                    if (value != NULL) {
                                        extensions[key] = (__bridge id)value;
                                    }
                                }
                            }
                            extensions[(__bridge NSString *)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = sampleDescriptionAtoms;
                            extensions[(__bridge NSString *)kCMFormatDescriptionExtension_Depth] = @10;
                            extensions[@"BitsPerComponent"] = @10;

                            CMVideoFormatDescriptionRef dolbyFormatDesc = NULL;
                            status = CMVideoFormatDescriptionCreate(
                                kCFAllocatorDefault,
                                kCMVideoCodecType_DolbyVisionHEVC,
                                dimensions.width,
                                dimensions.height,
                                (__bridge CFDictionaryRef)extensions,
                                &dolbyFormatDesc);
                            if (status == noErr && dolbyFormatDesc != NULL) {
                                CFRelease(formatDesc);
                                formatDesc = dolbyFormatDesc;
                                _dynamicDolbyVision = YES;
                                _dolbyVisionNalLogBudget = 16;
                                _dynamicDolbyVisionProfile = negotiatedDynamicHdr == DYNAMIC_HDR_FORMAT_DOLBY_VISION_PROFILE_84 ? 84 : 81;
                                Log(LOG_I, @"[video] Dolby Vision decoder format: profile=%d level=%d configurationBytes=%zu dimensions=%dx%d",
                                    _dynamicDolbyVisionProfile, dvcCBytes[3] >> 3, sizeof(dvcCBytes), dimensions.width, dimensions.height);
                            } else {
                                Log(LOG_W, @"[video] Dolby Vision dvh1 format unavailable: status=%d; retaining HEVC base layer", (int)status);
                                if (dolbyFormatDesc != NULL) {
                                    CFRelease(dolbyFormatDesc);
                                }
                            }
                        } else {
                            Log(LOG_W, @"[video] Dolby Vision dvh1 format unavailable: base hvcC is missing");
                        }
                    }
                }
                if (formatDesc != NULL && wantsDolbyVision && !_dynamicDolbyVision && !_dolbyVisionAwaitingRpu) {
                    // Generated metadata does not preserve Foundation's authored
                    // RPU. Report and present the compatible base HDR honestly.
                    [self useDolbyVisionBaseLayerWithReason:@"Dolby configuration unsupported"];
                }
                if (status != noErr) {
                    // A failed Dolby wrapper must never discard the valid base
                    // HEVC description. Only the base construction above is a
                    // fatal format error.
                    if (formatDesc == NULL) {
                        Log(LOG_E, @"Failed to create HEVC format description: %d", (int)status);
                    }
                }
            }

            // The base hvc1 description's colour extensions come from the
            // bitstream VUI; the final one may be the dvh1 wrapper.
            _loggedDecodedBufferAttachments = NO;
            Log(LOG_I, @"[hdr] Format description rebuilt: final(%@) base(%@) dynamicHdr=%d dolbyVision=%d profile=%d baseLayerFallback=%d",
                MLFormatDescriptionSummary(formatDesc),
                (videoFormat & VIDEO_FORMAT_MASK_H265) ? MLFormatDescriptionSummary(_baseHEVCFormatDesc) : @"n/a",
                dynamicHdr,
                _dynamicDolbyVision ? 1 : 0,
                _dynamicDolbyVisionProfile,
                _dolbyVisionBaseLayerFallback ? 1 : 0);

            if ([self usesDecompressionSession]) {
                if (![self updateDecompressionSessionForFormatChange]) {
                    [self fallbackToCompatibilityRenderer];
                }
            }
            if (formatDesc != NULL) {
                _configuredVPSData = vpsData;
                _configuredSPSData = spsData;
                _configuredPPSData = ppsData;
                _configuredVideoFormat = videoFormat;
                _configuredDynamicHdr = dynamicHdr;
            }
        }

        // Data is NOT to be freed here. It's a direct usage of the caller's buffer.

        // No frame data to submit for these NALUs
        return DR_OK;
    }

    if ((videoFormat & VIDEO_FORMAT_MASK_AV1) && MLAV1SoftwareDecodeNeeded()) {
        return [self submitAV1FrameToSoftwareDecoder:data
                                              length:length
                                         frameNumber:frameNumber
                                       enqueueTimeMs:enqueueTimeMs
                                         blockSource:blockSource];
    }

    if ((videoFormat & VIDEO_FORMAT_MASK_AV1) && frameType != FRAME_TYPE_PFRAME) {
        if (formatDesc != nil) {
            CFRelease(formatDesc);
            formatDesc = nil;
        }

        NSData *fullFrameData = [NSData dataWithBytesNoCopy:data length:length freeWhenDone:NO];
        Log(LOG_I, @"Constructing new AV1 format description");
        formatDesc = [self createAV1FormatDescriptionForIDRFrame:fullFrameData];

        if ([self usesDecompressionSession] && formatDesc != NULL) {
            if (![self updateDecompressionSessionForFormatChange]) {
                [self fallbackToCompatibilityRenderer];
            }
        }
    }

    if (formatDesc == NULL) {
        // Can't decode if we haven't gotten our parameter sets yet
        free(data);
        return DR_NEED_IDR;
    }

    OSStatus outputError = atomic_exchange(&_decompressionOutputError, noErr);
    if (outputError != noErr) {
        Log(LOG_W, @"[video] Asynchronous video decoder error: %d", (int)outputError);
        if (_dynamicDolbyVision && [self useDolbyVisionBaseLayerWithReason:[NSString stringWithFormat:@"decode %d", (int)outputError]]) {
            if (![self createDecompressionSession]) [self fallbackToCompatibilityRenderer];
        }
        if (blockSource != NULL && blockSource->FreeBlock != NULL) {
            blockSource->FreeBlock(blockSource->refCon, data, length);
        } else {
            free(data);
        }
        return DR_NEED_IDR;
    }

    // Check for previous decoder errors before doing anything
    if (displayLayer && [self sampleBufferRenderingStatus] == AVQueuedSampleBufferRenderingStatusFailed) {
        Log(LOG_E, @"Display layer rendering failed: %@", [self sampleBufferRendererError]);

        // Recreate the display layer
        dispatch_sync(dispatch_get_main_queue(), ^{
            [self reinitializeDisplayLayer];
        });

        // Request an IDR frame to initialize the new decoder
        free(data);
        return DR_NEED_IDR;
    }

    // Now we're decoding actual frame data here
    CMBlockBufferRef frameBlockBuffer;
    CMBlockBufferRef dataBlockBuffer;

    if (blockSource != NULL) {
        status = CMBlockBufferCreateWithMemoryBlock(NULL, data, length, kCFAllocatorNull, blockSource, 0, length, 0, &dataBlockBuffer);
    } else {
        // Legacy path: uses kCFAllocatorDefault which calls free()
        status = CMBlockBufferCreateWithMemoryBlock(NULL, data, length, kCFAllocatorDefault, NULL, 0, length, 0, &dataBlockBuffer);
    }

    if (status != noErr) {
        Log(LOG_E, @"CMBlockBufferCreateWithMemoryBlock failed: %d", (int)status);
        if (blockSource != NULL) {
            blockSource->FreeBlock(NULL, data, length);
        } else {
            free(data);
        }
        return DR_NEED_IDR;
    }

    // From now on, CMBlockBuffer owns the data pointer and will free it when it's dereferenced

    status = CMBlockBufferCreateEmpty(NULL, 0, 0, &frameBlockBuffer);
    if (status != noErr) {
        Log(LOG_E, @"CMBlockBufferCreateEmpty failed: %d", (int)status);
        CFRelease(dataBlockBuffer);
        return DR_NEED_IDR;
    }

    if (videoFormat & (VIDEO_FORMAT_MASK_H264 | VIDEO_FORMAT_MASK_H265)) {
        int lastOffset = -1;
        for (int i = 0; i < length - FRAME_START_PREFIX_SIZE; i++) {
            // Search for a NALU
            if (data[i] == 0 && data[i+1] == 0 && data[i+2] == 1) {
                // It's the start of a new NALU
                if (lastOffset != -1) {
                    // We've seen a start before this so enqueue that NALU
                    [self updateBufferForRange:frameBlockBuffer dataBlock:dataBlockBuffer offset:lastOffset length:i - lastOffset];
                }

                lastOffset = i;
            }
        }

        if (lastOffset != -1) {
            // Enqueue the remaining data
            [self updateBufferForRange:frameBlockBuffer dataBlock:dataBlockBuffer offset:lastOffset length:length - lastOffset];
        }
    } else {
        status = CMBlockBufferAppendBufferReference(frameBlockBuffer, dataBlockBuffer, 0, length, 0);
        if (status != noErr) {
            Log(LOG_E, @"CMBlockBufferAppendBufferReference failed: %d", (int)status);
            CFRelease(dataBlockBuffer);
            CFRelease(frameBlockBuffer);
            return DR_NEED_IDR;
        }
    }

    // From now on, CMBlockBuffer owns the data pointer and will free it when it's dereferenced

    CMSampleBufferRef sampleBuffer;

    CMSampleTimingInfo sampleTiming = {
        .duration = self.frameRate > 0 ? CMTimeMake(1, self.frameRate) : kCMTimeInvalid,
        .presentationTimeStamp = CMTimeMake(pts, 1000),
        .decodeTimeStamp = kCMTimeInvalid,
    };

    status = CMSampleBufferCreate(kCFAllocatorDefault,
                                  frameBlockBuffer,
                                  true, NULL,
                                  NULL, formatDesc, 1, 1,
                                  &sampleTiming, 0, NULL,
                                  &sampleBuffer);
    if (status != noErr) {
        Log(LOG_E, @"CMSampleBufferCreate failed: %d", (int)status);
        CFRelease(dataBlockBuffer);
        CFRelease(frameBlockBuffer);
        return DR_NEED_IDR;
    }

//    TODO: Make P3 color work
//    CVBufferRemoveAttachment(frame, kCVImageBufferCGColorSpaceKey);
//    CVBufferSetAttachment(frame, kCVImageBufferCGColorSpaceKey, CGColorSpaceCreateWithName([NSScreen.mainScreen canRepresentDisplayGamut:NSDisplayGamutP3] ? kCGColorSpaceDisplayP3 : kCGColorSpaceSRGB), kCVAttachmentMode_ShouldPropagate);

    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, YES);
    CFMutableDictionaryRef dict = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);

    CFDictionarySetValue(dict, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
    CFDictionarySetValue(dict, kCMSampleAttachmentKey_IsDependedOnByOthers, kCFBooleanTrue);

    if (@available(macOS 13.0, *)) {
        CFTypeRef hdr10PlusData = CFDictionaryGetValue(
            dict, kCMSampleAttachmentKey_HDR10PlusPerFrameData);
        if (hdr10PlusData != NULL &&
            CFGetTypeID(hdr10PlusData) == CFDataGetTypeID() &&
            !_hdr10PlusMetadataObserved) {
            _hdr10PlusMetadataObserved = YES;
            Log(LOG_I, @"[video] HDR10+ per-frame metadata is present on the compressed sample");
        }
    }

    if (frameType == FRAME_TYPE_PFRAME) {
        // P-frame
        CFDictionarySetValue(dict, kCMSampleAttachmentKey_NotSync, kCFBooleanTrue);
        CFDictionarySetValue(dict, kCMSampleAttachmentKey_DependsOnOthers, kCFBooleanTrue);
    } else {
        // I-frame
        CFDictionarySetValue(dict, kCMSampleAttachmentKey_NotSync, kCFBooleanFalse);
        CFDictionarySetValue(dict, kCMSampleAttachmentKey_DependsOnOthers, kCFBooleanFalse);
    }

    // Enqueue the next frame
    if ([self usesDecompressionSession]) {
        if (_decompressionSession) {
            VTDecodeFrameFlags decodeFlags = kVTDecodeFrame_EnableAsynchronousDecompression |
                                             kVTDecodeFrame_1xRealTimePlayback;
            VTDecodeInfoFlags infoFlags = 0;
            MLDecodeFrameContext *frameContext = NULL;
            if (_activeRendererMode == MLActiveVideoRendererModeEnhanced || _activeRendererMode == MLActiveVideoRendererModeNative) {
                frameContext = malloc(sizeof(*frameContext));
                if (frameContext != NULL) {
                    frameContext->enqueueTimeMs = enqueueTimeMs;
                    frameContext->frameNumber = frameNumber;
                }
            }
            status = VTDecompressionSessionDecodeFrame(_decompressionSession,
                                                       sampleBuffer,
                                                       decodeFlags,
                                                       frameContext,
                                                       &infoFlags);
            if (status != noErr) {
                if (frameContext != NULL) {
                    free(frameContext);
                }
                Log(LOG_W, @"VTDecompressionSessionDecodeFrame failed: %d infoFlags=0x%x",
                    (int)status,
                    (unsigned int)infoFlags);
                if (_dynamicDolbyVision && [self useDolbyVisionBaseLayerWithReason:[NSString stringWithFormat:@"decode submission %d", (int)status]]) {
                    if (![self createDecompressionSession]) [self fallbackToCompatibilityRenderer];
                    status = DR_NEED_IDR;
                } else {
                    [self fallbackToCompatibilityRenderer];
                    [self enqueueSampleBufferForDisplay:sampleBuffer];
                    status = noErr;
                }
            }
        } else {
            [self fallbackToCompatibilityRenderer];
            [self enqueueSampleBufferForDisplay:sampleBuffer];
        }
    } else {
        [self enqueueSampleBufferForDisplay:sampleBuffer];
    }

    // Dereference the buffers
    CFRelease(dataBlockBuffer);
    CFRelease(frameBlockBuffer);
    CFRelease(sampleBuffer);

    if (_dolbyVisionAwaitingRpu) {
        if (!_dolbyVisionRpuObserved) {
            _dolbyVisionFramesBeforeRpu++;
        } else if (!_dolbyVisionSwitchPending) {
            _dolbyVisionSwitchPending = YES;
            Log(LOG_I, @"[hdr] Dolby Vision RPU first seen after %llu base-layer frames; requesting a key frame to switch to the Dolby Vision decoder",
                (unsigned long long)_dolbyVisionFramesBeforeRpu);
            status = DR_NEED_IDR;
        }
    }

    return status == DR_NEED_IDR ? DR_NEED_IDR : DR_OK;
}

@end
