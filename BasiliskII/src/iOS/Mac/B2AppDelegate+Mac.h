//
//  B2AppDelegate+Mac.h
//  MacQuadra Mac
//

#import "B2AppDelegate.h"

NS_ASSUME_NONNULL_BEGIN

@interface B2AppDelegate (Mac)

@property (readonly, nonatomic) NSString *documentsPath;

/// YES while all key presses belong to the emulated Mac.
@property (readonly, nonatomic) BOOL keyboardCaptured;

- (void)emulatorStateDidChange;
- (IBAction)showSettings:(nullable id)sender;
- (IBAction)restartEmulator:(nullable id)sender;

/// Returns YES if the event was sent to the emulated Mac and must not be handled by the app.
- (BOOL)forwardKeyboardEvent:(NSEvent *)event;

/// Resets a disk image to its snapshot, stopping and restarting the emulator if necessary.
- (void)restoreSnapshotForVolumePath:(NSString *)volumePath completion:(void (^)(void))completion;
- (void)startOrRestartEmulator;
- (void)showAlertWithTitle:(NSString *)title message:(nullable NSString *)message;

@end

NS_ASSUME_NONNULL_END
