// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "ChargeHold.h"
#include <IOKit/IOKitLib.h>

// ChargeModel.h:65-69,168-170. Request the lowest supported limit and leave
// the hysteresis, charge pumps and thermal protection entirely to ErhaiPower.
static const NSInteger kHoldLimit = 55;
static NSString *const kPreviousLimit = @"BypassPreviousChargeLimit";

static NSNumber *validLimit(id n) {
    if (!n || CFGetTypeID((__bridge CFTypeRef)n) != CFNumberGetTypeID()) return nil;
    NSInteger v = [n integerValue];
    return [n isEqual:@(v)] && (v == 0 || (v >= kHoldLimit && v <= 100)) ? n : nil;
}

@implementation ErhaiChargeHold {
    NSUserDefaults *_defaults;
    NSNumber *_previous, *_pendingFrom, *_pendingTo;
    BOOL _failed;
    IONotificationPortRef _port;
    io_iterator_t _matches;
    io_service_t _service;
}

- (instancetype)initWithDefaults:(NSUserDefaults *)defaults {
    if ((self = [super init])) {
        _defaults = defaults;
        _previous = validLimit([defaults objectForKey:kPreviousLimit]);
    }
    return self;
}

- (NSDictionary *)properties {
    CFMutableDictionaryRef props = NULL;
    if (!_service || IORegistryEntryCreateCFProperties(_service, &props, kCFAllocatorDefault, 0) != KERN_SUCCESS)
        return nil;
    return CFBridgingRelease(props);
}

- (BOOL)writeLimit:(NSNumber *)limit {
    NSDictionary *request = @{ @"erhai-charge-limit": limit };
    return IORegistryEntrySetCFProperties(_service, (__bridge CFDictionaryRef)request) == KERN_SUCCESS;
}

// The write returns before the worker publishes ChargeModel (ErhaiPower.cpp:948-950).
// A second click in that interval must use the last accepted value, even on Off -> On.
- (BOOL)apply:(NSNumber *)target from:(NSDictionary *)p {
    _failed = ![self writeLimit:target];
    if (_failed) return NO;
    _pendingFrom = p[@"ChargeModel"][@"ChargeLimit"];
    _pendingTo = target;
    return YES;
}

- (void)driverMatched {
    // The driver's boot default is volatile. Reapply once at login, independently
    // of menu visibility. A later observed change is respected on Off.
    if (!_previous) return;
    NSDictionary *p = [self properties];
    if (![p[@"ChargeModel"][@"ChargeLimit"] isEqual:@(kHoldLimit)]) [self apply:@(kHoldLimit) from:p];
}

static void powerMatched(void *context, io_iterator_t iterator) {
    ErhaiChargeHold *hold = (__bridge ErhaiChargeHold *)context;
    io_service_t service;
    while ((service = IOIteratorNext(iterator))) {
        if (hold->_service) IOObjectRelease(hold->_service);
        hold->_service = service;
        [hold driverMatched];
    }
}

- (void)start {
    _port = IONotificationPortCreate(kIOMainPortDefault);
    if (!_port) return;
    IONotificationPortSetDispatchQueue(_port, dispatch_get_main_queue());
    if (IOServiceAddMatchingNotification(_port, kIOFirstMatchNotification, IOServiceMatching("ErhaiPower"),
                                         powerMatched, (__bridge void *)self, &_matches) == KERN_SUCCESS)
        powerMatched((__bridge void *)self, _matches);
}

- (void)dealloc {
    if (_matches) IOObjectRelease(_matches);
    if (_port) IONotificationPortDestroy(_port);
    if (_service) IOObjectRelease(_service);
}

- (NSNumber *)observedLimit:(NSDictionary *)p {
    NSNumber *n = validLimit(p[@"ChargeModel"][@"ChargeLimit"]);
    // Battery samples can advance without a new decision (ErhaiPower.cpp:588-599,663-667).
    // Until the limit itself changes we cannot distinguish a stale value from
    // an external write back to that same value. Off explicitly restores in this case.
    if (_pendingTo && n) {
        if (!_pendingFrom) _pendingFrom = n;
        if ([n isEqual:_pendingTo] || ![n isEqual:_pendingFrom]) _pendingFrom = _pendingTo = nil;
    }
    return n;
}

- (void)setRequested:(BOOL)requested {
    if (requested == (_previous != nil)) return;
    NSDictionary *p = [self properties];
    NSNumber *observed = [self observedLimit:p];
    if (!observed) return;
    NSNumber *effective = _pendingTo ?: observed;
    if (requested) {
        if (![self apply:@(kHoldLimit) from:p]) return;
        _previous = effective;
        [_defaults setObject:_previous forKey:kPreviousLimit];
    } else {
        if ([effective isEqual:@(kHoldLimit)] && ![self apply:_previous from:p]) return;
        _failed = NO;
        _previous = nil;
        [_defaults removeObjectForKey:kPreviousLimit];
    }
}

- (ErhaiHoldSample)sample {
    NSDictionary *p = [self properties], *m = p[@"ChargeModel"];
    NSNumber *limit = [self observedLimit:p];
    ErhaiHoldSample s = { .requested = _previous != nil, .canChange = limit != nil };
    if (!limit) return s;
    if (_failed) s.state = ErhaiHoldFailed;
    else if (_pendingTo) s.state = _previous ? ErhaiHoldUnconfirmed : ErhaiHoldRestoring;
    else if (!_previous) s.state = ErhaiHoldOff;
    else if (![limit isEqual:@(kHoldLimit)]) s.state = ErhaiHoldOverridden;
    else if (![p[@"TelemetryValid"] boolValue] || !p[@"ExternalOnline"]) s.state = ErhaiHoldUnavailable;
    else if (![p[@"ExternalOnline"] boolValue]) s.state = ErhaiHoldWaitingPower;
    else if ([m[@"InputSuspendRequested"] boolValue]) s.state = ErhaiHoldSuspended;
    else if ([m[@"Held"] isEqual:@NO] && p[@"PackCapacityHundredthPercent"] &&
             [p[@"PackCapacityHundredthPercent"] integerValue] < kHoldLimit * 100)
        s.state = ErhaiHoldWaitingLimit;
    // A held limit masks IsCharging. Require a confirmed disable, measured
    // input and signed pack current before claiming a pause (ErhaiPower.cpp:371-405,511-530).
    else if (![m[@"Held"] isEqual:@YES] || ![m[@"ChargeEnable"] isEqual:@0] ||
             ![p[@"ChargingEnabled"] isEqual:@0] || ![m[@"InputSuspended"] isEqual:@NO] ||
             ![m[@"InputSuspendRequested"] isEqual:@NO] || ![m[@"OTGVbus"] isEqual:@NO] ||
             [p[@"VBUSMicrovolts"] longLongValue] <= 0 || [p[@"IBUSMicroamps"] longLongValue] <= 0 ||
             !p[@"NetChargeCurrentUA"] || [p[@"NetChargeCurrentUA"] longLongValue] > 0)
        s.state = ErhaiHoldPending;
    else {
        int64_t net = [p[@"NetChargeCurrentUA"] longLongValue];
        s.dischargeMa = -(net / 1000);
        s.state = s.dischargeMa > 0 ? ErhaiHoldAssisted : ErhaiHoldPaused;
    }
    return s;
}

@end
