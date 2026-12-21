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
/// Takes effect only with the Accessibility permission.
@property (nonatomic, assign) BOOL capturesSystemShortcuts;

/// Returns YES if the event was consumed.
- (BOOL)handleEvent:(NSEvent *)event;

@end

NS_ASSUME_NONNULL_END
