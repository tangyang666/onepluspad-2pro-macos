// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "StatusPopoverView.h"
#include <assert.h>

@interface ErhaiChargeHold (Testing)
- (void)driverMatched;
@end

@interface FakeDriver : ErhaiChargeHold
@property (nonatomic, strong) NSMutableDictionary *fields;
@property (nonatomic, strong) NSNumber *lastWrite;
@property (nonatomic) BOOL refuse;
@property (nonatomic) unsigned writes;
@end

@implementation FakeDriver
- (NSDictionary *)properties { return self.fields; }
- (BOOL)writeLimit:(NSNumber *)limit {
    self.writes++;
    self.lastWrite = limit;
    return !self.refuse;
}
@end

static FakeDriver *driver(NSUserDefaults *defaults, NSNumber *limit) {
    FakeDriver *d = [[FakeDriver alloc] initWithDefaults:defaults];
    d.fields = [@{ @"ChargeModel": [@{ @"ChargeLimit": limit, @"Held": @YES, @"ChargeEnable": @0,
        @"InputSuspendRequested": @NO, @"InputSuspended": @NO, @"OTGVbus": @NO } mutableCopy],
        @"ExternalOnline": @1, @"TelemetryValid": @YES, @"ChargingEnabled": @0, @"NetChargeCurrentUA": @0,
        @"LastRefreshUptimeMS": @1000,
        @"VBUSMicrovolts": @9000000, @"IBUSMicroamps": @725000 } mutableCopy];
    return d;
}

static void testChargeHold(void) {
    NSString *suite = NSUUID.UUID.UUIDString;
    NSUserDefaults *prefs = [[NSUserDefaults alloc] initWithSuiteName:suite];
    for (NSNumber *old in @[@0, @55, @80, @100]) {
        FakeDriver *d = driver(prefs, old);
        [d driverMatched];
        assert(!d.sample.requested && !d.writes);
        [d setRequested:YES];
        assert(d.sample.requested && [d.lastWrite isEqual:@55]);
        if (![old isEqual:@55]) assert(d.sample.state == ErhaiHoldUnconfirmed);
        d.fields[@"ChargeModel"][@"ChargeLimit"] = @55;
        assert(d.sample.state == ErhaiHoldPaused);
        [d setRequested:NO];
        assert([d.lastWrite isEqual:old] && !d.sample.requested);
        d.fields[@"ChargeModel"][@"ChargeLimit"] = old;
        assert(d.sample.state == ErhaiHoldOff);
    }

    FakeDriver *d = driver(prefs, @80);
    d.refuse = YES;
    [d setRequested:YES];
    assert(d.sample.state == ErhaiHoldFailed && !d.sample.requested);
    d.refuse = NO;
    [d setRequested:YES];
    [d setRequested:NO]; // Still reporting 80, but the accepted 55 must be cancelled.
    assert([d.lastWrite isEqual:@80]);
    [d setRequested:YES];
    d.fields[@"ChargeModel"][@"ChargeLimit"] = @55;
    [d setRequested:NO];
    assert(d.sample.state == ErhaiHoldRestoring);
    [d setRequested:YES]; // Still reporting 55, the previous value must remain 80.
    d.refuse = YES;
    [d setRequested:NO];
    assert([d.lastWrite isEqual:@80] && d.sample.requested && d.sample.state == ErhaiHoldFailed);

    // No view, timer, or metrics enabled. An absent driver can match after launch.
    d = driver(prefs, @0);
    NSMutableDictionary *m = d.fields[@"ChargeModel"];
    [d.fields removeObjectForKey:@"ChargeModel"];
    assert(!d.sample.canChange && d.sample.requested && d.writes == 0);
    [d driverMatched];
    assert([d.lastWrite isEqual:@55]);
    d.fields[@"ChargeModel"] = m;
    m[@"ChargeLimit"] = @55;
    assert(d.sample.state == ErhaiHoldPaused);
    for (NSString *key in @[@"ChargeEnable", @"InputSuspended", @"InputSuspendRequested", @"OTGVbus", @"Held"]) {
        id original = m[key];
        [m removeObjectForKey:key];
        assert(d.sample.state != ErhaiHoldPaused);
        m[key] = original;
    }
    for (NSString *key in @[@"ChargingEnabled", @"NetChargeCurrentUA", @"ExternalOnline", @"TelemetryValid",
                            @"VBUSMicrovolts", @"IBUSMicroamps"]) {
        id original = d.fields[key];
        [d.fields removeObjectForKey:key];
        assert(d.sample.state != ErhaiHoldPaused);
        d.fields[key] = original;
    }
    d.fields[@"NetChargeCurrentUA"] = @450000;
    assert(d.sample.state == ErhaiHoldPending);
    d.fields[@"NetChargeCurrentUA"] = @(-137200);
    assert(d.sample.state == ErhaiHoldAssisted && d.sample.dischargeMa == 137);
    d.fields[@"NetChargeCurrentUA"] = @0;
    d.fields[@"IBUSMicroamps"] = @0;
    assert(d.sample.state != ErhaiHoldPaused);
    d.fields[@"IBUSMicroamps"] = @725000;
    m[@"ChargeEnable"] = @1;
    assert(d.sample.state == ErhaiHoldPending);
    m[@"ChargeEnable"] = @0;
    m[@"InputSuspended"] = @YES;
    assert(d.sample.state != ErhaiHoldPaused);
    m[@"InputSuspended"] = @NO;
    m[@"InputSuspendRequested"] = @YES;
    assert(d.sample.state == ErhaiHoldSuspended);
    m[@"InputSuspendRequested"] = @NO;
    d.fields[@"TelemetryValid"] = @NO;
    assert(d.sample.state == ErhaiHoldUnavailable);
    d.fields[@"TelemetryValid"] = @YES;
    d.fields[@"ExternalOnline"] = @0;
    assert(d.sample.state == ErhaiHoldWaitingPower && d.sample.requested);
    d.fields[@"ExternalOnline"] = @1;
    m[@"Held"] = @NO;
    d.fields[@"PackCapacityHundredthPercent"] = @8500;
    assert(d.sample.state == ErhaiHoldPending);
    d.fields[@"PackCapacityHundredthPercent"] = @5499;
    assert(d.sample.state == ErhaiHoldWaitingLimit);
    d.fields[@"PackCapacityHundredthPercent"] = @5500;
    m[@"Held"] = @YES;
    assert(d.sample.state == ErhaiHoldPaused && d.writes == 1);
    d = driver(prefs, @55);
    [d driverMatched];
    assert(d.sample.state == ErhaiHoldPaused && !d.writes);
    [d setRequested:NO];
    assert([d.lastWrite isEqual:@80]);

    d = driver(prefs, @80);
    [d setRequested:YES];
    m = d.fields[@"ChargeModel"];
    m[@"ChargeLimit"] = @55;
    assert(d.sample.state == ErhaiHoldPaused);
    m[@"ChargeLimit"] = @0;
    assert(d.sample.state == ErhaiHoldOverridden);
    [d setRequested:NO];
    assert(d.writes == 1 && !d.sample.requested); // Settings wins during this login.

    // Login can precede the first model. A fresh battery sample with the old
    // limit is still ambiguous. Off must cancel the accepted write in both cases.
    for (NSNumber *late in @[@YES, @NO]) {
        d = driver(prefs, @80);
        [d setRequested:YES];
        d = driver(prefs, @0);
        m = d.fields[@"ChargeModel"];
        if (late.boolValue) [d.fields removeObjectForKey:@"ChargeModel"];
        [d driverMatched];
        d.fields[@"ChargeModel"] = m;
        d.fields[@"LastRefreshUptimeMS"] = @2000;
        assert(d.sample.state == ErhaiHoldUnconfirmed);
        [d setRequested:NO];
        assert(d.writes == 2 && [d.lastWrite isEqual:@80] && !d.sample.requested);
    }
    d = driver(prefs, @80);
    [d setRequested:YES];
    m = d.fields[@"ChargeModel"];
    m[@"ChargeLimit"] = @55;
    [d setRequested:NO];
    assert(d.sample.state == ErhaiHoldRestoring);
    d.fields[@"LastRefreshUptimeMS"] = @2000;
    assert(d.sample.state == ErhaiHoldRestoring);
    [d setRequested:YES];
    [d setRequested:NO];
    assert([d.lastWrite isEqual:@80]);
    m[@"ChargeLimit"] = @80;
    assert(d.sample.state == ErhaiHoldOff);
    d = driver(prefs, @0);
    m = d.fields[@"ChargeModel"];
    for (id bad in @[@(-1), @1, @54, @101, @55.5, @"80", @NO]) {
        m[@"ChargeLimit"] = bad;
        [d setRequested:YES];
        assert(!d.sample.requested && !d.sample.canChange && d.writes == 0);
    }
    [prefs removePersistentDomainForName:suite];
}

@interface SwitchDelegate : NSObject
@property (nonatomic) BOOL requested;
@property (nonatomic) BOOL desktopRequested;
@end
@implementation SwitchDelegate
- (void)popoverSetDesktopMode:(BOOL)requested { self.desktopRequested = requested; }
- (void)popoverSetChargeHold:(BOOL)requested { self.requested = requested; }
@end

static void testSwitch(void) {
    ErhaiStatusPrefs prefs = { .showPanelPower = YES };
    ErhaiStatusPopoverController *c = [[ErhaiStatusPopoverController alloc]
        initWithAppVersion:@"1" macOSLabel:@"macOS" commitShort:nil prefs:prefs];
    SwitchDelegate *delegate = [[SwitchDelegate alloc] init];
    c.delegate = (id)delegate;
    (void)c.view;
    NSSwitch *toggle = [c valueForKey:@"holdSwitch"];
    NSTextField *status = [c valueForKey:@"holdStatus"];
    assert(toggle && !toggle.enabled && toggle.accessibilityLabel.length);
    [c updateChargeHold:(ErhaiHoldSample){ .canChange = YES, .state = ErhaiHoldOff }];
    assert(toggle.enabled && toggle.state == NSControlStateValueOff);
    toggle.state = NSControlStateValueOn;
    assert([toggle sendAction:toggle.action to:toggle.target] && delegate.requested);
    [c updateChargeHold:(ErhaiHoldSample){ .canChange = YES, .requested = YES, .state = ErhaiHoldWaitingPower }];
    assert(toggle.state == NSControlStateValueOn && status.stringValue.length);
    toggle.state = NSControlStateValueOff;
    assert([toggle sendAction:toggle.action to:toggle.target] && !delegate.requested);
    assert(NSContainsRect(toggle.superview.bounds, toggle.frame) && !NSIntersectsRect(toggle.frame, status.frame));
    NSSwitch *desktop = [c valueForKey:@"desktopSwitch"];
    NSTextField *info = [c valueForKey:@"desktopStatus"];
    assert(desktop && !desktop.enabled && desktop.accessibilityLabel.length && desktop.toolTip.length);
    [c updateDesktopMode:NO state:ErhaiDesktopOff];
    assert(desktop.enabled && desktop.state == NSControlStateValueOff);
    desktop.state = NSControlStateValueOn;
    assert([desktop sendAction:desktop.action to:desktop.target] && delegate.desktopRequested && !delegate.requested);
    NSMutableSet *labels = [NSMutableSet set];
    for (NSInteger i = ErhaiDesktopOff; i <= ErhaiDesktopReleaseFailed; ++i) {
        BOOL selected = i != ErhaiDesktopOff && i != ErhaiDesktopReleaseFailed;
        [c updateDesktopMode:selected state:i];
        assert(desktop.enabled && desktop.state == (selected ? NSControlStateValueOn : NSControlStateValueOff));
        assert(info.stringValue.length && [desktop.accessibilityHelp isEqual:info.stringValue]);
        assert(![labels containsObject:info.stringValue]);
        [labels addObject:info.stringValue];
    }
    assert([desktop sendAction:desktop.action to:desktop.target] && !delegate.desktopRequested);
    assert(NSContainsRect(desktop.superview.bounds, desktop.frame) && !NSIntersectsRect(desktop.frame, info.frame));
    assert(NSMinY(desktop.frame) > NSMaxY(toggle.frame) && NSMinY(info.frame) > NSMaxY(status.frame));
    c.expandAllDetails = YES;
    NSView *detail = [c valueForKey:@"powerDetailGroup"];
    assert(!detail.hidden && NSMinY(detail.frame) > NSMaxY(desktop.frame));
    assert(NSContainsRect(toggle.superview.bounds, detail.frame));
}

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        testChargeHold();
        testSwitch();
        ErhaiStatusPrefs prefs = { .showCpu = YES, .showPanelCompute = YES };
        ErhaiStatusPopoverController *controller = [[ErhaiStatusPopoverController alloc]
            initWithAppVersion:@"1" macOSLabel:@"macOS" commitShort:nil prefs:prefs];
        NSView *root = controller.view;
        NSView *container = root.subviews.firstObject;
        NSSize dashboard = root.frame.size;
        controller.customizeMode = YES;

        // Stand in for the origin assigned by NSPopover after the mode switch.
        [root setFrameOrigin:NSMakePoint(13, 9)];
        NSRect customize = root.frame;
        assert(!NSEqualSizes(customize.size, dashboard));
        prefs.showCpu = NO;
        [controller setPrefs:prefs];
        assert(NSEqualRects(root.frame, customize));
        assert(NSEqualRects(container.frame, root.bounds));

        controller.customizeMode = NO;
        assert(NSEqualSizes(root.frame.size, dashboard));
        assert(NSEqualPoints(root.frame.origin, customize.origin));
        assert(NSEqualRects(container.frame, root.bounds));

        // When hosted in an NSPopover, relayout must drive NSPopover.contentSize without
        // mutating the content view frame directly (which prevents NSPopover from growing
        // its window when expanding details and clips the top).
        NSPopover *popover = [[NSPopover alloc] init];
        ErhaiStatusPopoverController *hosted = [[ErhaiStatusPopoverController alloc]
            initWithAppVersion:@"1" macOSLabel:@"macOS" commitShort:nil prefs:prefs];
        popover.contentViewController = hosted;
        hosted.owningPopover = popover;
        NSView *hostedRoot = hosted.view;
        NSSize collapsed = hosted.preferredContentSize;
        assert(NSEqualSizes(popover.contentSize, collapsed));
        [hostedRoot setFrameOrigin:NSMakePoint(13, 9)];
        NSRect beforeExpand = hostedRoot.frame;
        hosted.expandAllDetails = YES;
        assert(hosted.preferredContentSize.height > collapsed.height);
        assert(NSEqualSizes(popover.contentSize, hosted.preferredContentSize));
        assert(NSEqualPoints(hostedRoot.frame.origin, beforeExpand.origin));
        assert(NSEqualSizes(hostedRoot.frame.size, beforeExpand.size));
    }
    return 0;
}
