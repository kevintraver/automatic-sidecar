#define main autoSidecarMain
#include "../auto-sidecar.m"
#undef main
#include <assert.h>

int main(void) {
    @autoreleasepool {
        NSString *connected = @"12:34:56 SidecarDisplayAgent[1:2] === Sidecar Connected to José’s iPad [AWDL] ===";
        NSString *started = @"12:34:57 SidecarDisplayAgent[1:2] AVCVideoStream-didStart";
        NSString *output = [NSString stringWithFormat:
            @"Filtering the log data using process == \"SidecarDisplayAgent\" AND eventMessage CONTAINS \"AVCVideoStream-didStart\"\n"
             "%@\n%@\n", connected, started];
        NSData *data = [output dataUsingEncoding:NSUTF8StringEncoding];
        NSString *marker = @"SidecarDisplayAgent[";
        NSArray *expected = @[connected, started];

        // Every possible split, including inside a UTF-8 character, a process name or the trigger.
        for (NSUInteger split = 1; split < data.length; ++split) {
            NSMutableData *pending = [NSMutableData data];
            NSMutableArray *seen = [NSMutableArray array];
            void (^record)(NSString *) = ^(NSString *line) { [seen addObject:line]; };
            readLogEntries(pending, [data subdataWithRange:NSMakeRange(0, split)], marker, record);
            assert(seen.count < 2);
            readLogEntries(pending, [data subdataWithRange:NSMakeRange(split, data.length - split)], marker, record);
            assert([seen isEqualToArray:expected]);
            assert(pending.length == 0);
        }
    }
    return 0;
}
