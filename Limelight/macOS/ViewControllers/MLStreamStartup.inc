// Clears the startup loading indicator. Main thread only.
- (void)finishWaitingForFirstRenderedFrameVia:(NSString *)source {
    self.waitingForFirstRenderedFrame = NO;
    self.streamView.statusText = nil;
    [self bringStreamControlsToFront];
    [self requestStreamMenuEntrypointsVisibilityUpdate];
    if (!source) {
        Log(LOG_I, @"[diag] Cleared loading indicator after GPU completion without a display timestamp");
        return;
    }
    Log(LOG_I, @"[diag] First rendered frame observed via %@, clearing loading indicator", source);
    [self logStartupSummary];
}

// One line that says where the time from click to first frame went. The stages are
// contiguous, so beforeRequest + hostLaunch + replyToConnect + connectToFirstVideo +
// firstVideoToFrame add up to the total. connectToFirstVideo covers the RTSP handshake and
// the host starting its encoder, and counts as host time although it includes a little
// client decoder setup. indicator is the extra delay until the loading indicator was cleared
// and is not part of the total. Logged once per stream attempt; main thread only.
- (void)logStartupSummary {
    if (self.startupSummaryLogged) {
        return;
    }
    self.startupSummaryLogged = YES;

    StreamConfiguration *config = self.streamMan.streamConfiguration;
    VideoDecoderRenderer *renderer = self.streamMan.connection.renderer;
    if (config == nil || renderer == nil || config.startupBeginMs == 0) {
        return;
    }

    uint64_t (^span)(uint64_t, uint64_t) = ^uint64_t(uint64_t from, uint64_t to) {
        return (from != 0 && to >= from) ? to - from : 0;
    };
    const uint64_t presentedMs = renderer.firstFramePresentedMs != 0 ? renderer.firstFramePresentedMs : LiGetMillis();
    const uint64_t beforeRequest = span(config.startupBeginMs, config.startupRequestMs);
    const uint64_t hostLaunch = span(config.startupRequestMs, config.startupReplyMs);
    const uint64_t replyToConnect = span(config.startupReplyMs, config.startupConnectMs);
    const uint64_t connectToFirstVideo = span(config.startupConnectMs, renderer.firstDecodeInputMs);
    const uint64_t firstVideoToFrame = span(renderer.firstDecodeInputMs, presentedMs);
    const uint64_t indicator = span(presentedMs, LiGetMillis());
    Log(LOG_I, @"[startup] first frame after %llums: beforeRequest=%llums hostLaunch=%llums replyToConnect=%llums connectToFirstVideo=%llums firstVideoToFrame=%llums indicator=%llums (client≈%llums host≈%llums)",
        (unsigned long long)span(config.startupBeginMs, presentedMs),
        (unsigned long long)beforeRequest,
        (unsigned long long)hostLaunch,
        (unsigned long long)replyToConnect,
        (unsigned long long)connectToFirstVideo,
        (unsigned long long)firstVideoToFrame,
        (unsigned long long)indicator,
        (unsigned long long)(beforeRequest + replyToConnect + firstVideoToFrame),
        (unsigned long long)(hostLaunch + connectToFirstVideo));
}

// The renderer reports its first rendered frame the moment it happens, so the indicator does
// not have to wait for the next tick of the startup poll below (which stays as the fallback).
- (void)handleFirstFramePresentedForGeneration:(NSUInteger)generation {
    if (!self.waitingForFirstRenderedFrame || self.activeStreamGeneration != generation) {
        return;
    }

    if (self.streamMan.connection.renderer.hasPresentedVideo) {
        [self finishWaitingForFirstRenderedFrameVia:@"renderer notification"];
    }
}

- (void)scheduleInitialRenderedFrameCheckForGeneration:(NSUInteger)generation remainingAttempts:(NSUInteger)remainingAttempts {
    if (!self.waitingForFirstRenderedFrame || self.activeStreamGeneration != generation) {
        return;
    }

    VideoDecoderRenderer *renderer = self.streamMan.connection.renderer;
    BOOL presented = renderer.hasPresentedVideo;
    if (presented || renderer.canDismissMetalStartupOverlay) {
        [self finishWaitingForFirstRenderedFrameVia:presented ? @"startup poll" : nil];
        return;
    }

    if (remainingAttempts == 0) {
        return;
    }

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }

        [strongSelf scheduleInitialRenderedFrameCheckForGeneration:generation remainingAttempts:remainingAttempts - 1];
    });
}
