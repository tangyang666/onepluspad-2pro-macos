// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <AppKit/AppKit.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import "SystemMetrics.h"
#include <assert.h>

static NSUserDefaults *prefs;
static BOOL noSession, offConsole, noSource, unplugOnAttach, failCreate, failRelease;
static IOPowerSourceCallbackType callback;
static void *client;
static CFRunLoopSourceRef observed;
static IOPMAssertionID owned;
static unsigned created, released;
static ErhaiPowerSample power;

@interface NSUserDefaults (DesktopTests)
+ (NSUserDefaults *)desktopTestDefaults;
@end
@implementation NSUserDefaults (DesktopTests)
+ (NSUserDefaults *)desktopTestDefaults { return prefs; }
@end

static CFDictionaryRef testSession(void) {
    if (noSession) return NULL;
    return CFBridgingRetain(@{ (__bridge NSString *)kCGSessionOnConsoleKey: @(!offConsole) });
}

static BOOL subscribed(void) {
    return observed && CFRunLoopContainsSource(CFRunLoopGetMain(), observed, kCFRunLoopCommonModes);
}

static void perform(void *info) {
    assert(info == client && subscribed());
    callback(client);
}

static CFRunLoopSourceRef attach(IOPowerSourceCallbackType call, void *context) {
    assert(!subscribed());
    if (noSource) return NULL;
    if (unplugOnAttach) power.externalConnected = NO;
    callback = call;
    client = context;
    CFRunLoopSourceContext c = { .info = context, .perform = perform };
    if (observed) CFRelease(observed);
    observed = CFRunLoopSourceCreate(NULL, 0, &c);
    return (CFRunLoopSourceRef)CFRetain(observed);
}

static IOReturn acquire(CFStringRef type, IOPMAssertionLevel level, CFStringRef name, IOPMAssertionID *token) {
    assert(!owned && subscribed() && power.externalKnown && power.externalConnected);
    assert(CFEqual(type, kIOPMAssertionTypePreventUserIdleSystemSleep));
    assert(level == kIOPMAssertionLevelOn && CFStringGetLength(name));
    if (failCreate) return kIOReturnError;
    *token = owned = ++created;
    return kIOReturnSuccess;
}

static IOReturn relinquish(IOPMAssertionID token) {
    assert(owned && token == owned);
    if (failRelease) return kIOReturnError;
    ++released;
    owned = kIOPMNullAssertionID;
    return kIOReturnSuccess;
}

@interface FakeMetrics : NSObject
@end
@implementation FakeMetrics
- (ErhaiPowerSample)readPowerFull:(BOOL)full {
    assert(!full && subscribed());
    return power;
}
@end

// Drive the actual delegate and registered callback without touching the host's sleep policy or preferences.
#define standardUserDefaults desktopTestDefaults
#define CGSessionCopyCurrentDictionary testSession
#define IOPSCreateLimitedPowerNotification attach
#define IOPMAssertionCreateWithName acquire
#define IOPMAssertionRelease relinquish
#define main erhai_main
#import "../main.m"
#undef main
#undef standardUserDefaults

static ErhaiDesktopState state(ErhaiStatusApp *app) {
    assert([[app valueForKey:@"desktopAssertion"] unsignedIntValue] == owned);
    return [[app valueForKey:@"desktopState"] integerValue];
}

int main(void) {
    @autoreleasepool {
        NSString *suite = NSUUID.UUID.UUIDString;
        prefs = [[NSUserDefaults alloc] initWithSuiteName:suite];
        [prefs setInteger:80 forKey:@"BypassPreviousChargeLimit"];
        ErhaiStatusApp *app = [ErhaiStatusApp new];
        [app setValue:[FakeMetrics new] forKey:@"metrics"];
        [app setValue:@YES forKey:@"sessionActive"];
        [app onScreenSleep:nil];
        assert(!subscribed() && state(app) == ErhaiDesktopOff && !owned);

        power = (ErhaiPowerSample){ .online = YES, .externalKnown = YES, .externalConnected = YES };
        noSource = YES;
        [app popoverSetDesktopMode:YES];
        assert([prefs boolForKey:kPrefACDesktopMode] && state(app) == ErhaiDesktopUnavailable && !owned);
        noSource = NO;
        unplugOnAttach = YES;
        [app updateActiveSubscriptions];
        assert(subscribed() && state(app) == ErhaiDesktopWaiting && !owned);
        unplugOnAttach = NO;
        power.externalConnected = YES;
        power.externalKnown = NO; // A raw cable flag alone cannot establish AC power.
        perform(client);
        assert(state(app) == ErhaiDesktopUnavailable && !owned);
        power.externalKnown = YES;
        failCreate = YES;
        perform(client);
        assert(state(app) == ErhaiDesktopAcquireFailed && !owned);
        failCreate = NO;
        perform(client);
        [app onScreenSleep:nil];
        perform(client);
        assert(state(app) == ErhaiDesktopActive && owned && created == 1);
        assert(![app valueForKey:@"idleTimer"] && ![app valueForKey:@"popoverTimer"]);
        power.externalConnected = NO;
        perform(client);
        assert(state(app) == ErhaiDesktopWaiting && !owned && subscribed() && released == 1);
        power.externalConnected = YES;
        perform(client);
        assert(state(app) == ErhaiDesktopActive && created == 2);
        power.externalKnown = NO;
        perform(client);
        assert(!owned && state(app) == ErhaiDesktopUnavailable);
        power.externalKnown = YES;
        perform(client);
        assert(owned);
        [app onSessionResign:nil];
        assert(!owned && !subscribed());
        noSession = YES;
        [app onSessionBecome:nil];
        assert(!owned && !subscribed() && state(app) == ErhaiDesktopUnavailable);
        noSession = NO;
        offConsole = YES;
        [app onSessionBecome:nil];
        assert(!owned && !subscribed());
        offConsole = NO;
        [app onSessionBecome:nil]; // Session returns before the display wakes.
        assert(owned && subscribed() && state(app) == ErhaiDesktopActive);
        failRelease = YES;
        [app popoverSetDesktopMode:NO];
        assert(owned && state(app) == ErhaiDesktopReleaseFailed && ![prefs boolForKey:kPrefACDesktopMode]);
        failRelease = NO;
        [app onWillSleep:nil];
        assert(!owned && !subscribed() && state(app) == ErhaiDesktopOff);
        [app setValue:@NO forKey:@"screenAsleep"];
        [app updateActiveSubscriptions];
        assert(subscribed() && !owned); // Normal menu telemetry when desktop mode is off.
        [app popoverSetDesktopMode:YES];
        assert(owned && [prefs boolForKey:kPrefACDesktopMode]);
        power.externalConnected = NO;
        perform(client);
        assert(!owned && state(app) == ErhaiDesktopWaiting);
        power.externalConnected = YES;
        perform(client);
        assert(owned && state(app) == ErhaiDesktopActive);
        [app popoverSetDesktopMode:NO];
        assert(!owned && subscribed() && state(app) == ErhaiDesktopOff);
        [app popoverSetDesktopMode:YES];
        assert(owned);
        [app applicationWillTerminate:[NSNotification notificationWithName:NSApplicationWillTerminateNotification object:nil]];
        assert(!owned && released == created && !subscribed() && [prefs boolForKey:kPrefACDesktopMode]);
        assert([prefs integerForKey:@"BypassPreviousChargeLimit"] == 80);
        CFRelease(observed);
        [prefs removePersistentDomainForName:suite];
    }
    return 0;
}
