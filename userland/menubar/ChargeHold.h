// SPDX-License-Identifier: BSD-2-Clause-Patent
// The requested charging policy and its independently observed result.
#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, ErhaiHoldState) {
    ErhaiHoldUnavailable, ErhaiHoldOff, ErhaiHoldWaitingPower, ErhaiHoldWaitingLimit,
    ErhaiHoldPending, ErhaiHoldPaused, ErhaiHoldAssisted, ErhaiHoldSuspended,
    ErhaiHoldOverridden, ErhaiHoldFailed, ErhaiHoldUnconfirmed, ErhaiHoldRestoring,
};

typedef struct {
    BOOL requested, canChange;
    ErhaiHoldState state;
    int64_t dischargeMa;
} ErhaiHoldSample;

@interface ErhaiChargeHold : NSObject
- (instancetype)initWithDefaults:(NSUserDefaults *)defaults;
- (void)start;
- (void)setRequested:(BOOL)requested;
- (ErhaiHoldSample)sample;
@end
