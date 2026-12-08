/**
 * ax-scan: Persistent daemon for fast grid-based accessibility scanning.
 *
 * Loads FBSimulatorControl once, then reads scan commands from stdin.
 * Each command is a single line of JSON, response is JSON followed by \n---\n sentinel.
 *
 * Command format:
 *   {"grid_step":50,"x_start":25,"y_start":25,"x_end":402,"y_end":874,"timeout_ms":12000}
 *
 * Launch:
 *   ax-scan --udid <UDID>
 *
 * Sends "READY\n" to stdout once initialization is complete.
 */

#import <Foundation/Foundation.h>
#import <FBControlCore/FBControlCore.h>
#import <FBSimulatorControl/FBSimulatorControl.h>
#include <stdio.h>
#include <stdlib.h>

static CGFloat readNumberOrDefault(NSDictionary *cmd, NSString *key, CGFloat fallback) {
    id value = cmd[key];
    if ([value isKindOfClass:[NSNumber class]]) {
        return [(NSNumber *)value doubleValue];
    }
    return fallback;
}

static NSString *safeStringField(NSDictionary *dict, NSString *key) {
    id value = dict[key];
    if ([value isKindOfClass:[NSString class]]) {
        return (NSString *)value;
    }
    if ([value isKindOfClass:[NSNumber class]]) {
        return [(NSNumber *)value stringValue];
    }
    return @"";
}

static NSArray<NSDictionary *> *scanGrid(FBSimulator *simulator,
                                         CGFloat gridStep,
                                         CGFloat xStart, CGFloat yStart,
                                         CGFloat xEnd, CGFloat yEnd,
                                         double timeoutSeconds) {
    if (gridStep <= 0.0 || xEnd < xStart || yEnd < yStart) {
        return @[];
    }

    NSMutableArray<NSValue *> *points = [NSMutableArray array];
    for (CGFloat y = yStart; y <= yEnd; y += gridStep) {
        for (CGFloat x = xStart; x <= xEnd; x += gridStep) {
            [points addObject:[NSValue valueWithPoint:NSMakePoint(x, y)]];
        }
    }

    NSMutableArray<NSDictionary *> *allResults = [NSMutableArray array];
    NSLock *resultsLock = [[NSLock alloc] init];
    dispatch_group_t group = dispatch_group_create();
    dispatch_queue_t cbQueue = dispatch_queue_create("com.agentcontroller.ax-scan.cb", DISPATCH_QUEUE_SERIAL);

    for (NSValue *pointValue in points) {
        CGPoint point = CGPointMake(pointValue.pointValue.x, pointValue.pointValue.y);
        FBFuture<NSDictionary<NSString *, id> *> *future =
            [simulator accessibilityElementAtPoint:point nestedFormat:NO];

        dispatch_group_enter(group);
        [future onQueue:cbQueue notifyOfCompletion:^(FBFuture *completed) {
            NSDictionary *result = completed.result;
            if (result && ![result isKindOfClass:[NSNull class]]) {
                [resultsLock lock];
                [allResults addObject:result];
                [resultsLock unlock];
            }
            dispatch_group_leave(group);
        }];
    }

    // Pump main run loop until all futures complete or the scan deadline expires.
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + timeoutSeconds;
    while (dispatch_group_wait(group, DISPATCH_TIME_NOW) != 0) {
        if (CFAbsoluteTimeGetCurrent() >= deadline) {
            fprintf(stderr, "ax-scan warning: grid scan reached %.1fs timeout; returning partial results\n", timeoutSeconds);
            break;
        }
        [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode
                              beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.005]];
    }

    [resultsLock lock];
    NSArray<NSDictionary *> *snapshot = [allResults copy];
    [resultsLock unlock];

    // Deduplicate by (AXLabel, AXValue, title, AXUniqueId, type, frame) so distinct controls
    // sharing geometry or empty labels are preserved.
    NSMutableDictionary<NSString *, NSDictionary *> *unique = [NSMutableDictionary dictionary];
    for (NSDictionary *element in snapshot) {
        NSString *label = safeStringField(element, @"AXLabel");
        NSString *value = safeStringField(element, @"AXValue");
        NSString *title = safeStringField(element, @"title");
        NSString *uniqueId = safeStringField(element, @"AXUniqueId");
        NSString *type = safeStringField(element, @"type");
        NSDictionary *frame = [element[@"frame"] isKindOfClass:[NSDictionary class]] ? element[@"frame"] : nil;
        NSString *key;
        if (frame) {
            key = [NSString stringWithFormat:@"%@|%@|%@|%@|%@|%.0f,%.0f,%.0f,%.0f",
                   label, value, title, uniqueId, type,
                   [frame[@"x"] doubleValue], [frame[@"y"] doubleValue],
                   [frame[@"width"] doubleValue], [frame[@"height"] doubleValue]];
        } else {
            key = [NSString stringWithFormat:@"%@|%@|%@|%@|%@|noframe",
                   label, value, title, uniqueId, type];
        }
        if (!unique[key]) {
            unique[key] = element;
        }
    }

    return [unique allValues];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSArray<NSString *> *args = [[NSProcessInfo processInfo] arguments];
        NSString *udid = nil;
        for (NSUInteger i = 1; i < args.count; i++) {
            if ([args[i] isEqualToString:@"--udid"] && i + 1 < args.count) {
                udid = args[++i];
            }
        }
        if (!udid) {
            fprintf(stderr, "Usage: ax-scan --udid <UDID>\n");
            return 1;
        }

        [FBSimulatorControlFrameworkLoader.essentialFrameworks loadPrivateFrameworksOrAbort];

        NSError *error = nil;
        FBSimulatorControlConfiguration *config = [FBSimulatorControlConfiguration
            configurationWithDeviceSetPath:nil logger:nil reporter:nil];
        FBSimulatorControl *control = [FBSimulatorControl withConfiguration:config error:&error];
        if (!control) {
            fprintf(stderr, "Error: %s\n", error.localizedDescription.UTF8String);
            return 1;
        }

        FBSimulator *simulator = [control.set simulatorWithUDID:udid];
        if (!simulator) {
            fprintf(stderr, "Error: No simulator with UDID %s\n", udid.UTF8String);
            return 1;
        }

        printf("READY\n");
        fflush(stdout);

        char *lineBuf = NULL;
        size_t lineCap = 0;
        ssize_t lineLen = 0;

        while ((lineLen = getline(&lineBuf, &lineCap, stdin)) != -1) {
            @autoreleasepool {
                NSString *line = [[NSString alloc] initWithBytes:lineBuf
                                                          length:(NSUInteger)lineLen
                                                        encoding:NSUTF8StringEncoding];
                line = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (line.length == 0) continue;

                NSData *cmdData = [line dataUsingEncoding:NSUTF8StringEncoding];
                NSError *parseErr = nil;
                id parsed = [NSJSONSerialization JSONObjectWithData:cmdData options:0 error:&parseErr];
                if (![parsed isKindOfClass:[NSDictionary class]]) {
                    fprintf(stderr, "Invalid JSON: %s\n", parseErr.localizedDescription.UTF8String ?: "expected object");
                    printf("{\"error\":\"invalid JSON\"}\n---\n");
                    fflush(stdout);
                    continue;
                }
                NSDictionary *cmd = (NSDictionary *)parsed;

                CGFloat gridStep = readNumberOrDefault(cmd, @"grid_step", 50.0);
                if (gridStep <= 0.0) gridStep = 50.0;
                CGFloat xStart = readNumberOrDefault(cmd, @"x_start", 25.0);
                CGFloat yStart = readNumberOrDefault(cmd, @"y_start", 25.0);
                CGFloat xEnd = readNumberOrDefault(cmd, @"x_end", 402.0);
                CGFloat yEnd = readNumberOrDefault(cmd, @"y_end", 874.0);
                double timeoutMs = readNumberOrDefault(cmd, @"timeout_ms", 12000.0);
                if (timeoutMs < 500.0) timeoutMs = 500.0;
                if (timeoutMs > 60000.0) timeoutMs = 60000.0;

                NSArray<NSDictionary *> *elements = scanGrid(
                    simulator, gridStep, xStart, yStart, xEnd, yEnd, timeoutMs / 1000.0);

                NSError *serErr = nil;
                NSData *jsonData = [NSJSONSerialization dataWithJSONObject:elements
                                                                  options:NSJSONWritingSortedKeys
                                                                    error:&serErr];
                if (jsonData) {
                    NSString *json = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
                    printf("%s\n---\n", json.UTF8String);
                } else {
                    printf("{\"error\":\"serialization failed\"}\n---\n");
                }
                fflush(stdout);
            }
        }

        free(lineBuf);
        return 0;
    }
}
