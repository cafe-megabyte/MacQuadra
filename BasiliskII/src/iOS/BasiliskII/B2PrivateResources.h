//
//  B2PrivateResources.h
//  BasiliskII
//

#if TARGET_OS_OSX
#import <Cocoa/Cocoa.h>
typedef NSWindow B2PresentationHost;
#else
#import <UIKit/UIKit.h>
typedef UIViewController B2PresentationHost;
#endif

NS_ASSUME_NONNULL_BEGIN

@interface B2PrivateResources : NSObject

@property (class, readonly, strong) B2PrivateResources *sharedInstance NS_SWIFT_NAME(shared);
- (BOOL)prepareResourcesIfNeededFromViewController:(B2PresentationHost *)viewController completion:(nullable dispatch_block_t)completion NS_SWIFT_NAME(prepareResourcesIfNeeded(from:completion:));
- (BOOL)allRequiredResourcesConfigured;

@end

NS_ASSUME_NONNULL_END
