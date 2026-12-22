//
//  B2ScreenView.h
//  BasiliskII
//
//  Created by Jesús A. Álvarez on 09/03/2014.
//  Copyright (c) 2014 namedfork. All rights reserved.
//

#if TARGET_OS_OSX
#import <Cocoa/Cocoa.h>
#else
#import <UIKit/UIKit.h>
#endif

NS_ASSUME_NONNULL_BEGIN

#if TARGET_OS_OSX

// Implemented in Mac/B2MacScreenView.mm
@interface B2ScreenView : NSView

@property (nonatomic, assign) CGSize screenSize;

/// Size of an emulated pixel in points when the resolution follows the window.
@property (nonatomic, readonly) CGFloat pointsPerPixel;

/// While captured, the mouse cannot leave the view and its movements are sent to the emulated Mac
/// instead of its location, like in the full screen mode of the original Basilisk II.
@property (nonatomic, assign, getter = isMouseCaptured) BOOL mouseCaptured;

- (void)reloadVideoModes;
- (CGSize)videoSizeForPreset:(NSString *)preset;
- (void)updateImage:(nullable CGImageRef)newImage;

@end

#else

@interface B2ScreenView : UIView

@property (nonatomic, assign) CGSize screenSize;
@property (nonatomic, assign) CGRect screenBounds;
@property (nonatomic, assign) CGFloat viewportScale;
@property (nonatomic, assign) CGPoint viewportOffset;
@property (nonatomic, readonly) NSArray<NSValue*> *videoModes;
@property (nonatomic, readonly) BOOL hasCustomVideoMode;
@property (nonatomic, readonly) CGFloat nativeDisplayScale;
@property (nonatomic, assign) BOOL resizePreviewActive;
@property (nonatomic, strong) IBOutletCollection(NSLayoutConstraint) NSArray<NSLayoutConstraint*> *fullScreenConstraints;
@property (nonatomic, strong) IBOutletCollection(NSLayoutConstraint) NSArray<NSLayoutConstraint*> *marginConstraints;

- (void)setViewportScale:(CGFloat)viewportScale anchoredAtPoint:(CGPoint)anchorPoint;
- (void)panViewportByTranslation:(CGPoint)translation;
- (void)resetViewportAnimated:(BOOL)animated;
- (void)refreshLayout;
- (void)restoreActiveLayoutFrameIfNeeded;
- (void)reloadVideoModes;
- (CGSize)videoSizeForPreset:(NSString *)preset;
- (CGRect)safeLayoutBoundsWithinBounds:(CGRect)bounds;
- (void)updateImage:(nullable CGImageRef)newImage;
- (void)updateResizePreviewImage:(nullable CGImageRef)newImage;
- (void)updateCustomSize:(CGSize)customSize;

@end

#endif

extern B2ScreenView* _Nullable sharedScreenView;
extern NSString * const B2VideoSizePresetDefaultsKey;
extern NSString * const B2VideoSizePresetStandard;
extern NSString * const B2VideoSizePresetLarge;
extern NSString * const B2VideoSizePresetStandardLandscape;
extern NSString * const B2VideoSizePresetLargeLandscape;

#if TARGET_OS_OSX
extern NSString * const B2VideoSizePresetScreen;
/// Width and height of an emulated pixel in pixels of the screen, like 1×, 2× and 4× in the iOS app.
/// If it is not set, an emulated pixel is one point wide and high.
extern NSString * const B2PixelScaleDefaultsKey;

static inline CGSize CGSizeFromString(NSString * _Nullable string) {
    return string ? NSSizeToCGSize(NSSizeFromString((NSString * _Nonnull)string)) : CGSizeZero;
}
#endif

NS_ASSUME_NONNULL_END
