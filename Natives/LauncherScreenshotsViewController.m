#import "LauncherScreenshotsViewController.h"
#import "ProfileTools.h"

@interface LauncherScreenshotsViewController ()
@property(nonatomic) NSArray<NSString *> *paths;
@property(nonatomic) NSCache<NSString *, UIImage *> *thumbs;
@end

@implementation LauncherScreenshotsViewController

- (instancetype)init {
    UICollectionViewFlowLayout *layout = [UICollectionViewFlowLayout new];
    layout.itemSize = CGSizeMake(200, 112);
    layout.sectionInset = UIEdgeInsetsMake(12, 12, 12, 12);
    self = [super initWithCollectionViewLayout:layout];
    self.title = @"Screenshots";
    self.thumbs = [NSCache new];
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.collectionView.backgroundColor = UIColor.systemBackgroundColor;
    [self.collectionView registerClass:UICollectionViewCell.class forCellWithReuseIdentifier:@"Shot"];
    NSString *dir = [ProfileCurrentGameDir() stringByAppendingPathComponent:@"screenshots"];
    NSMutableArray *found = [NSMutableArray new];
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil]) {
        if ([name.pathExtension.lowercaseString isEqualToString:@"png"]) [found addObject:[dir stringByAppendingPathComponent:name]];
    }
    // Minecraft names screenshots by date: newest first.
    self.paths = [[found sortedArrayUsingSelector:@selector(compare:)] reverseObjectEnumerator].allObjects;
    if (!self.paths.count) {
        UILabel *empty = [UILabel new];
        empty.text = @"No screenshot yet for this profile.";
        empty.textAlignment = NSTextAlignmentCenter;
        empty.textColor = UIColor.secondaryLabelColor;
        self.collectionView.backgroundView = empty;
    }
}

- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {
    return self.paths.count;
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    UICollectionViewCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"Shot" forIndexPath:indexPath];
    UIImageView *view = (UIImageView *)cell.backgroundView;
    if (!view) {
        view = [UIImageView new];
        view.contentMode = UIViewContentModeScaleAspectFill;
        view.clipsToBounds = YES;
        view.layer.cornerRadius = 8;
        cell.backgroundView = view;
    }
    NSString *path = self.paths[indexPath.item];
    view.image = [self.thumbs objectForKey:path];
    if (view.image) return cell;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        UIImage *full = [UIImage imageWithContentsOfFile:path];
        if (!full.size.width) return;
        CGSize size = CGSizeMake(400, 400 * full.size.height / full.size.width);
        UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
        format.scale = 1;
        UIImage *thumb = [[[UIGraphicsImageRenderer alloc] initWithSize:size format:format]
            imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
                [full drawInRect:CGRectMake(0, 0, size.width, size.height)];
            }];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.thumbs setObject:thumb forKey:path];
            // The cell may have been reused for another picture meanwhile.
            UICollectionViewCell *shown = [collectionView cellForItemAtIndexPath:indexPath];
            ((UIImageView *)shown.backgroundView).image = thumb;
        });
    });
    return cell;
}

- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    UICollectionViewCell *cell = [collectionView cellForItemAtIndexPath:indexPath];
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:@[[NSURL fileURLWithPath:self.paths[indexPath.item]]] applicationActivities:nil];
    share.popoverPresentationController.sourceView = cell;
    share.popoverPresentationController.sourceRect = cell.bounds;
    [self presentViewController:share animated:YES completion:nil];
}

@end
