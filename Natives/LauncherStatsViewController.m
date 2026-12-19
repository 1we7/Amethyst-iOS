#import "LauncherPreferences.h"
#import "LauncherStatsViewController.h"
#import "PLProfiles.h"
#import "ProfileTools.h"
#import "utils.h"

static NSString *duration(double seconds) {
    long minutes = (long)(seconds / 60);
    if (minutes < 1) return seconds > 0 ? @"< 1 min" : @"0 min";
    if (minutes < 60) return [NSString stringWithFormat:@"%ld min", minutes];
    return [NSString stringWithFormat:@"%ld h %02ld", minutes / 60, minutes % 60];
}

static double playSeconds(NSDictionary *json) {
    NSDictionary *custom = [json[@"stats"] isKindOfClass:NSDictionary.class] ? json[@"stats"][@"minecraft:custom"] : nil;
    id ticks = custom[@"minecraft:play_time"] ?: custom[@"minecraft:play_one_minute"] ?: json[@"stat.playOneMinute"];
    return [ticks respondsToSelector:@selector(doubleValue)] ? [ticks doubleValue] / 20.0 : 0;
}

@interface StatsBarsView : UIView
@property(nonatomic) NSArray<NSNumber *> *values;   // seconds, oldest day first
@property(nonatomic) NSArray<NSString *> *labels;
@end

@implementation StatsBarsView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    self.opaque = NO;
    self.contentMode = UIViewContentModeRedraw;
    return self;
}
- (void)tintColorDidChange { [super tintColorDidChange]; [self setNeedsDisplay]; }
- (void)drawRect:(CGRect)rect {
    NSUInteger n = self.values.count;
    if (!n) return;
    double peak = 1;
    for (NSNumber *v in self.values) peak = MAX(peak, v.doubleValue);
    CGFloat labelHeight = 18, top = 22, w = self.bounds.size.width, h = self.bounds.size.height;
    CGFloat slot = w / n, barWidth = slot * 0.55, chartHeight = h - labelHeight - top;
    NSDictionary *small = @{NSFontAttributeName: [UIFont systemFontOfSize:11], NSForegroundColorAttributeName: UIColor.secondaryLabelColor};
    for (NSUInteger i = 0; i < n; i++) {
        double v = [self.values[i] doubleValue];
        CGFloat barHeight = v > 0 ? MAX(3, chartHeight * v / peak) : 0;
        CGRect bar = CGRectMake(i * slot + (slot - barWidth) / 2, top + chartHeight - barHeight, barWidth, barHeight);
        [[self.tintColor colorWithAlphaComponent:i == n - 1 ? 1 : 0.55] setFill];
        [[UIBezierPath bezierPathWithRoundedRect:bar cornerRadius:4] fill];
        if (v > 0) {
            NSString *value = duration(v);
            CGSize vs = [value sizeWithAttributes:small];
            [value drawAtPoint:CGPointMake(i * slot + (slot - vs.width) / 2, bar.origin.y - 15) withAttributes:small];
        }
        CGSize ls = [self.labels[i] sizeWithAttributes:small];
        [self.labels[i] drawAtPoint:CGPointMake(i * slot + (slot - ls.width) / 2, h - labelHeight + 2) withAttributes:small];
    }
}
@end

@interface LauncherStatsViewController ()
@property(nonatomic) NSArray<NSNumber *> *dayValues;
@property(nonatomic) NSArray<NSString *> *dayLabels;
@property(nonatomic) NSArray<NSArray *> *summary;   // {title, value}
@property(nonatomic) NSArray<NSArray *> *profileRows;
@property(nonatomic) NSArray<NSArray *> *worldRows;
@property(nonatomic) BOOL worldsLoaded;
@end

@implementation LauncherStatsViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    self.title = @"Statistics";
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Reset" style:UIBarButtonItemStylePlain
        target:self action:@selector(actionReset)];
    [self reload];
}

- (void)reload {
    NSDictionary *stats = StatsLoad();
    NSCalendar *calendar = NSCalendar.currentCalendar;
    NSDateFormatter *weekday = [NSDateFormatter new];
    weekday.dateFormat = @"EEE";
    NSMutableArray *values = [NSMutableArray new], *labels = [NSMutableArray new];
    double week = 0, today = 0, all = 0;
    for (int back = 6; back >= 0; back--) {
        NSDate *date = [calendar dateByAddingUnit:NSCalendarUnitDay value:-back toDate:NSDate.date options:0];
        double sum = 0;
        for (NSDictionary *profile in stats.allValues) sum += [profile[@"days"][StatsDayKey(date)] doubleValue];
        [values addObject:@(sum)];
        [labels addObject:[weekday stringFromDate:date]];
        week += sum;
        if (back == 0) today = sum;
    }
    NSMutableArray *rows = [NSMutableArray new];
    for (NSString *name in stats) {
        double total = 0;
        for (NSNumber *s in [stats[name][@"days"] allValues]) total += s.doubleValue;
        all += total;
        double n = [stats[name][@"fpsN"] doubleValue];
        NSString *fps = n > 0 ? [NSString stringWithFormat:@" • %.0f FPS avg", [stats[name][@"fpsSum"] doubleValue] / n] : @"";
        [rows addObject:@[name, [duration(total) stringByAppendingString:fps], @(total)]];
    }
    [rows sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) { return [b[2] compare:a[2]]; }];
    self.dayValues = values;
    self.dayLabels = labels;
    self.summary = @[@[@"Today", duration(today)], @[@"Last 7 days", duration(week)], @[@"Total", duration(all)]];
    self.profileRows = rows;
    [self.tableView reloadData];
    [self loadWorlds];
}

// Minecraft keeps play time per world in saves/<world>/stats/*.json.
- (void)loadWorlds {
    NSDictionary *profiles = PLProfiles.current.profiles;
    NSString *base = [NSString stringWithFormat:@"%s/instances/%@", getenv("AME_HOME"), getPrefObject(@"general.game_directory")];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        NSMutableSet *seen = [NSMutableSet new];
        NSMutableArray *found = [NSMutableArray new];
        for (NSString *profile in profiles) {
            NSString *gd = profiles[profile][@"gameDir"];
            if (![gd isKindOfClass:NSString.class] || !gd.length) gd = @".";
            NSString *saves = [[base stringByAppendingPathComponent:gd].stringByStandardizingPath stringByAppendingPathComponent:@"saves"];
            if ([seen containsObject:saves]) continue;
            [seen addObject:saves];
            for (NSString *world in [fm contentsOfDirectoryAtPath:saves error:nil]) {
                NSString *statsDir = [[saves stringByAppendingPathComponent:world] stringByAppendingPathComponent:@"stats"];
                double best = 0;
                for (NSString *file in [fm contentsOfDirectoryAtPath:statsDir error:nil]) {
                    if (![file.pathExtension isEqualToString:@"json"]) continue;
                    best = MAX(best, playSeconds(parseJSONFromFile([statsDir stringByAppendingPathComponent:file])));
                }
                if (best > 0) [found addObject:@[world, [NSString stringWithFormat:@"%@ • %@", duration(best), profile], @(best)]];
            }
        }
        [found sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) { return [b[2] compare:a[2]]; }];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.worldRows = found.count > 5 ? [found subarrayWithRange:NSMakeRange(0, 5)] : found;
            self.worldsLoaded = YES;
            [self.tableView reloadData];
        });
    });
}

- (void)actionReset {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Reset statistics?"
        message:@"Play time and FPS history are erased. Worlds are not touched." preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Reset" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        StatsReset();
        [self reload];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 4; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return 1;
        case 1: return self.summary.count;
        case 2: return self.profileRows.count;
        default: return self.worldRows.count;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return @[@"Play time, last 7 days", @"Summary", @"Profiles", @"Most played worlds"][section];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0 && !getPrefBool(@"extras.stats_enabled")) return @"Statistics are off, nothing is recorded. Turn them on in Settings > Extras.";
    if (section == 1) return @"Counted while the game is on screen, since statistics were first recorded.";
    if (section == 2 && !self.profileRows.count) return @"Nothing yet. Play a bit and come back.";
    if (section == 3 && self.worldsLoaded && !self.worldRows.count) return @"No world with play time yet.";
    return nil;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath.section == 0 ? 170 : UITableViewAutomaticDimension;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"Chart"]
            ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"Chart"];
        StatsBarsView *bars = [cell.contentView viewWithTag:77];
        if (!bars) {
            bars = [[StatsBarsView alloc] initWithFrame:CGRectInset(cell.contentView.bounds, 12, 8)];
            bars.tag = 77;
            bars.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [cell.contentView addSubview:bars];
        }
        bars.values = self.dayValues;
        bars.labels = self.dayLabels;
        [bars setNeedsDisplay];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"Row"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:@"Row"];
    NSArray *row = indexPath.section == 1 ? self.summary[indexPath.row] :
                   indexPath.section == 2 ? self.profileRows[indexPath.row] : self.worldRows[indexPath.row];
    cell.textLabel.text = row[0];
    cell.detailTextLabel.text = row[1];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}

@end
