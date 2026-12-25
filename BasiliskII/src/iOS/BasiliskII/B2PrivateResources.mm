//
//  B2PrivateResources.mm
//  BasiliskII
//

#import "B2PrivateResources.h"
#import "B2AppDelegate.h"

#import <QuartzCore/QuartzCore.h>

#include <zlib.h>

#if __has_include("B2PrivateResourceURLs.h")
#import "B2PrivateResourceURLs.h"
#endif

#ifdef B2_PRIVATE_ROM_ZIP_URL
#error B2_PRIVATE_ROM_ZIP_URL is now B2_PRIVATE_ROM_ZIP_URL_68K. Rename it in B2PrivateResourceURLs.h and add B2_PRIVATE_ROM_ZIP_URL_PPC, see B2PrivateResourceURLs.example.h.
#endif

#ifndef B2_PRIVATE_ROM_ZIP_URL_68K
#define B2_PRIVATE_ROM_ZIP_URL_68K nil
#endif

#ifndef B2_PRIVATE_ROM_ZIP_URL_PPC
#define B2_PRIVATE_ROM_ZIP_URL_PPC nil
#endif

#ifndef B2_PRIVATE_DISK_ZIP_URL
#define B2_PRIVATE_DISK_ZIP_URL nil
#endif

typedef void (^B2ZipProgressHandler)(int64_t receivedBytes, int64_t expectedBytes);

typedef NS_ENUM(NSInteger, B2PrivateResourceKind) {
    B2PrivateResourceKindROM68K,
    B2PrivateResourceKindROMPPC,
    B2PrivateResourceKindDisk,
};

static uint16_t B2ReadUInt16LE(const uint8_t *bytes)
{
    return (uint16_t)bytes[0] | ((uint16_t)bytes[1] << 8);
}

static uint32_t B2ReadUInt32LE(const uint8_t *bytes)
{
    return (uint32_t)bytes[0] | ((uint32_t)bytes[1] << 8) | ((uint32_t)bytes[2] << 16) | ((uint32_t)bytes[3] << 24);
}

@interface B2ZipDownload : NSObject <NSURLSessionDataDelegate>

- (instancetype)initWithURL:(NSURL *)url destinationPath:(NSString *)destinationPath progressHandler:(B2ZipProgressHandler)progressHandler;
- (BOOL)run:(NSError **)error;

@end

@implementation B2ZipDownload
{
    NSURL *_url;
    NSString *_destinationPath;
    NSString *_temporaryPath;
    NSFileHandle *_outputFile;
    NSMutableData *_headerData;
    B2ZipProgressHandler _progressHandler;
    z_stream _zstream;
    dispatch_semaphore_t _semaphore;
    NSError *_error;
    int64_t _receivedBytes;
    int64_t _expectedBytes;
    uint16_t _method;
    uint16_t _flags;
    uint32_t _compressedSize;
    uint32_t _remainingStoredBytes;
    NSUInteger _bytesToSkip;
    BOOL _headerRead;
    BOOL _inflateInitialized;
    BOOL _finishedEntry;
}

- (instancetype)initWithURL:(NSURL *)url destinationPath:(NSString *)destinationPath progressHandler:(B2ZipProgressHandler)progressHandler
{
    self = [super init];
    if (self) {
        _url = url;
        _destinationPath = destinationPath;
        _temporaryPath = [destinationPath stringByAppendingString:@".download"];
        _headerData = [NSMutableData dataWithCapacity:30];
        _progressHandler = [progressHandler copy];
        _expectedBytes = NSURLSessionTransferSizeUnknown;
    }
    return self;
}

- (BOOL)run:(NSError **)error
{
    [[NSFileManager defaultManager] removeItemAtPath:_temporaryPath error:nil];
    [[NSFileManager defaultManager] createFileAtPath:_temporaryPath contents:nil attributes:nil];
    _outputFile = [NSFileHandle fileHandleForWritingAtPath:_temporaryPath];
    if (_outputFile == nil) {
        [self failWithMessage:L(@"privateResources.error.destinationFile")];
        if (error) *error = _error;
        return NO;
    }

    _semaphore = dispatch_semaphore_create(0);
    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration delegate:self delegateQueue:nil];
    [[session dataTaskWithURL:_url] resume];
    dispatch_semaphore_wait(_semaphore, DISPATCH_TIME_FOREVER);
    [session finishTasksAndInvalidate];

    if (_inflateInitialized) {
        inflateEnd(&_zstream);
        _inflateInitialized = NO;
    }
    [_outputFile closeFile];
    _outputFile = nil;

    if (_error != nil || !_finishedEntry) {
        [[NSFileManager defaultManager] removeItemAtPath:_temporaryPath error:nil];
        if (_error == nil) {
            [self failWithMessage:L(@"privateResources.error.zipIncomplete")];
        }
        if (error) *error = _error;
        return NO;
    }

    [[NSFileManager defaultManager] removeItemAtPath:_destinationPath error:nil];
    BOOL moved = [[NSFileManager defaultManager] moveItemAtPath:_temporaryPath toPath:_destinationPath error:error];
    if (!moved) {
        [[NSFileManager defaultManager] removeItemAtPath:_temporaryPath error:nil];
    }
    return moved;
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition disposition))completionHandler
{
    NSHTTPURLResponse *httpResponse = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
    if (httpResponse != nil && (httpResponse.statusCode < 200 || httpResponse.statusCode >= 300)) {
        [self failWithMessage:LX(@"privateResources.error.httpStatus", (long)httpResponse.statusCode)];
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    _expectedBytes = response.expectedContentLength;
    [self reportProgress];
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data
{
    if (_error != nil || _finishedEntry) {
        return;
    }
    _receivedBytes += (int64_t)data.length;
    [self reportProgress];
    [self processBytes:(const uint8_t *)data.bytes length:data.length];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error
{
    if (error != nil && _error == nil) {
        _error = error;
    }
    dispatch_semaphore_signal(_semaphore);
}

- (void)reportProgress
{
    if (_progressHandler != nil) {
        _progressHandler(_receivedBytes, _expectedBytes);
    }
}

- (void)processBytes:(const uint8_t *)bytes length:(NSUInteger)length
{
    NSUInteger offset = 0;
    while (offset < length && _error == nil && !_finishedEntry) {
        if (!_headerRead) {
            NSUInteger needed = 30 - _headerData.length;
            NSUInteger count = MIN(needed, length - offset);
            [_headerData appendBytes:bytes + offset length:count];
            offset += count;
            if (_headerData.length == 30 && ![self readHeader]) {
                return;
            }
        } else if (_bytesToSkip > 0) {
            NSUInteger count = MIN(_bytesToSkip, length - offset);
            offset += count;
            _bytesToSkip -= count;
        } else if (_method == 0) {
            NSUInteger count = MIN((NSUInteger)_remainingStoredBytes, length - offset);
            [_outputFile writeData:[NSData dataWithBytes:bytes + offset length:count]];
            offset += count;
            _remainingStoredBytes -= (uint32_t)count;
            if (_remainingStoredBytes == 0) {
                _finishedEntry = YES;
            }
        } else if (_method == 8) {
            [self inflateBytes:bytes + offset length:(uint32_t)(length - offset)];
            offset = length;
        } else {
            [self failWithMessage:L(@"privateResources.error.zipMethod")];
        }
    }
}

- (BOOL)readHeader
{
    const uint8_t *bytes = (const uint8_t *)_headerData.bytes;
    if (B2ReadUInt32LE(bytes) != 0x04034b50) {
        [self failWithMessage:L(@"privateResources.error.notZip")];
        return NO;
    }

    _flags = B2ReadUInt16LE(bytes + 6);
    _method = B2ReadUInt16LE(bytes + 8);
    _compressedSize = B2ReadUInt32LE(bytes + 18);
    uint16_t fileNameLength = B2ReadUInt16LE(bytes + 26);
    uint16_t extraLength = B2ReadUInt16LE(bytes + 28);
    _bytesToSkip = (NSUInteger)fileNameLength + (NSUInteger)extraLength;

    if ((_flags & 0x0001) != 0) {
        [self failWithMessage:L(@"privateResources.error.zipEncrypted")];
        return NO;
    }
    if (_method != 0 && _method != 8) {
        [self failWithMessage:L(@"privateResources.error.zipMethod")];
        return NO;
    }
    if (_method == 0 && (_flags & 0x0008) != 0) {
        [self failWithMessage:L(@"privateResources.error.zipStoredSize")];
        return NO;
    }
    if (_method == 0) {
        _remainingStoredBytes = _compressedSize;
    } else {
        memset(&_zstream, 0, sizeof(_zstream));
        int result = inflateInit2(&_zstream, -MAX_WBITS);
        if (result != Z_OK) {
            [self failWithMessage:L(@"privateResources.error.zipInit")];
            return NO;
        }
        _inflateInitialized = YES;
    }
    _headerRead = YES;
    return YES;
}

- (void)inflateBytes:(const uint8_t *)bytes length:(uint32_t)length
{
    uint8_t output[64 * 1024];
    _zstream.next_in = (Bytef *)bytes;
    _zstream.avail_in = length;

    while (_zstream.avail_in > 0 && _error == nil && !_finishedEntry) {
        _zstream.next_out = output;
        _zstream.avail_out = sizeof(output);
        int result = inflate(&_zstream, Z_NO_FLUSH);
        NSUInteger produced = sizeof(output) - _zstream.avail_out;
        if (produced > 0) {
            [_outputFile writeData:[NSData dataWithBytes:output length:produced]];
        }
        if (result == Z_STREAM_END) {
            _finishedEntry = YES;
            break;
        }
        if (result != Z_OK) {
            [self failWithMessage:L(@"privateResources.error.zipDecompress")];
            break;
        }
        if (produced == 0 && _zstream.avail_in == 0) {
            break;
        }
    }
}

- (void)failWithMessage:(NSString *)message
{
    NSDictionary *userInfo = @{NSLocalizedDescriptionKey: message};
    _error = [NSError errorWithDomain:@"B2PrivateResources" code:1 userInfo:userInfo];
}

@end

@implementation B2PrivateResources
{
    BOOL _didPrepare;
    BOOL _busy;
    BOOL _preparationActive;
}

+ (instancetype)sharedInstance
{
    static B2PrivateResources *sharedInstance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedInstance = [B2PrivateResources new];
    });
    return sharedInstance;
}

- (BOOL)prepareResourcesIfNeededFromViewController:(B2PresentationHost *)viewController completion:(dispatch_block_t)completion
{
#if TARGET_OS_OSX
    BOOL hostIsBusy = viewController.attachedSheet != nil;
#else
    BOOL hostIsBusy = viewController.presentedViewController != nil;
#endif
    if (_preparationActive || _busy || hostIsBusy) {
        return YES;
    }
    if (_didPrepare) {
        return NO;
    }
    _didPrepare = YES;
    dispatch_block_t finish = ^{
        self->_preparationActive = NO;
        if (completion) completion();
    };
    NSMutableArray<NSNumber *> *missingKinds = [NSMutableArray new];
    for (NSNumber *kind in @[@(B2PrivateResourceKindROM68K), @(B2PrivateResourceKindROMPPC), @(B2PrivateResourceKindDisk)]) {
        if (![self configureExistingResourceForKind:(B2PrivateResourceKind)kind.integerValue] && ![self canSkipKind:(B2PrivateResourceKind)kind.integerValue]) {
            [missingKinds addObject:kind];
        }
    }
    if (missingKinds.count == 0) {
        return NO;
    }

    _preparationActive = YES;
    [self prepareKinds:missingKinds fromViewController:viewController completion:finish];
    return YES;
}

- (void)prepareKinds:(NSArray<NSNumber *> *)kinds fromViewController:(B2PresentationHost *)viewController completion:(dispatch_block_t)completion
{
    if (kinds.count == 0) {
        completion();
        return;
    }
    [self prepareKind:(B2PrivateResourceKind)kinds.firstObject.integerValue fromViewController:viewController completion:^{
        [self prepareKinds:[kinds subarrayWithRange:NSMakeRange(1, kinds.count - 1)] fromViewController:viewController completion:completion];
    }];
}

// The PowerPC ROM is optional: without a URL the app works as before
- (BOOL)canSkipKind:(B2PrivateResourceKind)kind
{
    return kind == B2PrivateResourceKindROMPPC && [self urlStringForKind:kind].length == 0;
}

- (BOOL)allRequiredResourcesConfigured
{
    return [self configuredResourceExistsForKind:B2PrivateResourceKindROM68K] && [self configuredResourceExistsForKind:B2PrivateResourceKindDisk];
}

- (void)prepareKind:(B2PrivateResourceKind)kind fromViewController:(B2PresentationHost *)viewController completion:(dispatch_block_t)completion
{
    if ([self configureExistingResourceForKind:kind]) {
        if (completion) completion();
        return;
    }

    NSString *urlString = [self urlStringForKind:kind];
    if (urlString.length == 0) {
        [self showMissingURLAlertForKind:kind fromViewController:viewController completion:completion];
        return;
    }

    [self downloadKind:kind urlString:urlString fromViewController:viewController completion:completion];
}

- (BOOL)configureExistingResourceForKind:(B2PrivateResourceKind)kind
{
    if ([self configuredResourceExistsForKind:kind]) {
        return YES;
    }

    NSString *fileName = [self firstFileNameInDocumentsForKind:kind];
    if (fileName == nil) {
        return NO;
    }

    [self configureFileName:fileName forKind:kind];
    return YES;
}

- (BOOL)configuredResourceExistsForKind:(B2PrivateResourceKind)kind
{
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    id value = [defaults objectForKey:[self defaultsKeyForKind:kind]];
    NSArray *values = [value isKindOfClass:[NSArray class]] ? value : (value ? @[value] : @[]);
    for (NSString *path in values) {
        if (![path isKindOfClass:[NSString class]] || path.length == 0) {
            continue;
        }
        NSString *cleanPath = [path hasPrefix:@"*"] ? [path substringFromIndex:1] : path;
        NSString *fullPath = [cleanPath hasPrefix:@"/"] ? cleanPath : [[[B2AppDelegate sharedInstance] documentsPath] stringByAppendingPathComponent:cleanPath];
        if ([[NSFileManager defaultManager] fileExistsAtPath:fullPath]) {
            return YES;
        }
    }
    return NO;
}

- (NSString *)firstFileNameInDocumentsForKind:(B2PrivateResourceKind)kind
{
    NSSet<NSString *> *extensions = [self extensionsForKind:kind];
    NSArray<NSString *> *fileNames = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:[[B2AppDelegate sharedInstance] documentsPath] error:nil];
    for (NSString *fileName in fileNames) {
        if ([extensions containsObject:fileName.pathExtension.lowercaseString]) {
            NSString *fullPath = [[[B2AppDelegate sharedInstance] documentsPath] stringByAppendingPathComponent:fileName];
            BOOL isDirectory = NO;
            if ([[NSFileManager defaultManager] fileExistsAtPath:fullPath isDirectory:&isDirectory] && !isDirectory && [self fileAtPath:fullPath matchesKind:kind]) {
                return fileName;
            }
        }
    }
    return nil;
}

// Both ROMs share the extension; the machine number in the header is 7 for Power Macs with a Toolbox ROM
- (BOOL)fileAtPath:(NSString *)path matchesKind:(B2PrivateResourceKind)kind
{
    if (kind == B2PrivateResourceKindDisk) {
        return YES;
    }
    NSFileHandle *file = [NSFileHandle fileHandleForReadingAtPath:path];
    NSData *header = [file readDataOfLength:10];
    [file closeFile];
    BOOL isPPC = header.length == 10 && ((const uint8_t *)header.bytes)[8] == 0x07;
    return isPPC == (kind == B2PrivateResourceKindROMPPC);
}

- (NSString *)defaultsKeyForKind:(B2PrivateResourceKind)kind
{
    switch (kind) {
        case B2PrivateResourceKindROM68K: return @"rom";
        case B2PrivateResourceKindROMPPC: return @"romppc";
        case B2PrivateResourceKindDisk: return @"disk";
    }
}

- (NSSet<NSString *> *)extensionsForKind:(B2PrivateResourceKind)kind
{
    if (kind == B2PrivateResourceKindDisk) {
        return [NSSet setWithArray:@[@"img", @"dsk", @"hd", @"disk"]];
    }
    return [NSSet setWithObject:@"rom"];
}

- (NSString *)urlStringForKind:(B2PrivateResourceKind)kind
{
    switch (kind) {
        case B2PrivateResourceKindROM68K: return B2_PRIVATE_ROM_ZIP_URL_68K;
        case B2PrivateResourceKindROMPPC: return B2_PRIVATE_ROM_ZIP_URL_PPC;
        case B2PrivateResourceKindDisk: return B2_PRIVATE_DISK_ZIP_URL;
    }
}

- (NSString *)displayNameForKind:(B2PrivateResourceKind)kind
{
    switch (kind) {
        case B2PrivateResourceKindROM68K: return L(@"privateResources.romFile");
        case B2PrivateResourceKindROMPPC: return L(@"privateResources.romFilePPC");
        case B2PrivateResourceKindDisk: return L(@"privateResources.diskImage");
    }
}

- (NSString *)downloadFileNameForKind:(B2PrivateResourceKind)kind url:(NSURL *)url
{
    NSString *fileName = url.lastPathComponent.stringByRemovingPercentEncoding;
    if ([fileName.pathExtension.lowercaseString isEqualToString:@"zip"]) {
        fileName = fileName.stringByDeletingPathExtension;
    }
    if (fileName.length == 0) {
        switch (kind) {
            case B2PrivateResourceKindROM68K: fileName = @"Quadra.ROM"; break;
            case B2PrivateResourceKindROMPPC: fileName = @"PowerMac.ROM"; break;
            case B2PrivateResourceKindDisk: fileName = @"System 7.6.1.img"; break;
        }
    }
    return fileName;
}

- (void)configureFileName:(NSString *)fileName forKind:(B2PrivateResourceKind)kind
{
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:(kind == B2PrivateResourceKindDisk) ? @[fileName] : fileName forKey:[self defaultsKeyForKind:kind]];
}

- (void)showMissingURLAlertForKind:(B2PrivateResourceKind)kind fromViewController:(B2PresentationHost *)viewController completion:(dispatch_block_t)completion
{
#if TARGET_OS_OSX
    // The settings window opens next and lets the user choose the file.
    if (completion) completion();
#else
    NSString *message = LX(@"privateResources.missingURL.message", [self displayNameForKind:kind]);
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:L(@"privateResources.missingURL.title") message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:L(@"misc.ok") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        if (completion) completion();
    }]];
    [viewController presentViewController:alert animated:YES completion:nil];
#endif
}

- (void)downloadKind:(B2PrivateResourceKind)kind urlString:(NSString *)urlString fromViewController:(B2PresentationHost *)viewController completion:(dispatch_block_t)completion
{
    NSURL *url = [NSURL URLWithString:urlString];
    if (url == nil) {
        [[B2AppDelegate sharedInstance] showAlertWithTitle:L(@"privateResources.invalidURL.title") message:urlString];
        if (completion) completion();
        return;
    }

    NSString *fileName = [self downloadFileNameForKind:kind url:url];
    NSString *destinationPath = [[[B2AppDelegate sharedInstance] documentsPath] stringByAppendingPathComponent:fileName];
    _busy = YES;
    [self presentProgressForFileName:fileName host:viewController presented:^(void (^update)(NSString *message), void (^dismiss)(dispatch_block_t dismissed)) {
        __block int64_t lastProgressUpdate = 0;
        B2ZipProgressHandler progressHandler = ^(int64_t receivedBytes, int64_t expectedBytes) {
            int64_t now = (int64_t)(CACurrentMediaTime() * 10.0);
            if (now == lastProgressUpdate) {
                return;
            }
            lastProgressUpdate = now;
            dispatch_async(dispatch_get_main_queue(), ^{
                update([self progressMessageWithReceivedBytes:receivedBytes expectedBytes:expectedBytes]);
            });
        };

        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSError *error = nil;
            BOOL success = [[[B2ZipDownload alloc] initWithURL:url destinationPath:destinationPath progressHandler:progressHandler] run:&error];
            dispatch_async(dispatch_get_main_queue(), ^{
                self->_busy = NO;
                dismiss(^{
                    if (success) {
                        [self configureFileName:fileName forKind:kind];
                    } else if (kind == B2PrivateResourceKindROMPPC) {
                        // Not needed to boot the 68k Mac, so do not interrupt; the next launch tries again
                        NSLog(@"Could not download PowerPC ROM: %@", error.localizedDescription);
                    } else {
                        [[B2AppDelegate sharedInstance] showAlertWithTitle:LX(@"privateResources.download.error.title", [self displayNameForKind:kind]) message:error.localizedDescription];
                    }
                    if (completion) completion();
                });
            });
        });
    }];
}

#if TARGET_OS_OSX

- (void)presentProgressForFileName:(NSString *)fileName host:(NSWindow *)window presented:(void (^)(void (^update)(NSString *message), void (^dismiss)(dispatch_block_t dismissed)))presented
{
    NSTextField *title = [NSTextField labelWithString:LX(@"privateResources.progress.title", fileName)];
    title.font = [NSFont boldSystemFontOfSize:NSFont.systemFontSize];
    NSProgressIndicator *indicator = [NSProgressIndicator new];
    indicator.indeterminate = YES;
    [indicator startAnimation:nil];
    NSTextField *label = [NSTextField wrappingLabelWithString:L(@"privateResources.progress.starting")];
    label.font = [NSFont monospacedDigitSystemFontOfSize:NSFont.systemFontSize weight:NSFontWeightRegular];

    NSStackView *stack = [NSStackView stackViewWithViews:@[title, indicator, label]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.edgeInsets = NSEdgeInsetsMake(20, 20, 20, 20);
    [stack.widthAnchor constraintEqualToConstant:360].active = YES;
    [label.heightAnchor constraintGreaterThanOrEqualToConstant:36].active = YES;

    NSWindow *sheet = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 360, 130) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
    sheet.contentView = stack;
    [window beginSheet:sheet completionHandler:nil];
    presented(^(NSString *message) {
        label.stringValue = message;
    }, ^(dispatch_block_t dismissed) {
        [window endSheet:sheet];
        dismissed();
    });
}

#else

- (void)presentProgressForFileName:(NSString *)fileName host:(UIViewController *)viewController presented:(void (^)(void (^update)(NSString *message), void (^dismiss)(dispatch_block_t dismissed)))presented
{
    UIAlertController *progress = [UIAlertController alertControllerWithTitle:LX(@"privateResources.progress.title", fileName) message:L(@"privateResources.progress.starting") preferredStyle:UIAlertControllerStyleAlert];
    [self updateProgressAlert:progress message:L(@"privateResources.progress.starting")];
    [viewController presentViewController:progress animated:YES completion:^{
        presented(^(NSString *message) {
            [self updateProgressAlert:progress message:message];
        }, ^(dispatch_block_t dismissed) {
            [progress dismissViewControllerAnimated:YES completion:dismissed];
        });
    }];
}

- (void)updateProgressAlert:(UIAlertController *)alert message:(NSString *)message
{
    NSMutableParagraphStyle *paragraphStyle = [NSMutableParagraphStyle new];
    paragraphStyle.alignment = NSTextAlignmentLeft;

    UIFont *font = [UIFont monospacedDigitSystemFontOfSize:UIFont.labelFontSize weight:UIFontWeightRegular];
    NSDictionary *attributes = @{NSFontAttributeName: font,
                                 NSParagraphStyleAttributeName: paragraphStyle};
    NSAttributedString *attributedMessage = [[NSAttributedString alloc] initWithString:message attributes:attributes];
    [alert setValue:attributedMessage forKey:@"attributedMessage"];
}

#endif

- (NSString *)progressMessageWithReceivedBytes:(int64_t)receivedBytes expectedBytes:(int64_t)expectedBytes
{
    NSString *received = [self progressByteCountStringForBytes:receivedBytes];
    if (expectedBytes > 0) {
        NSString *expected = [self progressByteCountStringForBytes:expectedBytes];
        double percent = ((double)receivedBytes / (double)expectedBytes) * 100.0;
        return LX(@"privateResources.progress.withExpected", received, expected, [self progressPercentString:percent]);
    }
    return LX(@"privateResources.progress.downloaded", received);
}

- (NSString *)progressByteCountStringForBytes:(int64_t)bytes
{
    double megabytes = (double)bytes / (1024.0 * 1024.0);
    return [NSString stringWithFormat:@"%@ MB", [self progressDecimalString:megabytes]];
}

- (NSString *)progressPercentString:(double)percent
{
    return [NSString stringWithFormat:@"%@%%", [self progressDecimalString:percent]];
}

- (NSString *)progressDecimalString:(double)value
{
    NSNumberFormatter *formatter = [NSNumberFormatter new];
    formatter.numberStyle = NSNumberFormatterDecimalStyle;
    formatter.minimumFractionDigits = 1;
    formatter.maximumFractionDigits = 1;
    return [formatter stringFromNumber:@(value)] ?: @"0.0";
}

@end
