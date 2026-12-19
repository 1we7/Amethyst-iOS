#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "FPSOverlay.h"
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

NSString *StatsDayKey(NSDate *date) {
    static NSDateFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSDateFormatter new];
        formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        formatter.dateFormat = @"yyyy-MM-dd";
    });
    return [formatter stringFromDate:date];
}

NSDictionary *StatsLoad(void) {
    return [NSUserDefaults.standardUserDefaults dictionaryForKey:@"stats.v1"] ?: @{};
}

void StatsReset(void) {
    [NSUserDefaults.standardUserDefaults removeObjectForKey:@"stats.v1"];
}

static void statsTick(NSString *profile, double fps) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSMutableDictionary *all = [StatsLoad() mutableCopy];
    NSMutableDictionary *entry = [all[profile] mutableCopy] ?: [NSMutableDictionary new];
    NSMutableDictionary *days = [entry[@"days"] mutableCopy] ?: [NSMutableDictionary new];
    NSString *day = StatsDayKey(NSDate.date);
    days[day] = @([days[day] doubleValue] + 15);
    entry[@"days"] = days;
    if (fps > 0) {
        entry[@"fpsSum"] = @([entry[@"fpsSum"] doubleValue] + fps);
        entry[@"fpsN"] = @([entry[@"fpsN"] integerValue] + 1);
    }
    all[profile] = entry;
    [defaults setObject:all forKey:@"stats.v1"];
}

void PlayTimeStart(void) {
    static dispatch_source_t timer;
    if (timer) return;
    [FPSOverlay install]; // frame counter, also used for the average FPS statistic
    // Saved every 15 s: the game ends by killing the process, so there is no "on exit" moment to rely on.
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC), 15 * NSEC_PER_SEC, NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{
        if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
        NSString *profile = PLProfiles.current.selectedProfileName;
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        NSString *key = playKey(profile);
        [d setInteger:[d integerForKey:key] + 15 forKey:key];
        if (getPrefBool(@"extras.stats_enabled")) statsTick(profile, [FPSOverlay recentFPS]);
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

#pragma mark Import from Files

@interface FileImporter : NSObject <UIDocumentPickerDelegate>
@property(nonatomic, weak) UIViewController *from;
@end

static FileImporter *sImporter;

@implementation FileImporter

- (void)copyURLs:(NSArray<NSURL *> *)urls zipFolder:(NSString *)zipFolder {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *gameDir = ProfileCurrentGameDir();
    int done = 0;
    NSMutableArray *failed = [NSMutableArray new];
    for (NSURL *url in urls) {
        NSString *folder = [url.pathExtension.lowercaseString isEqualToString:@"jar"] ? @"mods" : zipFolder;
        NSString *dir = [gameDir stringByAppendingPathComponent:folder];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *dest = [dir stringByAppendingPathComponent:url.lastPathComponent];
        [fm removeItemAtPath:dest error:nil];
        NSError *error;
        if ([fm copyItemAtURL:url toURL:[NSURL fileURLWithPath:dest] error:&error]) done++;
        else [failed addObject:url.lastPathComponent];
        [fm removeItemAtURL:url error:nil]; // the picker made a temporary copy
    }
    NSString *message = [NSString stringWithFormat:@"%d file(s) added to “%@”.", done, PLProfiles.current.selectedProfileName];
    if (failed.count) message = [message stringByAppendingFormat:@"\n\nFailed:\n%@", [failed componentsJoinedByString:@"\n"]];
    showDialog(@"Import", message);
    sImporter = nil;
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    BOOL hasZip = NO;
    for (NSURL *url in urls) if (![url.pathExtension.lowercaseString isEqualToString:@"jar"]) hasZip = YES;
    if (!hasZip) { [self copyURLs:urls zipFolder:@"mods"]; return; }
    // A .zip is either a resource pack or a shader pack.
    UIAlertController *ask = [UIAlertController alertControllerWithTitle:@"What are the .zip files?" message:@".jar files always go to mods."
        preferredStyle:UIAlertControllerStyleAlert];
    [ask addAction:[UIAlertAction actionWithTitle:@"Resource packs" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { [self copyURLs:urls zipFolder:@"resourcepacks"]; }]];
    [ask addAction:[UIAlertAction actionWithTitle:@"Shader packs" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { [self copyURLs:urls zipFolder:@"shaderpacks"]; }]];
    [ask addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) { sImporter = nil; }]];
    [self.from presentViewController:ask animated:YES completion:nil];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    sImporter = nil;
}

@end

void ProfileImportFiles(UIViewController *from) {
    sImporter = [FileImporter new];
    sImporter.from = from;
    UTType *jar = [UTType typeWithFilenameExtension:@"jar"] ?: UTTypeArchive;
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[jar, UTTypeZIP] asCopy:YES];
    picker.allowsMultipleSelection = YES;
    picker.delegate = sImporter;
    [from presentViewController:picker animated:YES completion:nil];
}
