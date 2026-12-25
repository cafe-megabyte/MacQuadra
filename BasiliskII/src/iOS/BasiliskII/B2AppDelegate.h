//
//  B2AppDelegate.h
//  BasiliskII
//
//  Created by Jesús A. Álvarez on 08/03/2014.
//  Copyright (c) 2014 namedfork. All rights reserved.
//

#if TARGET_OS_OSX
#import <Cocoa/Cocoa.h>
#else
#import <UIKit/UIKit.h>
#import "B2DesktopDatabase.h"
#endif

NS_ASSUME_NONNULL_BEGIN

/// The emulator core that is used from the next start of the emulated Mac on
extern NSString * const B2EmulatorCoreDefaultsKey;
extern NSString * const B2EmulatorCore68k;
extern NSString * const B2EmulatorCorePPC;

#if TARGET_OS_OSX
// The AppKit side of this class lives in Mac/B2AppDelegate+Mac.mm
@interface B2AppDelegate : NSObject <NSApplicationDelegate>
#else
@interface B2AppDelegate : UIResponder <UIApplicationDelegate, B2DesktopDelegate>
#endif

@property (class, readonly, strong) B2AppDelegate *sharedInstance NS_SWIFT_NAME(shared);
#if TARGET_OS_OSX
@property (strong, nonatomic) NSWindow *window;
#else
@property (strong, nonatomic) UIWindow *window;
#endif
#if !TARGET_OS_OSX
@property (readonly, nonatomic) NSString *documentsPath;
#endif
@property (readonly, nonatomic) NSString *defaultFileSharingPath;
@property (readonly, nonatomic) NSString *fileSharingPath;
@property (readonly, nonatomic) NSString *fileSharingDisplayName;
@property (readonly, nonatomic) BOOL usingDefaultFileSharingPath;
@property (readonly, nonatomic) BOOL emulatorRunning;
#if !TARGET_OS_OSX
@property (readonly, nonatomic) NSString *userKeyboardLayoutsPath;
@property (readonly, nonatomic, getter = isSandboxed) BOOL sandboxed;
@property (readonly, nonatomic) NSArray<NSString *> *availableDiskImages;
@property (readonly, nonatomic) NSArray<NSString *> *availableKeyboardLayouts;
#endif

- (void)startEmulator;
- (void)terminateEmulator;
- (void)backupPRAMOfRunningEmulator;
- (void)terminateApplicationAfterEmulatorStopped;
#if TARGET_OS_OSX
- (void)initEmulator;
#else
- (void)activateMainScreen;
- (void)settingsPresentationDidBegin;
- (BOOL)openURL:(NSURL *)url inPlace:(BOOL)inPlace;
- (BOOL)performShortcutItem:(UIApplicationShortcutItem *)shortcutItem;
#endif
- (BOOL)setFileSharingDirectoryURL:(NSURL *)url error:(NSError **)error;
- (void)resetFileSharingDirectory;
#if !TARGET_OS_OSX
- (void)showAlertWithTitle:(NSString *)title message:(NSString *)message;
#endif

@end

NS_ASSUME_NONNULL_END

#if TARGET_OS_OSX
#import "B2AppDelegate+Mac.h"
#endif
