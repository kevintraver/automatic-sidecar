// auto-sidecar: start Sidecar when an iPad is plugged in over USB-C, and stop it when unplugged.
//
//   auto-sidecar               watch for an iPad on a USB-C port and connect/disconnect Sidecar (run by the LaunchAgent)
//   auto-sidecar connect       connect Sidecar once and exit
//   auto-sidecar disconnect    disconnect Sidecar once and exit
//   auto-sidecar list          list Sidecar-capable devices
//
// Set AUTO_SIDECAR_DEVICE to a device name to pick one iPad when several are available.

#import <Foundation/Foundation.h>
#import <AppKit/NSWorkspace.h>
#import <IOKit/IOKitLib.h>
#import <CoreGraphics/CoreGraphics.h>
#include <dlfcn.h>
#include <notify.h>

@interface SidecarDevice : NSObject
@property (readonly) NSString *name;
@property (readonly) NSUUID *identifier;
@property (readonly) unsigned long long status;
@end

@interface SidecarDisplayManager : NSObject
+ (instancetype)sharedManager;
- (NSArray<SidecarDevice *> *)devices;
- (NSArray<SidecarDevice *> *)connectedDevices;
- (void)connectToDevice:(SidecarDevice *)device completion:(void (^)(NSError *))completion;
- (void)disconnectFromDevice:(SidecarDevice *)device completion:(void (^)(NSError *))completion;
@end

@interface SidecarDisplayConfig : NSObject
@property (readonly) NSNumber *dataLink;
@end

@interface SidecarDisplayManager (Configuration)
- (SidecarDisplayConfig *)configForDevice:(SidecarDevice *)device;
@end

// SidecarDevice.status is Rapport's device-flag word; this bit means the device is reachable over USB
// (SidecarRelay names it "USB"). Sidecar only runs a session over the cable once it's set.
static const unsigned long long kSidecarStatusUSB = 0x1000000;
static NSString * const kManualDisconnect = @"com.kevintraver.auto-sidecar.disconnect";

static SidecarDisplayManager *manager(void) {
    return [NSClassFromString(@"SidecarDisplayManager") sharedManager];
}

static NSString *preferredDeviceName(void) {
    return NSProcessInfo.processInfo.environment[@"AUTO_SIDECAR_DEVICE"];
}

static SidecarDevice *targetDevice(NSArray<SidecarDevice *> *devices, NSString *wanted, BOOL requireUSB) {
    for (SidecarDevice *d in devices) {
        if (requireUSB && !(d.status & kSidecarStatusUSB)) continue;
        if (!wanted || [d.name isEqualToString:wanted]) return d;
    }
    return nil;
}

static SidecarDevice *deviceWithID(NSArray<SidecarDevice *> *devices, NSUUID *identifier) {
    for (SidecarDevice *d in devices) {
        if ([identifier isEqual:d.identifier]) return d;
    }
    return nil;
}

// SidecarDisplayAgent publishes its sessions' state as the Darwin notification state of this name,
// (its PID << 32) | a counter. Sidecar clients such as Control Center cache the connected devices until it
// changes. Flipping the top bit, which the agent never sets, always gives a value that differs both from
// the current one and from whatever the agent sets next.
static void clearStaleConnection(void) {
    NSString *name = [NSString stringWithFormat:@"user.uid.%d.com.apple.sidecar-display-agent.connection-generation", getuid()];
    int token;
    if (notify_register_check(name.UTF8String, &token) != NOTIFY_STATUS_OK) return;
    uint64_t state = 0;
    notify_get_state(token, &state);
    notify_set_state(token, state ^ (1ULL << 63));
    notify_cancel(token);
    notify_post(name.UTF8String);
}

static void disconnectSidecar(NSArray<SidecarDevice *> *connected, void (^done)(BOOL success)) {
    if (connected.count == 0) {
        done(YES);
        return;
    }
    __block NSUInteger pending = connected.count;
    __block BOOL success = YES;
    for (SidecarDevice *device in connected) {
        NSLog(@"Disconnecting Sidecar from %@", device.name);
        [manager() disconnectFromDevice:device completion:^(NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (error) {
                    success = NO;
                    NSLog(@"Sidecar disconnect failed: %@", error.localizedDescription);
                } else {
                    NSLog(@"Sidecar disconnected from %@", device.name);
                }
                if (--pending == 0) done(success);
            });
        }];
    }
}

// The USB-C port controller reads the identity of what's plugged in over USB Power Delivery. Unlike the
// USB device list, this doesn't flap while the iPad enumerates, and it still works after a restart, when
// macOS doesn't register an iPad that stayed plugged in as a USB device.
//
// A port keeps SOPMfgString from the last device that reported one, and ConnectionActive can stay on with
// only the CC lines up: a charger plugged in where the iPad was, or moisture in the port (which also sets off
// "Liquid Detected in USB-C Port"). So also require a USB data transport, which only a real partner brings up.
static BOOL iPadOnUSBCPort(void) {
    io_iterator_t iterator;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccessoryManager"), &iterator) != KERN_SUCCESS) return NO;
    BOOL found = NO;
    io_service_t port;
    while ((port = IOIteratorNext(iterator))) {
        id maker = CFBridgingRelease(IORegistryEntryCreateCFProperty(port, CFSTR("SOPMfgString"), kCFAllocatorDefault, 0));
        id active = CFBridgingRelease(IORegistryEntryCreateCFProperty(port, CFSTR("ConnectionActive"), kCFAllocatorDefault, 0));
        id transports = CFBridgingRelease(IORegistryEntryCreateCFProperty(port, CFSTR("TransportsActive"), kCFAllocatorDefault, 0));
        BOOL usb = [transports isKindOfClass:NSArray.class] &&
                   ([transports containsObject:@"USB2"] || [transports containsObject:@"USB3"]);
        if ([active isEqual:@YES] && usb && [maker isKindOfClass:NSString.class] && [maker hasPrefix:@"iPad"]) found = YES;
        IOObjectRelease(port);
    }
    IOObjectRelease(iterator);
    return found;
}

// A pipe read can split a log entry anywhere, including in the middle of a UTF-8 character.
static void readLogEntries(NSMutableData *pending, NSData *data, NSString *entryMarker, void (^onLine)(NSString *)) {
    NSUInteger previousLength = pending.length;
    [pending appendData:data];
    const char *bytes = pending.bytes;
    NSUInteger start = 0;
    for (NSUInteger i = previousLength, end = pending.length; i < end; ++i) {
        if (bytes[i] != '\n') continue;
        NSString *line = [[NSString alloc] initWithBytes:bytes + start length:i - start encoding:NSUTF8StringEncoding];
        if ([line containsString:entryMarker]) onLine(line);
        start = i + 1;
    }
    if (start) [pending replaceBytesInRange:NSMakeRange(0, start) withBytes:NULL length:0];
}

// Runs `log stream` with a predicate, stores it in *slot, and hands each real entry (not log stream's own
// header, which repeats the predicate) to the handler on the main queue while *slot still holds it.
static void startLogWatch(NSTask *__strong *slot, NSString *process, NSString *predicate,
                          void (^onLine)(NSString *line), dispatch_block_t onLoss) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/log"];
    task.arguments = @[@"stream", @"--style", @"compact", @"--type", @"log",
                       @"--process", process, @"--predicate", predicate];
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    NSError *error;
    if (![task launchAndReturnError:&error]) {
        NSLog(@"Could not start log stream: %@", error.localizedDescription);
        return;
    }
    *slot = task;

    NSString *entryMarker = [process stringByAppendingString:@"["];  // compact entries read "... process[pid:tid] ..."
    NSMutableData *pending = [NSMutableData data];
    pipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle *handle) {
        NSData *data = handle.availableData;
        if (data.length == 0) {  // EOF: the stream was stopped. Clear the handler (else it fires forever) and close the pipe (else its fd leaks).
            handle.readabilityHandler = nil;
            [handle closeFile];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (*slot != task) return;
                *slot = nil;
                NSLog(@"Lost %@ event stream", process);
                if (onLoss) onLoss();
            });
            return;
        }
        readLogEntries(pending, data, entryMarker, ^(NSString *line) {
            dispatch_async(dispatch_get_main_queue(), ^{
                @autoreleasepool { if (*slot == task) onLine(line); }
            });
        });
    };
}

static NSTask *sessionWatch, *directLinkWatch;
static BOOL pluggedIn, wantConnect, requestInFlight, unplugging;
static NSUUID *managedID, *directLinkID;
// Sidecar's completion and the notification invalidating its cached list can arrive in either order.
static BOOL awaitingSession;
static NSUUID *disconnectedID;
static NSUInteger generation;  // changes only on cable edges
static int attempts;
static NSUUID *attemptedID;
static BOOL attemptedUSB;

static enum { NoWireless, WirelessStarting, WirelessStreaming } wireless;
static struct Wake {
    enum { Idle, Starting, Identifying, Resuming } phase;
    unsigned session;
    BOOL failed, ended, sawEmpty;
} wake;

static void tryConnect(void);
static void beginUnplug(void);
static void sessionEvent(NSString *line);

static void stopLogWatch(NSTask *__strong *slot) {
    NSTask *task = *slot;
    *slot = nil;
    [task terminate];
}

static void clearSession(void) {
    managedID = nil;
    awaitingSession = NO;
    unplugging = NO;
    wireless = NoWireless;
    wake = (struct Wake){0};
    stopLogWatch(&sessionWatch);
}

// Watch before a wake or unplug can occur. A failed wake can be over before a newly spawned
// listener sees the first event. SidecarCore reports list changes, but no reason or first frame.
static void watchSession(BOOL restartOnLoss) {
    if (sessionWatch) return;
    startLogWatch(&sessionWatch, @"SidecarDisplayAgent",
        @"eventMessage BEGINSWITH \"=== Display Wake\" OR eventMessage BEGINSWITH \"=== Display Sleep\" OR "
         "eventMessage BEGINSWITH \"=== Sidecar \" OR eventMessage BEGINSWITH \"=== User Logout\" OR "
         "eventMessage CONTAINS \"AVCVideoStream-didStart\" OR eventMessage CONTAINS \"Reconnect Failed\" OR "
         "eventMessage CONTAINS \"Sidecar Error Alert\"", ^(NSString *line) { sessionEvent(line); }, ^{
            // A missing part of a wake must never be combined with a later session.
            wake = (struct Wake){0};
            if (restartOnLoss) watchSession(NO);
            if (!sessionWatch && unplugging) beginUnplug();
        });
}

static BOOL canConnect(void) {
    if (CGDisplayIsAsleep(CGMainDisplayID())) return NO;
    NSDictionary *session = CFBridgingRelease(CGSessionCopyCurrentDictionary());
    return ![session[@"CGSSessionScreenIsLocked"] boolValue];
}

// A session adopted after an agent restart may already be on wireless, with no new handoff
// to observe. SidecarDisplayAgent maps dataLink 4 to AWDL, 6 to WiFi, 8 to USB and 9 to Direct.
static BOOL alreadyWireless(SidecarDevice *device) {
    if (!device || ![manager() respondsToSelector:@selector(configForDevice:)]) return NO;
    SidecarDisplayConfig *config = [manager() configForDevice:device];
    if (![config respondsToSelector:@selector(dataLink)]) return NO;
    NSInteger link = config.dataLink.integerValue;
    return link == 4 || link == 6;
}

static void finishUnplug(NSString *reason) {
    if (!unplugging || requestInFlight || awaitingSession) return;
    unplugging = NO;
    // Re-read the managed device. A user may have switched sessions during the handoff.
    SidecarDevice *device = deviceWithID(manager().connectedDevices, managedID);
    if (device) NSLog(@"%@; disconnecting", reason);
    requestInFlight = YES;
    disconnectSidecar(device ? @[device] : @[], ^(BOOL success) {
        requestInFlight = NO;
        if (success) {
            disconnectedID = deviceWithID(manager().connectedDevices, device.identifier).identifier;
            clearSession();
            if (device) clearStaleConnection();
            wantConnect = pluggedIn;
        }
        tryConnect();  // a new cable may have arrived during the request
    });
}

static void beginUnplug(void) {
    if (requestInFlight || !managedID) return;
    unplugging = YES;
    if (awaitingSession) return;
    // A disconnect on a dead Direct link never reaches the iPad. A paused session has
    // no video to strand, and an established wireless stream is already safe to close.
    SidecarDevice *device = deviceWithID(manager().connectedDevices, managedID);
    if (!device) finishUnplug(@"Session ended");
    else if (CGDisplayIsAsleep(CGMainDisplayID())) finishUnplug(@"Sidecar is paused");
    else if (wireless == WirelessStreaming) finishUnplug(@"Sidecar is on wireless");
    else if (!sessionWatch && alreadyWireless(device)) finishUnplug(@"Sidecar reports wireless without video events");
}

static void connectDevice(SidecarDevice *device) {
    wake = (struct Wake){0};
    NSUInteger mine = generation;
    requestInFlight = YES;
    managedID = device.identifier;
    wireless = NoWireless;
    watchSession(YES);
    NSLog(@"Connecting Sidecar to %@", device.name);
    [manager() connectToDevice:device completion:^(NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            requestInFlight = NO;
            if (!error) {
                awaitingSession = !deviceWithID(manager().connectedDevices, managedID);
                NSLog(@"Sidecar connected to %@", device.name);
            } else {
                NSLog(@"Sidecar connect failed: %@", error.localizedDescription);
                clearSession();
            }
            if (mine != generation) {
                if (pluggedIn) tryConnect();
                else if (!error) beginUnplug();
                return;
            }
            if (error && wantConnect && attempts < 3) {
                tryConnect();  // USB may have arrived during a DirectLink attempt
                return;
            }
            wantConnect = NO;
            stopLogWatch(&directLinkWatch);
        });
    }];
}

static void tryConnect(void) {
    if (requestInFlight || awaitingSession || !pluggedIn || (!wantConnect && !(wake.failed && wake.ended))) return;
    NSArray<SidecarDevice *> *connected = manager().connectedDevices;
    if (disconnectedID && deviceWithID(connected, disconnectedID)) return;
    disconnectedID = nil;
    NSArray<SidecarDevice *> *devices = manager().devices;
    if (wake.failed) {
        if (connected.count) {
            // The native list can lag the Ended event. A new session after an empty
            // list is a new user/system decision, even when it's the very same iPad.
            if (wake.sawEmpty || !deviceWithID(connected, managedID)) wake = (struct Wake){0};
            return;
        }
        wake.sawEmpty = YES;
        SidecarDevice *device = deviceWithID(devices, managedID);
        if (!(device.status & kSidecarStatusUSB) || !canConnect()) return;
        NSLog(@"Sidecar failed to resume after wake, retrying once");
        connectDevice(device);
        return;
    }

    NSString *wanted = preferredDeviceName();
    // A DirectLink announcement doesn't identify an iPad.
    BOOL direct = !wanted && devices.count == 1 && [directLinkID isEqual:devices.firstObject.identifier];
    SidecarDevice *device = targetDevice(devices, wanted, !direct);
    if (connected.count) {
        SidecarDevice *managed = deviceWithID(connected, managedID);
        if (managed && ![managedID isEqual:device.identifier]) {
            if (!device && !targetDevice(devices, nil, YES)) return;
            wantConnect = NO;
            beginUnplug();
            return;
        }
        if (!managed && (device.status & kSidecarStatusUSB)) {
            managed = deviceWithID(connected, device.identifier);
            if (managed && alreadyWireless(managed)) wireless = WirelessStreaming;
        }
        managedID = managed.identifier;
        if (managed) watchSession(YES);
        else clearSession();
        NSLog(@"Sidecar already connected");
        wantConnect = NO;
        stopLogWatch(&directLinkWatch);
        return;
    }

    if (managedID) clearSession();
    if (!device.identifier) {
        attemptedID = nil;
        return;
    }
    // Consume each readiness edge once. Duplicated notifications, our own disconnect
    // and unrelated changes in the device list must not spin up another request.
    BOOL usb = (device.status & kSidecarStatusUSB) != 0;
    if (usb) directLinkID = nil;
    if ([attemptedID isEqual:device.identifier] && (attemptedUSB || !usb)) return;
    if (!canConnect()) return;
    attemptedID = device.identifier;
    attemptedUSB = usb;
    ++attempts;
    connectDevice(device);
}

static void displayPaused(void) {
    wake = (struct Wake){0};
    wireless = NoWireless;
    finishUnplug(@"Sidecar is paused");
}

// A rapid sleep/wake starts a new UUID before the old one finishes closing. The start
// contains the full UUID. Ended prints the first 32 bits in hex without leading zeroes.
static void sessionEvent(NSString *line) {
    if (!managedID) return;
    // A LaunchAgent may see Sidecar pause without any workspace screen notification.
    if ([line containsString:@"=== Display Sleep: Disconnecting ==="]) {
        displayPaused();
        return;
    }
    if ([line containsString:@"=== Sidecar Disconnect "] || [line containsString:@"=== User Logout"]) {
        if (requestInFlight) return;  // our disconnect owns the completion
        wantConnect = NO;
        stopLogWatch(&directLinkWatch);
        clearSession();
        return;
    }
    if ([line containsString:@"=== Display Sleep ==="] || [line containsString:@"=== Display Wake ==="] ||
        [line containsString:@"=== Sidecar Connect "]) {
        wake = (struct Wake){0};
        wireless = NoWireless;
        return;
    }
    if ([line containsString:@"Display Wake: Reconnecting"]) {
        if (unplugging) finishUnplug(@"Sidecar is resuming over the unplugged cable");
        else if (pluggedIn && !requestInFlight && !wantConnect) wake = (struct Wake){ .phase = Starting };
        return;
    }

    NSRange prefix = [line rangeOfString:@"=== Sidecar Session "];
    if (prefix.location != NSNotFound && wake.phase != Idle) {
        NSScanner *scanner = [NSScanner scannerWithString:[line substringFromIndex:NSMaxRange(prefix)]];
        unsigned tag;
        if (![scanner scanHexInt:&tag]) return;
        if ([scanner scanString:@"-" intoString:NULL]) {
            wake = (struct Wake){ .phase = Identifying, .session = tag };
        } else if (wake.phase == Resuming && tag == wake.session && [scanner scanString:@"Ended" intoString:NULL]) {
            wake.ended = YES;
            tryConnect();
        }
        return;
    }

    if ([line containsString:@"=== Sidecar Reconnecting to "] || [line containsString:@"=== Sidecar Connected "]) {
        NSString *label = [NSString stringWithFormat:@"IDS %@ ", [managedID.UUIDString substringToIndex:8]];
        wireless = NoWireless;
        if (![line containsString:label]) {
            wake = (struct Wake){0};
        } else if ([line containsString:@"=== Sidecar Reconnecting to "]) {
            if (wake.phase == Identifying) wake.phase = Resuming;
        } else if ([line containsString:@"[AWDL]"] || [line containsString:@"[WiFi]"]) {
            wireless = WirelessStarting;
        }
    } else if ([line containsString:@"AVCVideoStream-didStart"] && [line containsString:@"didSucceed=1"]) {
        if (wake.phase == Resuming) NSLog(@"Sidecar resumed after wake");
        wake = (struct Wake){0};
        if (wireless == WirelessStarting) {
            wireless = WirelessStreaming;
            finishUnplug(@"Sidecar moved to wireless");
        }
    } else if ([line containsString:@"Reconnect Failed"] || [line containsString:@"Sidecar Error Alert"]) {
        if (unplugging) finishUnplug(@"Sidecar could not reconnect");
        else if (wake.phase == Resuming) {
            wake.failed = YES;
            tryConnect();
        }
    }
}

static void observeDisplayPower(NSNotificationCenter *workspace) {
    [workspace addObserverForName:NSWorkspaceScreensDidSleepNotification object:nil queue:NSOperationQueue.mainQueue
                       usingBlock:^(NSNotification *note) { displayPaused(); }];
    [workspace addObserverForName:NSWorkspaceScreensDidWakeNotification object:nil queue:NSOperationQueue.mainQueue
                       usingBlock:^(NSNotification *note) { tryConnect(); }];
    NSNotificationCenter *distributed = NSDistributedNotificationCenter.defaultCenter;
    [distributed addObserverForName:@"com.apple.screenIsUnlocked" object:nil queue:NSOperationQueue.mainQueue
                         usingBlock:^(NSNotification *note) { tryConnect(); }];
    // The CLI can be asked to disconnect between sessions, when macOS has nothing to disconnect.
    [distributed addObserverForName:kManualDisconnect object:nil queue:NSOperationQueue.mainQueue
                         usingBlock:^(NSNotification *note) {
        wantConnect = NO;
        stopLogWatch(&directLinkWatch);
        wake = (struct Wake){0};
    }];
}

static void observeSidecar(void) {
    // Prime SidecarCore's cache and internal Darwin observers. These notifications run
    // after its generation changes, so re-reading connectedDevices sees the new list.
    (void)manager().connectedDevices;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:@"SidecarDevicesChangedNotification" object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
        if (requestInFlight && attemptedID && attemptedUSB &&
            !(deviceWithID(manager().devices, attemptedID).status & kSidecarStatusUSB)) attemptedID = nil;
        tryConnect();
    }];
    [center addObserverForName:@"SidecarDisplayManagerConnectedDevicesChangedNotification" object:nil
                         queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        if (requestInFlight) return;
        NSArray *connected = manager().connectedDevices;
        if (!deviceWithID(connected, disconnectedID)) disconnectedID = nil;
        if (managedID && connected.count) {
            if (!deviceWithID(connected, managedID)) clearSession();
            else if (awaitingSession || !sessionWatch) {
                awaitingSession = NO;
                if (unplugging) beginUnplug();
            }
        }
        tryConnect();
    }];
}

static void portsChanged(BOOL now) {
    if (now == pluggedIn) return;
    pluggedIn = now;
    wake = (struct Wake){0};
    ++generation;
    wantConnect = now;
    stopLogWatch(&directLinkWatch);
    if (now) {
        NSLog(@"iPad plugged in");
        unplugging = NO;
        attempts = 0;
        attemptedID = directLinkID = nil;
        if (!preferredDeviceName()) {
            startLogWatch(&directLinkWatch, @"rapportd",
                @"eventMessage BEGINSWITH \"Bonjour device\" AND eventMessage CONTAINS \"DirectLink\"",
                ^(NSString *line) {
                    NSArray<SidecarDevice *> *devices = manager().devices;
                    BOOL up = ![line containsString:@"Bonjour device lost"];
                    directLinkID = up && devices.count == 1 ? devices.firstObject.identifier : nil;
                    tryConnect();
                }, nil);
        }
        tryConnect();
    } else {
        NSLog(@"iPad unplugged");
        beginUnplug();
    }
}

static void portMessage(void *refcon, io_service_t service, natural_t messageType, void *argument) {
    @autoreleasepool { portsChanged(iPadOnUSBCPort()); }
}

static int watch(void) {
    // The kernel sends a general-interest message on a USB-C port whenever its properties change,
    // including ConnectionActive on plug-in and unplug.
    IONotificationPortRef notifyPort = IONotificationPortCreate(kIOMainPortDefault);
    CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(notifyPort), kCFRunLoopDefaultMode);
    io_iterator_t ports;
    kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccessoryManager"), &ports);
    if (kr != KERN_SUCCESS) {
        NSLog(@"Could not list USB-C ports: 0x%x", kr);
        return 1;
    }
    io_service_t port;
    while ((port = IOIteratorNext(ports))) {
        io_object_t notification;
        kr = IOServiceAddInterestNotification(notifyPort, port, kIOGeneralInterest, portMessage, NULL, &notification);
        if (kr != KERN_SUCCESS) NSLog(@"Could not watch a USB-C port: 0x%x", kr);
        IOObjectRelease(port);
    }
    IOObjectRelease(ports);

    observeSidecar();
    observeDisplayPower(NSWorkspace.sharedWorkspace.notificationCenter);

    NSLog(@"Watching for an iPad on USB-C");
    portsChanged(iPadOnUSBCPort());  // an iPad already plugged in, including after a restart
    CFRunLoopRun();
    return 1;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (!dlopen("/System/Library/PrivateFrameworks/SidecarCore.framework/SidecarCore", RTLD_NOW)) {
            NSLog(@"Could not load SidecarCore: %s", dlerror());
            return 1;
        }
        NSString *command = argc > 1 ? @(argv[1]) : @"watch";

        if ([command isEqualToString:@"list"]) {
            NSArray *connected = manager().connectedDevices;
            for (SidecarDevice *d in manager().devices) {
                printf("%s%s%s\n", d.name.UTF8String, (d.status & kSidecarStatusUSB) ? " (USB)" : "",
                       deviceWithID(connected, d.identifier) ? " (connected)" : "");
            }
            return 0;
        }
        if ([command isEqualToString:@"connect"]) {
            SidecarDevice *device = targetDevice(manager().devices, preferredDeviceName(), NO);
            if (!device) {
                fprintf(stderr, "No Sidecar device found\n");
                return 1;
            }
            [manager() connectToDevice:device completion:^(NSError *error) {
                if (error) NSLog(@"Sidecar connect failed: %@", error.localizedDescription);
                exit(error ? 1 : 0);
            }];
            CFRunLoopRun();
            return 1;
        }
        if ([command isEqualToString:@"disconnect"]) {
            [NSDistributedNotificationCenter.defaultCenter postNotificationName:kManualDisconnect object:nil];
            disconnectSidecar(manager().connectedDevices, ^(BOOL success) { exit(success ? 0 : 1); });
            CFRunLoopRun();
            return 1;
        }
        if ([command isEqualToString:@"watch"]) return watch();

        fprintf(stderr, "usage: auto-sidecar [watch|connect|disconnect|list]\n");
        return 2;
    }
}
