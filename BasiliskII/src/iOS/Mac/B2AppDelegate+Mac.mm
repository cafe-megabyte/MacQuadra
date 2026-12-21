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

#include "sysdeps.h"
#include "adb.h"

static NSString * const B2SystemShortcutsDefaultsKey = @"captureSystemShortcuts";
static void *B2ScreenSizeContext = &B2ScreenSizeContext;

static B2MacKeyboard *keyboard = nil;
static B2MacSettingsWindowController *settingsWindowController = nil;
static id<NSObject> emulationActivity = nil;
static CGSize fittedScreenSize = CGSizeZero;

// Menu items lose their key equivalents while the emulated Mac receives the keyboard,
// so that the menus never promise a shortcut that goes to Mac OS instead.
static NSMapTable<NSMenuItem *, NSString *> *menuShortcuts = nil;

@interface B2AppDelegate (MacWindow) <NSWindowDelegate, NSMenuItemValidation>
- (void)createWindow;
- (void)buildMainMenu;
@end

@implementation B2AppDelegate (Mac)

#pragma mark - Launch

- (void)applicationWillFinishLaunching:(NSNotification *)notification {
    keyboard = [B2MacKeyboard new];
    menuShortcuts = [NSMapTable strongToStrongObjectsMapTable];
    NSWindow.allowsAutomaticWindowTabbing = NO;
    [self buildMainMenu];
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    [self initEmulator];
    [self createWindow];
    keyboard.capturesSystemShortcuts = [[NSUserDefaults standardUserDefaults] boolForKey:B2SystemShortcutsDefaultsKey];
    [NSApp activateIgnoringOtherApps:YES];

    BOOL preparing = [[B2PrivateResources sharedInstance] prepareResourcesIfNeededFromViewController:self.window completion:^{
        [self startEmulatorOrShowSettings];
    }];
    if (!preparing) {
        [self startEmulatorOrShowSettings];
    }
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
    return [keyboard handleEvent:event];
}

- (void)updateKeyboardCapture {
    keyboard.active = self.emulatorRunning && NSApp.active && self.window.keyWindow && self.window.attachedSheet == nil;
    for (NSMenuItem *item in menuShortcuts) {
        item.keyEquivalent = keyboard.active ? @"" : [menuShortcuts objectForKey:item];
    }
}

- (IBAction)toggleSystemShortcuts:(id)sender {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    BOOL capture = ![defaults boolForKey:B2SystemShortcutsDefaultsKey];
    [defaults setBool:capture forKey:B2SystemShortcutsDefaultsKey];
    if (capture) {
        // Shows the system's request for the Accessibility permission if it is missing
        AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES});
    }
    keyboard.capturesSystemShortcuts = capture;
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
    self.window = window;

    [sharedScreenView addObserver:self forKeyPath:@"screenSize" options:0 context:B2ScreenSizeContext];
    [window makeFirstResponder:sharedScreenView];
    [window makeKeyAndOrderFront:nil];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary<NSKeyValueChangeKey,id> *)change context:(void *)context {
    if (context == B2ScreenSizeContext) {
        [self screenSizeDidChange];
    } else {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
    }
}

// Keeps the zoom factor the user has chosen when Mac OS switches to another resolution.
- (void)screenSizeDidChange {
    CGSize screenSize = sharedScreenView.screenSize;
    if (screenSize.width <= 0 || screenSize.height <= 0 || CGSizeEqualToSize(screenSize, fittedScreenSize)) {
        return;
    }
    CGFloat scale = fittedScreenSize.width > 0 ? sharedScreenView.bounds.size.width / fittedScreenSize.width : 1.0;
    fittedScreenSize = screenSize;
    self.window.contentAspectRatio = screenSize;
    self.window.contentMinSize = NSMakeSize(screenSize.width / 4.0, screenSize.height / 4.0);
    [self fitWindowToScale:scale];
}

- (void)fitWindowToScale:(CGFloat)scale {
    NSWindow *window = self.window;
    if ((window.styleMask & NSWindowStyleMaskFullScreen) || fittedScreenSize.width <= 0) {
        return;
    }
    NSRect visibleFrame = (window.screen ?: NSScreen.mainScreen).visibleFrame;
    NSSize available = [window contentRectForFrameRect:visibleFrame].size;
    scale = MIN(scale, MIN(available.width / fittedScreenSize.width, available.height / fittedScreenSize.height));

    NSRect frame = [window frameRectForContentRect:NSMakeRect(0, 0, floor(fittedScreenSize.width * scale), floor(fittedScreenSize.height * scale))];
    // Keep the center in place, but the whole window on the screen
    frame.origin.x = round(NSMidX(window.frame) - frame.size.width / 2.0);
    frame.origin.y = round(NSMidY(window.frame) - frame.size.height / 2.0);
    frame.origin.x = MAX(NSMinX(visibleFrame), MIN(frame.origin.x, NSMaxX(visibleFrame) - frame.size.width));
    frame.origin.y = MAX(NSMinY(visibleFrame), MIN(frame.origin.y, NSMaxY(visibleFrame) - frame.size.height));
    [window setFrame:frame display:YES];
}

- (IBAction)showActualSize:(id)sender {
    [self fitWindowToScale:1.0];
}

- (IBAction)showDoubleSize:(id)sender {
    [self fitWindowToScale:2.0];
}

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

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action == @selector(restartEmulator:)) {
        item.title = self.emulatorRunning ? L(@"mac.menu.emulator.restart") : L(@"mac.menu.emulator.start");
    } else if (item.action == @selector(toggleSystemShortcuts:)) {
        item.state = [[NSUserDefaults standardUserDefaults] boolForKey:B2SystemShortcutsDefaultsKey] ? NSControlStateValueOn : NSControlStateValueOff;
    } else if (item.action == @selector(showActualSize:) || item.action == @selector(showDoubleSize:)) {
        return !(self.window.styleMask & NSWindowStyleMaskFullScreen) && fittedScreenSize.width > 0;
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

    // For the text fields in the settings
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
