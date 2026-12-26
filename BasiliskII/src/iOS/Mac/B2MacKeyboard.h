//
//  B2MacKeyboard.h
//  MacQuadra Mac
//
//  Sends keyboard events to the emulated Mac, including those that macOS or AppKit
//  would otherwise treat as shortcuts.
//

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@interface B2MacKeyboard : NSObject

/// While active, key events go to the emulated Mac. Deactivating releases all pressed keys.
@property (nonatomic, assign, getter = isActive) BOOL active;

/// Also capture shortcuts that macOS handles before any app sees them, such as Command-Tab.
/// Takes effect only while canCaptureSystemShortcuts is YES.
@property (nonatomic, assign) BOOL capturesSystemShortcuts;

/// Whether the user has allowed this app to control the whole Mac, which macOS requires for this.
@property (class, nonatomic, readonly) BOOL canCaptureSystemShortcuts;

/// Lists this app under "Recently Requested" in System Settings, so that the user can choose it there.
/// Before macOS 27.3 this also showed a prompt.
+ (void)requestSystemShortcutsPermission;

/// Presses and releases a key together with Command, even while not active.
- (void)pressCommandWithKey:(unsigned short)keyCode;

/// Returns YES if the event was consumed.
- (BOOL)handleEvent:(NSEvent *)event;

/// Whether the Fn/Globe key, or Control, Option and Command together for keyboards without it, is held
/// down while active. These keys give access to the Mac outside of the emulated one.
@property (nonatomic, readonly, getter = isHostKeyDown) BOOL hostKeyDown;

/// Called on the main thread when hostKeyDown changes because of a key event.
@property (nonatomic, copy, nullable) void (^hostKeyHandler)(void);

/// YES for combinations with the host key that are not sent to the emulated Mac.
- (BOOL)isHostShortcut:(NSEvent *)event;

@end

NS_ASSUME_NONNULL_END
