//
//  B2MacScreenView.mm
//  MacQuadra Mac
//

#import "B2ScreenView.h"
#import "B2AppDelegate.h"
#import <QuartzCore/QuartzCore.h>

#include "sysdeps.h"
#include "B2EmulatorCore.h"

#include <deque>

// The ADB emulation only samples the mouse. Mac OS needs up to two ticks (1/60 s) to notice a new
// pointer location or button state, and "tap to click" presses and releases faster than that.
static const NSTimeInterval MouseSettleTime = 2.0 / 60.0;

// How long after the pointer was moved to the center events may still have its old location
static const NSTimeInterval PointerSettleTime = 0.02;

struct B2MouseAction {
    enum { move, moveBy, press, release } type;
    int x, y;       // move, moveBy
    int button;     // press, release
};

B2ScreenView *sharedScreenView = nil;
NSString * const B2VideoSizePresetDefaultsKey = @"videoSizePreset";
NSString * const B2VideoSizePresetScreen = @"screen";
NSString * const B2PixelScaleDefaultsKey = @"videoPixelScale";

// The row bytes of a QuickDraw pixel map must be less than 0x4000, with up to 4 bytes per pixel.
static const CGFloat MaxVideoWidth = 4088;

@implementation B2ScreenView
{
    CALayer *videoLayer;
    NSTrackingArea *trackingArea;
    NSCursor *hiddenCursor;
    std::deque<B2MouseAction> mouseActions;
    NSTimeInterval nextMouseActionTime, nextMouseButtonTime;
    BOOL mouseActionsScheduled;
    int mouseX, mouseY;     // last location sent
    // While the mouse is captured
    NSPoint pointerLocation;        // where the last event has left the invisible macOS pointer
    NSPoint centeredFromLocation;   // where it was before it was moved back to the center
    BOOL pointerCentered;           // events from before that may still arrive
    NSTimeInterval pointerCenteredTime;
    CGFloat mouseRestX, mouseRestY; // movement of less than an emulated pixel
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        sharedScreenView = self;
        hiddenCursor = [[NSCursor alloc] initWithImage:[[NSImage alloc] initWithSize:NSMakeSize(16, 16)] hotSpot:NSZeroPoint];

        CALayer *rootLayer = [CALayer layer];
        rootLayer.backgroundColor = NSColor.blackColor.CGColor;
        videoLayer = [CALayer layer];
        [rootLayer addSublayer:videoLayer];
        self.layer = rootLayer;
        self.wantsLayer = YES;

        [[NSUserDefaults standardUserDefaults] addObserver:self forKeyPath:@"screenFilter" options:0 context:NULL];
    }
    return self;
}

- (void)dealloc {
    [[NSUserDefaults standardUserDefaults] removeObserver:self forKeyPath:@"screenFilter"];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary<NSKeyValueChangeKey,id> *)change context:(void *)context {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.needsLayout = YES;
    });
}

#pragma mark - Video

- (void)setScreenSize:(CGSize)screenSize {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.screenSize = screenSize;
        });
        return;
    }
    if (CGSizeEqualToSize(_screenSize, screenSize)) {
        return;
    }
    // The app delegate observes this property and fits the window.
    _screenSize = screenSize;
    self.needsLayout = YES;
}

- (void)reloadVideoModes {
}

- (CGFloat)pointsPerPixel {
    CGFloat backingScale = self.window.backingScaleFactor ?: 1.0;
    NSInteger pixelScale = [[NSUserDefaults standardUserDefaults] integerForKey:B2PixelScaleDefaultsKey];
    if (pixelScale <= 0) {
        pixelScale = (NSInteger)round(backingScale);
    }
    while (self.bounds.size.width * backingScale / pixelScale > MaxVideoWidth) {
        pixelScale++;
    }
    return pixelScale / backingScale;
}

- (CGSize)videoSizeForPreset:(NSString *)preset {
    if (![NSThread isMainThread]) {
        __block CGSize size;
        dispatch_sync(dispatch_get_main_queue(), ^{
            size = [self videoSizeForPreset:preset];
        });
        return size;
    }

    // The size of the window, or of the whole screen in full screen mode.
    CGFloat pointsPerPixel = self.pointsPerPixel;
    CGSize size = CGSizeMake(self.bounds.size.width / pointsPerPixel, self.bounds.size.height / pointsPerPixel);
    // Row bytes must be whole numbers even with 1 bit per pixel.
    return CGSizeMake(MAX((int)size.width & ~7, 512), MAX((int)size.height, 342));
}

- (CGRect)videoFrame {
    CGSize bounds = self.bounds.size;
    if (_screenSize.width <= 0 || _screenSize.height <= 0 || bounds.width <= 0 || bounds.height <= 0) {
        return CGRectZero;
    }
    CGFloat scale = MIN(bounds.width / _screenSize.width, bounds.height / _screenSize.height);
    CGFloat backingScale = self.window.backingScaleFactor ?: 1.0;
    // Rather leave a few pixels at the edges black than enlarge some of the emulated pixels more than others
    CGFloat wholeScale = floor(scale * backingScale) / backingScale;
    if (wholeScale > 0 && scale / wholeScale < 1.005) {
        scale = wholeScale;
    }
    CGSize size = CGSizeMake(round(_screenSize.width * scale * backingScale) / backingScale, round(_screenSize.height * scale * backingScale) / backingScale);
    return CGRectMake(floor((bounds.width - size.width) / 2.0), floor((bounds.height - size.height) / 2.0), size.width, size.height);
}

- (void)layout {
    [super layout];
    CGRect videoFrame = [self videoFrame];
    CGFloat backingScale = self.window.backingScaleFactor ?: 1.0;
    CGFloat pixelScale = _screenSize.width > 0 ? videoFrame.size.width * backingScale / _screenSize.width : 1.0;
    NSString *filter = [[NSUserDefaults standardUserDefaults] stringForKey:@"screenFilter"] ?: kCAFilterNearest;
    if (floor(pixelScale) == pixelScale) {
        filter = kCAFilterNearest;
    }

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    videoLayer.frame = videoFrame;
    videoLayer.magnificationFilter = filter;
    // nearest neighbour would drop whole lines when shrinking
    videoLayer.minificationFilter = kCAFilterLinear;
    [CATransaction commit];
    [self.window invalidateCursorRectsForView:self];
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    self.needsLayout = YES;
}

- (void)updateImage:(CGImageRef)newImage {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    videoLayer.contents = (__bridge id)newImage;
    [CATransaction commit];
}

#pragma mark - Mouse

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (trackingArea == nil) {
        trackingArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect
                                                    options:NSTrackingMouseMoved | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect
                                                      owner:self
                                                   userInfo:nil];
        [self addTrackingArea:trackingArea];
    }
}

- (void)resetCursorRects {
    // Mac OS draws its own pointer
    if ([B2AppDelegate sharedInstance].emulatorRunning) {
        [self addCursorRect:[self videoFrame] cursor:hiddenCursor];
    }
}

- (void)setMouseCaptured:(BOOL)mouseCaptured {
    if (_mouseCaptured == mouseCaptured) {
        return;
    }
    _mouseCaptured = mouseCaptured;
    // The cursor rectangle is not enough: AppKit does not always notice that the pointer is inside of it,
    // for example when the pointer was moved by the app or the window has just entered full screen mode.
    if (mouseCaptured) {
        [NSCursor hide];
        mouseRestX = mouseRestY = 0.0;
        pointerCentered = NO;
        pointerLocation = [self convertPoint:self.window.mouseLocationOutsideOfEventStream fromView:nil];
        [self keepPointerInside];
    } else {
        [NSCursor unhide];
    }
}

// The pointer is moved back to the center long before it reaches an edge of the screen. It is not
// disconnected from the mouse, so that it still works in Mission Control or other spaces.
- (void)keepPointerInside {
    NSRect bounds = self.bounds;
    if (NSPointInRect(pointerLocation, NSInsetRect(bounds, bounds.size.width / 3.0, bounds.size.height / 3.0))) {
        return;
    }
    centeredFromLocation = pointerLocation;
    pointerLocation = NSMakePoint(floor(NSMidX(bounds)), floor(NSMidY(bounds)));
    pointerCentered = YES;
    NSPoint screenLocation = [self.window convertPointToScreen:[self convertPoint:pointerLocation toView:nil]];
    CGWarpMouseCursorPosition(CGPointMake(screenLocation.x, NSMaxY(NSScreen.screens.firstObject.frame) - screenLocation.y));
    CGAssociateMouseAndMouseCursorPosition(true);   // or macOS would ignore the mouse for a moment
    pointerCenteredTime = NSProcessInfo.processInfo.systemUptime;
}

- (void)forwardMouseMovement:(NSEvent *)event inVideoFrame:(CGRect)videoFrame {
    NSPoint location = [self convertPoint:event.locationInWindow fromView:nil];
    NSPoint origin = pointerLocation;
    if (pointerCentered) {
        CGFloat distance = hypot(location.x - pointerLocation.x, location.y - pointerLocation.y);
        // A fast movement can also bring the pointer back near its old location, but not in such a short time.
        // Mistaking that for an old event would leave the pointer to itself until it is stuck at an edge.
        if (event.timestamp < pointerCenteredTime + PointerSettleTime
            && hypot(location.x - centeredFromLocation.x, location.y - centeredFromLocation.y) < distance) {
            // This event is from before the pointer was moved to the center
            origin = centeredFromLocation;
            centeredFromLocation = location;
        } else {
            pointerCentered = NO;
        }
    }
    if (NSEqualPoints(origin, pointerLocation)) {
        pointerLocation = location;
        [self keepPointerInside];
    }

    mouseRestX += (location.x - origin.x) * _screenSize.width / videoFrame.size.width;
    mouseRestY += (origin.y - location.y) * _screenSize.height / videoFrame.size.height;
    int x = (int)mouseRestX, y = (int)mouseRestY;
    mouseRestX -= x;
    mouseRestY -= y;
    if (x != 0 || y != 0) {
        [self addMouseAction:{B2MouseAction::moveBy, x, y, 0}];
    }
}

- (void)forwardMouseLocation:(NSEvent *)event {
    CGRect videoFrame = [self videoFrame];
    if (![B2AppDelegate sharedInstance].emulatorRunning || CGRectIsEmpty(videoFrame)) {
        return;
    }
    if (_mouseCaptured) {
        [self forwardMouseMovement:event inVideoFrame:videoFrame];
        return;
    }
    NSPoint location = [self convertPoint:event.locationInWindow fromView:nil];
    if ((self.window.styleMask & NSWindowStyleMaskFullScreen) != 0 && NSPointInRect(location, videoFrame)) {
        [hiddenCursor set];     // see setMouseCaptured:
    }
    CGFloat x = (location.x - videoFrame.origin.x) * _screenSize.width / videoFrame.size.width;
    CGFloat y = (CGRectGetMaxY(videoFrame) - location.y) * _screenSize.height / videoFrame.size.height;
    [self addMouseAction:{B2MouseAction::move, (int)MAX(0, MIN(x, _screenSize.width - 1)), (int)MAX(0, MIN(y, _screenSize.height - 1)), 0}];
}

- (void)forwardMouseButton:(NSEvent *)event down:(BOOL)down {
    [self forwardMouseLocation:event];
    // Control-clicks may be delivered as right mouse events but are still button 0 for Mac OS.
    int button = event.buttonNumber == 1 ? 1 : 0;
    [self addMouseAction:{down ? B2MouseAction::press : B2MouseAction::release, 0, 0, button}];
}

- (void)addMouseAction:(B2MouseAction)action {
    if (action.type == B2MouseAction::move && !mouseActions.empty() && mouseActions.back().type == B2MouseAction::move) {
        mouseActions.back() = action;
    } else if (action.type == B2MouseAction::moveBy && !mouseActions.empty() && mouseActions.back().type == B2MouseAction::moveBy) {
        mouseActions.back().x += action.x;
        mouseActions.back().y += action.y;
    } else {
        mouseActions.push_back(action);
    }
    if (!mouseActionsScheduled) {
        [self performMouseActions];
    }
}

// Performs the actions in order, but never faster than Mac OS can follow.
- (void)performMouseActions {
    mouseActionsScheduled = NO;
    if (![B2AppDelegate sharedInstance].emulatorRunning) {
        mouseActions.clear();
        return;
    }
    while (!mouseActions.empty()) {
        B2MouseAction action = mouseActions.front();
        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        NSTimeInterval time = action.type == B2MouseAction::move || action.type == B2MouseAction::moveBy ? nextMouseActionTime : MAX(nextMouseActionTime, nextMouseButtonTime);
        if (now < time) {
            mouseActionsScheduled = YES;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((time - now) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [self performMouseActions];
            });
            return;
        }
        mouseActions.pop_front();
        switch (action.type) {
            case B2MouseAction::move:
                B2ActiveCore->setRelativeMouseMode(false);
                if (action.x != mouseX || action.y != mouseY) {
                    mouseX = action.x;
                    mouseY = action.y;
                    nextMouseButtonTime = now + MouseSettleTime;
                }
                B2ActiveCore->mouseMoved(action.x, action.y);
                break;
            case B2MouseAction::moveBy:
                B2ActiveCore->setRelativeMouseMode(true);
                B2ActiveCore->mouseMoved(action.x, action.y);
                mouseX = mouseY = -1;
                nextMouseButtonTime = now + MouseSettleTime;
                break;
            case B2MouseAction::press:
                B2ActiveCore->mouseDown(action.button);
                nextMouseActionTime = now + MouseSettleTime;
                break;
            case B2MouseAction::release:
                B2ActiveCore->mouseUp(action.button);
                nextMouseActionTime = now + MouseSettleTime;
                break;
        }
    }
}

- (void)mouseMoved:(NSEvent *)event { [self forwardMouseLocation:event]; }
- (void)mouseDragged:(NSEvent *)event { [self forwardMouseLocation:event]; }
- (void)rightMouseDragged:(NSEvent *)event { [self forwardMouseLocation:event]; }
- (void)mouseDown:(NSEvent *)event { [self forwardMouseButton:event down:YES]; }
- (void)mouseUp:(NSEvent *)event { [self forwardMouseButton:event down:NO]; }
- (void)rightMouseDown:(NSEvent *)event { [self forwardMouseButton:event down:YES]; }
- (void)rightMouseUp:(NSEvent *)event { [self forwardMouseButton:event down:NO]; }

- (BOOL)acceptsFirstResponder {
    return YES;
}

@end
