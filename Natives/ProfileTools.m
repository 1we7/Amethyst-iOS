#import "LauncherPreferences.h"
#import "PLProfiles.h"
#import "ProfileTools.h"
#import "ios_uikit_bridge.h"
#import "utils.h"

static NSString *instanceRoot(void) {
    return [NSString stringWithFormat:@"%s/instances/%@", getenv("AME_HOME"), getPrefObject(@"general.game_directory")];
}

NSString *ProfileCurrentGameDir(void) {
    return [instanceRoot() stringByAppendingPathComponent:[PLProfiles resolveKeyForCurrentProfile:@"gameDir"]].stringByStandardizingPath;
}

static NSString *playKey(NSString *profileName) {
    return [NSString stringWithFormat:@"playtime.%@.%@", getPrefObject(@"general.game_directory"), profileName];
}

void PlayTimeStart(void) {
    static dispatch_source_t timer;
    if (timer) return;
    NSString *key = playKey(PLProfiles.current.selectedProfileName);
    // Saved every 15 s: the game ends by killing the process, so there is no "on exit" moment to rely on.
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC), 15 * NSEC_PER_SEC, NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{
        if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        [d setInteger:[d integerForKey:key] + 15 forKey:key];
    });
    dispatch_resume(timer);
}

NSString *PlayTimeText(NSString *profileName) {
    NSInteger minutes = [NSUserDefaults.standardUserDefaults integerForKey:playKey(profileName)] / 60;
    if (minutes < 1) return nil;
    if (minutes < 60) return [NSString stringWithFormat:@"%ld min", (long)minutes];
    return [NSString stringWithFormat:@"%ld h %02ld", (long)(minutes / 60), (long)(minutes % 60)];
}

void ProfileDuplicate(NSString *name, UIViewController *from, void (^done)(void)) {
    NSDictionary *source = PLProfiles.current.profiles[name];
    if (!source) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *root = instanceRoot();
    NSString *sourceDir = [root stringByAppendingPathComponent:[PLProfiles profile:(id)source resolveKey:@"gameDir"]].stringByStandardizingPath;

    NSString *copyName = [name stringByAppendingString:@" copy"];
    NSString *folder, *relative;
    for (int i = 2; ; i++) {
        folder = [[copyName componentsSeparatedByString:@"/"] componentsJoinedByString:@"-"];
        relative = [@"./profiles/" stringByAppendingString:folder];
        if (!PLProfiles.current.profiles[copyName] && ![fm fileExistsAtPath:[root stringByAppendingPathComponent:relative]]) break;
        copyName = [NSString stringWithFormat:@"%@ copy %d", name, i];
    }
    NSString *destDir = [root stringByAppendingPathComponent:relative].stringByStandardizingPath;

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Duplicating…" message:nil preferredStyle:UIAlertControllerStyleAlert];
    [from presentViewController:alert animated:YES completion:^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSError *error = nil;
            [fm createDirectoryAtPath:destDir withIntermediateDirectories:YES attributes:nil error:&error];
            for (NSString *item in @[@"mods", @"config", @"resourcepacks", @"shaderpacks", @"options.txt"]) {
                NSString *path = [sourceDir stringByAppendingPathComponent:item];
                if (error || ![fm fileExistsAtPath:path]) continue;
                [fm copyItemAtPath:path toPath:[destDir stringByAppendingPathComponent:item] error:&error];
            }
            if (error) [fm removeItemAtPath:destDir error:nil];
            dispatch_async(dispatch_get_main_queue(), ^{
                [alert dismissViewControllerAnimated:YES completion:^{
                    if (error) {
                        showDialog(localize(@"Error", nil), error.localizedDescription);
                        return;
                    }
                    NSMutableDictionary *copy = [source mutableCopy];
                    copy[@"name"] = copyName;
                    copy[@"gameDir"] = relative;
                    PLProfiles.current.profiles[copyName] = copy;
                    [PLProfiles.current save];
                    done();
                }];
            });
        });
    }];
}
