"""Exercise production close methods against a deterministic Foundation window model."""
from pathlib import Path
import subprocess,tempfile,sys
root=Path(__file__).resolve().parents[2]
s=(root/'Limelight/macOS/ViewControllers/StreamViewController.m').read_text()
w=(root/'Limelight/macOS/ViewControllers/StreamViewController+WindowModes.m').read_text()
close=s[s.index('@implementation ClientWindow'):s.index('static NSScreen *MLScreenContainingMouseLocation')]
life=s[s.index('- (void)tearDownPresentationWindowObservers {'):s.index('- (void)tearDownStreamLifecycleObserversAndTimers {')]
network=s[s.index('- (void)tearDownStreamLifecycleObserversAndTimers {'):]
network=network[:network.index('\n- (',5)]
for key in ['windowDidExitFullScreenNotification','windowDidEnterFullScreenNotification','windowWillCloseNotification']:
 assert key not in network, 'Network cleanup must not remove presentation observers'
start=s.index('        if ([weakSelf isOurWindowTheWindowInNotiifcation:note]) {')
end=s.index('            if (weakSelf.pendingWindowMode',start)
continuation=s[start:end]+'        }\n'
a=w.index('- (void)windowDidFailToExitFullScreen:');b=w.index('- (void)windowWillEnterFullScreen:',a)
failure=w[a:b]
request=w[w.index('- (void)requestSafeCloseOfStreamWindow {'):w.index('- (void)closeWindowFromMainQueueWithMessage:')]
start=s.index('        if ([weakSelf isOurWindowTheWindowInNotiifcation:note]) {', s.index('addObserverForName:NSWindowDidEnterFullScreenNotification'))
entry=s[start:s.index('            [weakSelf requestStreamMenuEntrypointsVisibilityUpdate];',start)]+'        }\n'
fixture=r'''
#import <Foundation/Foundation.h>
#include <assert.h>
// Separate the next main-queue turn from timeouts, without real Spaces or sleeps.
static NSMutableArray *nextTurn, *timeouts;
static void drain(NSMutableArray *queue) {
 while (queue.count) {
  void (^block)(void) = queue.firstObject;
  [queue removeObjectAtIndex:0];
  block();
 }
}
#define dispatch_async(queue, ...) [nextTurn addObject:[(__VA_ARGS__) copy]]
#define dispatch_after(when, queue, ...) [timeouts addObject:[(__VA_ARGS__) copy]]
#define NSWindowStyleMaskFullScreen (1UL << 14)
#define LOG_W 1
#define Log(...) ((void)0)
@class NSWindowController;
@interface NSViewController : NSObject
@end
@implementation NSViewController
@end
@interface NSWindow : NSObject
@property(weak) NSWindowController *windowController;
@property NSViewController *contentViewController;
@property(weak) id delegate;
@property BOOL excludedFromWindowsMenu;
@property BOOL ignoresMouseEvents;
@property double alphaValue;
@property BOOL visible;
@property int closes, toggles;
@property NSUInteger styleMask;
- (void)toggleFullScreen:(id)sender;
- (void)close;
- (void)makeKeyAndOrderFront:(id)sender;
@end
@implementation NSWindow
- (void)toggleFullScreen:(id)sender { self.toggles++; }
- (void)close { self.closes++; self.visible=NO; [[NSNotificationCenter defaultCenter] postNotificationName:@"willClose" object:self]; }
- (void)makeKeyAndOrderFront:(id)sender { self.visible=YES; }
@end
@interface NSWindowController : NSObject
@property NSWindow *window;
@end
@implementation NSWindowController
@end
@interface FakeApp : NSObject
@property int removals;
- (void)removeWindowsItem:(NSWindow *)window;
@end
@implementation FakeApp
- (void)removeWindowsItem:(NSWindow *)window { self.removals++; }
@end
static FakeApp *NSApp;
@protocol TestHID
- (void)releaseAllModifierKeys;
@end
@interface StreamViewController : NSViewController
@property id<TestHID> hidSupport;
@property NSWindowController *presentationWindowController;
@property BOOL pendingCloseWindowAfterFullscreenExit;
@property(weak) NSWindow *closeOnLateFullscreenExitWindow;
@property NSUInteger fullscreenCloseToken;
@property BOOL fullscreenTransitionInProgress;
@property BOOL stopped;
@property int stops;
@property int powerReleases;
@property int closeContinuations;
@property id windowDidExitFullScreenNotification;
@property id windowDidEnterFullScreenNotification;
@property id windowWillCloseNotification;
@property(weak) NSWindow *testWindow;
- (void)beginStopStreamIfNeededWithReason:(NSString *)reason;
- (void)allowDisplaySleep;
- (void)finishClosingStreamWindow:(NSWindow *)window;
- (BOOL)isOurWindowTheWindowInNotiifcation:(NSNotification *)note;
- (void)logCurrentWindowStateWithContext:(NSString *)context;
- (void)requestSafeCloseOfStreamWindow;
- (void)tearDownPresentationWindowObservers;
- (void)windowDidFailToExitFullScreen:(NSWindow *)window;
- (void)windowDidFailToEnterFullScreen:(NSWindow *)window;
- (void)recoverFullscreenClose:(NSWindow *)window timedOut:(BOOL)timedOut;
@end
@interface ClientWindow : NSWindow
@end
'''
impl=r'''
@implementation StreamViewController
- (void)beginStopStreamIfNeededWithReason:(NSString *)r { if (!self.stopped) { self.stopped=YES; self.stops++; } }
- (void)allowDisplaySleep { self.powerReleases++; }
- (BOOL)isOurWindowTheWindowInNotiifcation:(NSNotification *)n { return n.object==self.testWindow; }
- (void)logCurrentWindowStateWithContext:(NSString *)s {}
- (NSWindowController *)view { return self.presentationWindowController; }
- (void)uncaptureMouseWithCode:(NSString *)code reason:(NSString *)reason {}
- (void)teardownStreamMenuEntrypointsForClosingWindow:(NSWindow *)w {}
- (void)prepareStreamWindowForSafeClose:(NSWindow *)w { self.closeContinuations++; }
- (BOOL)isWindowFullscreen { return (self.view.window.styleMask & NSWindowStyleMaskFullScreen) != 0; }
- (void)didEnter:(NSNotification *)note {
 __weak typeof(self) weakSelf=self;
''' + entry + r'''
}
''' + request + r'''
'''+life+failure+'\n@end\n'
checks=r'''
static ClientWindow *create(StreamViewController **out) {
 ClientWindow *window=[ClientWindow new];StreamViewController *c=[StreamViewController new];NSWindowController *wc=[NSWindowController new];
 wc.window=window;window.windowController=wc;window.contentViewController=c;c.presentationWindowController=wc;c.testWindow=window;
 window.visible=YES;window.alphaValue=1;*out=c;return window;
}
static void observeExit(StreamViewController *c) {
 __weak StreamViewController *weakSelf=c;
 c.windowDidExitFullScreenNotification=[[NSNotificationCenter defaultCenter] addObserverForName:@"didExit" object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
'''+continuation+r'''
 }];
}
int main(void) { @autoreleasepool {
 NSApp=[FakeApp new];
 nextTurn=[NSMutableArray array];timeouts=[NSMutableArray array];
 __weak ClientWindow *deadWindow;__weak StreamViewController *deadController;
 @autoreleasepool {
  StreamViewController *c;ClientWindow *window=create(&c);deadWindow=window;deadController=c;
  [window close];assert(window.closes==1 && !window.visible && window.excludedFromWindowsMenu);
  assert(!window.contentViewController && !window.windowController.window && !c.presentationWindowController);
  assert(c.stops==1 && c.powerReleases==1);
 }
 assert(!deadWindow && !deadController);
 StreamViewController *c,*other;ClientWindow *window=create(&c),*live=create(&other);
 window.styleMask=NSWindowStyleMaskFullScreen;
 [c requestSafeCloseOfStreamWindow];drain(nextTurn);
 assert(window.toggles==1);
 c.fullscreenTransitionInProgress=YES;
 observeExit(c);
 // Network stop occurs before AppKit reports exit from the native fullscreen Space.
 [c beginStopStreamIfNeededWithReason:@"disconnect"];
 [[NSNotificationCenter defaultCenter] postNotificationName:@"didExit" object:live];assert(c.closeContinuations==0);
 window.styleMask=0;
 [[NSNotificationCenter defaultCenter] postNotificationName:@"didExit" object:window];
 drain(nextTurn);drain(timeouts);drain(nextTurn);
 assert(c.closeContinuations==1 && window.closes==1 && !window.visible);
 assert(c.windowDidExitFullScreenNotification==nil && c.stops==1);
 assert(live.visible && live.closes==0 && other.stops==0);
 [[NSNotificationCenter defaultCenter] postNotificationName:@"didExit" object:window];assert(window.closes==1);
 // Failure to leave fullscreen restores a usable window instead of an invisible ghost.
 other.pendingCloseWindowAfterFullscreenExit=YES;other.fullscreenTransitionInProgress=YES;
 live.alphaValue=0;live.ignoresMouseEvents=YES;live.visible=NO;
 [other windowDidFailToExitFullScreen:live];
 assert(live.visible && live.alphaValue==1 && !live.ignoresMouseEvents && !other.pendingCloseWindowAfterFullscreenExit);
 [live close];
 // The style bit may clear before didExit. A second disconnect callback
 // must not consume the pending close during this interval.
 StreamViewController *owner;ClientWindow *w=create(&owner);
 w.styleMask=NSWindowStyleMaskFullScreen;
 [owner requestSafeCloseOfStreamWindow];drain(nextTurn);
 assert(w.toggles==1 && owner.pendingCloseWindowAfterFullscreenExit && w.alphaValue==0);
 w.styleMask=0;
 [owner requestSafeCloseOfStreamWindow];drain(nextTurn);
 assert(w.closes==0 && owner.pendingCloseWindowAfterFullscreenExit && w.toggles==1);
 // No didExit delivered. A single bounded callback closes the old window.
 drain(timeouts);drain(nextTurn);
 assert(w.closes==1 && !w.visible && !owner.presentationWindowController);
 // A slow exit that is still fullscreen recovers normal mouse input.
 w=create(&owner);w.styleMask=NSWindowStyleMaskFullScreen;
 observeExit(owner);
 [owner requestSafeCloseOfStreamWindow];drain(nextTurn);drain(timeouts);
 assert(w.visible && w.alphaValue==1 && !w.ignoresMouseEvents && !owner.pendingCloseWindowAfterFullscreenExit);
 // A timeout isn't a definitive failure. The original exit may still finish.
 [[NSNotificationCenter defaultCenter] postNotificationName:@"didExit" object:live];drain(nextTurn);
 assert(w.visible && !w.closes && w.toggles==1);
 w.styleMask=0;
 [[NSNotificationCenter defaultCenter] postNotificationName:@"didExit" object:w];
 [[NSNotificationCenter defaultCenter] postNotificationName:@"didExit" object:w];
 drain(nextTurn);
 assert(w.closes==1 && !w.visible && w.toggles==1);
 // Recovery must also allow an explicit retry without waiting for didExit.
 w=create(&owner);w.styleMask=NSWindowStyleMaskFullScreen;
 observeExit(owner);
 [owner requestSafeCloseOfStreamWindow];drain(nextTurn);drain(timeouts);
 [owner requestSafeCloseOfStreamWindow];drain(nextTurn);
 assert(w.toggles==2 && owner.pendingCloseWindowAfterFullscreenExit);
 w.styleMask=0;
 [[NSNotificationCenter defaultCenter] postNotificationName:@"didExit" object:w];
 drain(nextTurn);drain(timeouts);drain(nextTurn);
 assert(w.closes==1 && !w.visible);
 // A real failure after timeout cancels the old intent, even on this window.
 w=create(&owner);w.styleMask=NSWindowStyleMaskFullScreen;
 observeExit(owner);
 [owner requestSafeCloseOfStreamWindow];drain(nextTurn);drain(timeouts);
 [owner windowDidFailToExitFullScreen:w];
 w.styleMask=0;
 [[NSNotificationCenter defaultCenter] postNotificationName:@"didExit" object:w];drain(nextTurn);
 assert(!w.closes && w.visible && !w.ignoresMouseEvents);
 [w close];
 puts("PASS: late exit after timeout, explicit retry and definitive exit failure");
 // A failed exit may be retried on the same presentation. Its earlier
 // timeout must not settle the second request, even if the style bit cleared.
 w=create(&owner);w.styleMask=NSWindowStyleMaskFullScreen;
 [owner requestSafeCloseOfStreamWindow];drain(nextTurn);
 [owner windowDidFailToExitFullScreen:w];
 [owner requestSafeCloseOfStreamWindow];drain(nextTurn);
 assert(timeouts.count==2);
 w.styleMask=0;
 void (^oldTimeout)(void)=timeouts.firstObject;
 [timeouts removeObjectAtIndex:0];oldTimeout();drain(nextTurn);
 assert(w.closes==0 && owner.pendingCloseWindowAfterFullscreenExit);
 drain(timeouts);drain(nextTurn);
 assert(w.closes==1 && !w.visible);
 // A successful early close makes the delayed fallback inert.
 w=create(&owner);w.styleMask=NSWindowStyleMaskFullScreen;
 [owner requestSafeCloseOfStreamWindow];drain(nextTurn);
 w.styleMask=0;[w close];drain(timeouts);
 assert(w.closes==1 && !w.visible);
 // A replacement presentation cannot be closed by a previous timeout.
 w=create(&owner);w.styleMask=NSWindowStyleMaskFullScreen;
 [owner requestSafeCloseOfStreamWindow];drain(nextTurn);w.styleMask=0;
 StreamViewController *replacement;ClientWindow *newWindow=create(&replacement);
 NSWindowController *original=owner.presentationWindowController;
 owner.presentationWindowController=replacement.presentationWindowController;
 drain(timeouts);
 assert(!w.closes && !newWindow.closes && newWindow.alphaValue==1);
 owner.presentationWindowController=original;[w close];[newWindow close];
 // A cleared style bit is not proof that a slow Space animation finished.
 w=create(&owner);observeExit(owner);owner.fullscreenTransitionInProgress=YES;
 [owner requestSafeCloseOfStreamWindow];drain(nextTurn);drain(timeouts);
 assert(!w.closes && w.alphaValue==1 && !w.ignoresMouseEvents);
 [[NSNotificationCenter defaultCenter] postNotificationName:@"didExit" object:w];drain(nextTurn);
 assert(w.closes==1);
 for (int delayed=0; delayed<2; delayed++) {
  w=create(&owner);owner.fullscreenTransitionInProgress=YES;
  [owner requestSafeCloseOfStreamWindow];drain(nextTurn);
  if (delayed) drain(timeouts);
  [owner windowDidFailToEnterFullScreen:live];assert(!w.closes);
  [owner windowDidFailToEnterFullScreen:w];drain(nextTurn);
  assert(w.closes==1 && !w.toggles);drain(timeouts);assert(w.closes==1);
 }
 puts("PASS: slow Space transition, failed entry before and after timeout");
 // Entry may complete after the timeout restored interaction.
 w=create(&owner);observeExit(owner);owner.fullscreenTransitionInProgress=YES;
 [owner requestSafeCloseOfStreamWindow];drain(nextTurn);drain(timeouts);
 w.styleMask=NSWindowStyleMaskFullScreen;
 [owner didEnter:[NSNotification notificationWithName:@"didEnter" object:w]];drain(nextTurn);
 assert(w.toggles==1 && !w.closes);
 w.styleMask=0;
 [[NSNotificationCenter defaultCenter] postNotificationName:@"didExit" object:w];drain(nextTurn);drain(timeouts);
 assert(w.closes==1);
 // Disconnect during fullscreen entry waits until AppKit reports entry.
 w=create(&owner);owner.fullscreenTransitionInProgress=YES;
 [owner requestSafeCloseOfStreamWindow];drain(nextTurn);
 assert(!w.toggles && !w.closes);
 w.styleMask=NSWindowStyleMaskFullScreen;
 [owner didEnter:[NSNotification notificationWithName:@"didEnter" object:w]];
 assert(!w.toggles);drain(nextTurn);assert(w.toggles==1);
 w.styleMask=0;drain(timeouts);drain(nextTurn);
 assert(w.closes==1 && !w.visible);
 puts("PASS: overlapping callbacks, missing exit, stuck fullscreen, retry, close before timeout, replacement, entry race");
 puts("PASS: production close breaks window/VC/controller cycle and removes window entries");
 puts("PASS: production fullscreen continuation survives stream stop; unrelated/repeated events are harmless");
 puts("PASS: failed fullscreen exit restores a visible, interactive window; another stream is unaffected");
} }
'''
with tempfile.TemporaryDirectory(prefix='moonlight-window-test-') as tmp:
 p=Path(tmp);f=p/'test.m';f.write_text(fixture+close+impl+checks)
 subprocess.run(['clang','-fobjc-arc','-fblocks','-framework','Foundation',str(f),'-o',str(p/'test')],check=True)
 subprocess.run([str(p/'test')],check=True)

# Shared adapters must also survive delayed teardown of a previous presentation.
for script in ('shared_input.py', 'awdl_ownership.py'):
 subprocess.run([sys.executable, str(root/'tests/window-cleanup'/script)], check=True)
