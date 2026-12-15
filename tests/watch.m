#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#include <assert.h>
#include <notify.h>

// Feed compact log entries through the real stream predicate, pipe handler and main-queue callbacks.
static BOOL asleep, locked;
static NSNotificationCenter *workspace;

@interface TestPipe : NSObject
@property (copy) void (^readabilityHandler)(NSFileHandle *);
@property NSData *availableData;
@end
@implementation TestPipe
+ (instancetype)pipe { return [self new]; }
- (NSFileHandle *)fileHandleForReading { return (NSFileHandle *)self; }
- (void)closeFile {}
@end

@interface TestTask : NSObject
@property NSURL *executableURL;
@property NSArray *arguments;
@property TestPipe *standardOutput;
@property NSFileHandle *standardError;
@property NSPredicate *predicate;
@end
@implementation TestTask
- (BOOL)launchAndReturnError:(NSError **)error {
    assert([self.arguments.firstObject isEqual:@"stream"]);
    NSUInteger i = [self.arguments indexOfObject:@"--predicate"];
    assert(i != NSNotFound);
    self.predicate = [NSPredicate predicateWithFormat:self.arguments[i+1]];
    return YES;
}
- (void)terminate { self.standardOutput.readabilityHandler = nil; }
@end

#define NSPipe TestPipe
#define NSTask TestTask
#define NSDistributedNotificationCenter NSNotificationCenter
#define dispatch_async(queue, ...) (__VA_ARGS__)()
#define CGDisplayIsAsleep(display) asleep
#define CGSessionCopyCurrentDictionary() ((CFDictionaryRef)CFBridgingRetain(@{@"CGSSessionScreenIsLocked": @(locked)}))
#define notify_register_check(name, token) ((void)(name), NOTIFY_STATUS_FAILED)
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
static SidecarDevice *a, *b, *connectingTo, *disconnectingFrom;
static NSError *failure;
static void (^reply)(NSError *);
static int connects;
static NSNumber *activeLink;

@implementation SidecarDisplayConfig
- (NSNumber *)dataLink { return activeLink; }
@end

@implementation SidecarDisplayManager (Configuration)
- (SidecarDisplayConfig *)configForDevice:(SidecarDevice *)device { return [SidecarDisplayConfig new]; }
@end

@implementation SidecarDisplayManager
+ (instancetype)sharedManager { return [self new]; }
- (NSArray *)devices { return available; }
- (NSArray *)connectedDevices { return sessions; }
- (void)connectToDevice:(SidecarDevice *)device completion:(void (^)(NSError *))completion {
    assert(!reply && !sessions.count && !asleep && !locked);
    connects++;
    connectingTo = device;
    reply = completion;
}
- (void)disconnectFromDevice:(SidecarDevice *)device completion:(void (^)(NSError *))completion {
    assert(!reply && [sessions containsObject:device]);
    disconnectingFrom = device;
    reply = completion;
}
@end

static void returnResult(NSError *error) {
    assert(reply);
    void (^callback)(NSError *) = reply;
    reply = nil;
    connectingTo = disconnectingFrom = nil;
    callback(error);
}

static void complete(NSError *error) {
    if (!error) sessions = connectingTo ? @[connectingTo] : @[];
    returnResult(error);
}

static void devicesChanged(void) {
    [NSNotificationCenter.defaultCenter postNotificationName:@"SidecarDevicesChangedNotification" object:nil];
}

static void setSessions(NSArray *devices) {
    sessions = devices;
    [NSNotificationCenter.defaultCenter postNotificationName:@"SidecarDisplayManagerConnectedDevicesChangedNotification" object:nil];
}

static void displaySleep(BOOL sleep) {
    asleep = sleep;
    [workspace postNotificationName:sleep ? NSWorkspaceScreensDidSleepNotification : NSWorkspaceScreensDidWakeNotification
                            object:nil];
}

static void emit(TestTask *task, NSString *process, NSString *message) {
    if (![task.predicate evaluateWithObject:@{@"process": process, @"eventMessage": message}]) return;
    NSString *line = [NSString stringWithFormat:@"12:34:56 %@[1:2] %@\n", process, message];
    TestPipe *pipe = task.standardOutput;
    pipe.availableData = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (pipe.readabilityHandler) pipe.readabilityHandler(pipe.fileHandleForReading);
}

static void event(NSString *message) { emit(sessionWatch, @"SidecarDisplayAgent", message); }
static void direct(void) { emit(directLinkWatch, @"rapportd", @"Bonjour device changed DirectLink"); }

static void loseStream(void) {
    TestPipe *pipe = sessionWatch.standardOutput;
    pipe.availableData = [NSData data];
    pipe.readabilityHandler(pipe.fileHandleForReading);
    assert(!pipe.readabilityHandler);
}

static NSString * const awdl = @"=== Sidecar Connected IDS 1234ABCD [AWDL] ===";
static NSString * const wired = @"=== Sidecar Connected IDS 1234ABCD [Direct] ===";
static NSString * const video = @"AVCVideoStream-didStart (0x1) didSucceed=1, error=(null)";
static NSString * const alert = @"Sidecar Error Alert: SidecarErrorDomain (-101) <private>";
static NSString * const ended = @"=== Sidecar Session a1b2c3d Ended iPad16,6 IDS 1234ABCD ===";
static NSString * const manual = @"=== Sidecar Disconnect 1234ABCD (PID 1) ===";

static void resume(NSString *device) {
    event(@"=== Display Wake: Reconnecting ===");
    event(@"=== Sidecar Session 0A1B2C3D-1111-2222-3333-444444444444 ===");
    event([NSString stringWithFormat:@"=== Sidecar Reconnecting to iPad16,6 IDS %@ (1) ===", device]);
}

static void adopt(void) {
    assert(!reply);
    asleep = YES;
    portsChanged(NO);
    if (reply) complete(nil);
    asleep = NO;
    a.status = b.status = kSidecarStatusUSB;
    available = @[a, b];
    sessions = @[a];
    portsChanged(YES);
    available = @[b, a];
    assert(sessionWatch && !reply);
    connects = 0;
}

static void checkWakeRecovery(void) {
    // 17:32 wired wake. Sidecar paused and restored video before the unlock notification.
    // Neither workspace screen notification reached the command-line observer.
    adopt();
    locked = YES;
    asleep = YES;
    event(@"=== Display Sleep ===");
    event(@"=== Display Sleep: Disconnecting ===");
    event(@"=== Sidecar Session deadbeef Ended iPad16,6 IDS 1234ABCD ===");
    devicesChanged();
    asleep = NO;
    event(@"=== Display Wake ===");
    resume(@"1234ABCD");
    event(wired);
    setSessions(@[a]);
    event(video);
    locked = NO;
    [NSNotificationCenter.defaultCenter postNotificationName:@"com.apple.screenIsUnlocked" object:nil];
    assert(!reply && !connects && sessionWatch);

    // Dec 14, 14:42:13.550–14.355. The old session ends after work on the new one begins.
    adopt();
    displaySleep(YES);
    event(@"=== Display Sleep ===");
    event(@"=== Display Wake ===");
    event(@"=== Display Sleep: Disconnecting ===");
    resume(@"1234ABCD");
    displaySleep(NO);
    event(@"=== SideCar Session didClose ===");
    event(@"=== Sidecar Session deadbeef Ended iPad16,6 IDS 1234ABCD ===");
    event(@"Sidecar Session Error: SidecarErrorDomain (-101) <private>");
    event(wired);
    event(@"=== SideCar Session didClose ===");
    setSessions(@[]);
    event(alert);
    assert(!reply);
    event(ended);
    assert(connectingTo == a);
    event(ended);
    event(alert);
    devicesChanged();
    complete(nil);
    setSessions(@[]);
    assert(!reply && connects == 1);

    // Dec 14, 10:50 direct wake and 10:48 AWDL -> USB handoff. The latter logged an error.
    for (NSString *link in @[wired, awdl]) {
        adopt();
        displaySleep(NO);
        resume(@"1234ABCD");
        event(link);
        event(video);
        if (link == awdl) {
            event(@"Sidecar Session Error: SidecarErrorDomain (-204) <private>");
            event(@"=== Sidecar Session 01234567-1111-2222-3333-444444444444 ===");
            event(@"=== Sidecar Reconnecting to iPad16,6 IDS 1234ABCD (1) ===");
            event(ended);
            event(wired);
            event(video);
        }
        setSessions(@[]);
        event(alert);
        event(ended);
        assert(!reply && !connects);
    }

    // All orders of native list invalidation, USB readiness, failure and the matching session end.
    for (int i = 0; i < 4; ++i) for (int j = 0; j < 4; ++j) for (int k = 0; k < 4; ++k) {
        if (i == j || i == k || j == k) continue;
        adopt();
        a.status = 0;
        resume(@"1234ABCD");
        for (int n = 0; n < 4; ++n) {
            assert(!reply);
            if (n == i) setSessions(@[]);
            else if (n == j) { a.status = kSidecarStatusUSB; devicesChanged(); }
            else if (n == k) event(alert);
            else event(ended);
        }
        assert(connectingTo == a);
        complete(failure);
        setSessions(@[]);
        devicesChanged();
        event(alert);
        event(ended);
        assert(!reply && connects == 1);
    }

    // Explicit cancellation before the failure, during teardown or before USB returns.
    for (NSString *cancel in @[manual, @"=== Sidecar Connect DEADBEEF (PID 1) ===", video,
                               @"=== Display Wake ===", @"=== User Logout ===", @"sleep", @"switch", @"unplug", @"cli"]) {
        for (int pos = 0; pos < 3; ++pos) {
            adopt();
            a.status = 0;
            resume(@"1234ABCD");
            setSessions(@[]);
            for (int step = 0; step < 3; ++step) {
                if (step == pos) {
                    if ([cancel isEqual:@"sleep"]) displaySleep(YES);
                    else if ([cancel isEqual:@"cli"]) [NSNotificationCenter.defaultCenter
                        postNotificationName:@"com.kevintraver.auto-sidecar.disconnect" object:nil];
                    else if ([cancel isEqual:@"switch"]) { setSessions(@[b]); setSessions(@[]); }
                    else if ([cancel isEqual:@"unplug"]) portsChanged(NO);
                    else event(cancel);
                }
                if (step == 0) event(alert);
                if (step == 1) event(ended);
            }
            displaySleep(NO);
            a.status = kSidecarStatusUSB;
            devicesChanged();
            assert(!reply && !connects);
        }
    }

    adopt();
    setSessions(@[]);
    displaySleep(NO);
    event(alert);  // No resume.
    resume(@"FEEDFACE");
    event(alert);
    event(ended);
    resume(@"1234ABCD");
    event(@"Sidecar Session Error: SidecarErrorDomain (-204) <private>");
    event(ended);  // No terminal failure.
    event(manual);
    devicesChanged();
    assert(!reply && !connects);

    adopt();
    locked = YES;
    resume(@"1234ABCD");
    event(@"Reconnect Failed");
    event(ended);
    setSessions(@[]);
    assert(!reply);
    locked = NO;
    [NSNotificationCenter.defaultCenter postNotificationName:@"com.apple.screenIsUnlocked" object:nil];
    assert(connectingTo == a);
    complete(nil);

    // Another session on the same iPad supersedes a recovery whose cable has not returned.
    adopt();
    a.status = 0;
    resume(@"1234ABCD");
    event(alert);
    event(ended);
    setSessions(@[]);
    setSessions(@[a]);
    setSessions(@[]);
    a.status = kSidecarStatusUSB;
    devicesChanged();
    assert(!reply);

    // Dropped stream data cannot be used to complete an earlier wake.
    adopt();
    resume(@"1234ABCD");
    event(alert);
    TestPipe *oldPipe = sessionWatch.standardOutput;
    loseStream();
    assert(sessionWatch && sessionWatch.standardOutput != oldPipe);
    setSessions(@[]);
    event(ended);
    assert(!reply);
}

static void unplugPaused(void) {
    asleep = YES;
    portsChanged(NO);
    asleep = NO;
}

static void checkCable(void) {
    // An unrelated awdl session survives, an adopted USB session is managed.
    available = @[b, a];
    sessions = @[b];
    portsChanged(YES);
    unplugPaused();
    assert(!reply);
    sessions = @[a];
    portsChanged(YES);
    assert(!reply);
    unplugPaused();
    assert(disconnectingFrom == a);
    complete(nil);

    a.status = 0;
    portsChanged(YES);
    direct();  // Ambiguous with multiple devices.
    assert(!reply);
    a.status = kSidecarStatusUSB;
    devicesChanged();
    assert(connectingTo == a);
    complete(nil);

    // A replug during a disconnect takes effect on completion.
    unplugPaused();
    assert(disconnectingFrom == a);
    portsChanged(YES);
    complete(nil);
    assert(connectingTo == a);

    // An old failure cannot consume the new cable's attempt. Duplicate notifications aren't retries.
    portsChanged(NO);
    portsChanged(YES);
    complete(failure);
    for (int i = 0; i < 3; ++i) {
        assert(connectingTo == a);
        complete(failure);
        devicesChanged();
        devicesChanged();
        assert(!reply);
        a.status = 0;
        devicesChanged();
        a.status = kSidecarStatusUSB;
        devicesChanged();
    }
    assert(!reply);
    portsChanged(NO);

    // A late success on the old cable must still be cleaned up.
    portsChanged(YES);
    assert(connectingTo == a);
    asleep = YES;
    portsChanged(NO);
    complete(nil);
    assert(disconnectingFrom == a);
    complete(nil);
    asleep = NO;

    // Replug cancels an unplug. Only successful wireless video permits a normal disconnect.
    portsChanged(YES);
    complete(nil);
    portsChanged(NO);
    portsChanged(YES);
    event(awdl);
    event(video);
    assert(!reply);
    event(wired);
    SidecarDevice *refreshed = [SidecarDevice new];
    refreshed.identifier = a.identifier;
    refreshed.name = a.name;
    sessions = @[refreshed];
    portsChanged(NO);
    event(video);
    event(@"=== Sidecar Connected IDS FEEDFACE [AWDL] ===");
    event(video);
    event(awdl);
    event(@"AVCVideoStream-didStart (0x1) didSucceed=0");
    assert(!reply);
    event(video);
    assert(disconnectingFrom == refreshed);
    complete(nil);

    // A user switch during handoff must survive, even if the old stream reports a failure.
    portsChanged(YES);
    complete(nil);
    portsChanged(NO);
    setSessions(@[b]);
    event(@"Reconnect Failed");
    assert(!reply);

    sessions = @[];
    available = @[a];
    a.status = 0;
    portsChanged(YES);
    assert(!reply);
    direct();
    assert(connectingTo == a);
    complete(nil);

    // A failed disconnect on replug keeps track of our active session.
    unplugPaused();
    portsChanged(YES);
    complete(failure);
    a.status = kSidecarStatusUSB;
    devicesChanged();
    unplugPaused();
    assert(disconnectingFrom == a);
    complete(nil);

    // The old session can drop while identifying the new cable.
    portsChanged(YES);
    complete(nil);
    portsChanged(NO);
    a.status = 0;
    portsChanged(YES);
    setSessions(@[]);
    a.status = kSidecarStatusUSB;
    devicesChanged();
    assert(connectingTo == a);

    // A's late success cannot consume B's plug-in.
    portsChanged(NO);
    a.status = 0;
    b.status = kSidecarStatusUSB;
    available = @[a, b];
    portsChanged(YES);
    complete(nil);
    event(awdl);
    event(video);
    assert(disconnectingFrom == a);
    complete(nil);
    assert(connectingTo == b);
    complete(nil);
    portsChanged(NO);
    event(@"Reconnect Failed");
    assert(disconnectingFrom == b);
    complete(nil);

    // A wake on the missing cable must end the paused session immediately.
    available = @[a];
    a.status = kSidecarStatusUSB;
    displaySleep(YES);
    portsChanged(YES);
    assert(!reply);
    displaySleep(NO);
    complete(nil);
    portsChanged(NO);
    event(@"=== Display Wake: Reconnecting ===");
    assert(disconnectingFrom == a);
    complete(nil);

    // The cable can also come out just before Sidecar pauses. A background agent
    // may only receive the pause event from SidecarDisplayAgent.
    portsChanged(YES);
    complete(nil);
    portsChanged(NO);
    assert(!reply);
    asleep = YES;
    event(@"=== Display Sleep ===");
    event(@"=== Display Sleep: Disconnecting ===");
    assert(disconnectingFrom == a);
    complete(nil);
    asleep = NO;
    [NSNotificationCenter.defaultCenter postNotificationName:@"com.apple.screenIsUnlocked" object:nil];
    assert(!reply && !sessionWatch);

    // The cached connected-device list can lag a successful disconnect callback.
    portsChanged(YES);
    complete(nil);
    unplugPaused();
    portsChanged(YES);
    returnResult(nil);
    assert(!reply);
    setSessions(@[]);
    assert(connectingTo == a);
    complete(nil);
    unplugPaused();
    complete(nil);

    // A handoff during an in-flight connect must not be lost when no more video events are due.
    portsChanged(YES);
    portsChanged(NO);
    event(awdl);
    event(video);
    assert(!disconnectingFrom);
    returnResult(nil);
    assert(!reply);
    setSessions(@[a]);
    assert(disconnectingFrom == a);
    complete(nil);

    // A restarted watcher can adopt an already wireless session, without a fresh video event.
    activeLink = @4;
    sessions = @[a];
    portsChanged(YES);
    portsChanged(NO);
    assert(disconnectingFrom == a);
    complete(nil);
    activeLink = nil;

    // One stream restart, then no respawn loop. The native link must leave USB before cleanup.
    portsChanged(YES);
    complete(nil);
    portsChanged(NO);
    loseStream();
    loseStream();
    activeLink = @9;
    setSessions(@[a]);
    assert(!sessionWatch && !reply);
    activeLink = @4;
    setSessions(@[a]);
    assert(disconnectingFrom == a);
    complete(nil);
    activeLink = nil;

    // Don't miss a genuine loss and return of USB while the original request is in flight.
    portsChanged(YES);
    a.status = 0;
    devicesChanged();
    a.status = kSidecarStatusUSB;
    devicesChanged();
    complete(failure);
    assert(connectingTo == a);
    complete(nil);
    unplugPaused();
    complete(nil);

    // USB becoming available during an early DirectLink request is one new readiness event.
    a.status = 0;
    portsChanged(YES);
    direct();
    a.status = kSidecarStatusUSB;
    devicesChanged();
    complete(failure);
    assert(connectingTo == a);
    complete(failure);
    devicesChanged();
    direct();
    assert(!reply);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        a = [SidecarDevice new];
        a.identifier = [[NSUUID alloc] initWithUUIDString:@"1234ABCD-1111-2222-3333-444444444444"];
        a.name = @"A";
        a.status = kSidecarStatusUSB;
        b = [SidecarDevice new];
        b.identifier = [[NSUUID alloc] initWithUUIDString:@"FEEDFACE-1111-2222-3333-444444444444"];
        b.name = @"B";
        failure = [NSError errorWithDomain:@"Test" code:1 userInfo:nil];
        workspace = [NSNotificationCenter new];
        observeDisplayPower(workspace);
        observeSidecar();

        if (argc == 2 && !strcmp(argv[1], "wake")) checkWakeRecovery();
        else if (getenv("AUTO_SIDECAR_DEVICE")) {
            available = @[b, a];
            a.status = 0;
            b.status = kSidecarStatusUSB;
            portsChanged(YES);
            direct();
            assert(!reply);
            available = @[a];
            direct();
            assert(!reply);
            a.status = kSidecarStatusUSB;
            devicesChanged();
            assert(connectingTo == a);
        } else checkCable();
    }
    return 0;
}
