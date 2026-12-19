#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <os/proc.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#import "FPSOverlay.h"

// Every frame the game's renderer (ANGLE/Metal, used by all renderers here) asks its CAMetalLayer for a
// drawable exactly once, so the time between those calls is the game's real frame time.
#define kRing 2048
static double sTimes[kRing];          // seconds
static unsigned long sCount;
static os_unfair_lock sLock = OS_UNFAIR_LOCK_INIT;
static BOOL sInstalled;

static double nowSeconds(void) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * tb.numer / tb.denom / 1e9;
}

static id (*orig_nextDrawable)(id, SEL);
static id fps_nextDrawable(id self, SEL _cmd) {
    double t = nowSeconds();
    os_unfair_lock_lock(&sLock);
    sTimes[sCount++ % kRing] = t;
    os_unfair_lock_unlock(&sLock);
    return orig_nextDrawable(self, _cmd);
}

static int cmpDouble(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : x > y;
}

// Memory used by the app (what iOS counts against its limit), what is left, and the heat level.
static NSString *deviceStats(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    NSString *ram = @"RAM --";
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
        ram = [NSString stringWithFormat:@"RAM %llu MB", (unsigned long long)info.phys_footprint >> 20];
    }
    size_t left = os_proc_available_memory();
    if (left) ram = [ram stringByAppendingFormat:@"\nfree %zu MB", left >> 20];
    NSString *heat;
    switch (NSProcessInfo.processInfo.thermalState) {
        case NSProcessInfoThermalStateNominal:  heat = @"normal"; break;
        case NSProcessInfoThermalStateFair:     heat = @"warm"; break;
        case NSProcessInfoThermalStateSerious:  heat = @"HOT"; break;
        default:                                heat = @"CRITICAL"; break;
    }
    return [NSString stringWithFormat:@"%@\nheat %@", ram, heat];
}

@implementation FPSOverlay

static UILabel *sLabel;
static NSTimer *sTimer;

+ (void)install {
    if (sInstalled) return;
    sInstalled = YES;
    Method m = class_getInstanceMethod(CAMetalLayer.class, @selector(nextDrawable));
    if (!m) return;
    orig_nextDrawable = (id (*)(id, SEL))method_getImplementation(m);
    method_setImplementation(m, (IMP)fps_nextDrawable);
}

+ (void)watchHeatInView:(UIView *)parent {
    static id observer;
    if (observer) return;
    __weak UIView *view = parent;
    __block NSProcessInfoThermalState last = NSProcessInfoThermalStateNominal;
    void (^check)(NSNotification *) = ^(NSNotification *note) {
        NSProcessInfoThermalState state = NSProcessInfo.processInfo.thermalState;
        BOOL gotHotter = state >= NSProcessInfoThermalStateSerious && state > last;
        last = state;
        if (!gotHotter || !view) return;
        UILabel *label = [UILabel new];
        label.text = state == NSProcessInfoThermalStateCritical ? @"  iPhone very hot  " : @"  iPhone is getting hot  ";
        label.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        label.textColor = UIColor.whiteColor;
        label.backgroundColor = [UIColor colorWithRed:0.8 green:0.35 blue:0 alpha:0.85];
        label.layer.cornerRadius = 8;
        label.clipsToBounds = YES;
        label.userInteractionEnabled = NO;
        [label sizeToFit];
        label.bounds = CGRectMake(0, 0, label.bounds.size.width, 22);
        label.center = CGPointMake(CGRectGetMidX(view.bounds), MAX(view.safeAreaInsets.top, 8) + 11);
        [view addSubview:label];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            [label removeFromSuperview];
        });
    };
    observer = [NSNotificationCenter.defaultCenter addObserverForName:NSProcessInfoThermalStateDidChangeNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:check];
    check(nil);
}

+ (double)recentFPS {
    double now = nowSeconds();
    int count = 0;
    os_unfair_lock_lock(&sLock);
    unsigned long total = sCount;
    unsigned long avail = total < kRing ? total : kRing;
    for (unsigned long i = 0; i < avail; i++) if (now - sTimes[(total - avail + i) % kRing] <= 5.0) count++;
    os_unfair_lock_unlock(&sLock);
    return count >= 5 ? count / 5.0 : 0;
}

+ (void)startInView:(UIView *)parent {
    [self install];
    [self stop];
    UILabel *label = [[UILabel alloc] init];
    label.numberOfLines = 0;
    label.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightSemibold];
    label.textColor = UIColor.whiteColor;
    label.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    label.layer.cornerRadius = 6;
    label.clipsToBounds = YES;
    label.userInteractionEnabled = NO;
    label.text = @"FPS …";
    sLabel = label;
    [parent addSubview:label];
    sTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) {
        [self refreshInView:parent];
    }];
}

+ (void)stop {
    [sTimer invalidate]; sTimer = nil;
    [sLabel removeFromSuperview]; sLabel = nil;
}

+ (void)refreshInView:(UIView *)parent {
    if (!sLabel) return;
    double now = nowSeconds();
    // Copy the last 10 s of frame timestamps.
    double stamps[kRing]; int n = 0;
    os_unfair_lock_lock(&sLock);
    unsigned long total = sCount;
    unsigned long avail = total < kRing ? total : kRing;
    for (unsigned long i = 0; i < avail; i++) {
        double t = sTimes[(total - avail + i) % kRing];
        if (now - t <= 10.0) stamps[n++] = t;
    }
    os_unfair_lock_unlock(&sLock);

    NSString *text;
    if (n < 3) {
        text = (now - 0) > 0 && total == 0 ? @"FPS --\n(waiting for frames)" : @"FPS 0";
    } else {
        int fpsCount = 0;
        for (int i = 0; i < n; i++) if (now - stamps[i] <= 1.0) fpsCount++;
        double deltas[kRing]; int dn = 0;
        for (int i = 1; i < n; i++) deltas[dn++] = stamps[i] - stamps[i - 1];
        double sum = 0; for (int i = 0; i < dn; i++) sum += deltas[i];
        double avgFps = sum > 0 ? dn / sum : 0;
        qsort(deltas, dn, sizeof(double), cmpDouble);       // ascending frame times
        double p99  = deltas[MIN(dn - 1, (int)ceil(dn * 0.99)  - 1)];
        double p999 = deltas[MIN(dn - 1, (int)ceil(dn * 0.999) - 1)];
        text = [NSString stringWithFormat:@"FPS %d\navg %.0f\n1%% low %.0f\n0.1%% low %.0f\n%.1f ms",
                fpsCount, avgFps, p99 > 0 ? 1.0 / p99 : 0, p999 > 0 ? 1.0 / p999 : 0, dn ? deltas[dn / 2] * 1000.0 : 0];
    }
    text = [NSString stringWithFormat:@"%@\n%@", text, deviceStats()];
    sLabel.text = text;
    CGSize size = [sLabel sizeThatFits:CGSizeMake(200, CGFLOAT_MAX)];
    UIEdgeInsets safe = parent.safeAreaInsets;
    sLabel.frame = CGRectMake(MAX(safe.left, 8) + 4, MAX(safe.top, 8) + 4, size.width + 12, size.height + 8);
    // text inset via padding: shift by drawing in a slightly larger box
    [parent bringSubviewToFront:sLabel];
}

@end
