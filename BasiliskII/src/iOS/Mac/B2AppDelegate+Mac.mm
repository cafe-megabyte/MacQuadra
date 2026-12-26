//
//  B2AppDelegate+Mac.mm
//  MacQuadra Mac
//
//  Window, menus and life cycle of the Mac app. The emulator control shared with
//  the iOS app is in B2AppDelegate.mm.
//

#import "B2AppDelegate+Mac.h"
#import "B2DiskImageSnapshots.h"
#import "B2MacKeyboard.h"
#import "B2PrivateResources.h"
#import "B2ScreenView.h"
#import "MacQuadra-Swift.h"
#import "NSUserDefaults+B2Accessors.h"

#import <Carbon/Carbon.h>

#include "sysdeps.h"
#include "adb.h"

static NSString * const B2SystemShortcutsDefaultsKey = @"captureSystemShortcuts";
static NSString * const B2FullScreenDefaultsKey = @"fullScreen";
static NSString * const B2CaptureMouseDefaultsKey = @"captureMouseInFullScreen";
static NSString * const B2FittedScreenSizeDefaultsKey = @"windowScreenSize";
static void *B2ScreenSizeContext = &B2ScreenSizeContext;
static void *B2VideoSizePresetContext = &B2VideoSizePresetContext;

static B2MacKeyboard *keyboard = nil;
static B2MacSettingsWindowController *settingsWindowController = nil;
static id<NSObject> emulationActivity = nil;

// The resolution the window was last fitted to. Zero if the resolution follows the window instead.
static CGSize fittedScreenSize = CGSizeZero;
static void (^fullScreenRestorationHandler)(void) = nil;

// Not during the transitions to and from full screen, unlike the style mask of the window
static BOOL inFullScreen = NO;
static BOOL menuBarInUse = NO;
static NSRect frameBeforeFullScreen;

// Menu items lose their key equivalents while the emulated Mac receives the keyboard,
// so that the menus never promise a shortcut that goes to Mac OS instead.
static NSMapTable<NSMenuItem *, NSString *> *menuShortcuts = nil;

@interface B2AppDelegate (MacWindow) <NSWindowDelegate, NSMenuItemValidation>
- (void)createWindow;
- (void)restoreFullScreenWithCompletion:(void (^)(void))completion;
- (void)updateWindowSizing;
- (void)updateFullScreenAccess;
- (void)updateFullScreenAccessAfterTransition;
- (void)buildMainMenu;
@end

@implementation B2AppDelegate (Mac)

#pragma mark - Launch

- (void)applicationWillFinishLaunching:(NSNotification *)notification {
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{B2CaptureMouseDefaultsKey: @YES}];
    keyboard = [B2MacKeyboard new];
    keyboard.hostKeyHandler = ^{
        [self updateFullScreenAccess];
    };
    menuShortcuts = [NSMapTable strongToStrongObjectsMapTable];
    NSWindow.allowsAutomaticWindowTabbing = NO;
    [self buildMainMenu];

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(menuBarTrackingDidChange:) name:NSMenuDidBeginTrackingNotification object:NSApp.mainMenu];
    [center addObserver:self selector:@selector(menuBarTrackingDidChange:) name:NSMenuDidEndTrackingNotification object:NSApp.mainMenu];
    [[NSWorkspace sharedWorkspace].notificationCenter addObserver:self selector:@selector(activeSpaceDidChange:) name:NSWorkspaceActiveSpaceDidChangeNotification object:nil];
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    [self initEmulator];
    [self createWindow];
    keyboard.capturesSystemShortcuts = [[NSUserDefaults standardUserDefaults] boolForKey:B2SystemShortcutsDefaultsKey];
    [NSApp activateIgnoringOtherApps:YES];

    // The emulator must not start before the window has the size its resolution may depend on
    [self restoreFullScreenWithCompletion:^{
        BOOL preparing = [[B2PrivateResources sharedInstance] prepareResourcesIfNeededFromViewController:self.window completion:^{
            [self startEmulatorOrShowSettings];
        }];
        if (!preparing) {
            [self startEmulatorOrShowSettings];
        }
    }];
}

- (void)startEmulatorOrShowSettings {
    if ([[B2PrivateResources sharedInstance] allRequiredResourcesConfigured]) {
        [self startEmulator];
    } else {
        [self showSettings:nil];
    }
}

- (NSString *)documentsPath {
    static dispatch_once_t onceToken;
    static NSString *documentsPath;
    dispatch_once(&onceToken, ^{
        NSString *applicationSupport = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
        documentsPath = [applicationSupport stringByAppendingPathComponent:@"MacQuadra"];
        [[NSFileManager defaultManager] createDirectoryAtPath:documentsPath withIntermediateDirectories:YES attributes:nil error:NULL];
    });
    return documentsPath;
}

- (void)showAlertWithTitle:(NSString *)title message:(NSString *)message {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSAlert *alert = [NSAlert new];
        alert.messageText = title;
        alert.informativeText = message ?: @"";
        [alert addButtonWithTitle:L(@"misc.ok")];
        if (self.window.visible && self.window.attachedSheet == nil) {
            [alert beginSheetModalForWindow:self.window completionHandler:nil];
        } else {
            [alert runModal];
        }
    });
}

#pragma mark - Quit

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    if (self.emulatorRunning) {
        NSAlert *alert = [NSAlert new];
        alert.messageText = L(@"mac.quit.title");
        alert.informativeText = L(@"mac.quit.message");
        [alert addButtonWithTitle:L(@"misc.cancel")];
        NSButton *quitButton = [alert addButtonWithTitle:L(@"mac.quit.anyway")];
        quitButton.hasDestructiveAction = YES;
        // Mac OS may have been shut down while the alert was open
        if ([alert runModal] != NSAlertSecondButtonReturn && self.emulatorRunning) {
            return NSTerminateCancel;
        }
    }
    [self terminateEmulator];
    return NSTerminateNow;
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)hasVisibleWindows {
    [self.window makeKeyAndOrderFront:nil];
    return NO;
}

- (BOOL)applicationSupportsSecureRestorableState:(NSApplication *)app {
    return YES;
}

#pragma mark - Emulator

- (void)emulatorStateDidChange {
    if (self.emulatorRunning && emulationActivity == nil) {
        // Keeps App Nap from slowing down the emulated Mac in the background
        emulationActivity = [[NSProcessInfo processInfo] beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep reason:@"Emulation"];
    } else if (!self.emulatorRunning && emulationActivity != nil) {
        [[NSProcessInfo processInfo] endActivity:emulationActivity];
        emulationActivity = nil;
    }
    if (self.emulatorRunning) {
        // The resolution may be the same as before, but the setting behind it another one
        [self updateWindowSizing];
    }
    [self.window invalidateCursorRectsForView:self.window.contentView];
    [self updateKeyboardCapture];
}

- (IBAction)restartEmulator:(id)sender {
    if (self.emulatorRunning) {
        NSAlert *alert = [NSAlert new];
        alert.messageText = L(@"mac.restart.title");
        alert.informativeText = L(@"mac.restart.message");
        [alert addButtonWithTitle:L(@"misc.cancel")];
        NSButton *restartButton = [alert addButtonWithTitle:L(@"mac.restart.anyway")];
        restartButton.hasDestructiveAction = YES;
        if ([alert runModal] != NSAlertSecondButtonReturn) {
            return;
        }
    }
    [self startOrRestartEmulator];
}

- (void)startOrRestartEmulator {
    [self terminateEmulator];
    [self startEmulator];
    [self.window makeKeyAndOrderFront:nil];
}

- (void)restoreSnapshotForVolumePath:(NSString *)volumePath completion:(void (^)(void))completion {
    BOOL wasRunning = self.emulatorRunning;
    [self terminateEmulator];
    [B2DiskImageSnapshots restoreSnapshotForVolumePath:volumePath documentsPath:self.documentsPath completion:^(BOOL success, NSError *error) {
        if (!success) {
            [self showAlertWithTitle:L(@"settings.volumes.reset.error.title") message:error.localizedDescription];
        }
        if (wasRunning) {
            [self startEmulator];
        }
        completion();
    }];
}

- (IBAction)showSettings:(id)sender {
    if (settingsWindowController == nil) {
        settingsWindowController = [B2MacSettingsWindowController new];
    }
    [settingsWindowController showWindow:sender];
    [settingsWindowController.window makeKeyAndOrderFront:sender];
}

#pragma mark - Keyboard

- (BOOL)keyboardCaptured {
    return keyboard.active;
}

- (BOOL)forwardKeyboardEvent:(NSEvent *)event {
    if ([keyboard isHostShortcut:event] && [self performHostShortcut:event]) {
        return YES;
    }
    return [keyboard handleEvent:event];
}

// Shortcuts that work even while all other keys go to the emulated Mac
- (BOOL)performHostShortcut:(NSEvent *)event {
    NSString *characters = event.charactersIgnoringModifiers.lowercaseString;
    BOOL pressed = event.type == NSEventTypeKeyDown && !event.isARepeat;
    if ([characters isEqualToString:@","]) {
        if (pressed) {
            [self showSettings:nil];
        }
        return YES;
    }
    if ([characters isEqualToString:@"f"] && (event.modifierFlags & NSEventModifierFlagFunction) == 0) {
        // The menu has only Fn-F
        if (pressed) {
            [self.window toggleFullScreen:nil];
        }
        return YES;
    }
    return NO;
}

- (void)updateKeyboardCapture {
    BOOL capture = self.emulatorRunning && NSApp.active && self.window.keyWindow && self.window.attachedSheet == nil;
    keyboard.active = capture && !menuBarInUse;
    for (NSMenuItem *item in menuShortcuts) {
        item.keyEquivalent = capture ? @"" : [menuShortcuts objectForKey:item];
    }
    [self updateFullScreenAccess];
}

- (void)menuBarTrackingDidChange:(NSNotification *)notification {
    menuBarInUse = [notification.name isEqualToString:NSMenuDidBeginTrackingNotification];
    [self updateKeyboardCapture];
}

- (void)activeSpaceDidChange:(NSNotification *)notification {
    [self updateKeyboardCapture];
    [self updateFullScreenAccessAfterTransition];
}

- (IBAction)toggleMouseCapture:(id)sender {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setBool:![defaults boolForKey:B2CaptureMouseDefaultsKey] forKey:B2CaptureMouseDefaultsKey];
    [self updateFullScreenAccess];
}

- (IBAction)toggleSystemShortcuts:(id)sender {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    // Without the permission the setting has no effect yet, so choosing the command again asks for it again.
    BOOL capture = B2MacKeyboard.canCaptureSystemShortcuts ? ![defaults boolForKey:B2SystemShortcutsDefaultsKey] : [self askForSystemShortcutsPermission];
    [defaults setBool:capture forKey:B2SystemShortcutsDefaultsKey];
    keyboard.capturesSystemShortcuts = capture;
}

// Since macOS 27.3 the system does not show a prompt of its own. The user has to add the app in System Settings.
- (BOOL)askForSystemShortcutsPermission {
    [B2MacKeyboard requestSystemShortcutsPermission];

    NSString *appName = NSRunningApplication.currentApplication.localizedName;
    NSString *message = L(@"mac.shortcuts.message.accessibility");
    if (@available(macOS 27.3, *)) {
        message = L(@"mac.shortcuts.message");
    }
    NSAlert *alert = [NSAlert new];
    alert.messageText = L(@"mac.shortcuts.title");
    alert.informativeText = [message stringByReplacingOccurrencesOfString:@"%@" withString:appName];
    [alert addButtonWithTitle:L(@"mac.shortcuts.openSettings")];
    [alert addButtonWithTitle:L(@"misc.cancel")];
    if ([alert runModal] != NSAlertFirstButtonReturn) {
        return NO;
    }
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]];
    return YES;
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    [self updateKeyboardCapture];
}

- (void)applicationDidResignActive:(NSNotification *)notification {
    [self updateKeyboardCapture];
}

@end

@implementation B2AppDelegate (MacWindow)

#pragma mark - Window

- (void)createWindow {
    NSRect contentRect = NSMakeRect(0, 0, 1024, 768);
    NSWindow *window = [[NSWindow alloc] initWithContentRect:contentRect
                                                   styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
    window.releasedWhenClosed = NO;
    window.title = NSRunningApplication.currentApplication.localizedName ?: @"MacQuadra";
    window.backgroundColor = NSColor.blackColor;
    window.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
    window.contentView = [[B2ScreenView alloc] initWithFrame:contentRect];
    window.delegate = self;
    [window center];
    [window setFrameAutosaveName:@"Screen"];    // also restores the saved frame
    self.window = window;

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *fittedSize = [defaults stringForKey:B2FittedScreenSizeDefaultsKey];
    fittedScreenSize = fittedSize != nil ? NSSizeFromString(fittedSize) : CGSizeZero;
    [self restoreWindowSizeLimits];

    [sharedScreenView addObserver:self forKeyPath:@"screenSize" options:0 context:B2ScreenSizeContext];
    [defaults addObserver:self forKeyPath:B2VideoSizePresetDefaultsKey options:0 context:B2VideoSizePresetContext];
    [defaults addObserver:self forKeyPath:B2PixelScaleDefaultsKey options:0 context:B2VideoSizePresetContext];
    [window makeFirstResponder:sharedScreenView];
    [window makeKeyAndOrderFront:nil];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary<NSKeyValueChangeKey,id> *)change context:(void *)context {
    if (context == B2ScreenSizeContext) {
        [self updateWindowSizing];
    } else if (context == B2VideoSizePresetContext) {
        // The window can be given its new size right away. A fixed resolution applies at the next start.
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.screenSizeFollowsWindow) {
                [self updateWindowSizing];
            }
        });
    } else {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
    }
}

- (BOOL)screenSizeFollowsWindow {
    return [[[NSUserDefaults standardUserDefaults] b2VideoSizePreset] isEqualToString:B2VideoSizePresetScreen];
}

- (BOOL)isFullScreen {
    return (self.window.styleMask & NSWindowStyleMaskFullScreen) != 0;
}

- (void)setFittedScreenSize:(CGSize)size {
    fittedScreenSize = size;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (size.width > 0) {
        [defaults setObject:NSStringFromSize(size) forKey:B2FittedScreenSizeDefaultsKey];
    } else {
        [defaults removeObjectForKey:B2FittedScreenSizeDefaultsKey];
    }
}

- (void)unlockWindowSize {
    NSWindow *window = self.window;
    // Steps the emulated screen can follow, see -[B2ScreenView videoSizeForPreset:].
    CGFloat pointsPerPixel = sharedScreenView.pointsPerPixel;
    NSSize step = NSMakeSize(8 * pointsPerPixel, MAX(pointsPerPixel, 1.0));
    NSSize available = [window contentRectForFrameRect:(window.screen ?: NSScreen.mainScreen).visibleFrame].size;
    NSSize minSize = NSMakeSize(MIN(512 * pointsPerPixel, available.width), MIN(342 * pointsPerPixel, available.height));
    // This also removes the fixed aspect ratio.
    window.contentResizeIncrements = step;
    window.contentMinSize = minSize;

    NSSize size = window.contentView.frame.size;
    NSSize fittingSize = NSMakeSize(MAX(floor(size.width / step.width) * step.width, minSize.width),
                                    MAX(floor(size.height / step.height) * step.height, minSize.height));
    if (!NSEqualSizes(size, fittingSize)) {
        // Keep the title bar in place, but the whole window on the screen
        NSRect frame = [window frameRectForContentRect:NSMakeRect(0, 0, fittingSize.width, fittingSize.height)];
        frame.origin = NSMakePoint(NSMinX(window.frame), NSMaxY(window.frame) - frame.size.height);
        [window setFrame:[self frame:frame movedOntoScreen:window.screen] display:YES];
    }
}

- (NSRect)frame:(NSRect)frame movedOntoScreen:(nullable NSScreen *)screen {
    NSRect visibleFrame = (screen ?: NSScreen.mainScreen).visibleFrame;
    frame.origin.x = MAX(NSMinX(visibleFrame), MIN(frame.origin.x, NSMaxX(visibleFrame) - frame.size.width));
    frame.origin.y = MAX(NSMinY(visibleFrame), MIN(frame.origin.y, NSMaxY(visibleFrame) - frame.size.height));
    return frame;
}

- (void)lockWindowToAspectRatioOfSize:(CGSize)size {
    self.window.contentAspectRatio = size;
    self.window.contentMinSize = NSMakeSize(size.width / 4.0, size.height / 4.0);
}

// In full screen mode, the window must be free to fill the whole screen.
- (void)removeWindowSizeLimits {
    self.window.contentResizeIncrements = NSMakeSize(1.0, 1.0);     // also removes the fixed aspect ratio
    self.window.contentMinSize = NSZeroSize;
}

- (void)restoreWindowSizeLimits {
    if (self.screenSizeFollowsWindow) {
        [self unlockWindowSize];
    } else if (fittedScreenSize.width > 0) {
        [self lockWindowToAspectRatioOfSize:fittedScreenSize];
    }
}

// With a fixed resolution, the window follows the emulated screen and keeps the zoom factor the user has
// chosen when Mac OS switches to another resolution. Otherwise the emulated screen follows the window.
- (void)updateWindowSizing {
    CGSize screenSize = sharedScreenView.screenSize;
    if (self.isFullScreen) {
        return;     // done when leaving full screen
    }
    if (self.screenSizeFollowsWindow) {
        [self setFittedScreenSize:CGSizeZero];
        [self unlockWindowSize];
        return;
    }
    if (screenSize.width <= 0 || screenSize.height <= 0 || CGSizeEqualToSize(screenSize, fittedScreenSize)) {
        return;
    }
    CGFloat scale = fittedScreenSize.width > 0 ? sharedScreenView.bounds.size.width / fittedScreenSize.width : 1.0;
    [self setFittedScreenSize:screenSize];
    [self lockWindowToAspectRatioOfSize:screenSize];
    [self fitWindowToScale:scale];
}

- (void)fitWindowToScale:(CGFloat)scale {
    NSWindow *window = self.window;
    CGSize screenSize = sharedScreenView.screenSize;
    if (self.isFullScreen || screenSize.width <= 0) {
        return;
    }
    NSRect visibleFrame = (window.screen ?: NSScreen.mainScreen).visibleFrame;
    NSSize available = [window contentRectForFrameRect:visibleFrame].size;
    scale = MIN(scale, MIN(available.width / screenSize.width, available.height / screenSize.height));

    NSRect frame = [window frameRectForContentRect:NSMakeRect(0, 0, floor(screenSize.width * scale), floor(screenSize.height * scale))];
    // Keep the center in place, but the whole window on the screen
    frame.origin.x = round(NSMidX(window.frame) - frame.size.width / 2.0);
    frame.origin.y = round(NSMidY(window.frame) - frame.size.height / 2.0);
    [window setFrame:[self frame:frame movedOntoScreen:window.screen] display:YES];
}

- (CGFloat)originalScale {
    return self.screenSizeFollowsWindow ? sharedScreenView.pointsPerPixel : 1.0;
}

- (IBAction)showActualSize:(id)sender {
    [self fitWindowToScale:self.originalScale];
}

- (IBAction)showDoubleSize:(id)sender {
    [self fitWindowToScale:2.0 * self.originalScale];
}

#pragma mark - Full screen

- (void)restoreFullScreenWithCompletion:(void (^)(void))completion {
    if (![[NSUserDefaults standardUserDefaults] boolForKey:B2FullScreenDefaultsKey]) {
        completion();
        return;
    }
    fullScreenRestorationHandler = [completion copy];
    [self.window toggleFullScreen:nil];
}

- (void)finishFullScreenRestoration {
    void (^handler)(void) = fullScreenRestorationHandler;
    fullScreenRestorationHandler = nil;
    if (handler != nil) {
        handler();
    }
}

// While Mac OS has the keyboard, nothing of macOS may appear at the edges of the screen. The menu bar
// and with it the title bar are only available as long as the host key is held down.
static const NSApplicationPresentationOptions B2AccessiblePresentationOptions = NSApplicationPresentationFullScreen
    | NSApplicationPresentationAutoHideMenuBar | NSApplicationPresentationAutoHideDock;
static const NSApplicationPresentationOptions B2LockedPresentationOptions = NSApplicationPresentationFullScreen
    | NSApplicationPresentationHideMenuBar | NSApplicationPresentationHideDock
    | NSApplicationPresentationDisableScreenCornerInteractions | NSApplicationPresentationDisableCursorLocationAssistance;

- (void)updateFullScreenAccess {
    BOOL locked = keyboard.active && !keyboard.hostKeyDown;
    if (inFullScreen) {
        NSApplicationPresentationOptions options = locked ? B2LockedPresentationOptions : B2AccessiblePresentationOptions;
        if (NSApp.presentationOptions != options) {
            NSApp.presentationOptions = options;
        }
    }
    sharedScreenView.mouseCaptured = inFullScreen && locked && self.window.onActiveSpace
        && [[NSUserDefaults standardUserDefaults] boolForKey:B2CaptureMouseDefaultsKey];
}

// AppKit sets the options returned here itself after changes of the window or space, even after it has
// notified the delegate. This can undo a change made in the meantime, so it is checked once more.
- (void)updateFullScreenAccessAfterTransition {
    [self updateFullScreenAccess];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateFullScreenAccess];
    });
}

- (NSApplicationPresentationOptions)window:(NSWindow *)window willUseFullScreenPresentationOptions:(NSApplicationPresentationOptions)proposedOptions {
    // If the displays do not have separate spaces, AppKit combines these options with those of the application
    // as long as the window is in full screen mode. A menu bar hidden here could never be made available again.
    return B2AccessiblePresentationOptions;
}

- (void)windowWillEnterFullScreen:(NSNotification *)notification {
    frameBeforeFullScreen = self.window.frame;
    [self removeWindowSizeLimits];
}

- (void)windowDidEnterFullScreen:(NSNotification *)notification {
    inFullScreen = YES;
    [self updateFullScreenAccessAfterTransition];
    [[NSUserDefaults standardUserDefaults] setBool:YES forKey:B2FullScreenDefaultsKey];
    [self finishFullScreenRestoration];
}

- (void)windowDidFailToEnterFullScreen:(NSWindow *)window {
    [self restoreWindowSizeLimits];
    [self finishFullScreenRestoration];
}

- (void)windowWillExitFullScreen:(NSNotification *)notification {
    inFullScreen = NO;
    [self updateFullScreenAccess];
}

- (void)windowDidFailToExitFullScreen:(NSWindow *)window {
    inFullScreen = YES;
    [self updateFullScreenAccess];
}

- (void)windowDidExitFullScreen:(NSNotification *)notification {
    [[NSUserDefaults standardUserDefaults] setBool:NO forKey:B2FullScreenDefaultsKey];
    // AppKit may return to an older frame, from before the window was fitted to the resolution
    [self.window setFrame:[self frame:frameBeforeFullScreen movedOntoScreen:self.window.screen] display:YES];
    [self restoreWindowSizeLimits];
    [self updateWindowSizing];
}

#pragma mark - Window delegate

- (BOOL)windowShouldClose:(NSWindow *)sender {
    [NSApp terminate:sender];
    return NO;
}

- (void)windowDidBecomeKey:(NSNotification *)notification {
    [self updateKeyboardCapture];
}

- (void)windowDidResignKey:(NSNotification *)notification {
    [self updateKeyboardCapture];
}

- (void)windowDidEndSheet:(NSNotification *)notification {
    [self updateKeyboardCapture];
}

#pragma mark - Menus

- (IBAction)showDataFolder:(id)sender {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:self.documentsPath isDirectory:YES]];
}

- (IBAction)showFileSharingFolder:(id)sender {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:self.fileSharingPath isDirectory:YES]];
}

// The emulated Mac has the same commands. Text fields handle them before they get here.

- (IBAction)cut:(id)sender {
    [keyboard pressCommandWithKey:kVK_ANSI_X];
}

- (IBAction)copy:(id)sender {
    [keyboard pressCommandWithKey:kVK_ANSI_C];
}

- (IBAction)paste:(id)sender {
    [keyboard pressCommandWithKey:kVK_ANSI_V];
}

- (IBAction)selectAll:(id)sender {
    [keyboard pressCommandWithKey:kVK_ANSI_A];
}

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action == @selector(restartEmulator:)) {
        item.title = self.emulatorRunning ? L(@"mac.menu.emulator.restart") : L(@"mac.menu.emulator.start");
    } else if (item.action == @selector(toggleSystemShortcuts:)) {
        // A dash instead of the check mark means that the permission is still missing
        BOOL capture = [[NSUserDefaults standardUserDefaults] boolForKey:B2SystemShortcutsDefaultsKey];
        item.state = !capture ? NSControlStateValueOff : B2MacKeyboard.canCaptureSystemShortcuts ? NSControlStateValueOn : NSControlStateValueMixed;
    } else if (item.action == @selector(toggleMouseCapture:)) {
        item.state = [[NSUserDefaults standardUserDefaults] boolForKey:B2CaptureMouseDefaultsKey] ? NSControlStateValueOn : NSControlStateValueOff;
    } else if (item.action == @selector(showActualSize:) || item.action == @selector(showDoubleSize:)) {
        return !self.isFullScreen && sharedScreenView.screenSize.width > 0;
    } else if (item.action == @selector(cut:) || item.action == @selector(copy:) || item.action == @selector(paste:) || item.action == @selector(selectAll:)) {
        return self.emulatorRunning && self.window.keyWindow && self.window.attachedSheet == nil;
    }
    return YES;
}

- (NSMenuItem *)addItemTo:(NSMenu *)menu title:(NSString *)title action:(SEL)action key:(NSString *)key {
    NSMenuItem *item = [menu addItemWithTitle:title action:action keyEquivalent:key];
    if (key.length > 0) {
        [menuShortcuts setObject:key forKey:item];
    }
    return item;
}

- (NSMenu *)addMenuWithTitle:(NSString *)title {
    NSMenuItem *item = [NSApp.mainMenu addItemWithTitle:title action:NULL keyEquivalent:@""];
    item.submenu = [[NSMenu alloc] initWithTitle:title];
    return item.submenu;
}

- (void)buildMainMenu {
    NSApp.mainMenu = [NSMenu new];
    NSString *name = NSRunningApplication.currentApplication.localizedName ?: @"MacQuadra";

    NSMenu *menu = [self addMenuWithTitle:name];
    [self addItemTo:menu title:LX(@"mac.menu.app.about", name) action:@selector(orderFrontStandardAboutPanel:) key:@""];
    [menu addItem:[NSMenuItem separatorItem]];
    [self addItemTo:menu title:L(@"mac.menu.app.settings") action:@selector(showSettings:) key:@","];
    [menu addItem:[NSMenuItem separatorItem]];
    [self addItemTo:menu title:LX(@"mac.menu.app.hide", name) action:@selector(hide:) key:@"h"];
    [self addItemTo:menu title:L(@"mac.menu.app.hideOthers") action:@selector(hideOtherApplications:) key:@"h"].keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
    [self addItemTo:menu title:L(@"mac.menu.app.showAll") action:@selector(unhideAllApplications:) key:@""];
    [menu addItem:[NSMenuItem separatorItem]];
    [self addItemTo:menu title:LX(@"mac.menu.app.quit", name) action:@selector(terminate:) key:@"q"];

    menu = [self addMenuWithTitle:L(@"mac.menu.file")];
    [self addItemTo:menu title:L(@"mac.menu.file.dataFolder") action:@selector(showDataFolder:) key:@""];
    [self addItemTo:menu title:L(@"mac.menu.file.fileSharingFolder") action:@selector(showFileSharingFolder:) key:@""];
    [menu addItem:[NSMenuItem separatorItem]];
    [self addItemTo:menu title:L(@"mac.menu.file.close") action:@selector(performClose:) key:@"w"];

    // For the emulated Mac and the text fields in the settings
    menu = [self addMenuWithTitle:L(@"mac.menu.edit")];
    [self addItemTo:menu title:L(@"mac.menu.edit.undo") action:NSSelectorFromString(@"undo:") key:@"z"];
    [self addItemTo:menu title:L(@"mac.menu.edit.redo") action:NSSelectorFromString(@"redo:") key:@"Z"];
    [menu addItem:[NSMenuItem separatorItem]];
    [self addItemTo:menu title:L(@"mac.menu.edit.cut") action:@selector(cut:) key:@"x"];
    [self addItemTo:menu title:L(@"mac.menu.edit.copy") action:@selector(copy:) key:@"c"];
    [self addItemTo:menu title:L(@"mac.menu.edit.paste") action:@selector(paste:) key:@"v"];
    [self addItemTo:menu title:L(@"mac.menu.edit.selectAll") action:@selector(selectAll:) key:@"a"];

    menu = [self addMenuWithTitle:L(@"mac.menu.emulator")];
    [self addItemTo:menu title:L(@"mac.menu.emulator.start") action:@selector(restartEmulator:) key:@""];
    [menu addItem:[NSMenuItem separatorItem]];
    [self addItemTo:menu title:L(@"mac.menu.emulator.systemShortcuts") action:@selector(toggleSystemShortcuts:) key:@""];
    [self addItemTo:menu title:L(@"mac.menu.emulator.captureMouse") action:@selector(toggleMouseCapture:) key:@""];

    menu = [self addMenuWithTitle:L(@"mac.menu.view")];
    [self addItemTo:menu title:L(@"mac.menu.view.actualSize") action:@selector(showActualSize:) key:@""];
    [self addItemTo:menu title:L(@"mac.menu.view.doubleSize") action:@selector(showDoubleSize:) key:@""];
    [menu addItem:[NSMenuItem separatorItem]];
    // Works even while the keyboard is captured, see -[B2MacKeyboard isHostShortcut:]
    NSMenuItem *fullScreenItem = [menu addItemWithTitle:L(@"mac.menu.view.fullScreen") action:@selector(toggleFullScreen:) keyEquivalent:@"f"];
    fullScreenItem.keyEquivalentModifierMask = NSEventModifierFlagFunction;

    menu = [self addMenuWithTitle:L(@"mac.menu.window")];
    [self addItemTo:menu title:L(@"mac.menu.window.minimize") action:@selector(performMiniaturize:) key:@"m"];
    [self addItemTo:menu title:L(@"mac.menu.window.zoom") action:@selector(performZoom:) key:@""];
    NSApp.windowsMenu = menu;
}

@end
