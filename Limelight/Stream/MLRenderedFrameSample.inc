// VideoDecoderRenderer implementation. Estimated samples update statistics only.
- (void)recordRenderedFrameSampleAtTimeMs:(uint64_t)renderSampleNowMs
                            enqueueTimeMs:(uint64_t)enqueueTimeMs
                 presentationTimeSeconds:(double)presentationTimeSeconds estimated:(BOOL)estimated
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

        if (!estimated && _firstFramePresentedMs == 0) {
            _firstFramePresentedMs = LiGetMillis();
            firstFrameHandler = self.firstFramePresentedHandler;
            self.firstFramePresentedHandler = nil;
        }
    }
    if (firstFrameHandler != nil) {
        firstFrameHandler();
    }
}
