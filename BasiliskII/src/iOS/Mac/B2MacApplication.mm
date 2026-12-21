//
//  B2MacApplication.mm
//  MacQuadra Mac
//

#import "B2MacApplication.h"
#import "B2AppDelegate+Mac.h"

@implementation B2MacApplication

// Key events must be caught here: NSApplication offers them to the main menu before any window or
// view sees them, and it drops the key-up events of Command shortcuts.
- (void)sendEvent:(NSEvent *)event {
    switch (event.type) {
        case NSEventTypeKeyDown:
        case NSEventTypeKeyUp:
        case NSEventTypeFlagsChanged:
            if ([[B2AppDelegate sharedInstance] forwardKeyboardEvent:event]) {
                return;
            }
            break;
        default:
            break;
    }
    [super sendEvent:event];
}

@end
