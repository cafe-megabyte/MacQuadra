//
//  B2MacKeyboard.mm
//  MacQuadra Mac
//

#import "B2MacKeyboard.h"

#import <Carbon/Carbon.h>
#import <IOKit/hidsystem/IOLLEvent.h>
#include <bitset>
#include "B2EmulatorCore.h"

// Declared here because adb.h needs the emulator's own integer types

static const int ADBKeyCapsLock = 0x39;

// Virtual key codes are ADB key codes, apart from the arrow keys and the modifiers on the right.
static int ADBKeyCodeForVirtualKey(unsigned short keyCode)
{
    switch (keyCode) {
        case kVK_LeftArrow:     return 0x3b;
        case kVK_RightArrow:    return 0x3c;
        case kVK_DownArrow:     return 0x3d;
        case kVK_UpArrow:       return 0x3e;
        case kVK_Control:
        case kVK_RightControl:  return 0x36;
        case kVK_RightShift:    return kVK_Shift;
        case kVK_RightOption:   return kVK_Option;
        case kVK_RightCommand:  return kVK_Command;
        case kVK_Function:      return -1;
        default:                return keyCode < 0x80 ? keyCode : -1;
    }
}

// Device dependent flag that tells the left and right modifier keys apart
static NSUInteger DeviceFlagForModifierKey(unsigned short keyCode)
{
    switch (keyCode) {
        case kVK_Command:       return NX_DEVICELCMDKEYMASK;
        case kVK_RightCommand:  return NX_DEVICERCMDKEYMASK;
        case kVK_Shift:         return NX_DEVICELSHIFTKEYMASK;
        case kVK_RightShift:    return NX_DEVICERSHIFTKEYMASK;
        case kVK_Option:        return NX_DEVICELALTKEYMASK;
        case kVK_RightOption:   return NX_DEVICERALTKEYMASK;
        case kVK_Control:       return NX_DEVICELCTLKEYMASK;
        case kVK_RightControl:  return NX_DEVICERCTLKEYMASK;
        default:                return 0;
    }
}

static CGEventRef HandleTapEvent(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *info);

@implementation B2MacKeyboard
{
    std::bitset<256> pressedKeys;   // by virtual key code
    BOOL capsLocked;
    BOOL functionKeyDown;
    CFMachPortRef eventTap;
    CFRunLoopSourceRef eventTapSource;
}

- (void)dealloc {
    [self removeEventTap];
}

#pragma mark - State

- (void)setActive:(BOOL)active {
    if (_active == active) {
        return;
    }
    _active = active;
    functionKeyDown = active && ([NSEvent modifierFlags] & NSEventModifierFlagFunction) != 0;
    if (active) {
        [self setCapsLocked:([NSEvent modifierFlags] & NSEventModifierFlagCapsLock) != 0];
    } else {
        [self releaseAllKeys];
    }
    [self updateEventTap];
}

- (void)setCapturesSystemShortcuts:(BOOL)capturesSystemShortcuts {
    _capturesSystemShortcuts = capturesSystemShortcuts;
    [self updateEventTap];
}

- (void)releaseAllKeys {
    for (unsigned short keyCode = 0; keyCode < pressedKeys.size(); keyCode++) {
        [self setKey:keyCode down:NO];
    }
}

- (void)setCapsLocked:(BOOL)locked {
    if (capsLocked == locked) {
        return;
    }
    capsLocked = locked;
    if (locked) {
        B2ActiveCore->keyDown(ADBKeyCapsLock);
    } else {
        B2ActiveCore->keyUp(ADBKeyCapsLock);
    }
}

// Both keys of a modifier pair share one ADB code; it is released with the last of them.
- (BOOL)isADBKeyDown:(int)adbKeyCode {
    for (unsigned short keyCode = 0; keyCode < pressedKeys.size(); keyCode++) {
        if (pressedKeys[keyCode] && ADBKeyCodeForVirtualKey(keyCode) == adbKeyCode) {
            return YES;
        }
    }
    return NO;
}

- (void)setKey:(unsigned short)keyCode down:(BOOL)down {
    int adbKeyCode = ADBKeyCodeForVirtualKey(keyCode);
    if (keyCode >= pressedKeys.size() || adbKeyCode < 0 || pressedKeys[keyCode] == (bool)down) {
        return;
    }
    BOOL wasDown = [self isADBKeyDown:adbKeyCode];
    pressedKeys[keyCode] = down;
    BOOL isDown = [self isADBKeyDown:adbKeyCode];
    if (isDown && !wasDown) {
        B2ActiveCore->keyDown(adbKeyCode);
    } else if (!isDown && wasDown) {
        B2ActiveCore->keyUp(adbKeyCode);
    }
}

- (void)pressCommandWithKey:(unsigned short)keyCode {
    B2ActiveCore->keyDown(kVK_Command);
    B2ActiveCore->keyDown(ADBKeyCodeForVirtualKey(keyCode));
    B2ActiveCore->keyUp(ADBKeyCodeForVirtualKey(keyCode));
    B2ActiveCore->keyUp(kVK_Command);
}

#pragma mark - Events

- (BOOL)handleEvent:(NSEvent *)event {
    if (!_active) {
        return NO;
    }
    if (eventTap != NULL && CGEventTapIsEnabled(eventTap)) {
        // The event tap has already sent this to the emulated Mac.
        return event.keyCode != kVK_Function && ![self isHostShortcut:event];
    }
    return [self forwardEvent:event];
}

- (BOOL)forwardEvent:(NSEvent *)event {
    BOOL hostKeyWasDown = self.hostKeyDown;
    BOOL forwarded = [self sendEvent:event];
    if (self.hostKeyDown != hostKeyWasDown && self.hostKeyHandler != nil) {
        self.hostKeyHandler();
    }
    return forwarded;
}

- (BOOL)sendEvent:(NSEvent *)event {
    unsigned short keyCode = event.keyCode;
    switch (event.type) {
        case NSEventTypeKeyDown:
            if ([self isHostShortcut:event]) {
                return NO;
            }
            // Mac OS generates its own key repeat
            if (!event.isARepeat) {
                [self setKey:keyCode down:YES];
            }
            return YES;
        case NSEventTypeKeyUp:
            if (keyCode >= pressedKeys.size() || !pressedKeys[keyCode]) {
                return NO;
            }
            [self setKey:keyCode down:NO];
            return YES;
        case NSEventTypeFlagsChanged:
            if (keyCode == kVK_Function) {
                functionKeyDown = (event.modifierFlags & NSEventModifierFlagFunction) != 0;
                return NO;
            }
            if (keyCode == kVK_CapsLock) {
                [self setCapsLocked:(event.modifierFlags & NSEventModifierFlagCapsLock) != 0];
                return YES;
            }
            if (NSUInteger deviceFlag = DeviceFlagForModifierKey(keyCode)) {
                [self setKey:keyCode down:(event.modifierFlags & deviceFlag) != 0];
            }
            return YES;
        default:
            return NO;
    }
}

- (BOOL)isHostKeyDown {
    return functionKeyDown || self.hostModifiersDown;
}

- (BOOL)hostModifiersDown {
    return [self isADBKeyDown:kVK_Command] && [self isADBKeyDown:kVK_Option] && [self isADBKeyDown:ADBKeyCodeForVirtualKey(kVK_Control)];
}

// The Fn/Globe key does not exist on a classic Mac, so its combinations stay with macOS (Fn-F toggles
// full screen, for example). Keys like Fn-Delete or Fn-Left arrive as Forward Delete or Home and are
// recognizable by not being printable characters.
- (BOOL)isHostShortcut:(NSEvent *)event {
    if (!_active || (event.type != NSEventTypeKeyDown && event.type != NSEventTypeKeyUp)) {
        return NO;
    }
    NSString *characters = event.charactersIgnoringModifiers.lowercaseString;
    if (functionKeyDown) {
        return [characters isEqualToString:@","] || (characters.length > 0 && [[NSCharacterSet alphanumericCharacterSet] characterIsMember:[characters characterAtIndex:0]]);
    }
    // Mac OS may use these modifiers itself, so only the shortcuts of this app are kept back.
    return self.hostModifiersDown && ([characters isEqualToString:@","] || [characters isEqualToString:@"f"]);
}

#pragma mark - System shortcuts

static BOOL CheckPermission(BOOL request)
{
    NSMutableDictionary *options = [NSMutableDictionary dictionary];
    options[(__bridge NSString *)kAXTrustedCheckOptionPrompt] = @(request);
    if (@available(macOS 27.3, *)) {
        // Permission for selected apps only is not enough to receive all key events.
        options[(__bridge NSString *)kAXTrustedCheckOptionTargetBundleIdentifier] = (__bridge NSString *)kAXTrustedCheckTargetAllApplications;
    }
    return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)options);
}

+ (BOOL)canCaptureSystemShortcuts {
    return CheckPermission(NO);
}

+ (void)requestSystemShortcutsPermission {
    CheckPermission(YES);
}

- (void)updateEventTap {
    if (!_capturesSystemShortcuts || !B2MacKeyboard.canCaptureSystemShortcuts) {
        [self removeEventTap];
        return;
    }
    if (eventTap == NULL && _active) {
        CGEventMask mask = CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp) | CGEventMaskBit(kCGEventFlagsChanged);
        // Taps at kCGHIDEventTap are reserved for the root user.
        eventTap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault, mask, HandleTapEvent, (__bridge void *)self);
        if (eventTap == NULL) {
            NSLog(@"Could not create event tap for system shortcuts");
            return;
        }
        eventTapSource = CFMachPortCreateRunLoopSource(NULL, eventTap, 0);
        CFRunLoopAddSource(CFRunLoopGetMain(), eventTapSource, kCFRunLoopCommonModes);
    }
    if (eventTap != NULL) {
        CGEventTapEnable(eventTap, _active);
    }
}

- (void)removeEventTap {
    if (eventTap == NULL) {
        return;
    }
    CFRunLoopRemoveSource(CFRunLoopGetMain(), eventTapSource, kCFRunLoopCommonModes);
    CFRelease(eventTapSource);
    eventTapSource = NULL;
    CFMachPortInvalidate(eventTap);
    CFRelease(eventTap);
    eventTap = NULL;
}

- (CGEventRef)handleTapEvent:(CGEventRef)event type:(CGEventType)type {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (_active) {
            CGEventTapEnable(eventTap, true);
        }
        return event;
    }
    NSEvent *keyEvent = _active ? [NSEvent eventWithCGEvent:event] : nil;
    if (keyEvent == nil) {
        return event;
    }
    BOOL forwarded = [self forwardEvent:keyEvent];
    // Modifiers are passed on so that macOS keeps track of their state.
    return (forwarded && type != kCGEventFlagsChanged) ? NULL : event;
}

@end

static CGEventRef HandleTapEvent(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *info)
{
    @autoreleasepool {
        return [(__bridge B2MacKeyboard *)info handleTapEvent:event type:type];
    }
}
