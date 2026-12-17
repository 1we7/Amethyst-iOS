#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "LauncherPreferences.h"
#import "LauncherWorldsViewController.h"
#import "PLProfiles.h"
#import "UnzipKit.h"
#import "ios_uikit_bridge.h"
#import "utils.h"

@interface LauncherWorldsViewController () <UIDocumentPickerDelegate>
@property(nonatomic) NSString *savesPath;
@property(nonatomic) NSArray<NSString *> *worlds;
@end

@implementation LauncherWorldsViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    self.title = @"Worlds";
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    // Same game directory as JavaLauncher.
    NSString *gameDir = [NSString stringWithFormat:@"%s/instances/%@/%@",
        getenv("AME_HOME"), getPrefObject(@"general.game_directory"),
        [PLProfiles resolveKeyForCurrentProfile:@"gameDir"]].stringByStandardizingPath;
    self.savesPath = [gameDir stringByAppendingPathComponent:@"saves"];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Import .zip"
        style:UIBarButtonItemStylePlain target:self action:@selector(actionImport)];
    [self reload];
}

- (void)reload {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray *found = [NSMutableArray new];
    for (NSString *name in [fm contentsOfDirectoryAtPath:self.savesPath error:nil]) {
        NSString *level = [[self.savesPath stringByAppendingPathComponent:name] stringByAppendingPathComponent:@"level.dat"];
        if ([fm fileExistsAtPath:level]) [found addObject:name];
    }
    self.worlds = [found sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.worlds.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return [NSString stringWithFormat:@"Profile: %@. Tap a world to export it. On PC, unzip it into .minecraft/saves.%@",
        PLProfiles.current.selectedProfileName, self.worlds.count ? @"" : @"\nNo world yet."];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"World"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"World"];
    cell.textLabel.text = self.worlds[indexPath.row];
    cell.imageView.image = [UIImage systemImageNamed:@"globe"];
    return cell;
}

// Runs work off the main thread behind a waiting alert.
- (void)runWithMessage:(NSString *)message work:(NSString *(^)(void))work done:(void (^)(NSString *error))done {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:message message:nil preferredStyle:UIAlertControllerStyleAlert];
    [self presentViewController:alert animated:YES completion:^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *error = work();
            dispatch_async(dispatch_get_main_queue(), ^{
                [alert dismissViewControllerAnimated:YES completion:^{ done(error); }];
            });
        });
    }];
}

#pragma mark Export

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSString *name = self.worlds[indexPath.row];
    NSURL *source = [NSURL fileURLWithPath:[self.savesPath stringByAppendingPathComponent:name] isDirectory:YES];
    NSURL *zip = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
        [name stringByAppendingPathExtension:@"zip"]]];
    UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
    [self runWithMessage:@"Zipping…" work:^NSString *{
        [NSFileManager.defaultManager removeItemAtURL:zip error:nil];
        __block NSError *copyError;
        NSError *error;
        // Reading a folder "for uploading" makes iOS hand us a zip of it.
        [[NSFileCoordinator new] coordinateReadingItemAtURL:source options:NSFileCoordinatorReadingForUploading
            error:&error byAccessor:^(NSURL *tmp) {
                NSError *e;
                if (![NSFileManager.defaultManager copyItemAtURL:tmp toURL:zip error:&e]) copyError = e;
            }];
        return (error ?: copyError).localizedDescription;
    } done:^(NSString *error) {
        if (error) {
            showDialog(localize(@"Error", nil), error);
            return;
        }
        UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[zip] applicationActivities:nil];
        share.popoverPresentationController.sourceView = cell;
        share.popoverPresentationController.sourceRect = cell.bounds;
        [self presentViewController:share animated:YES completion:nil];
    }];
}

#pragma mark Import

- (void)actionImport {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypeZIP] asCopy:YES];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    NSString *saves = self.savesPath;
    [self runWithMessage:@"Importing…" work:^NSString *{
        return [LauncherWorldsViewController importZip:url.path intoSaves:saves];
    } done:^(NSString *error) {
        if (error) showDialog(localize(@"Error", nil), error);
        [self reload];
    }];
}

// Returns nil on success. Never overwrites an existing world.
+ (NSString *)importZip:(NSString *)zipPath intoSaves:(NSString *)saves {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *error;
    UZKArchive *archive = [[UZKArchive alloc] initWithPath:zipPath error:&error];
    NSArray<UZKFileInfo *> *files = [archive listFileInfo:&error];
    if (!files) return error.localizedDescription ?: @"Cannot read this zip.";

    // The world is the folder holding the shallowest level.dat.
    NSString *prefix = nil;
    for (UZKFileInfo *info in files) {
        if (![info.filename.lastPathComponent isEqualToString:@"level.dat"] || [info.filename hasPrefix:@"__MACOSX"]) continue;
        NSString *dir = info.filename.stringByDeletingLastPathComponent;
        if (!prefix || dir.pathComponents.count < prefix.pathComponents.count) prefix = dir;
    }
    if (!prefix) return @"No Minecraft world (level.dat) in this zip.";

    NSString *name = prefix.length ? prefix.lastPathComponent : zipPath.lastPathComponent.stringByDeletingPathExtension;
    if ([name hasPrefix:@"."]) name = @"World";
    NSString *dest = [saves stringByAppendingPathComponent:name];
    for (int i = 2; [fm fileExistsAtPath:dest]; i++) {
        dest = [saves stringByAppendingPathComponent:[NSString stringWithFormat:@"%@ (%d)", name, i]];
    }
    // Extract next to saves/, then move: a failed import leaves no half world behind.
    NSString *staging = [saves stringByAppendingPathComponent:[@".import-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSString *root = prefix.length ? [prefix stringByAppendingString:@"/"] : @"";
    NSString *failure = nil;
    if (![fm createDirectoryAtPath:staging withIntermediateDirectories:YES attributes:nil error:&error]) {
        return error.localizedDescription;
    }
    for (UZKFileInfo *info in files) {
        if (info.isDirectory || ![info.filename hasPrefix:root]) continue;
        NSString *relative = [info.filename substringFromIndex:root.length];
        // Refuse entries that would escape the world folder.
        if (!relative.length || [relative hasPrefix:@"/"] || [relative.pathComponents containsObject:@".."]) continue;
        NSString *path = [staging stringByAppendingPathComponent:relative];
        [fm createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        [fm createFileAtPath:path contents:nil attributes:nil];
        NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
        __block NSError *writeError;
        BOOL ok = handle && [archive extractBufferedDataFromFile:info.filename error:&error action:^(NSData *chunk, CGFloat percent) {
            NSError *e;
            if (!writeError && ![handle writeData:chunk error:&e]) writeError = e;
        }];
        [handle closeFile];
        if (!ok || writeError) {
            failure = (writeError ?: error).localizedDescription ?: @"Extraction failed.";
            break;
        }
    }
    if (!failure && ![fm moveItemAtPath:staging toPath:dest error:&error]) failure = error.localizedDescription;
    [fm removeItemAtPath:staging error:nil];
    [fm removeItemAtPath:zipPath error:nil];
    return failure;
}

@end
