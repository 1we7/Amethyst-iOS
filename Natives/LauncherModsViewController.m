#import <CommonCrypto/CommonDigest.h>
#import "LauncherModsViewController.h"
#import "ModrinthBrowserViewController.h"
#import "PLProfiles.h"
#import "ProfileTools.h"
#import "ios_uikit_bridge.h"
#import "utils.h"

static NSString *sha1OfData(NSData *data) {
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString new];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

// Blocking; call from a background queue.
static NSData *fetch(NSURLRequest *request, NSError **error) {
    __block NSData *data; __block NSError *err;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        NSInteger code = [(NSHTTPURLResponse *)r statusCode];
        if (!e && code >= 400) e = [NSError errorWithDomain:@"Modrinth" code:code
            userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"HTTP %ld", (long)code]}];
        data = d; err = e;
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (error) *error = err;
    return err ? nil : data;
}

static NSDictionary *modrinthPOST(NSString *path, NSDictionary *body, NSError **error) {
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:[@"https://api.modrinth.com/v2" stringByAppendingString:path]]];
    req.HTTPMethod = @"POST";
    [req setValue:@"akuuvfx/Amethyst-iOS (fork of AngelAuraMC/Amethyst-iOS)" forHTTPHeaderField:@"User-Agent"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    NSData *data = fetch(req, error);
    id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:error] : nil;
    return [json isKindOfClass:NSDictionary.class] ? json : nil;
}

// Updates the enabled mods of `dir`. Returns a report for the user. Blocking.
static NSString *updateMods(NSString *dir, NSString *mcVersion, NSString *loader) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableDictionary<NSString *, NSString *> *files = [NSMutableDictionary new]; // sha1 -> file name
    for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
        if (![name.pathExtension isEqualToString:@"jar"]) continue;
        @autoreleasepool {
            NSData *data = [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:name] options:NSDataReadingMappedIfSafe error:nil];
            if (data) files[sha1OfData(data)] = name;
        }
    }
    if (!files.count) return @"No enabled mod to update.";

    NSError *error;
    NSDictionary *current = modrinthPOST(@"/version_files", @{@"hashes": files.allKeys, @"algorithm": @"sha1"}, &error);
    NSDictionary *latest = current ? modrinthPOST(@"/version_files/update", @{@"hashes": files.allKeys, @"algorithm": @"sha1",
        @"loaders": @[loader], @"game_versions": @[mcVersion]}, &error) : nil;
    if (!latest) return error.localizedDescription ?: @"Modrinth is unreachable.";

    NSMutableArray *updated = [NSMutableArray new], *failed = [NSMutableArray new];
    for (NSString *hash in files) {
        NSDictionary *now = current[hash], *next = latest[hash];
        // Only move forward: ISO dates compare as strings.
        if (!now || !next || [next[@"date_published"] compare:now[@"date_published"]] != NSOrderedDescending) continue;
        NSDictionary *file = [next[@"files"] firstObject];
        for (NSDictionary *f in next[@"files"]) if ([f[@"primary"] boolValue]) file = f;
        NSString *newName = [file[@"filename"] lastPathComponent];
        NSURL *url = [NSURL URLWithString:file[@"url"] ?: @""];
        NSData *data = url && newName.length ? fetch([NSURLRequest requestWithURL:url], &error) : nil;
        // The old jar is removed only once the new one is verified and written.
        if (!data || ![sha1OfData(data) isEqualToString:file[@"hashes"][@"sha1"]] ||
            ![data writeToFile:[dir stringByAppendingPathComponent:newName] atomically:YES]) {
            [failed addObject:files[hash]];
            continue;
        }
        if (![newName isEqualToString:files[hash]]) [fm removeItemAtPath:[dir stringByAppendingPathComponent:files[hash]] error:nil];
        [updated addObject:newName];
    }
    NSMutableString *report = [NSMutableString stringWithString:updated.count ?
        [@"Updated:\n" stringByAppendingString:[updated componentsJoinedByString:@"\n"]] : @"No update installed."];
    if (failed.count) [report appendFormat:@"\n\nFailed:\n%@", [failed componentsJoinedByString:@"\n"]];
    return report;
}

@interface LauncherModsViewController ()
@property(nonatomic) NSString *modsPath;
@property(nonatomic) NSMutableArray<NSString *> *mods;
@end

@implementation LauncherModsViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    self.title = @"My mods";
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.modsPath = [ProfileCurrentGameDir() stringByAppendingPathComponent:@"mods"];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Update all"
        style:UIBarButtonItemStylePlain target:self action:@selector(actionUpdateAll)];
    [self reload];
}

- (void)reload {
    self.mods = [NSMutableArray new];
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:self.modsPath error:nil]) {
        if ([name hasSuffix:@".jar"] || [name hasSuffix:@".jar.disabled"]) [self.mods addObject:name];
    }
    [self.mods sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.mods.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return [NSString stringWithFormat:@"Profile: %@. Switch off to disable, swipe to delete.%@",
        PLProfiles.current.selectedProfileName, self.mods.count ? @"" : @"\nNo mod yet."];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"Mod"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"Mod"];
    NSString *file = self.mods[indexPath.row];
    BOOL enabled = [file hasSuffix:@".jar"];
    cell.textLabel.text = enabled ? file : file.stringByDeletingPathExtension;
    cell.textLabel.numberOfLines = 0;
    cell.textLabel.textColor = enabled ? UIColor.labelColor : UIColor.secondaryLabelColor;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    UISwitch *toggle = [UISwitch new];
    toggle.on = enabled;
    toggle.tag = indexPath.row;
    [toggle addTarget:self action:@selector(actionToggle:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;
    return cell;
}

- (void)actionToggle:(UISwitch *)sender {
    if (sender.tag >= self.mods.count) return;
    NSString *file = self.mods[sender.tag];
    NSString *renamed = sender.on ? file.stringByDeletingPathExtension : [file stringByAppendingPathExtension:@"disabled"];
    NSError *error;
    if (![NSFileManager.defaultManager moveItemAtPath:[self.modsPath stringByAppendingPathComponent:file]
            toPath:[self.modsPath stringByAppendingPathComponent:renamed] error:&error]) {
        showDialog(localize(@"Error", nil), error.localizedDescription);
    }
    [self reload];
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)style forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (style != UITableViewCellEditingStyleDelete) return;
    [NSFileManager.defaultManager removeItemAtPath:[self.modsPath stringByAppendingPathComponent:self.mods[indexPath.row]] error:nil];
    [self reload];
}

- (void)actionUpdateAll {
    NSString *mc, *loader;
    ModrinthResolveVersion(PLProfiles.current.selectedProfile[@"lastVersionId"], &mc, &loader);
    if (!mc || !loader) {
        showDialog(localize(@"Error", nil), @"This profile needs a mod loader and a fixed Minecraft version.");
        return;
    }
    NSString *dir = self.modsPath;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Updating…" message:nil preferredStyle:UIAlertControllerStyleAlert];
    [self presentViewController:alert animated:YES completion:^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *report = updateMods(dir, mc, loader);
            dispatch_async(dispatch_get_main_queue(), ^{
                [alert dismissViewControllerAnimated:YES completion:^{
                    [self reload];
                    showDialog(self.title, report);
                }];
            });
        });
    }];
}

@end
