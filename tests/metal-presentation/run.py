"""Startup cover is one-shot. GPU completion alone is never a rendered frame."""
from pathlib import Path
import subprocess, tempfile

root = Path(__file__).resolve().parents[2] / 'Limelight'
controllers = root / 'macOS/ViewControllers'
s = (controllers / 'StreamViewController.m').read_text()
d = (controllers / 'StreamViewController+Diagnostics.m').read_text()
first = s.index('if (!self.startupStatusShown) {')
block = s[first:s.index('\n    }', first)]
assert 'self.startupStatusShown = YES;' in block and 'statusText = @"Starting"' in block
assert s.count('statusText = @"Starting"') == 1 and s.count('self.startupStatusShown =') == 1
s = (controllers / 'MLStreamStartup.inc').read_text()
finish = s.split('- (void)finishWaitingForFirstRenderedFrameVia:', 1)[1].split('\n}', 1)[0]
for action in ('waitingForFirstRenderedFrame = NO', 'statusText = nil',
               'bringStreamControlsToFront', 'requestStreamMenuEntrypointsVisibilityUpdate'):
    assert action in finish, action
assert 'finishWaitingForFirstRenderedFrameVia:' in d
poll = s.split('- (void)scheduleInitialRenderedFrameCheckForGeneration:', 1)[1].split('\n}', 1)[0]
assert 'activeStreamGeneration != generation' in poll and 'statusText = nil' not in poll
assert 'canDismissMetalStartupOverlay' in poll and 'finishWaitingForFirstRenderedFrameVia:' in poll
print('PASS: one startup cover, common completion and stale poll guard')
with tempfile.TemporaryDirectory() as tmp:
    print('Compiling clock.c with clang -std=c11')
    exe = Path(tmp) / 'clock'
    subprocess.run(['clang', '-std=c11', '-Wall', '-Werror', '-I', root / 'Stream',
                    Path(__file__).with_name('clock.c'), '-o', exe], check=True)
    subprocess.run([exe], check=True)
    print('Compiling callbacks.m with clang -fobjc-arc')
    subprocess.run(['clang', '-fobjc-arc', '-Wall', '-Werror', '-I', root / 'Stream',
                    Path(__file__).with_name('callbacks.m'), '-framework', 'Foundation',
                    '-framework', 'QuartzCore', '-o', exe], check=True)
    subprocess.run([exe], check=True)
