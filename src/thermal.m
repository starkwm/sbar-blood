// How hot macOS says the Mac is, and whether Low Power Mode is on.
#include "sensors.h"
#import <Foundation/Foundation.h>

void sbar_watch_thermal(int on) {
    static NSArray *tokens;
    for (id token in tokens) [NSNotificationCenter.defaultCenter removeObserver:token];
    tokens = nil;
    if (!on) return;
    NSMutableArray *added = [NSMutableArray array];
    for (NSString *name in @[ NSProcessInfoThermalStateDidChangeNotification, NSProcessInfoPowerStateDidChangeNotification ]) {
        // Both can arrive on any thread.
        [added addObject:[NSNotificationCenter.defaultCenter addObserverForName:name
                                                                         object:nil
                                                                          queue:NSOperationQueue.mainQueue
                                                                     usingBlock:^(NSNotification *notification) {
                                                                         (void)notification;
                                                                         sbar_signal_change();
                                                                     }]];
    }
    tokens = added;
}

/// Returns a `ThermalStatus` from sensors.blood. Anything macOS adds later counts as critical.
int32_t sbar_thermal(int32_t *low_power) {
    *low_power = NSProcessInfo.processInfo.isLowPowerModeEnabled;
    NSInteger state = NSProcessInfo.processInfo.thermalState;
    return state >= 0 && state < 3 ? (int32_t)state : 3;
}
