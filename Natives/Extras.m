#import "Extras.h"
#import "LauncherNavigationController.h"
#import "LauncherPreferences.h"
#import "ModrinthBrowserViewController.h"
#import "PLProfiles.h"
#import "ios_uikit_bridge.h"
#import "utils.h"

#pragma clang diagnostic ignored "-Warc-performSelector-leaks"

extern UIWindow *mainWindow;

static NSString *const kShortcutType = @"amethyst.launch";
static NSDictionary *sPending;

#pragma mark - Theme

void ThemeApply(void) {
    NSDictionary *colors = @{
        @"blue": UIColor.systemBlueColor, @"green": UIColor.systemGreenColor, @"red": UIColor.systemRedColor,
        @"orange": UIColor.systemOrangeColor, @"pink": UIColor.systemPinkColor, @"purple": UIColor.systemPurpleColor,
        @"teal": UIColor.systemTealColor
    };
    id accent = getPrefObject(@"extras.theme_accent");
    id mode = getPrefObject(@"extras.theme_mode");
    UIColor *tint = [accent isKindOfClass:NSString.class] ? colors[accent] : nil; // nil = stock colour
    UIUserInterfaceStyle style = [mode isEqual:@"dark"] ? UIUserInterfaceStyleDark :
                                 [mode isEqual:@"light"] ? UIUserInterfaceStyleLight : UIUserInterfaceStyleUnspecified;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            window.tintColor = tint;
            window.overrideUserInterfaceStyle = style;
        }
    }
}

UIViewController *TopViewController(void) {
    UIViewController *vc = mainWindow.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

#pragma mark - Links and shortcuts

static NSString *modrinthSlugInString(NSString *text) {
    if (![text isKindOfClass:NSString.class] || text.length > 500) return nil;
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
        @"modrinth\\.com/(?:mod|plugin|datapack|resourcepack|shader|modpack)/([A-Za-z0-9_-]+)" options:0 error:nil];
    NSTextCheckingResult *m = [re firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
    return m ? [text substringWithRange:[m rangeAtIndex:1]] : nil;
}

static void runPending(void) {
    NSDictionary *action = sPending;
    sPending = nil;
    if (!action) return;
    UIViewController *root = mainWindow.rootViewController;
    if (![root isKindOfClass:UISplitViewController.class]) return; // a game is running
    UISplitViewController *split = (UISplitViewController *)root;
    if ([action[@"kind"] isEqualToString:@"modrinth"]) {
        ModrinthOpenProject(action[@"slug"], TopViewController());
        return;
    }
    LauncherNavigationController *nav = (LauncherNavigationController *)split.viewControllers.lastObject;
    if (![nav isKindOfClass:LauncherNavigationController.class]) return;
    NSString *profile = action[@"profile"], *server = action[@"server"];
    if (profile.length && PLProfiles.current.profiles[profile]) {
        PLProfiles.current.selectedProfileName = profile;
        [nav performSelector:@selector(reloadProfileList)];
    }
    if (server.length) setenv("AME_QUICKPLAY_SERVER", server.UTF8String, 1);
    else unsetenv("AME_QUICKPLAY_SERVER");
    [nav performSelector:@selector(performInstallOrShowDetails:) withObject:nav.view];
}

static void schedule(NSDictionary *action) {
    sPending = action;
    // The launcher may still be loading when the app is opened from a link.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.7 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ runPending(); });
}

void ExtrasHandleURL(NSURL *url) {
    if (![url.scheme.lowercaseString isEqualToString:@"amethyst"]) return;
    NSString *host = url.host.lowercaseString;
    if ([host isEqualToString:@"launch"]) {
        NSMutableDictionary *action = [@{@"kind": @"launch"} mutableCopy];
        for (NSURLQueryItem *item in [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO].queryItems) {
            if (item.value && ([item.name isEqualToString:@"profile"] || [item.name isEqualToString:@"server"])) action[item.name] = item.value;
        }
        schedule(action);
    } else if ([host isEqualToString:@"modrinth"] && url.pathComponents.count >= 2) {
        schedule(@{@"kind": @"modrinth", @"slug": url.pathComponents.lastObject});
    }
}

void ExtrasHandleShortcut(UIApplicationShortcutItem *item) {
    if (![item.type isEqualToString:kShortcutType]) return;
    NSMutableDictionary *action = [@{@"kind": @"launch"} mutableCopy];
    if (item.userInfo[@"profile"]) action[@"profile"] = item.userInfo[@"profile"];
    if (item.userInfo[@"server"]) action[@"server"] = item.userInfo[@"server"];
    schedule(action);
}

void ExtrasUpdateShortcuts(void) {
    NSDictionary *profiles = PLProfiles.current.profiles;
    NSString *selected = PLProfiles.current.selectedProfileName;
    if (!selected.length || !profiles.count) return;
    NSMutableArray<UIApplicationShortcutItem *> *items = [NSMutableArray new];
    // Up to two favourite servers (played with the selected profile), then profiles.
    NSArray *servers = [NSUserDefaults.standardUserDefaults arrayForKey:@"favoriteServers"] ?: @[];
    for (NSDictionary *server in servers) {
        if (items.count >= 2) break;
        [items addObject:[[UIApplicationShortcutItem alloc] initWithType:kShortcutType localizedTitle:server[@"name"]
            localizedSubtitle:[NSString stringWithFormat:@"%@ · %@", selected, server[@"address"]]
            icon:[UIApplicationShortcutIcon iconWithSystemImageName:@"server.rack"]
            userInfo:@{@"profile": selected, @"server": server[@"address"]}]];
    }
    NSMutableArray *names = [[profiles.allKeys sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)] mutableCopy];
    [names removeObject:selected];
    [names insertObject:selected atIndex:0];
    for (NSString *name in names) {
        if (items.count >= 4) break;
        [items addObject:[[UIApplicationShortcutItem alloc] initWithType:kShortcutType localizedTitle:name
            localizedSubtitle:profiles[name][@"lastVersionId"]
            icon:[UIApplicationShortcutIcon iconWithSystemImageName:@"play.fill"]
            userInfo:@{@"profile": name}]];
    }
    UIApplication.sharedApplication.shortcutItems = items;
}

void ExtrasCheckClipboard(void) {
    if (!getPrefBool(@"extras.modrinth_links")) return;
    static NSInteger lastCount = -1;
    UIPasteboard *board = UIPasteboard.generalPasteboard;
    if (board.changeCount == lastCount) return;
    lastCount = board.changeCount;
    // Asking what the clipboard holds does not show the "allow paste" prompt; reading it does.
    [board detectPatternsForPatterns:[NSSet setWithObject:UIPasteboardDetectionPatternProbableWebURL]
        completionHandler:^(NSSet<UIPasteboardDetectionPattern> *patterns, NSError *error) {
            if (![patterns containsObject:UIPasteboardDetectionPatternProbableWebURL]) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (![mainWindow.rootViewController isKindOfClass:UISplitViewController.class]) return;
                NSString *slug = modrinthSlugInString(board.string);
                if (!slug) return;
                UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Modrinth link found"
                    message:[NSString stringWithFormat:@"Open “%@” in the app?", slug] preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:@"Not now" style:UIAlertActionStyleCancel handler:nil]];
                [alert addAction:[UIAlertAction actionWithTitle:@"Open" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                    ModrinthOpenProject(slug, TopViewController());
                }]];
                [TopViewController() presentViewController:alert animated:YES completion:nil];
            });
        }];
}
