#import <dlfcn.h>
#import <Security/Security.h>
#import <UIKit/UIKit.h>
#import <arpa/inet.h>
#import <ifaddrs.h>
#import <dns_sd.h>
#import <net/if.h>
#import "JITBuiltIn.h"
#import "LauncherPreferences.h"
#import "utils.h"

static NSString *const kRequestKey = @"amethyst-jit-request";
static NSString *const kResponseKey = @"amethyst-jit-response";
static NSString *const kHelperFile = @"AmethystJITHelper.appex";

// Private ExtensionFoundation API (the same calls LiveContainer uses to start its own app extension).
@protocol AMENSExtensionClass <NSObject>
+ (id)extensionWithIdentifier:(NSString *)identifier error:(NSError **)error;
@end
@protocol AMENSExtension <NSObject>
- (void)beginExtensionRequestWithInputItems:(NSArray *)items completion:(void (^)(NSUUID *_Nullable))completion;
- (int)pidForRequestIdentifier:(NSUUID *)identifier;
- (void)setRequestCompletionBlock:(void (^)(NSUUID *_Nullable, NSArray *_Nullable))block;
- (void)setRequestCancellationBlock:(void (^)(NSUUID *_Nullable, NSError *_Nullable))block;
- (void)setRequestInterruptionBlock:(void (^)(NSUUID *_Nullable))block;
@end

static NSMutableArray *sRunning;

#pragma mark RemotePairing port

// iOS picks the RemotePairing port at boot (StikJIT only assumes 49152), so ask Bonjour for it.
// Same idea as Husk's RemotePairingPortDiscovery. Everything below runs on the finder's queue.
@interface AMEPortFinder : NSObject {
@public
    dispatch_queue_t _queue;
    DNSServiceRef _browse;
    NSMutableArray<NSValue *> *_resolves;
    uint16_t _port;
    BOOL _done;
    void (^_completion)(uint16_t);
}
- (void)finish;
@end

#pragma mark LocalDevVPN

// The helper reaches the device at 10.7.0.1, which only exists while LocalDevVPN is connected.
static BOOL isDeviceVPNUp(void) {
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) return NO;
    BOOL up = NO;
    for (struct ifaddrs *i = list; i && !up; i = i->ifa_next) {
        if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET || strncmp(i->ifa_name, "utun", 4)) continue;
        const uint8_t *ip = (const uint8_t *)&((struct sockaddr_in *)i->ifa_addr)->sin_addr;
        up = ip[0] == 10 && ip[1] == 7 && ip[2] == 0;
    }
    freeifaddrs(list);
    return up;
}

static void waitForVPN(int tries, void (^then)(void)) {
    if (tries <= 0 || isDeviceVPNUp()) { then(); return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
        waitForVPN(tries - 1, then);
    });
}

// When the VPN is off, has LocalDevVPN connect and come back to us (amethyst://), then continues.
// Without LocalDevVPN installed, continues at once and the helper reports the failure.
static void withDeviceVPN(void (^then)(void)) {
    if (isDeviceVPNUp()) { then(); return; }
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    __block id token = [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil
                                            queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        if (!token) return;
        [center removeObserver:token];
        token = nil;
        waitForVPN(12, then);
    }];
    NSURL *url = [NSURL URLWithString:@"localdevvpn://enable?scheme=amethyst"];
    [UIApplication.sharedApplication openURL:url options:@{} completionHandler:^(BOOL opened) {
        if (opened || !token) return;
        [center removeObserver:token];
        token = nil;
        then();
    }];
}

static BOOL isLocalInterface(uint32_t index) {
    return index == kDNSServiceInterfaceIndexLocalOnly || index == if_nametoindex("lo0");
}

static void resolvedCallback(DNSServiceRef ref, DNSServiceFlags flags, uint32_t index, DNSServiceErrorType error,
                             const char *fullname, const char *host, uint16_t port, uint16_t txtLength,
                             const unsigned char *txt, void *context) {
    AMEPortFinder *finder = (__bridge AMEPortFinder *)context;
    if (error != kDNSServiceErr_NoError || finder->_done) return;
    // This device's own advertisement wins; otherwise keep the first answer until the timeout.
    if (isLocalInterface(index)) {
        finder->_port = ntohs(port);
        dispatch_async(finder->_queue, ^{ [finder finish]; });
    } else if (!finder->_port) {
        finder->_port = ntohs(port);
    }
}

static void foundCallback(DNSServiceRef ref, DNSServiceFlags flags, uint32_t index, DNSServiceErrorType error,
                          const char *name, const char *type, const char *domain, void *context) {
    AMEPortFinder *finder = (__bridge AMEPortFinder *)context;
    if (error != kDNSServiceErr_NoError || finder->_done || !(flags & kDNSServiceFlagsAdd)) return;
    DNSServiceRef resolve = NULL;
    if (DNSServiceResolve(&resolve, 0, index, name, type, domain, resolvedCallback, context) != kDNSServiceErr_NoError) return;
    DNSServiceSetDispatchQueue(resolve, finder->_queue);
    [finder->_resolves addObject:[NSValue valueWithPointer:resolve]];
}

@implementation AMEPortFinder

- (void)finish {
    if (_done) return;
    _done = YES;
    for (NSValue *v in _resolves) DNSServiceRefDeallocate((DNSServiceRef)v.pointerValue);
    if (_browse) DNSServiceRefDeallocate(_browse);
    uint16_t port = _port;
    void (^completion)(uint16_t) = _completion;
    dispatch_async(dispatch_get_main_queue(), ^{ completion(port); });
}

/// Calls back on the main queue, with 0 when nothing was found.
+ (void)findPort:(void (^)(uint16_t))completion {
    AMEPortFinder *finder = [AMEPortFinder new];
    finder->_queue = dispatch_queue_create("org.angelauramc.amethyst.rsd-port", DISPATCH_QUEUE_SERIAL);
    finder->_resolves = [NSMutableArray new];
    finder->_completion = completion;
    dispatch_async(finder->_queue, ^{
        DNSServiceRef browse = NULL;
        if (DNSServiceBrowse(&browse, 0, 0, "_remotepairing._tcp", NULL, foundCallback, (__bridge void *)finder) != kDNSServiceErr_NoError) {
            [finder finish];
            return;
        }
        finder->_browse = browse;
        DNSServiceSetDispatchQueue(browse, finder->_queue);
    });
    // This block also keeps the finder alive while the callbacks can still run.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), finder->_queue, ^{ [finder finish]; });
}

@end

@implementation JITBuiltIn

+ (NSString *)unavailableReason {
    if (@available(iOS 17.4, *)) {} else {
        return @"Built-in JIT needs iOS 17.4 or later. Use StikDebug instead.";
    }
    if (getenv("LC_HOME_PATH") != NULL) {
        return @"Built-in JIT is unavailable inside LiveContainer. Use StikDebug instead.";
    }
    if (![self helperIdentifier]) {
        // Say what is really on disk, to tell a broken build from an installer that moved or dropped it.
        NSString *bundle = NSBundle.mainBundle.bundlePath;
        NSArray *plugins = [NSFileManager.defaultManager contentsOfDirectoryAtPath:[bundle stringByAppendingPathComponent:@"PlugIns"] error:nil];
        NSArray *extensions = [NSFileManager.defaultManager contentsOfDirectoryAtPath:[bundle stringByAppendingPathComponent:@"Extensions"] error:nil];
        return [NSString stringWithFormat:@"The JIT helper is missing from this installation.\nPlugIns: %@\nExtensions: %@",
                [plugins componentsJoinedByString:@", "] ?: @"(no folder)", [extensions componentsJoinedByString:@", "] ?: @"(no folder)"];
    }
    if (!getEntitlementValue(@"get-task-allow")) {
        return @"This installation does not have get-task-allow. Reinstall with a signing method that keeps it (SideStore/AltStore with a developer account), or use StikDebug.";
    }
    return nil;
}

+ (NSString *)helperIdentifier {
    NSURL *url = [NSBundle.mainBundle.builtInPlugInsURL URLByAppendingPathComponent:kHelperFile];
    return url ? [NSBundle bundleWithURL:url].bundleIdentifier : nil;
}

#pragma mark Pairing file

+ (NSString *)pairingFilePath {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [docs stringByAppendingPathComponent:@"StikJIT/pairingFile.plist"];
}

+ (BOOL)hasPairingFile {
    NSData *d = [NSData dataWithContentsOfFile:self.pairingFilePath];
    return d.length > 0;
}

+ (BOOL)storePairingData:(NSData *)data error:(NSError **)error {
    NSString *path = self.pairingFilePath;
    [NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent
                            withIntermediateDirectories:YES attributes:nil error:nil];
    return [data writeToFile:path options:NSDataWritingAtomic error:error];
}

+ (void)deletePairingFile {
    [NSFileManager.defaultManager removeItemAtPath:self.pairingFilePath error:nil];
}

#pragma mark Helper requests

+ (void)sendRequest:(NSDictionary *)request
            started:(void (^)(void))started
         completion:(void (^)(BOOL, NSString *))completion {
    NSString *reason = [self unavailableReason];
    if (reason) { completion(NO, reason); return; }
    if (!NSClassFromString(@"NSExtension")) {
        dlopen("/System/Library/Frameworks/ExtensionFoundation.framework/ExtensionFoundation", RTLD_NOW);
    }
    Class cls = NSClassFromString(@"NSExtension");
    if (!cls) { completion(NO, @"iOS did not provide the extension API the JIT helper needs."); return; }
    NSString *identifier = [self helperIdentifier];
    NSError *error;
    id ext = [(id<AMENSExtensionClass>)cls extensionWithIdentifier:identifier error:&error];
    if (!ext) {
        completion(NO, [NSString stringWithFormat:@"The JIT helper (%@) could not be found: %@", identifier, error.localizedDescription]);
        return;
    }
    NSData *json = [NSJSONSerialization dataWithJSONObject:request options:0 error:nil];
    id<AMENSExtension> e = ext;
    if (!sRunning) sRunning = [NSMutableArray new];
    [sRunning addObject:ext];

    __block BOOL done = NO;
    void (^finish)(BOOL, NSString *) = ^(BOOL ok, NSString *msg) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (done) return;
            done = YES;
            [sRunning removeObject:ext];
            completion(ok, msg);
        });
    };
    [e setRequestCompletionBlock:^(NSUUID *uuid, NSArray *items) {
        NSDictionary *info = [(NSExtensionItem *)items.firstObject userInfo];
        NSData *payload = info[kResponseKey];
        NSDictionary *resp = payload ? [NSJSONSerialization JSONObjectWithData:payload options:0 error:nil] : nil;
        if (![resp isKindOfClass:NSDictionary.class]) { finish(NO, @"The JIT helper finished without an answer."); return; }
        finish([resp[@"success"] boolValue], resp[@"message"] ?: @"");
    }];
    [e setRequestCancellationBlock:^(NSUUID *uuid, NSError *err) {
        finish(NO, [NSString stringWithFormat:@"The JIT helper stopped: %@", err.localizedDescription ?: @"cancelled"]);
    }];
    [e setRequestInterruptionBlock:^(NSUUID *uuid) {
        finish(NO, @"The JIT helper stopped unexpectedly. Try again.");
    }];
    NSExtensionItem *item = [NSExtensionItem new];
    item.userInfo = @{kRequestKey: json};
    [e beginExtensionRequestWithInputItems:@[item] completion:^(NSUUID *uuid) {
        if (!uuid) {
            finish(NO, @"The JIT helper did not start. Reinstall the app and keep its app extensions if your sideloader asks.");
            return;
        }
        NSLog(@"[JITBuiltIn] helper started as pid %d", [e pidForRequestIdentifier:uuid]);
        if (started) dispatch_async(dispatch_get_main_queue(), started);
    }];
}

+ (NSString *)pairingBase64OrNil:(NSString **)err {
    NSData *d = [NSData dataWithContentsOfFile:self.pairingFilePath];
    if (!d.length) { if (err) *err = @"No pairing file. Pair this device (iOS 27) or import a pairing file in Settings first."; return nil; }
    return [d base64EncodedStringWithOptions:0];
}

+ (void)sendOnDiscoveredPort:(NSDictionary *)request
                     started:(void (^)(void))started
                  completion:(void (^)(BOOL, NSString *))completion {
    withDeviceVPN(^{
        [AMEPortFinder findPort:^(uint16_t port) {
            NSLog(@"[JITBuiltIn] RemotePairing port: %d (0 = not found, StikJIT default)", port);
            NSMutableDictionary *full = [request mutableCopy];
            if (port) full[@"rsdPort"] = @(port);
            [self sendRequest:full started:started completion:completion];
        }];
    });
}

+ (void)enableJITWithScript:(NSString *)script forceScript:(BOOL)forceScript
                    started:(void (^)(void))started completion:(void (^)(BOOL, NSString *))completion {
    NSString *err;
    NSString *pairing = [self pairingBase64OrNil:&err];
    if (!pairing) { completion(NO, err); return; }
    NSString *scriptB64 = [[script dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0];
    [self sendOnDiscoveredPort:@{@"operation": @"enable", @"targetPID": @(getpid()), @"pairingData": pairing,
                                 @"scriptBase64": scriptB64, @"forceScript": @(forceScript)}
                       started:started completion:completion];
}

+ (void)prepareWithCompletion:(void (^)(BOOL, NSString *))completion {
    NSString *err;
    NSString *pairing = [self pairingBase64OrNil:&err];
    if (!pairing) { completion(NO, err); return; }
    [self sendOnDiscoveredPort:@{@"operation": @"prepare", @"pairingData": pairing} started:nil completion:completion];
}

+ (void)resetDDIWithCompletion:(void (^)(BOOL, NSString *))completion {
    [self sendRequest:@{@"operation": @"resetDDI"} started:nil completion:completion];
}

@end
