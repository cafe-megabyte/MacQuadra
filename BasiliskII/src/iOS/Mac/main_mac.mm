//
//  main_mac.mm
//  MacQuadra Mac
//

#import "B2MacApplication.h"
#import "B2AppDelegate.h"

int main(int argc, const char *argv[])
{
    @autoreleasepool {
        NSApplication *application = [B2MacApplication sharedApplication];
        application.delegate = [B2AppDelegate sharedInstance];
        [application run];
    }
    return 0;
}
