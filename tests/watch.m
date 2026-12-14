#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#include <assert.h>
#include <notify.h>

// Drive callbacks and timers explicitly. Never launch log stream or change Control Center.
static dispatch_block_t timer;
static BOOL asleep = YES;
static NSString *wakeLog;
static int logQueries;

static void fireTimer(void) {
    dispatch_block_t callback = timer;
    assert(callback);
    timer = nil;
    callback();
}

@interface TestTask : NSObject
@property NSURL *executableURL;
@property NSArray *arguments;
@property NSPipe *standardOutput;
@property NSFileHandle *standardError;
@end
@implementation TestTask
- (BOOL)launchAndReturnError:(NSError **)error {
    if (![self.arguments.firstObject isEqual:@"show"]) return NO;
    logQueries++;
    [self.standardOutput.fileHandleForWriting writeData:[wakeLog dataUsingEncoding:NSUTF8StringEncoding]];
    [self.standardOutput.fileHandleForWriting closeFile];
    return YES;
}
- (void)waitUntilExit {}
- (int)terminationStatus { return 0; }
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

static void checkWakeRecovery(SidecarDevice *a, SidecarDevice *b, NSError *failure) {
    NSNotificationCenter *workspace = [NSNotificationCenter new];
    observeDisplayPower(workspace);
    void (^wake)(void) = ^{ [workspace postNotificationName:NSWorkspaceScreensDidWakeNotification object:nil]; };
    a.identifier = [[NSUUID alloc] initWithUUIDString:@"1234ABCD-1111-2222-3333-444444444444"];
    b.status = kSidecarStatusUSB;
    available = @[a, b];
    asleep = NO;
    portsChanged(YES);
    complete(nil);
    available = @[b, a];

    NSString *resume = @"SidecarDisplayAgent[1:2] === Display Wake: Reconnecting ===\n"
                        "SidecarDisplayAgent[1:2] === Sidecar Reconnecting to iPad16,6 IDS 1234ABCD (1) ===\n"
                        "SidecarDisplayAgent[1:2] === Sidecar Connected IDS 1234ABCD [Direct] ===\n";
    NSString *error = @"SidecarDisplayAgent[1:2] Sidecar Error Alert: SidecarErrorDomain (-101) <private>\n";
    NSString *video = @"SidecarDisplayAgent[1:2] AVCVideoStream-didStart\n";
    NSString *failed = [resume stringByAppendingString:error];

    // Give macOS the first chance to resume, without reading the log on success.
    wake();
    assert(timer && !reply);
    fireTimer();
    assert(!reply && !logQueries);

    // A manual disconnect, a later failure after video starts, or a different iPad must stay idle.
    sessions = @[];
    for (NSString *log in @[@"", error, resume, [resume stringByAppendingString:video],
                            [[resume stringByAppendingString:video] stringByAppendingString:error],
                            [failed stringByAppendingString:video],
                            [failed stringByAppendingString:@"SidecarDisplayAgent[1:2] === Display Wake ===\n"],
                            [failed stringByReplacingOccurrencesOfString:@"1234ABCD" withString:@"99999999"]]) {
        wakeLog = log;
        wake();
        fireTimer();
        tryConnect();
        assert(!reply);
    }

    // The failed wake looked connected for 9 ms but video never started.
    wakeLog = failed;
    wake();
    assert(!reply);
    fireTimer();
    assert(connectingTo == a);
    complete(nil);
    fireTimer();  // The late check must not issue a second request.
    assert(!reply);

    // The original iPad may regain USB later. A different USB iPad is never a substitute.
    sessions = @[];
    a.status = 0;
    wake();
    fireTimer();
    tryConnect();
    assert(!reply);
    a.status = kSidecarStatusUSB;
    tryConnect();
    assert(connectingTo == a);
    complete(failure);
    tryConnect();
    assert(!reply);
    fireTimer();
    assert(!reply);

    // If macOS takes longer to report the failure, the late check can still recover it.
    wakeLog = [resume stringByAppendingString:@"SidecarDisplayAgent[1:2] Reconnect Failed\n"];
    sessions = @[a];
    wake();
    fireTimer();
    assert(!reply);
    sessions = @[];
    fireTimer();
    assert(connectingTo == a);
    complete(nil);

    // The opportunity to recover expires even if USB later becomes available.
    sessions = @[];
    a.status = 0;
    wake();
    fireTimer();
    fireTimer();
    a.status = kSidecarStatusUSB;
    tryConnect();
    assert(!reply);

    // A session started elsewhere while USB was unavailable must survive.
    a.status = 0;
    wake();
    fireTimer();
    sessions = @[b];
    a.status = kSidecarStatusUSB;
    tryConnect();
    sessions = @[];
    tryConnect();
    assert(!reply);

    // A new sleep cancels an outstanding retry.
    a.status = 0;
    wake();
    fireTimer();
    [workspace postNotificationName:NSWorkspaceScreensDidSleepNotification object:nil];
    a.status = kSidecarStatusUSB;
    tryConnect();
    assert(!reply);

    // A stale check cannot act after a second wake or a cable change.
    wake();
    dispatch_block_t stale = timer;
    wake();
    sessions = @[];
    stale();
    assert(!reply);
    dispatch_block_t pending = timer;
    portsChanged(NO);
    pending();
    assert(!reply);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        SidecarDevice *a = [SidecarDevice new], *b = [SidecarDevice new];
        a.identifier = [NSUUID UUID];
        a.name = @"A";
        a.status = kSidecarStatusUSB;
        b.identifier = [NSUUID UUID];
        b.name = @"B";
        NSError *failure = [NSError errorWithDomain:@"Test" code:1 userInfo:nil];

        if (argc == 2 && !strcmp(argv[1], "wake")) {
            checkWakeRecovery(a, b, failure);
            return 0;
        }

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
            if (i < 2) fireTimer();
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
        fireTimer();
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
        fireTimer();
        assert(disconnectingFrom == refreshed);
        complete(nil);

        // A manual switch to another iPad while waiting must survive the fallback.
        portsChanged(YES);
        complete(nil);
        portsChanged(NO);
        sessions = @[b];
        fireTimer();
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
        fireTimer();
        assert(disconnectingFrom == a);
        complete(nil);
        assert(connectingTo == b);
    }
    return 0;
}
