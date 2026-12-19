#import "ModrinthBrowserViewController.h"
#import "LauncherPreferences.h"
#import "PLProfiles.h"
#import "UIKit+hook.h"
#import "installer/modpack/ModrinthAPI.h"
#import "ios_uikit_bridge.h"
#import "utils.h"
#import <CommonCrypto/CommonDigest.h>

static NSString *const kAPI = @"https://api.modrinth.com/v2";
static NSString *const kUA = @"akuuvfx/Amethyst-iOS (fork of AngelAuraMC/Amethyst-iOS)";
static NSString *const kInstalledChanged = @"ModrinthInstalledChanged";

#pragma mark - Network helpers

static NSMutableURLRequest *mrRequest(NSURL *url) {
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    [req setValue:kUA forHTTPHeaderField:@"User-Agent"];
    req.timeoutInterval = 30;
    return req;
}

/// Runs a request and parses the JSON answer (blocking; call from a background queue).
static id mrSend(NSMutableURLRequest *req, NSError **error) {
    __block NSData *data; __block NSError *err;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        NSInteger code = [(NSHTTPURLResponse *)r statusCode];
        if (!e && code >= 400) e = [NSError errorWithDomain:@"Modrinth" code:code userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Modrinth returned HTTP %ld", (long)code]}];
        data = d; err = e;
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (err || !data) { if (error) *error = err; return nil; }
    return [NSJSONSerialization JSONObjectWithData:data options:0 error:error];
}

/// GET JSON from Modrinth (blocking; call from a background queue).
static id mrGET(NSString *path, NSDictionary<NSString *, NSString *> *query, NSError **error) {
    NSURLComponents *c = [NSURLComponents componentsWithString:[kAPI stringByAppendingString:path]];
    NSMutableArray *items = [NSMutableArray new];
    [query enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *stop) {
        [items addObject:[NSURLQueryItem queryItemWithName:k value:v]];
    }];
    if (items.count) c.queryItems = items;
    return mrSend(mrRequest(c.URL), error);
}

/// POST a JSON body to Modrinth (blocking; call from a background queue).
static id mrPOST(NSString *path, id body, NSError **error) {
    NSMutableURLRequest *req = mrRequest([NSURL URLWithString:[kAPI stringByAppendingString:path]]);
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    return mrSend(req, error);
}

static NSString *jsonArrayString(NSArray *a) {
    return [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:a options:0 error:nil] encoding:NSUTF8StringEncoding];
}

#pragma mark - Small helpers

static NSString *mrFolderForType(NSString *type) {
    if ([type isEqualToString:@"resourcepack"]) return @"resourcepacks";
    if ([type isEqualToString:@"shader"]) return @"shaderpacks";
    return @"mods";
}

static NSString *mrCompact(id number) {
    double v = [number respondsToSelector:@selector(doubleValue)] ? [number doubleValue] : 0;
    NSString *s;
    if (v >= 1e9) s = [NSString stringWithFormat:@"%.1fB", v / 1e9];
    else if (v >= 1e6) s = [NSString stringWithFormat:@"%.1fM", v / 1e6];
    else if (v >= 1e3) s = [NSString stringWithFormat:@"%.1fK", v / 1e3];
    else s = [NSString stringWithFormat:@"%.0f", v];
    return [s stringByReplacingOccurrencesOfString:@".0" withString:@""];
}

static NSString *mrPretty(NSString *s) {
    return [[s stringByReplacingOccurrencesOfString:@"-" withString:@" "] capitalizedString];
}

static UILabel *mrLabel(UIFont *font, UIColor *color, NSInteger lines) {
    UILabel *l = [UILabel new];
    l.font = font; l.textColor = color; l.numberOfLines = lines;
    l.translatesAutoresizingMaskIntoConstraints = NO;
    return l;
}

static NSString *mrRegex(NSString *s, NSString *pattern, NSString *tpl) {
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pattern options:NSRegularExpressionAnchorsMatchLines error:nil];
    return [re stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:tpl];
}

/// Modrinth project bodies are Markdown + HTML. A label can't render that, so flatten it to readable text.
static NSString *mrFlattenBody(NSString *md) {
    NSString *s = [md isKindOfClass:NSString.class] ? md : @"";
    s = mrRegex(s, @"<br\\s*/?>", @"\n");
    s = mrRegex(s, @"<[^>]+>", @"");
    s = mrRegex(s, @"!\\[[^\\]]*\\]\\([^)]*\\)", @"");
    s = mrRegex(s, @"\\[([^\\]]*)\\]\\([^)]*\\)", @"$1");
    s = mrRegex(s, @"^#{1,6}\\s*", @"");
    s = mrRegex(s, @"^\\s*[-*+]\\s+", @"• ");
    s = mrRegex(s, @"\\*\\*|__|`", @"");
    for (NSArray *pair in @[@[@"&amp;", @"&"], @[@"&lt;", @"<"], @[@"&gt;", @">"], @[@"&quot;", @"\""], @[@"&#39;", @"'"], @[@"&nbsp;", @" "]])
        s = [s stringByReplacingOccurrencesOfString:pair[0] withString:pair[1]];
    s = mrRegex(s, @"\\n{3,}", @"\n\n");
    s = [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (s.length > 2500) s = [[s substringToIndex:2500] stringByAppendingString:@"…"];
    return s;
}

#pragma mark - Images

static NSCache<NSString *, UIImage *> *mrImageCache(void) {
    static NSCache *cache; static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 300; });
    return cache;
}

static UIImage *mrDownscale(UIImage *img, CGFloat maxDim) {
    CGFloat longest = MAX(img.size.width, img.size.height);
    if (longest <= maxDim || longest <= 0) return img;
    CGFloat r = maxDim / longest;
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(img.size.width * r, img.size.height * r) format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [img drawInRect:CGRectMake(0, 0, img.size.width * r, img.size.height * r)];
    }];
}

/// Loads (and caches) an image, downscaled to maxDim. `done` is always called on the main queue, with nil on failure.
static void mrLoadImage(NSString *urlString, CGFloat maxDim, void (^done)(UIImage *img)) {
    NSURL *url = ([urlString isKindOfClass:NSString.class] && urlString.length) ? [NSURL URLWithString:urlString] : nil;
    if (!url) { done(nil); return; }
    NSString *key = [NSString stringWithFormat:@"%@|%d", urlString, (int)maxDim];
    UIImage *hit = [mrImageCache() objectForKey:key];
    if (hit) { done(hit); return; }
    [[NSURLSession.sharedSession dataTaskWithRequest:mrRequest(url) completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        UIImage *img = nil;
        if (d && !e && [(NSHTTPURLResponse *)r statusCode] < 400) {
            UIImage *raw = [UIImage imageWithData:d];
            if (raw) img = mrDownscale(raw, maxDim);
        }
        if (img) [mrImageCache() setObject:img forKey:key];
        dispatch_async(dispatch_get_main_queue(), ^{ done(img); });
    }] resume];
}

static UIImage *mrPlaceholderIcon(void) {
    return [UIImage systemImageNamed:@"puzzlepiece.extension"];
}

#pragma mark - Instances (= launcher profiles)

@interface MRInstance : NSObject
@property(nonatomic) NSString *name, *gameDir, *versionId, *mcVersion, *loader, *iconDataURL;
@property(nonatomic) BOOL isSelected;
@end
@implementation MRInstance
- (NSString *)summary {
    NSMutableArray *parts = [NSMutableArray new];
    if (self.loader.length) [parts addObject:self.loader.capitalizedString];
    if (self.mcVersion.length) [parts addObject:self.mcVersion];
    else if (self.versionId.length) [parts addObject:self.versionId];
    return [parts componentsJoinedByString:@" • "];
}
- (UIImage *)iconImage {
    NSRange comma = [self.iconDataURL rangeOfString:@"base64,"];
    if (comma.location != NSNotFound) {
        NSData *d = [[NSData alloc] initWithBase64EncodedString:[self.iconDataURL substringFromIndex:NSMaxRange(comma)] options:NSDataBase64DecodingIgnoreUnknownCharacters];
        UIImage *img = d ? [UIImage imageWithData:d] : nil;
        if (img) return img;
    }
    return [UIImage imageNamed:@"DefaultProfile"];
}
@end

/// Works out the Minecraft version and the loader behind a profile's "lastVersionId".
void ModrinthResolveVersion(NSString *vid, NSString **mc, NSString **loader) {
    *mc = nil; *loader = nil;
    if (![vid isKindOfClass:NSString.class] || !vid.length) return;
    NSString *low = vid.lowercaseString;
    *loader = [low containsString:@"neoforge"] ? @"neoforge" : [low containsString:@"fabric"] ? @"fabric" :
              [low containsString:@"quilt"] ? @"quilt" : [low containsString:@"forge"] ? @"forge" : nil;
    if ([low hasPrefix:@"latest"]) return;

    // Most reliable: the version json says which vanilla version it builds on.
    NSString *jsonPath = [NSString stringWithFormat:@"%s/versions/%@/%@.json", getenv("GAME_DIR"), vid, vid];
    NSDictionary *json = parseJSONFromFile(jsonPath);
    NSString *inherits = json[@"inheritsFrom"];
    if ([inherits isKindOfClass:NSString.class] && inherits.length) { *mc = inherits; return; }

    NSRegularExpression *plain = [NSRegularExpression regularExpressionWithPattern:@"^\\d+(\\.\\d+)+$" options:0 error:nil];
    if ([plain firstMatchInString:vid options:0 range:NSMakeRange(0, vid.length)]) { *mc = vid; return; }

    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"(\\d+\\.\\d+(\\.\\d+)?)" options:0 error:nil];
    NSArray *matches = [re matchesInString:vid options:0 range:NSMakeRange(0, vid.length)];
    if (!matches.count) return;
    // Forge ids start with the Minecraft version ("1.20.1-forge-47.2.0"); Fabric/Quilt ids end with it.
    NSTextCheckingResult *m = [*loader isEqualToString:@"forge"] ? matches.firstObject : matches.lastObject;
    *mc = [vid substringWithRange:m.range];
}

/// Instances = the profiles of the currently selected game directory. Call on the main queue.
static NSArray<MRInstance *> *mrInstances(void) {
    NSDictionary *profiles = PLProfiles.current.profiles;
    NSString *base = [NSString stringWithFormat:@"%s/instances/%@", getenv("AME_HOME"), getPrefObject(@"general.game_directory")];
    NSString *selected = PLProfiles.current.selectedProfileName;
    NSMutableArray *out = [NSMutableArray new];
    for (NSString *key in [profiles.allKeys sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)]) {
        NSDictionary *p = profiles[key];
        MRInstance *i = [MRInstance new];
        i.name = ([p[@"name"] isKindOfClass:NSString.class] && [p[@"name"] length]) ? p[@"name"] : key;
        NSString *gd = ([p[@"gameDir"] isKindOfClass:NSString.class] && [p[@"gameDir"] length]) ? p[@"gameDir"] : @".";
        i.gameDir = [base stringByAppendingPathComponent:gd].stringByStandardizingPath;
        i.versionId = p[@"lastVersionId"];
        NSString *mc, *loader;
        ModrinthResolveVersion(i.versionId, &mc, &loader);
        i.mcVersion = mc; i.loader = loader;
        i.iconDataURL = p[@"icon"];
        i.isSelected = [key isEqualToString:selected];
        [out addObject:i];
    }
    // Selected profile first
    [out sortUsingComparator:^NSComparisonResult(MRInstance *a, MRInstance *b) {
        if (a.isSelected != b.isSelected) return a.isSelected ? NSOrderedAscending : NSOrderedDescending;
        return [a.name localizedCaseInsensitiveCompare:b.name];
    }];
    return out;
}

#pragma mark - Installed content detection

static NSMutableDictionary<NSString *, NSString *> *gFileSHA;   // "path|size|mtime" -> sha1
static NSMutableDictionary<NSString *, id> *gHashInfo;          // sha1 -> {project_id, version_number} or NSNull

static NSString *mrSHA1(NSString *path) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary *attr = [fm attributesOfItemAtPath:path error:nil];
    NSString *key = [NSString stringWithFormat:@"%@|%llu|%.0f", path, attr.fileSize, attr.fileModificationDate.timeIntervalSince1970];
    NSString *cached = gFileSHA[key];
    if (cached) return cached;
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!fh) return nil;
    CC_SHA1_CTX ctx; CC_SHA1_Init(&ctx);
    BOOL more = YES;
    while (more) {
        @autoreleasepool {
            NSData *chunk = [fh readDataOfLength:1 << 20];
            if (chunk.length) CC_SHA1_Update(&ctx, chunk.bytes, (CC_LONG)chunk.length); else more = NO;
        }
    }
    [fh closeFile];
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1_Final(digest, &ctx);
    NSMutableString *hex = [NSMutableString stringWithCapacity:40];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    gFileSHA[key] = hex;
    return hex;
}

/// Regular files of one content folder of an instance, as {path, filename, sha1}.
static NSArray<NSDictionary *> *mrLocalFiles(NSString *gameDir, NSString *type) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = [gameDir stringByAppendingPathComponent:mrFolderForType(type)];
    NSMutableArray *out = [NSMutableArray new];
    for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil] ?: @[]) {
        if ([name hasPrefix:@"."]) continue;
        NSString *path = [dir stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:path isDirectory:&isDir] || isDir) continue;
        NSString *sha = mrSHA1(path);
        if (sha) [out addObject:@{@"path": path, @"filename": name, @"sha1": sha}];
    }
    return out;
}

static id mrScanLock(void) {
    static NSObject *lock; static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; gFileSHA = [NSMutableDictionary new]; gHashInfo = [NSMutableDictionary new]; });
    return lock;
}

/// Asks Modrinth which of these file hashes belong to which project (only the ones we don't know yet).
static void mrResolveHashes(NSArray<NSString *> *hashes) {
    NSMutableArray *unknown = [NSMutableArray new];
    for (NSString *h in hashes) if (!gHashInfo[h] && ![unknown containsObject:h]) [unknown addObject:h];
    for (NSUInteger i = 0; i < unknown.count; i += 200) {
        NSArray *chunk = [unknown subarrayWithRange:NSMakeRange(i, MIN(200, unknown.count - i))];
        NSDictionary *resp = mrPOST(@"/version_files", @{@"hashes": chunk, @"algorithm": @"sha1"}, nil);
        if (![resp isKindOfClass:NSDictionary.class]) continue; // network problem: don't remember "unknown"
        for (NSString *h in chunk) {
            NSDictionary *v = resp[h];
            gHashInfo[h] = [v isKindOfClass:NSDictionary.class]
                ? @{@"project_id": v[@"project_id"] ?: @"", @"version_number": v[@"version_number"] ?: @""}
                : (id)NSNull.null;
        }
    }
}

/// For every instance directory: the files of `type` that belong to this Modrinth project.
/// Result: gameDir -> [{filename, path, version_number}]. Blocking; call from a background queue.
static NSDictionary<NSString *, NSArray<NSDictionary *> *> *mrInstalledForProject(NSString *projectId, NSString *type, NSArray<NSString *> *gameDirs) {
    @synchronized (mrScanLock()) {
        NSMutableDictionary *filesByDir = [NSMutableDictionary new];
        NSMutableArray *allHashes = [NSMutableArray new];
        for (NSString *dir in gameDirs) {
            if (filesByDir[dir]) continue;
            NSArray *files = mrLocalFiles(dir, type);
            filesByDir[dir] = files;
            for (NSDictionary *f in files) [allHashes addObject:f[@"sha1"]];
        }
        mrResolveHashes(allHashes);
        NSMutableDictionary *result = [NSMutableDictionary new];
        for (NSString *dir in filesByDir) {
            NSMutableArray *mine = [NSMutableArray new];
            for (NSDictionary *f in filesByDir[dir]) {
                NSDictionary *info = gHashInfo[f[@"sha1"]];
                if (![info isKindOfClass:NSDictionary.class] || ![info[@"project_id"] isEqualToString:projectId]) continue;
                [mine addObject:@{@"filename": f[@"filename"], @"path": f[@"path"], @"version_number": info[@"version_number"] ?: @""}];
            }
            result[dir] = mine;
        }
        return result;
    }
}

/// SHA-1 of every file of `type` in an instance (no network). Blocking; call from a background queue.
static NSSet<NSString *> *mrInstalledHashes(NSString *gameDir, NSString *type) {
    @synchronized (mrScanLock()) {
        NSMutableSet *set = [NSMutableSet new];
        for (NSDictionary *f in mrLocalFiles(gameDir, type)) [set addObject:f[@"sha1"]];
        return set;
    }
}

#pragma mark - Installer

@interface ModrinthInstaller : NSObject
+ (void)installVersion:(NSDictionary *)version project:(NSDictionary *)project type:(NSString *)type
              instance:(MRInstance *)instance from:(UIViewController *)vc;
@end

@implementation ModrinthInstaller

+ (NSDictionary *)primaryFile:(NSDictionary *)version {
    for (NSDictionary *f in version[@"files"]) if ([f[@"primary"] boolValue]) return f;
    return [version[@"files"] firstObject];
}

+ (BOOL)download:(NSDictionary *)file to:(NSString *)dir error:(NSError **)error {
    NSURL *url = [NSURL URLWithString:file[@"url"]];
    __block NSURL *tmp; __block NSError *err;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[NSURLSession.sharedSession downloadTaskWithURL:url completionHandler:^(NSURL *loc, NSURLResponse *r, NSError *e) {
        NSInteger code = [(NSHTTPURLResponse *)r statusCode];
        if (!e && code >= 400) e = [NSError errorWithDomain:@"Modrinth" code:code userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Download failed (HTTP %ld)", (long)code]}];
        if (!e && loc) {
            // The temp file is deleted when this block returns: move it now.
            NSString *keep = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
            [NSFileManager.defaultManager moveItemAtPath:loc.path toPath:keep error:&e];
            tmp = [NSURL fileURLWithPath:keep];
        }
        err = e;
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (err || !tmp) { if (error) *error = err; return NO; }
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *dest = [dir stringByAppendingPathComponent:[file[@"filename"] lastPathComponent]];
    [fm removeItemAtPath:dest error:nil];
    return [fm moveItemAtPath:tmp.path toPath:dest error:error];
}

+ (void)installVersion:(NSDictionary *)version project:(NSDictionary *)project type:(NSString *)type
              instance:(MRInstance *)instance from:(UIViewController *)vc {
    if ([type isEqualToString:@"modpack"]) {
        [self installModpackVersion:version project:project from:vc];
        return;
    }
    if (!instance) { showDialog(localize(@"Error", nil), @"No instance selected."); return; }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:project[@"title"] message:@"…" preferredStyle:UIAlertControllerStyleAlert];
    [vc presentViewController:alert animated:YES completion:nil];

    NSString *folder = mrFolderForType(type);
    NSString *dir = [instance.gameDir stringByAppendingPathComponent:folder];
    NSString *projectId = project[@"id"] ?: project[@"project_id"] ?: @"";
    NSString *instanceName = instance.name, *gameDir = instance.gameDir;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        // Older copies of this same project in this instance get replaced (two versions of a mod would crash the game).
        NSArray *previous = projectId.length ? mrInstalledForProject(projectId, type, @[gameDir])[gameDir] : @[];

        NSMutableArray<NSString *> *installed = [NSMutableArray new];
        NSMutableSet<NSString *> *seenProjects = [NSMutableSet setWithObject:projectId];
        NSMutableArray<NSDictionary *> *queue = [NSMutableArray arrayWithObject:version];
        NSArray *gv = version[@"game_versions"], *loaders = version[@"loaders"];
        NSString *failure = nil;
        int guard = 0;
        while (queue.count && guard++ < 25 && !failure) {
            NSDictionary *v = queue.firstObject; [queue removeObjectAtIndex:0];
            NSDictionary *file = [self primaryFile:v];
            if (!file) continue;
            dispatch_async(dispatch_get_main_queue(), ^{ alert.message = file[@"filename"]; });
            NSError *err;
            if (![self download:file to:dir error:&err]) { failure = err.localizedDescription ?: @"Download failed"; break; }
            [installed addObject:file[@"filename"]];
            if (![type isEqualToString:@"mod"]) continue;
            // Required dependencies (e.g. Fabric API)
            for (NSDictionary *dep in v[@"dependencies"]) {
                if (![dep[@"dependency_type"] isEqualToString:@"required"]) continue;
                NSDictionary *depVersion = nil;
                if ([dep[@"version_id"] isKindOfClass:NSString.class]) {
                    depVersion = mrGET([@"/version/" stringByAppendingString:dep[@"version_id"]], nil, nil);
                } else if ([dep[@"project_id"] isKindOfClass:NSString.class] && ![seenProjects containsObject:dep[@"project_id"]]) {
                    NSDictionary *q = @{@"game_versions": jsonArrayString(gv ? @[gv.firstObject ?: @""] : @[]),
                                        @"loaders": jsonArrayString(loaders ?: @[])};
                    depVersion = [mrGET([NSString stringWithFormat:@"/project/%@/version", dep[@"project_id"]], q, nil) firstObject];
                }
                NSString *pid = depVersion[@"project_id"] ?: dep[@"project_id"];
                if (depVersion && pid && ![seenProjects containsObject:pid]) {
                    [seenProjects addObject:pid];
                    [queue addObject:depVersion];
                } else if (depVersion && !pid) {
                    [queue addObject:depVersion];
                }
            }
        }
        NSMutableArray<NSString *> *replaced = [NSMutableArray new];
        if (!failure && installed.firstObject) {
            for (NSDictionary *old in previous) {
                if ([old[@"filename"] isEqualToString:installed.firstObject]) continue;
                if ([NSFileManager.defaultManager removeItemAtPath:old[@"path"] error:nil]) [replaced addObject:old[@"filename"]];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [alert dismissViewControllerAnimated:YES completion:^{
                if (failure) {
                    showDialog(localize(@"Error", nil), failure);
                } else {
                    NSMutableString *msg = [NSMutableString stringWithFormat:@"Installed in “%@” (%@/):\n%@", instanceName, folder, [installed componentsJoinedByString:@"\n"]];
                    if (replaced.count) [msg appendFormat:@"\n\nReplaced:\n%@", [replaced componentsJoinedByString:@"\n"]];
                    showDialog(project[@"title"], msg);
                    [NSNotificationCenter.defaultCenter postNotificationName:kInstalledChanged object:nil];
                }
            }];
        });
    });
}

+ (void)installModpackVersion:(NSDictionary *)version project:(NSDictionary *)project from:(UIViewController *)vc {
    NSDictionary *file = [self primaryFile:version];
    if (!file) { showDialog(localize(@"Error", nil), @"This version has no file."); return; }
    // The existing modpack installer reads the icon from this path.
    NSString *icon = [project[@"icon_url"] isKindOfClass:NSString.class] ? project[@"icon_url"] : nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *tmpIconPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"icon.png"];
        NSData *img = icon ? [NSData dataWithContentsOfURL:[NSURL URLWithString:icon]] : nil;
        UIImage *ui = img ? [UIImage imageWithData:img] : nil;
        if (ui) {
            UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(40, 40)];
            UIImage *small = [r imageWithActions:^(UIGraphicsImageRendererContext *c) { [ui drawInRect:CGRectMake(0, 0, 40, 40)]; }];
            [UIImagePNGRepresentation(small) writeToFile:tmpIconPath atomically:YES];
        } else {
            [UIImagePNGRepresentation([UIImage imageNamed:@"DefaultProfile"] ?: [UIImage new]) writeToFile:tmpIconPath atomically:YES];
        }
        NSDictionary *detail = @{
            @"apiSource": @(1), @"isModpack": @(YES),
            @"id": project[@"id"] ?: project[@"project_id"] ?: @"",
            @"title": project[@"title"] ?: @"modpack",
            @"versionNames": @[version[@"name"] ?: @""],
            @"mcVersionNames": @[[version[@"game_versions"] firstObject] ?: @""],
            @"versionSizes": @[file[@"size"] ?: @0],
            @"versionUrls": @[file[@"url"]],
            @"versionHashes": @[file[@"hashes"][@"sha1"] ?: [NSNull null]],
            @"versionDetailsLoaded": @(YES)
        };
        dispatch_async(dispatch_get_main_queue(), ^{
            [[ModrinthAPI new] installModpackFromDetail:detail atIndex:0];
            showDialog(project[@"title"], @"Modpack download started. Progress is shown at the bottom of the launcher; a profile will be created when it finishes.");
        });
    });
}

@end

#pragma mark - Versions screen

@interface ModrinthVersionsViewController : UITableViewController
@property(nonatomic) NSDictionary *project;
@property(nonatomic) NSString *type, *mcVersion, *loader;
@property(nonatomic) MRInstance *instance; // nil for modpacks (they create their own instance)
@property(nonatomic) NSArray<NSDictionary *> *versions;
@property(nonatomic) NSSet<NSString *> *installedHashes;
@property(nonatomic) BOOL ignoreFilters;
@end

@implementation ModrinthVersionsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.project[@"title"];
    if (self.instance) self.navigationItem.prompt = [NSString stringWithFormat:@"Instance: %@", self.instance.name];
    self.installedHashes = [NSSet set];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(refreshInstalled) name:kInstalledChanged object:nil];
    [self refreshFilterButton];
    [self loadVersions];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)refreshInstalled {
    NSString *gameDir = self.instance.gameDir, *type = self.type;
    if (!gameDir) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSSet *hashes = mrInstalledHashes(gameDir, type);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.installedHashes = hashes;
            [self.tableView reloadData];
        });
    });
}

- (void)refreshFilterButton {
    BOOL hasFilter = self.mcVersion.length || self.loader.length;
    if (!hasFilter) { self.navigationItem.rightBarButtonItem = nil; return; }
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:self.ignoreFilters ? @"Filter on" : @"All versions"
                                                                             style:UIBarButtonItemStylePlain target:self action:@selector(toggleFilters)];
}

- (void)toggleFilters {
    self.ignoreFilters = !self.ignoreFilters;
    [self refreshFilterButton];
    [self loadVersions];
}

- (void)loadVersions {
    self.versions = nil;
    [self.tableView reloadData];
    UIActivityIndicatorView *spin = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.tableView.backgroundView = spin;
    [spin startAnimating];
    NSString *mc = self.ignoreFilters ? nil : self.mcVersion, *loader = self.ignoreFilters ? nil : self.loader;
    NSString *type = self.type, *gameDir = self.instance.gameDir;
    NSString *pid = self.project[@"project_id"] ?: self.project[@"id"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableDictionary *q = [NSMutableDictionary new];
        if (mc.length) q[@"game_versions"] = jsonArrayString(@[mc]);
        if (loader.length && ![type isEqualToString:@"resourcepack"] && ![type isEqualToString:@"shader"])
            q[@"loaders"] = jsonArrayString(@[loader]);
        NSError *err;
        NSArray *vs = mrGET([NSString stringWithFormat:@"/project/%@/version", pid], q, &err);
        NSSet *hashes = gameDir ? mrInstalledHashes(gameDir, type) : [NSSet set];
        dispatch_async(dispatch_get_main_queue(), ^{
            [spin stopAnimating];
            self.tableView.backgroundView = nil;
            if (![vs isKindOfClass:NSArray.class]) {
                showDialog(localize(@"Error", nil), err.localizedDescription ?: @"Could not load versions");
                return;
            }
            self.versions = vs;
            self.installedHashes = hashes;
            if (!vs.count) {
                UILabel *l = [UILabel new];
                l.text = @"No version matches this instance's Minecraft version / loader.\nTap “All versions” to see every version.";
                l.textAlignment = NSTextAlignmentCenter; l.numberOfLines = 0; l.textColor = UIColor.secondaryLabelColor;
                self.tableView.backgroundView = l;
            }
            [self.tableView reloadData];
        });
    });
}

- (BOOL)isInstalled:(NSDictionary *)v {
    for (NSDictionary *f in v[@"files"]) {
        NSString *sha = f[@"hashes"][@"sha1"];
        if (sha && [self.installedHashes containsObject:sha]) return YES;
    }
    return NO;
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return self.versions.count; }

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"v"] ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"v"];
    NSDictionary *v = self.versions[ip.row];
    BOOL installed = [self isInstalled:v];
    cell.textLabel.text = v[@"name"];
    NSArray *gvs = v[@"game_versions"];
    NSString *gv = [[gvs subarrayWithRange:NSMakeRange(0, MIN(3, gvs.count))] componentsJoinedByString:@", "];
    NSString *kind = [v[@"version_type"] isKindOfClass:NSString.class] ? [v[@"version_type"] uppercaseString] : @"";
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@%@ • %@ • %@%@", installed ? @"✓ Already downloaded • " : @"", v[@"version_number"],
                                 [v[@"loaders"] componentsJoinedByString:@"/"], gv, kind.length ? [@" • " stringByAppendingString:kind] : @""];
    cell.detailTextLabel.textColor = installed ? UIColor.systemGreenColor : UIColor.secondaryLabelColor;
    UIImageView *accessory = [UIImageView.alloc initWithImage:[UIImage systemImageNamed:installed ? @"checkmark.circle.fill" : @"arrow.down.circle"]];
    accessory.tintColor = installed ? UIColor.systemGreenColor : self.view.tintColor;
    cell.accessoryView = accessory;
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSDictionary *v = self.versions[ip.row];
    __weak typeof(self) weakSelf = self;
    void (^go)(void) = ^{
        [ModrinthInstaller installVersion:v project:weakSelf.project type:weakSelf.type instance:weakSelf.instance from:weakSelf];
    };
    if ([self isInstalled:v]) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Already downloaded"
            message:@"This exact version is already in the instance. Download it again?" preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        [a addAction:[UIAlertAction actionWithTitle:@"Download again" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { go(); }]];
        [self presentViewController:a animated:YES completion:nil];
    } else {
        go();
    }
}

@end

#pragma mark - Instance picker

@interface ModrinthInstancePickerViewController : UITableViewController
@property(nonatomic) NSDictionary *project;
@property(nonatomic) NSString *type, *fallbackMcVersion, *fallbackLoader;
@property(nonatomic) NSArray<MRInstance *> *instances;
@property(nonatomic) NSDictionary<NSString *, NSArray<NSDictionary *> *> *installed; // gameDir -> files
@end

@implementation ModrinthInstancePickerViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Choose an instance";
    self.navigationItem.prompt = self.project[@"title"];
    self.tableView.rowHeight = 64;
    self.instances = mrInstances();
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(scanInstalled) name:kInstalledChanged object:nil];
    [self scanInstalled];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)scanInstalled {
    NSString *pid = self.project[@"project_id"] ?: self.project[@"id"] ?: @"";
    NSString *type = self.type;
    NSMutableArray *dirs = [NSMutableArray new];
    for (MRInstance *i in self.instances) if (i.gameDir.length) [dirs addObject:i.gameDir];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *found = pid.length ? mrInstalledForProject(pid, type, dirs) : @{};
        dispatch_async(dispatch_get_main_queue(), ^{
            self.installed = found;
            [self.tableView reloadData];
        });
    });
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return self.instances.count; }

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"inst"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"inst"];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.imageView.clipsToBounds = YES;
        cell.imageView.layer.cornerRadius = 8;
        cell.imageView.contentMode = UIViewContentModeScaleAspectFill;
    }
    MRInstance *inst = self.instances[ip.row];
    cell.textLabel.text = inst.isSelected ? [NSString stringWithFormat:@"%@ (Active)", inst.name] : inst.name;
    cell.imageView.image = [inst.iconImage _imageWithSize:CGSizeMake(40, 40)];

    NSArray *files = self.installed[inst.gameDir];
    NSString *summary = inst.summary.length ? inst.summary : @"Default";
    if (files.count) {
        NSMutableArray *vers = [NSMutableArray new];
        for (NSDictionary *f in files) {
            NSString *vn = [f[@"version_number"] length] ? f[@"version_number"] : f[@"filename"];
            [vers addObject:vn];
        }
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ • ✓ Installed (%@)", summary, [vers componentsJoinedByString:@", "]];
        cell.detailTextLabel.textColor = UIColor.systemGreenColor;
    } else {
        cell.detailTextLabel.text = summary;
        cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    }
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    MRInstance *inst = self.instances[ip.row];
    ModrinthVersionsViewController *vc = [ModrinthVersionsViewController new];
    vc.project = self.project;
    vc.type = self.type;
    vc.instance = inst;
    vc.mcVersion = inst.mcVersion.length ? inst.mcVersion : self.fallbackMcVersion;
    vc.loader = inst.loader.length ? inst.loader : self.fallbackLoader;
    [self.navigationController pushViewController:vc animated:YES];
}

@end

#pragma mark - Image viewer

@interface ModrinthImageViewerViewController : UIViewController <UIScrollViewDelegate>
@property(nonatomic) NSString *imageURL, *caption;
@property(nonatomic) UIImageView *imageView;
@property(nonatomic) UIScrollView *scrollView;
@end

@implementation ModrinthImageViewerViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.title = self.caption.length ? self.caption : @"Image";

    self.scrollView = [UIScrollView new];
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    self.scrollView.minimumZoomScale = 1.0;
    self.scrollView.maximumZoomScale = 4.0;
    self.scrollView.delegate = self;
    [self.view addSubview:self.scrollView];

    self.imageView = [UIImageView new];
    self.imageView.translatesAutoresizingMaskIntoConstraints = NO;
    self.imageView.contentMode = UIViewContentModeScaleAspectFit;
    [self.scrollView addSubview:self.imageView];

    [NSLayoutConstraint activateConstraints:@[
        [self.scrollView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.imageView.widthAnchor constraintEqualToAnchor:self.scrollView.widthAnchor],
        [self.imageView.heightAnchor constraintEqualToAnchor:self.scrollView.heightAnchor],
        [self.imageView.topAnchor constraintEqualToAnchor:self.scrollView.topAnchor],
        [self.imageView.bottomAnchor constraintEqualToAnchor:self.scrollView.bottomAnchor],
        [self.imageView.leadingAnchor constraintEqualToAnchor:self.scrollView.leadingAnchor],
        [self.imageView.trailingAnchor constraintEqualToAnchor:self.scrollView.trailingAnchor],
    ]];

    UIActivityIndicatorView *spin = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    spin.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:spin];
    [NSLayoutConstraint activateConstraints:@[
        [spin.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [spin.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
    ]];
    [spin startAnimating];

    mrLoadImage(self.imageURL, 2048, ^(UIImage *img) {
        [spin stopAnimating];
        self.imageView.image = img ?: [UIImage systemImageNamed:@"photo"];
    });
}

- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView {
    return self.imageView;
}

@end

#pragma mark - Project detail screen

@interface ModrinthProjectViewController : UIViewController
@property(nonatomic) NSDictionary *project, *fullProject;
@property(nonatomic) NSString *type, *mcVersion, *loader;
@property(nonatomic) UIImageView *iconView;
@property(nonatomic) UILabel *titleLabel, *subtitleLabel, *statsLabel, *installedLabel, *bodyLabel, *metaLabel;
@property(nonatomic) UIView *installedBanner;
@property(nonatomic) UIButton *downloadButton;
@property(nonatomic) UIScrollView *galleryScroll;
@property(nonatomic) UIStackView *galleryStack, *linksStack;
@property(nonatomic) NSArray<NSDictionary *> *galleryItems;
@end

@implementation ModrinthProjectViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.title = self.project[@"title"];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(refreshInstalled) name:kInstalledChanged object:nil];

    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];

    UIStackView *root = [UIStackView new];
    root.axis = UILayoutConstraintAxisVertical;
    root.spacing = 16;
    root.translatesAutoresizingMaskIntoConstraints = NO;
    root.layoutMargins = UIEdgeInsetsMake(16, 16, 24, 16);
    root.layoutMarginsRelativeArrangement = YES;
    [scroll addSubview:root];

    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [root.topAnchor constraintEqualToAnchor:scroll.topAnchor],
        [root.bottomAnchor constraintEqualToAnchor:scroll.bottomAnchor],
        [root.leadingAnchor constraintEqualToAnchor:scroll.leadingAnchor],
        [root.trailingAnchor constraintEqualToAnchor:scroll.trailingAnchor],
        [root.widthAnchor constraintEqualToAnchor:scroll.widthAnchor],
    ]];

    // Header: fixed 72x72 icon + title/author/stats
    self.iconView = [UIImageView new];
    self.iconView.translatesAutoresizingMaskIntoConstraints = NO;
    self.iconView.clipsToBounds = YES;
    self.iconView.layer.cornerRadius = 14;
    self.iconView.backgroundColor = UIColor.secondarySystemFillColor;
    self.iconView.tintColor = UIColor.tertiaryLabelColor;
    [NSLayoutConstraint activateConstraints:@[
        [self.iconView.widthAnchor constraintEqualToConstant:72],
        [self.iconView.heightAnchor constraintEqualToConstant:72],
    ]];

    self.titleLabel = mrLabel([UIFont systemFontOfSize:20 weight:UIFontWeightBold], UIColor.labelColor, 2);
    self.subtitleLabel = mrLabel([UIFont systemFontOfSize:14], UIColor.secondaryLabelColor, 2);
    self.statsLabel = mrLabel([UIFont systemFontOfSize:13 weight:UIFontWeightMedium], UIColor.tertiaryLabelColor, 2);

    UIStackView *headTexts = [[UIStackView alloc] initWithArrangedSubviews:@[self.titleLabel, self.subtitleLabel, self.statsLabel]];
    headTexts.axis = UILayoutConstraintAxisVertical;
    headTexts.spacing = 4;

    UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:@[self.iconView, headTexts]];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.spacing = 14;
    header.alignment = UIStackViewAlignmentTop;
    [root addArrangedSubview:header];

    // Installed banner (hidden unless found in at least one instance)
    self.installedBanner = [UIView new];
    self.installedBanner.backgroundColor = [UIColor.systemGreenColor colorWithAlphaComponent:0.12];
    self.installedBanner.layer.cornerRadius = 10;
    self.installedBanner.hidden = YES;
    self.installedLabel = mrLabel([UIFont systemFontOfSize:13 weight:UIFontWeightMedium], UIColor.systemGreenColor, 0);
    [self.installedBanner addSubview:self.installedLabel];
    [NSLayoutConstraint activateConstraints:@[
        [self.installedLabel.topAnchor constraintEqualToAnchor:self.installedBanner.topAnchor constant:10],
        [self.installedLabel.bottomAnchor constraintEqualToAnchor:self.installedBanner.bottomAnchor constant:-10],
        [self.installedLabel.leadingAnchor constraintEqualToAnchor:self.installedBanner.leadingAnchor constant:12],
        [self.installedLabel.trailingAnchor constraintEqualToAnchor:self.installedBanner.trailingAnchor constant:-12],
    ]];
    [root addArrangedSubview:self.installedBanner];

    // Primary download button
    self.downloadButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.downloadButton.backgroundColor = self.view.tintColor;
    [self.downloadButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    self.downloadButton.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    self.downloadButton.layer.cornerRadius = 10;
    NSString *btnTitle = [self.type isEqualToString:@"modpack"] ? @"Download Modpack" : @"Download / Choose Instance";
    [self.downloadButton setTitle:btnTitle forState:UIControlStateNormal];
    [self.downloadButton addTarget:self action:@selector(downloadTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.downloadButton.heightAnchor constraintEqualToConstant:46].active = YES;
    [root addArrangedSubview:self.downloadButton];

    // Gallery (hidden if no images)
    self.galleryScroll = [UIScrollView new];
    self.galleryScroll.showsHorizontalScrollIndicator = NO;
    self.galleryScroll.hidden = YES;
    self.galleryScroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.galleryScroll.heightAnchor constraintEqualToConstant:140].active = YES;
    self.galleryStack = [UIStackView new];
    self.galleryStack.axis = UILayoutConstraintAxisHorizontal;
    self.galleryStack.spacing = 10;
    self.galleryStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.galleryScroll addSubview:self.galleryStack];
    [NSLayoutConstraint activateConstraints:@[
        [self.galleryStack.topAnchor constraintEqualToAnchor:self.galleryScroll.topAnchor],
        [self.galleryStack.bottomAnchor constraintEqualToAnchor:self.galleryScroll.bottomAnchor],
        [self.galleryStack.leadingAnchor constraintEqualToAnchor:self.galleryScroll.leadingAnchor],
        [self.galleryStack.trailingAnchor constraintEqualToAnchor:self.galleryScroll.trailingAnchor],
        [self.galleryStack.heightAnchor constraintEqualToAnchor:self.galleryScroll.heightAnchor],
    ]];
    [root addArrangedSubview:self.galleryScroll];

    // Metadata & description
    self.metaLabel = mrLabel([UIFont systemFontOfSize:13], UIColor.secondaryLabelColor, 0);
    [root addArrangedSubview:self.metaLabel];

    self.bodyLabel = mrLabel([UIFont systemFontOfSize:15], UIColor.labelColor, 0);
    [root addArrangedSubview:self.bodyLabel];

    self.linksStack = [UIStackView new];
    self.linksStack.axis = UILayoutConstraintAxisHorizontal;
    self.linksStack.spacing = 10;
    self.linksStack.distribution = UIStackViewDistributionFillEqually;
    self.linksStack.hidden = YES;
    [root addArrangedSubview:self.linksStack];

    [self applyProject:self.project isFull:NO];
    [self loadFullProject];
    [self refreshInstalled];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)applyProject:(NSDictionary *)p isFull:(BOOL)isFull {
    self.titleLabel.text = p[@"title"] ?: @"";
    NSString *author = [p[@"author"] isKindOfClass:NSString.class] ? p[@"author"] : nil;
    NSString *desc = [p[@"description"] isKindOfClass:NSString.class] ? p[@"description"] : @"";
    self.subtitleLabel.text = author.length ? [NSString stringWithFormat:@"by %@ — %@", author, desc] : desc;

    NSMutableArray *stats = [NSMutableArray new];
    if (p[@"downloads"]) [stats addObject:[NSString stringWithFormat:@"%@ downloads", mrCompact(p[@"downloads"])]];
    id followers = p[@"followers"] ?: p[@"follows"];
    if (followers) [stats addObject:[NSString stringWithFormat:@"%@ followers", mrCompact(followers)]];
    NSArray *cats = [p[@"categories"] isKindOfClass:NSArray.class] ? p[@"categories"] : @[];
    if (cats.count) {
        NSMutableArray *pretty = [NSMutableArray new];
        for (NSInteger i = 0; i < MIN(3, (NSInteger)cats.count); i++) [pretty addObject:mrPretty(cats[i])];
        [stats addObject:[pretty componentsJoinedByString:@", "]];
    }
    self.statsLabel.text = [stats componentsJoinedByString:@" • "];

    NSString *iconURL = [p[@"icon_url"] isKindOfClass:NSString.class] ? p[@"icon_url"] : nil;
    self.iconView.contentMode = UIViewContentModeCenter;
    self.iconView.image = mrPlaceholderIcon();
    if (iconURL.length) {
        __weak typeof(self) weakSelf = self;
        mrLoadImage(iconURL, 144, ^(UIImage *img) {
            if (!img) return;
            weakSelf.iconView.contentMode = UIViewContentModeScaleAspectFill;
            weakSelf.iconView.image = img;
        });
    }

    if (!isFull) {
        self.bodyLabel.text = desc;
        return;
    }

    self.fullProject = p;
    NSMutableArray *meta = [NSMutableArray new];
    NSArray *loaders = [p[@"loaders"] isKindOfClass:NSArray.class] ? p[@"loaders"] : @[];
    if (loaders.count) [meta addObject:[NSString stringWithFormat:@"Loaders: %@", [loaders componentsJoinedByString:@", "]]];
    NSArray *gvs = [p[@"game_versions"] isKindOfClass:NSArray.class] ? p[@"game_versions"] : @[];
    if (gvs.count) {
        NSString *range = gvs.count > 1 ? [NSString stringWithFormat:@"%@ … %@", gvs.firstObject, gvs.lastObject] : gvs.firstObject;
        [meta addObject:[NSString stringWithFormat:@"Minecraft: %@", range]];
    }
    NSString *cs = [p[@"client_side"] isKindOfClass:NSString.class] ? p[@"client_side"] : nil;
    NSString *ss = [p[@"server_side"] isKindOfClass:NSString.class] ? p[@"server_side"] : nil;
    if (cs && ss) [meta addObject:[NSString stringWithFormat:@"Client: %@ • Server: %@", cs, ss]];
    self.metaLabel.text = [meta componentsJoinedByString:@"\n"];

    NSString *body = mrFlattenBody(p[@"body"]);
    self.bodyLabel.text = body.length ? body : desc;

    // Gallery
    NSArray *gallery = [p[@"gallery"] isKindOfClass:NSArray.class] ? p[@"gallery"] : @[];
    self.galleryItems = gallery;
    for (UIView *v in self.galleryStack.arrangedSubviews) [v removeFromSuperview];
    self.galleryScroll.hidden = (gallery.count == 0);
    for (NSUInteger i = 0; i < gallery.count; i++) {
        NSDictionary *g = gallery[i];
        NSString *u = [g[@"url"] isKindOfClass:NSString.class] ? g[@"url"] : nil;
        if (!u.length) continue;
        UIImageView *iv = [UIImageView new];
        iv.translatesAutoresizingMaskIntoConstraints = NO;
        iv.clipsToBounds = YES;
        iv.layer.cornerRadius = 10;
        iv.backgroundColor = UIColor.secondarySystemFillColor;
        iv.contentMode = UIViewContentModeScaleAspectFill;
        iv.userInteractionEnabled = YES;
        iv.tag = (NSInteger)i;
        [NSLayoutConstraint activateConstraints:@[
            [iv.widthAnchor constraintEqualToConstant:230],
            [iv.heightAnchor constraintEqualToConstant:140],
        ]];
        [iv addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(galleryTapped:)]];
        [self.galleryStack addArrangedSubview:iv];
        mrLoadImage(u, 600, ^(UIImage *img) { if (img) iv.image = img; });
    }

    // Links
    for (UIView *v in self.linksStack.arrangedSubviews) [v removeFromSuperview];
    NSArray *linkDefs = @[
        @[@"Modrinth", [NSString stringWithFormat:@"https://modrinth.com/%@/%@", self.type, p[@"slug"] ?: p[@"id"] ?: @""]],
        @[@"Source", [p[@"source_url"] isKindOfClass:NSString.class] ? p[@"source_url"] : @""],
        @[@"Wiki", [p[@"wiki_url"] isKindOfClass:NSString.class] ? p[@"wiki_url"] : @""],
        @[@"Discord", [p[@"discord_url"] isKindOfClass:NSString.class] ? p[@"discord_url"] : @""],
    ];
    for (NSArray *ld in linkDefs) {
        NSString *u = ld[1];
        if (!u.length) continue;
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:ld[0] forState:UIControlStateNormal];
        b.backgroundColor = UIColor.secondarySystemFillColor;
        b.layer.cornerRadius = 8;
        [b.heightAnchor constraintEqualToConstant:36].active = YES;
        b.accessibilityValue = u;
        [b addTarget:self action:@selector(linkTapped:) forControlEvents:UIControlEventTouchUpInside];
        [self.linksStack addArrangedSubview:b];
    }
    self.linksStack.hidden = (self.linksStack.arrangedSubviews.count == 0);
}

- (void)loadFullProject {
    NSString *pid = self.project[@"project_id"] ?: self.project[@"id"];
    if (!pid.length) return;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *full = mrGET([@"/project/" stringByAppendingString:pid], nil, nil);
        if (![full isKindOfClass:NSDictionary.class]) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf applyProject:full isFull:YES];
        });
    });
}

- (void)refreshInstalled {
    if ([self.type isEqualToString:@"modpack"]) {
        self.installedBanner.hidden = YES;
        return;
    }
    NSString *pid = self.project[@"project_id"] ?: self.project[@"id"];
    if (!pid.length) return;
    NSArray<MRInstance *> *instances = mrInstances();
    NSMutableArray *dirs = [NSMutableArray new];
    for (MRInstance *i in instances) if (i.gameDir.length) [dirs addObject:i.gameDir];
    NSString *type = self.type;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *found = mrInstalledForProject(pid, type, dirs);
        NSMutableArray *lines = [NSMutableArray new];
        for (MRInstance *i in instances) {
            NSArray *files = found[i.gameDir];
            if (!files.count) continue;
            NSMutableArray *vers = [NSMutableArray new];
            for (NSDictionary *f in files) {
                NSString *vn = [f[@"version_number"] length] ? f[@"version_number"] : f[@"filename"];
                [vers addObject:vn];
            }
            [lines addObject:[NSString stringWithFormat:@"• %@ (%@)", i.name, [vers componentsJoinedByString:@", "]]];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (lines.count) {
                weakSelf.installedLabel.text = [@"✓ Already downloaded in:\n" stringByAppendingString:[lines componentsJoinedByString:@"\n"]];
                weakSelf.installedBanner.hidden = NO;
            } else {
                weakSelf.installedBanner.hidden = YES;
            }
        });
    });
}

- (void)downloadTapped {
    if ([self.type isEqualToString:@"modpack"]) {
        ModrinthVersionsViewController *vc = [ModrinthVersionsViewController new];
        vc.project = self.fullProject ?: self.project;
        vc.type = self.type;
        vc.mcVersion = self.mcVersion;
        vc.loader = self.loader;
        [self.navigationController pushViewController:vc animated:YES];
        return;
    }
    ModrinthInstancePickerViewController *picker = [ModrinthInstancePickerViewController new];
    picker.project = self.fullProject ?: self.project;
    picker.type = self.type;
    picker.fallbackMcVersion = self.mcVersion;
    picker.fallbackLoader = self.loader;
    [self.navigationController pushViewController:picker animated:YES];
}

- (void)galleryTapped:(UITapGestureRecognizer *)gr {
    NSInteger idx = gr.view.tag;
    if (idx < 0 || idx >= (NSInteger)self.galleryItems.count) return;
    NSDictionary *g = self.galleryItems[idx];
    ModrinthImageViewerViewController *vc = [ModrinthImageViewerViewController new];
    vc.imageURL = g[@"url"];
    vc.caption = [g[@"title"] isKindOfClass:NSString.class] ? g[@"title"] : nil;
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)linkTapped:(UIButton *)sender {
    NSURL *url = sender.accessibilityValue.length ? [NSURL URLWithString:sender.accessibilityValue] : nil;
    if (url) openLink(self, url);
}

@end

#pragma mark - List cell

/// Every row has the same fixed icon box, whatever the size or ratio of the project's image.
@interface ModrinthProjectCell : UITableViewCell
@property(nonatomic) UIImageView *iconView;
@property(nonatomic) UILabel *titleLabel, *descLabel, *statsLabel;
@property(nonatomic) NSString *iconURL;
- (void)showProject:(NSDictionary *)project;
@end

@implementation ModrinthProjectCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    self.accessoryType = UITableViewCellAccessoryDisclosureIndicator;

    self.iconView = [UIImageView new];
    self.iconView.translatesAutoresizingMaskIntoConstraints = NO;
    self.iconView.clipsToBounds = YES;
    self.iconView.layer.cornerRadius = 10;
    self.iconView.backgroundColor = UIColor.secondarySystemFillColor;
    self.iconView.tintColor = UIColor.tertiaryLabelColor;
    [self.contentView addSubview:self.iconView];

    self.titleLabel = mrLabel([UIFont systemFontOfSize:16 weight:UIFontWeightSemibold], UIColor.labelColor, 1);
    self.descLabel = mrLabel([UIFont systemFontOfSize:13], UIColor.secondaryLabelColor, 2);
    self.statsLabel = mrLabel([UIFont systemFontOfSize:12], UIColor.tertiaryLabelColor, 1);
    UIStackView *texts = [[UIStackView alloc] initWithArrangedSubviews:@[self.titleLabel, self.descLabel, self.statsLabel]];
    texts.axis = UILayoutConstraintAxisVertical;
    texts.spacing = 2;
    texts.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:texts];

    [NSLayoutConstraint activateConstraints:@[
        [self.iconView.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16],
        [self.iconView.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
        [self.iconView.widthAnchor constraintEqualToConstant:48],
        [self.iconView.heightAnchor constraintEqualToConstant:48],
        [texts.leadingAnchor constraintEqualToAnchor:self.iconView.trailingAnchor constant:12],
        [texts.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-8],
        [texts.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:10],
        [texts.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-10],
        [self.contentView.heightAnchor constraintGreaterThanOrEqualToConstant:68],
    ]];
    return self;
}

- (void)showProject:(NSDictionary *)p {
    self.titleLabel.text = p[@"title"];
    self.descLabel.text = [p[@"description"] isKindOfClass:NSString.class] ? p[@"description"] : @"";
    NSString *author = [p[@"author"] isKindOfClass:NSString.class] ? p[@"author"] : nil;
    NSString *dl = [NSString stringWithFormat:@"%@ downloads", mrCompact(p[@"downloads"])];
    self.statsLabel.text = author.length ? [NSString stringWithFormat:@"%@ • by %@", dl, author] : dl;

    NSString *url = [p[@"icon_url"] isKindOfClass:NSString.class] ? p[@"icon_url"] : nil;
    self.iconURL = url;
    self.iconView.contentMode = UIViewContentModeCenter;
    self.iconView.image = mrPlaceholderIcon();
    if (!url.length) return;
    __weak typeof(self) weakSelf = self;
    mrLoadImage(url, 96, ^(UIImage *img) {
        if (!img || ![weakSelf.iconURL isEqualToString:url]) return;
        weakSelf.iconView.contentMode = UIViewContentModeScaleAspectFill;
        weakSelf.iconView.image = img;
    });
}

@end

#pragma mark - Browser

@interface ModrinthBrowserViewController ()
@property(nonatomic) UISearchController *searchController;
@property(nonatomic) UISegmentedControl *typeControl;
@property(nonatomic) UIButton *versionButton, *loaderButton;
@property(nonatomic) NSMutableArray<NSDictionary *> *results;
@property(nonatomic) NSArray<NSString *> *gameVersions;
@property(nonatomic) NSString *mcVersion, *loader, *query;
@property(nonatomic) NSInteger total, requestID;
@property(nonatomic) BOOL loading;
@end

@implementation ModrinthBrowserViewController

- (instancetype)init {
    return [super initWithStyle:UITableViewStylePlain];
}

- (NSString *)title { return @"Mods"; }
- (NSString *)imageName { return @"puzzlepiece.extension"; }

- (NSString *)currentType {
    return @[@"mod", @"modpack", @"resourcepack", @"shader"][self.typeControl.selectedSegmentIndex];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.results = [NSMutableArray new];
    self.query = @"";

    // Defaults from the selected profile (e.g. "fabric-loader-0.17.2-26.1" / "1.21.4")
    NSString *mc, *loader;
    ModrinthResolveVersion([PLProfiles resolveKeyForCurrentProfile:@"lastVersionId"], &mc, &loader);
    self.mcVersion = mc;
    self.loader = loader ?: @"fabric";

    self.searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.searchController.searchResultsUpdater = self;
    self.searchController.obscuresBackgroundDuringPresentation = NO;
    self.searchController.searchBar.placeholder = @"Modrinth";
    self.navigationItem.searchController = self.searchController;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;

    self.typeControl = [[UISegmentedControl alloc] initWithItems:@[@"Mods", @"Modpacks", @"Resource packs", @"Shaders"]];
    self.typeControl.selectedSegmentIndex = 0;
    [self.typeControl addTarget:self action:@selector(filtersChanged) forControlEvents:UIControlEventValueChanged];
    self.versionButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.loaderButton = [UIButton buttonWithType:UIButtonTypeSystem];
    for (UIButton *b in @[self.versionButton, self.loaderButton]) {
        b.showsMenuAsPrimaryAction = YES;
        b.titleLabel.adjustsFontSizeToFitWidth = YES;
        [b setImage:[UIImage systemImageNamed:@"chevron.up.chevron.down"] forState:UIControlStateNormal];
        b.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;
    }
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[self.versionButton, self.loaderButton]];
    row.distribution = UIStackViewDistributionFillEqually;
    UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:@[self.typeControl, row]];
    header.axis = UILayoutConstraintAxisVertical;
    header.spacing = 8;
    header.layoutMargins = UIEdgeInsetsMake(8, 16, 8, 16);
    header.layoutMarginsRelativeArrangement = YES;
    header.frame = CGRectMake(0, 0, self.view.bounds.size.width, 92);
    header.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    self.tableView.tableHeaderView = header;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    self.tableView.estimatedRowHeight = 76;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    [self.tableView registerClass:ModrinthProjectCell.class forCellReuseIdentifier:@"p"];
    [self refreshFilterButtons];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray *tags = mrGET(@"/tag/game_version", nil, nil);
        NSMutableArray *rel = [NSMutableArray new];
        if ([tags isKindOfClass:NSArray.class]) {
            for (NSDictionary *t in tags) if ([t[@"version_type"] isEqualToString:@"release"]) [rel addObject:t[@"version"]];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.gameVersions = rel;
            [self refreshFilterButtons];
        });
    });
    [self reload];
}

- (void)refreshFilterButtons {
    BOOL loaderApplies = [self.currentType isEqualToString:@"mod"] || [self.currentType isEqualToString:@"modpack"];
    [self.versionButton setTitle:[NSString stringWithFormat:@"Minecraft: %@", self.mcVersion.length ? self.mcVersion : @"Any"] forState:UIControlStateNormal];
    [self.loaderButton setTitle:[NSString stringWithFormat:@"Loader: %@", self.loader.length ? self.loader.capitalizedString : @"Any"] forState:UIControlStateNormal];
    self.loaderButton.enabled = loaderApplies;

    NSMutableArray *vActions = [NSMutableArray new];
    [vActions addObject:[UIAction actionWithTitle:@"Any" image:nil identifier:nil handler:^(UIAction *a) { self.mcVersion = nil; [self filtersChanged]; }]];
    NSMutableArray *list = self.gameVersions.count ? self.gameVersions.mutableCopy : [NSMutableArray new];
    if (self.mcVersion.length && ![list containsObject:self.mcVersion]) [list insertObject:self.mcVersion atIndex:0];
    for (NSString *v in list) {
        UIAction *act = [UIAction actionWithTitle:v image:nil identifier:nil handler:^(UIAction *a) { self.mcVersion = v; [self filtersChanged]; }];
        act.state = [v isEqualToString:self.mcVersion] ? UIMenuElementStateOn : UIMenuElementStateOff;
        [vActions addObject:act];
    }
    self.versionButton.menu = [UIMenu menuWithChildren:vActions];

    NSMutableArray *lActions = [NSMutableArray new];
    for (NSString *l in @[@"", @"fabric", @"forge", @"neoforge", @"quilt"]) {
        UIAction *act = [UIAction actionWithTitle:l.length ? l.capitalizedString : @"Any" image:nil identifier:nil handler:^(UIAction *a) { self.loader = l; [self filtersChanged]; }];
        act.state = [l isEqualToString:self.loader ?: @""] ? UIMenuElementStateOn : UIMenuElementStateOff;
        [lActions addObject:act];
    }
    self.loaderButton.menu = [UIMenu menuWithChildren:lActions];
}

- (void)filtersChanged {
    [self refreshFilterButtons];
    [self reload];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)sc {
    NSString *text = sc.searchBar.text ?: @"";
    if ([text isEqualToString:self.query]) return;
    self.query = text;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(reload) object:nil];
    [self performSelector:@selector(reload) withObject:nil afterDelay:0.4];
}

- (void)reload {
    [self.results removeAllObjects];
    self.total = 0;
    self.requestID++;
    self.loading = NO;
    [self.tableView reloadData];
    [self loadMore];
}

- (void)loadMore {
    if (self.loading) return;
    self.loading = YES;
    NSInteger rid = self.requestID;
    NSString *type = self.currentType;
    NSMutableArray *facets = [NSMutableArray arrayWithObject:@[[@"project_type:" stringByAppendingString:type]]];
    if (self.mcVersion.length) [facets addObject:@[[@"versions:" stringByAppendingString:self.mcVersion]]];
    if (self.loader.length && ([type isEqualToString:@"mod"] || [type isEqualToString:@"modpack"]))
        [facets addObject:@[[@"categories:" stringByAppendingString:self.loader]]];
    NSDictionary *q = @{@"query": self.query ?: @"", @"facets": jsonArrayString(facets), @"limit": @"30",
                        @"offset": @(self.results.count).stringValue, @"index": self.query.length ? @"relevance" : @"downloads"};
    UIActivityIndicatorView *spin = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    if (!self.results.count) { self.tableView.backgroundView = spin; [spin startAnimating]; }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *err;
        NSDictionary *resp = mrGET(@"/search", q, &err);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (rid != self.requestID) return;
            self.loading = NO;
            [spin stopAnimating];
            self.tableView.backgroundView = nil;
            if (![resp isKindOfClass:NSDictionary.class]) {
                showDialog(localize(@"Error", nil), err.localizedDescription ?: @"Could not reach Modrinth");
                return;
            }
            [self.results addObjectsFromArray:resp[@"hits"]];
            self.total = [resp[@"total_hits"] integerValue];
            if (!self.results.count) {
                UILabel *l = [UILabel new];
                l.text = @"No results."; l.textAlignment = NSTextAlignmentCenter; l.textColor = UIColor.secondaryLabelColor;
                self.tableView.backgroundView = l;
            }
            [self.tableView reloadData];
        });
    });
}

#pragma mark Table

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return self.results.count; }

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    ModrinthProjectCell *cell = [tv dequeueReusableCellWithIdentifier:@"p" forIndexPath:ip];
    [cell showProject:self.results[ip.row]];
    if (ip.row >= (NSInteger)self.results.count - 5 && (NSInteger)self.results.count < self.total) [self loadMore];
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    ModrinthProjectViewController *vc = [ModrinthProjectViewController new];
    vc.project = self.results[ip.row];
    vc.type = self.currentType;
    vc.mcVersion = self.mcVersion;
    vc.loader = self.loader;
    [self.navigationController pushViewController:vc animated:YES];
}

@end

void ModrinthOpenProject(NSString *slug, UIViewController *from) {
    NSString *encoded = [slug stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *err;
        NSDictionary *found = mrGET([@"/project/" stringByAppendingString:encoded ?: @""], nil, &err);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![found isKindOfClass:NSDictionary.class]) {
                showDialog(localize(@"Error", nil), err.localizedDescription ?: @"Project not found on Modrinth.");
                return;
            }
            NSString *type = found[@"project_type"];
            if (![@[@"mod", @"modpack", @"resourcepack", @"shader"] containsObject:type ?: @""]) {
                showDialog(found[@"title"] ?: slug, @"This kind of project cannot be installed from the app.");
                return;
            }
            NSMutableDictionary *project = [found mutableCopy];
            project[@"project_id"] = found[@"id"];
            project[@"follows"] = found[@"followers"] ?: @0;
            MRInstance *instance = mrInstances().firstObject;
            ModrinthProjectViewController *vc = [ModrinthProjectViewController new];
            vc.project = project;
            vc.type = type;
            vc.mcVersion = instance.mcVersion;
            vc.loader = instance.loader;
            UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
            __weak UINavigationController *weakNav = nav;
            vc.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose
                primaryAction:[UIAction actionWithHandler:^(UIAction *action) { [weakNav dismissViewControllerAnimated:YES completion:nil]; }]];
            [from presentViewController:nav animated:YES completion:nil];
        });
    });
}
