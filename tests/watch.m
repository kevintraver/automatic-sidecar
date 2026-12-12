#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#include <assert.h>
#include <notify.h>

// Drive callbacks and timers explicitly. Never launch log stream or change Control Center.
static dispatch_block_t timer;
static BOOL asleep = YES;
@interface TestTask : NSObject
@property NSURL *executableURL;
@property NSArray *arguments;
@property NSPipe *standardOutput;
@property NSFileHandle *standardError;
@end
@implementation TestTask
- (BOOL)launchAndReturnError:(NSError **)error { return NO; }
- (void)terminate {}
@end

#define NSTask TestTask
#define dispatch_async(queue, ...) (__VA_ARGS__)()
#define dispatch_after(deadline, queue, block) (timer = (block))
#define CGDisplayIsAsleep(display) asleep
#define notify_register_check(name, token) NOTIFY_STATUS_FAILED
#define main sidecarMain
#include "../auto-sidecar.m"
#undef main

@interface SidecarDevice ()
@property (readwrite) NSUUID *identifier;
@property (readwrite) NSString *name;
@property (readwrite) unsigned long long status;
@end
@implementation SidecarDevice
@end

static NSArray *available, *sessions;
static SidecarDevice *connectingTo, *disconnectingFrom;
static void (^reply)(NSError *);

@implementation SidecarDisplayManager
+ (instancetype)sharedManager { return [self new]; }
- (NSArray *)devices { return available; }
- (NSArray *)connectedDevices { return sessions; }
- (void)connectToDevice:(SidecarDevice *)device completion:(void (^)(NSError *))completion {
    assert(!reply);
    connectingTo = device;
    reply = completion;
}
- (void)disconnectFromDevice:(SidecarDevice *)device completion:(void (^)(NSError *))completion {
    assert(!reply);
    disconnectingFrom = device;
    reply = completion;
}
@end

static void complete(NSError *error) {
    assert(reply);
    if (!error) sessions = connectingTo ? @[connectingTo] : @[];
    void (^callback)(NSError *) = reply;
    reply = nil;
    connectingTo = disconnectingFrom = nil;
    callback(error);
}

int main(void) {
    @autoreleasepool {
        SidecarDevice *a = [SidecarDevice new], *b = [SidecarDevice new];
        a.identifier = [NSUUID UUID];
        a.name = @"A";
        a.status = kSidecarStatusUSB;
        b.identifier = [NSUUID UUID];
        b.name = @"B";
        NSError *failure = [NSError errorWithDomain:@"Test" code:1 userInfo:nil];

        if (getenv("AUTO_SIDECAR_DEVICE")) {
            // The configured A is nearby while B is plugged in.
            available = @[b, a];
            a.status = 0;
            b.status = kSidecarStatusUSB;
            portsChanged(YES);
            directLinkChanged(YES);
            assert(!reply);
            available = @[a];
            directLinkChanged(YES);
            assert(!reply);
            a.status = kSidecarStatusUSB;
            tryConnect();
            assert(connectingTo == a);
            return 0;
        }

        // An unrelated wireless session stays open.
        available = @[b, a];
        sessions = @[b];
        portsChanged(YES);
        portsChanged(NO);
        assert(!reply);

        // A restart while the selected USB session is already running keeps it under management.
        sessions = @[a];
        portsChanged(YES);
        assert(!reply);
        portsChanged(NO);
        assert(disconnectingFrom == a);
        complete(nil);

        // DirectLink alone cannot identify one of several iPads.
        sessions = @[];
        a.status = 0;
        portsChanged(YES);
        directLinkChanged(YES);
        assert(!reply);
        a.status = kSidecarStatusUSB;
        tryConnect();
        assert(connectingTo == a);
        complete(nil);

        // Replugging during an outstanding disconnect must reconnect when it finishes.
        portsChanged(NO);
        assert(disconnectingFrom == a);
        portsChanged(YES);
        complete(nil);
        assert(connectingTo == a);

        // A late failure belongs to the old cable connection. The new one gets all three tries.
        portsChanged(NO);
        portsChanged(YES);
        complete(failure);
        for (int i = 0; i < 3; ++i) {
            assert(connectingTo == a);
            complete(failure);
            if (i < 2) timer();
        }
        tryConnect();
        assert(!reply);
        portsChanged(NO);

        // An old timer cannot retry the next plug-in.
        portsChanged(YES);
        complete(failure);
        dispatch_block_t oldRetry = timer;
        portsChanged(NO);
        portsChanged(YES);
        complete(failure);
        oldRetry();
        assert(!reply);
        timer();
        assert(connectingTo == a);

        // A late success still needs to be cleaned up if the cable is gone.
        portsChanged(NO);
        complete(nil);
        assert(disconnectingFrom == a);
        complete(nil);

        // Cancel an unplug during the wireless handoff, even if Sidecar refreshes its objects.
        asleep = NO;
        portsChanged(YES);
        complete(nil);
        portsChanged(NO);
        dispatch_block_t oldFallback = timer;
        portsChanged(YES);
        oldFallback();
        assert(!reply);
        SidecarDevice *refreshed = [SidecarDevice new];
        refreshed.identifier = a.identifier;
        refreshed.name = a.name;
        sessions = @[refreshed];
        portsChanged(NO);
        timer();
        assert(disconnectingFrom == refreshed);
        complete(nil);

        // A manual switch to another iPad while waiting must survive the fallback.
        portsChanged(YES);
        complete(nil);
        portsChanged(NO);
        sessions = @[b];
        timer();
        assert(!reply);

        // The single-iPad fast path still works before Sidecar publishes USB status.
        asleep = YES;
        sessions = @[];
        available = @[a];
        a.status = 0;
        portsChanged(YES);
        assert(!reply);
        directLinkChanged(YES);
        assert(connectingTo == a);
        complete(nil);

        // A failed disconnect on replug must not lose track of our still-active session.
        portsChanged(NO);
        portsChanged(YES);
        complete(failure);
        a.status = kSidecarStatusUSB;
        tryConnect();
        portsChanged(NO);
        assert(disconnectingFrom == a);
        complete(nil);

        // If the old session drops during a replug, connect once the cable is ready again.
        asleep = NO;
        portsChanged(YES);
        complete(nil);
        portsChanged(NO);
        a.status = 0;
        portsChanged(YES);
        sessions = @[];
        a.status = kSidecarStatusUSB;
        tryConnect();
        assert(connectingTo == a);

        // A late success for A cannot consume a new plug-in for B.
        portsChanged(NO);
        a.status = 0;
        b.status = kSidecarStatusUSB;
        available = @[a, b];
        portsChanged(YES);
        complete(nil);
        timer();
        assert(disconnectingFrom == a);
        complete(nil);
        assert(connectingTo == b);
    }
    return 0;
}
