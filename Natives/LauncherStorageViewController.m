#import "LauncherPreferences.h"
#import "LauncherStorageViewController.h"
#import "PLProfiles.h"
#import "utils.h"

static unsigned long long sizeOfPath(NSString *path) {
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:path isDirectory:&isDir]) return 0;
    if (!isDir) return [fm attributesOfItemAtPath:path error:nil].fileSize;
    unsigned long long total = 0;
    NSDirectoryEnumerator *e = [fm enumeratorAtURL:[NSURL fileURLWithPath:path]
        includingPropertiesForKeys:@[NSURLTotalFileAllocatedSizeKey] options:0 errorHandler:^BOOL(NSURL *url, NSError *error) { return YES; }];
    for (NSURL *url in e) {
        NSNumber *size;
        if ([url getResourceValue:&size forKey:NSURLTotalFileAllocatedSizeKey error:nil]) total += size.unsignedLongLongValue;
    }
    return total;
}

@interface LauncherStorageViewController ()
@property(nonatomic) NSArray<NSDictionary *> *sections;   // {title, footer, rows:[{name, note, paths, size, keepDir, warn}]}
@property(nonatomic) unsigned long long total;
@property(nonatomic) BOOL loading;
@end

@implementation LauncherStorageViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    self.title = @"Storage";
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self reload];
}

- (NSMutableDictionary *)rowNamed:(NSString *)name note:(NSString *)note paths:(NSArray *)paths keepDir:(BOOL)keep warn:(NSString *)warn {
    return @{@"name": name, @"note": note ?: @"", @"paths": paths, @"keepDir": @(keep), @"warn": warn ?: @""}.mutableCopy;
}

- (void)reload {
    self.loading = YES;
    [self.tableView reloadData];
    NSString *home = @(getenv("AME_HOME"));
    NSString *base = [NSString stringWithFormat:@"%@/instances/%@", home, getPrefObject(@"general.game_directory")];
    NSDictionary *profiles = PLProfiles.current.profiles;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        NSMutableArray *sections = [NSMutableArray new];

        // Versions: the ones a profile uses (or builds on) are flagged.
        NSMutableSet *used = [NSMutableSet new];
        for (NSDictionary *p in profiles.allValues) {
            NSString *vid = p[@"lastVersionId"];
            if (![vid isKindOfClass:NSString.class]) continue;
            [used addObject:vid];
            NSDictionary *json = parseJSONFromFile([NSString stringWithFormat:@"%@/versions/%@/%@.json", base, vid, vid]);
            if ([json[@"inheritsFrom"] isKindOfClass:NSString.class]) [used addObject:json[@"inheritsFrom"]];
        }
        NSMutableArray *versions = [NSMutableArray new];
        for (NSString *name in [fm contentsOfDirectoryAtPath:[base stringByAppendingPathComponent:@"versions"] error:nil]) {
            if ([name hasPrefix:@"."]) continue;
            BOOL inUse = [used containsObject:name];
            [versions addObject:[self rowNamed:name note:inUse ? @"used by a profile" : @"unused"
                paths:@[[base stringByAppendingFormat:@"/versions/%@", name]] keepDir:NO
                warn:inUse ? @"A profile uses this version. It will be downloaded again the next time you play it (a Fabric or Forge profile needs to be installed again)." : nil]];
        }
        [sections addObject:@{@"title": @"Minecraft versions", @"footer": @"Tap to delete. Unused versions are safe to remove.", @"rows": versions}];

        // Profiles: size of each game directory (worlds, mods, screenshots...).
        NSMutableArray *profileRows = [NSMutableArray new];
        NSMutableSet *known = [NSMutableSet new];
        for (NSString *key in [profiles.allKeys sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)]) {
            NSString *gd = profiles[key][@"gameDir"];
            if (![gd isKindOfClass:NSString.class] || !gd.length) gd = @".";
            NSString *dir = [base stringByAppendingPathComponent:gd].stringByStandardizingPath;
            if ([dir isEqualToString:base.stringByStandardizingPath]) {
                // The default folder also holds the shared files, count only the game's own folders.
                NSMutableArray *paths = [NSMutableArray new];
                for (NSString *sub in @[@"saves", @"mods", @"resourcepacks", @"shaderpacks", @"screenshots"]) [paths addObject:[dir stringByAppendingPathComponent:sub]];
                [profileRows addObject:[self rowNamed:key note:@"worlds, mods, screenshots" paths:paths keepDir:NO warn:nil]];
                [profileRows.lastObject setObject:@YES forKey:@"readOnly"];
                continue;
            }
            [known addObject:dir];
            NSMutableDictionary *row = [self rowNamed:key note:@"worlds, mods, screenshots" paths:@[dir] keepDir:NO warn:nil];
            row[@"readOnly"] = @YES;
            [profileRows addObject:row];
        }
        // Folders of deleted profiles.
        for (NSString *name in [fm contentsOfDirectoryAtPath:[base stringByAppendingPathComponent:@"profiles"] error:nil]) {
            NSString *dir = [base stringByAppendingFormat:@"/profiles/%@", name].stringByStandardizingPath;
            if ([name hasPrefix:@"."] || [known containsObject:dir]) continue;
            [profileRows addObject:[self rowNamed:name note:@"no profile uses it — tap to delete" paths:@[dir] keepDir:NO
                warn:@"This folder (worlds, mods…) belongs to no profile. Deleting it cannot be undone."]];
        }
        [sections addObject:@{@"title": @"Profiles", @"footer": @"To delete a world, export it first from the Worlds screen.", @"rows": profileRows}];

        // Files that are downloaded again when needed.
        NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
        NSMutableArray *shared = [@[
            [self rowNamed:@"Assets (sounds, languages)" note:@"downloaded again when you play" paths:@[[base stringByAppendingPathComponent:@"assets"]] keepDir:NO
                warn:@"Minecraft will download them again at the next launch."],
            [self rowNamed:@"Libraries" note:@"downloaded again when you play" paths:@[[base stringByAppendingPathComponent:@"libraries"]] keepDir:NO
                warn:@"Minecraft will download them again at the next launch."],
            [self rowNamed:@"Logs" note:@"latestlog.txt" paths:@[[home stringByAppendingPathComponent:@"latestlog.txt"], [home stringByAppendingPathComponent:@"latestlog.old.txt"]] keepDir:NO warn:nil],
            [self rowNamed:@"Temporary files" note:@"" paths:@[NSTemporaryDirectory()] keepDir:YES warn:nil],
            [self rowNamed:@"Cache" note:@"images, downloads" paths:@[caches ?: @""] keepDir:YES warn:nil],
        ] mutableCopy];
        [sections addObject:@{@"title": @"Clean up", @"footer": @"Nothing here deletes your worlds.", @"rows": shared}];

        unsigned long long total = 0;
        for (NSDictionary *section in sections) {
            for (NSMutableDictionary *row in section[@"rows"]) {
                unsigned long long size = 0;
                for (NSString *path in row[@"paths"]) size += sizeOfPath(path);
                row[@"size"] = @(size);
            }
            [section[@"rows"] sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [b[@"size"] compare:a[@"size"]]; }];
        }
        // Shared files are inside the default folder's totals only partly: sum distinct blocks once.
        for (NSDictionary *section in sections) for (NSDictionary *row in section[@"rows"]) total += [row[@"size"] unsignedLongLongValue];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.sections = sections;
            self.total = total;
            self.loading = NO;
            [self.tableView reloadData];
        });
    });
}

static NSString *bytes(unsigned long long n) {
    return [NSByteCountFormatter stringFromByteCount:(long long)n countStyle:NSByteCountFormatterCountStyleFile];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.sections.count;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return [self.sections[section][@"rows"] count];
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    NSString *title = self.sections[section][@"title"];
    return section == 0 ? [NSString stringWithFormat:@"%@ — total %@", title, bytes(self.total)] : title;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return self.sections[section][@"footer"];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"Row"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"Row"];
    NSDictionary *row = self.sections[indexPath.section][@"rows"][indexPath.row];
    cell.textLabel.text = row[@"name"];
    NSString *size = bytes([row[@"size"] unsignedLongLongValue]);
    cell.detailTextLabel.text = [row[@"note"] length] ? [NSString stringWithFormat:@"%@ • %@", size, row[@"note"]] : size;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    BOOL readOnly = [row[@"readOnly"] boolValue];
    cell.selectionStyle = readOnly ? UITableViewCellSelectionStyleNone : UITableViewCellSelectionStyleDefault;
    cell.accessoryType = readOnly ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDetailButton;
    cell.imageView.image = [UIImage systemImageNamed:readOnly ? @"folder" : @"trash"];
    cell.imageView.tintColor = readOnly ? UIColor.secondaryLabelColor : UIColor.systemRedColor;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *row = self.sections[indexPath.section][@"rows"][indexPath.row];
    if ([row[@"readOnly"] boolValue]) return;
    NSString *message = [row[@"warn"] length] ? row[@"warn"] : [NSString stringWithFormat:@"Free %@.", bytes([row[@"size"] unsignedLongLongValue])];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"Delete “%@”?", row[@"name"]]
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Delete" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        NSArray *paths = row[@"paths"];
        BOOL keep = [row[@"keepDir"] boolValue];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSFileManager *fm = NSFileManager.defaultManager;
            for (NSString *path in paths) {
                if (!path.length) continue;
                if (keep) {
                    for (NSString *item in [fm contentsOfDirectoryAtPath:path error:nil]) [fm removeItemAtPath:[path stringByAppendingPathComponent:item] error:nil];
                } else {
                    [fm removeItemAtPath:path error:nil];
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{ [self reload]; });
        });
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)tableView:(UITableView *)tableView accessoryButtonTappedForRowAtIndexPath:(NSIndexPath *)indexPath {
    [self tableView:tableView didSelectRowAtIndexPath:indexPath];
}

@end
