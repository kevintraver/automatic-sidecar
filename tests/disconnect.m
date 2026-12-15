#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <unistd.h>

#define dlopen(path, mode) ((void *)1)
#define NSDistributedNotificationCenter NSNotificationCenter
#define main sidecarMain
#include "../auto-sidecar.m"
#undef main
#undef dlopen

static NSArray<SidecarDevice *> *sessions;
static SidecarDevice *failing;

@implementation SidecarDevice
- (NSString *)name { return self == failing ? @"Unavailable" : @"Available"; }
@end

@implementation SidecarDisplayManager
+ (instancetype)sharedManager { return [self new]; }
- (NSArray *)devices { return sessions; }
- (NSArray *)connectedDevices { return sessions; }
- (void)connectToDevice:(SidecarDevice *)device completion:(void (^)(NSError *))completion { abort(); }
- (void)disconnectFromDevice:(SidecarDevice *)device completion:(void (^)(NSError *))completion {
    completion(device == failing ? [NSError errorWithDomain:@"Test" code:1 userInfo:nil] : nil);
}
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc == 2) {
            alarm(5);
            SidecarDevice *working = [SidecarDevice new];
            failing = [SidecarDevice new];
            sessions = @{@"empty": @[], @"success": @[working], @"failure": @[failing],
                         @"first": @[failing, working], @"last": @[working, failing]}[@(argv[1])];
            const char *args[] = {"auto-sidecar", "disconnect"};
            return sidecarMain(2, args);
        }

        // Run the real command in a child so each case checks its process exit status.
        NSDictionary *expected = @{@"empty": @0, @"success": @0, @"failure": @1, @"first": @1, @"last": @1};
        for (NSString *scenario in expected) {
            NSTask *task = [NSTask new];
            task.executableURL = [NSURL fileURLWithPath:@(argv[0])];
            task.arguments = @[scenario];
            task.standardError = [NSFileHandle fileHandleWithNullDevice];
            NSError *error;
            if (![task launchAndReturnError:&error]) {
                NSLog(@"Could not run disconnect test: %@", error);
                return 1;
            }
            [task waitUntilExit];
            if (task.terminationReason != NSTaskTerminationReasonExit || task.terminationStatus != [expected[scenario] intValue]) {
                NSLog(@"Disconnect %@ expected %@, got %d", scenario, expected[scenario], task.terminationStatus);
                return 1;
            }
        }
    }
    return 0;
}
