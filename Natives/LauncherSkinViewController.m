#import <SafariServices/SafariServices.h>
#import <SceneKit/SceneKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "LauncherSkinViewController.h"
#import "authenticator/BaseAuthenticator.h"
#import "ios_uikit_bridge.h"
#import "utils.h"

static NSString *const kProfileURL = @"https://api.minecraftservices.com/minecraft/profile";

#pragma mark - Skin texture helpers

// Any valid skin (64x64, or old 64x32) as a 64x64 image; old skins get their left limbs mirrored from the right ones.
static UIImage *normalizedSkin(UIImage *skin) {
    CGImageRef src = skin.CGImage;
    if (!src) return nil;
    size_t w = CGImageGetWidth(src), h = CGImageGetHeight(src);
    if (w != 64 || (h != 64 && h != 32)) return nil;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1;
    format.opaque = NO;
    return [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(64, 64) format:format]
        imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            CGContextRef c = ctx.CGContext;
            CGContextSetInterpolationQuality(c, kCGInterpolationNone);
            [[UIImage imageWithCGImage:src] drawInRect:CGRectMake(0, 0, 64, h)];
            if (h != 32) return;
            void (^flip)(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat) = ^(CGFloat sx, CGFloat sy, CGFloat fw, CGFloat fh, CGFloat dx, CGFloat dy) {
                CGImageRef piece = CGImageCreateWithImageInRect(src, CGRectMake(sx, sy, fw, fh));
                if (!piece) return;
                CGContextSaveGState(c);
                CGContextTranslateCTM(c, dx + fw, dy);
                CGContextScaleCTM(c, -1, 1);
                [[UIImage imageWithCGImage:piece] drawInRect:CGRectMake(0, 0, fw, fh)];
                CGContextRestoreGState(c);
                CGImageRelease(piece);
            };
            // right leg (0,16) -> left leg (16,48); right arm (40,16) -> left arm (32,48)
            CGFloat origins[2][4] = {{0, 16, 16, 48}, {40, 16, 32, 48}};
            for (int i = 0; i < 2; i++) {
                CGFloat ox = origins[i][0], oy = origins[i][1], dx = origins[i][2], dy = origins[i][3];
                flip(ox + 4, oy, 4, 4, dx + 4, dy);          // top
                flip(ox + 8, oy, 4, 4, dx + 8, dy);          // bottom
                flip(ox + 8, oy + 4, 4, 12, dx, dy + 4);     // outer side
                flip(ox + 4, oy + 4, 4, 12, dx + 4, dy + 4); // front
                flip(ox, oy + 4, 4, 12, dx + 8, dy + 4);     // inner side
                flip(ox + 12, oy + 4, 4, 12, dx + 12, dy + 4); // back
            }
        }];
}

static UIImage *cropOf(CGImageRef texture, CGFloat x, CGFloat y, CGFloat w, CGFloat h) {
    CGImageRef piece = CGImageCreateWithImageInRect(texture, CGRectMake(x, y, w, h));
    if (!piece) return nil;
    UIImage *image = [UIImage imageWithCGImage:piece];
    CGImageRelease(piece);
    return image;
}

// Flat front view (with the outer layers), used for the history thumbnails.
static UIImage *frontView(UIImage *skin, BOOL slim) {
    UIImage *normal = normalizedSkin(skin);
    if (!normal) return nil;
    CGImageRef t = normal.CGImage;
    CGFloat arm = slim ? 3 : 4, scale = 6;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1;
    format.opaque = NO;
    return [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(16 * scale, 32 * scale) format:format]
        imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            CGContextSetInterpolationQuality(ctx.CGContext, kCGInterpolationNone);
            void (^part)(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat) = ^(CGFloat sx, CGFloat sy, CGFloat w, CGFloat h, CGFloat x, CGFloat y) {
                [cropOf(t, sx, sy, w, h) drawInRect:CGRectMake(x * scale, y * scale, w * scale, h * scale)];
            };
            part(4, 20, 4, 12, 4, 20);  part(4, 36, 4, 12, 4, 20);       // right leg + pants
            part(20, 52, 4, 12, 8, 20); part(4, 52, 4, 12, 8, 20);       // left leg + pants
            part(20, 20, 8, 12, 4, 8);  part(20, 36, 8, 12, 4, 8);       // body + jacket
            part(44, 20, arm, 12, 4 - arm, 8); part(44, 36, arm, 12, 4 - arm, 8);   // right arm + sleeve
            part(36, 52, arm, 12, 12, 8); part(52, 52, arm, 12, 12, 8);              // left arm + sleeve
            part(8, 8, 8, 8, 4, 0);     part(40, 8, 8, 8, 4, 0);         // head + hat
        }];
}

#pragma mark - 3D model

// One box of the player. (u,v) is its origin in the texture, (w,h,d) its size in pixels.
static SCNNode *playerPart(CGImageRef t, CGFloat u, CGFloat v, CGFloat w, CGFloat h, CGFloat d, BOOL outer) {
    CGFloat grow = outer ? 0.5 : 0;
    SCNBox *box = [SCNBox boxWithWidth:w + grow height:h + grow length:d + grow chamferRadius:0];
    // SceneKit order: front, +x, back, -x, top, bottom. +x is the player's left side.
    CGFloat rects[6][4] = {
        {u + d, v + d, w, h}, {u + d + w, v + d, d, h}, {u + d + w + d, v + d, w, h},
        {u, v + d, d, h}, {u + d, v, w, d}, {u + d + w, v, w, d}
    };
    NSMutableArray *materials = [NSMutableArray new];
    for (int i = 0; i < 6; i++) {
        SCNMaterial *m = [SCNMaterial material];
        m.lightingModelName = SCNLightingModelConstant;
        m.diffuse.contents = cropOf(t, rects[i][0], rects[i][1], rects[i][2], rects[i][3]);
        m.diffuse.magnificationFilter = SCNFilterModeNearest;
        m.diffuse.minificationFilter = SCNFilterModeNearest;
        m.diffuse.mipFilter = SCNFilterModeNone;
        if (outer) m.writesToDepthBuffer = NO; // transparent pixels must not hide what is behind
        [materials addObject:m];
    }
    box.materials = materials;
    SCNNode *node = [SCNNode nodeWithGeometry:box];
    if (outer) node.renderingOrder = 10;
    return node;
}

@interface LauncherSkinViewController () <UIDocumentPickerDelegate, UICollectionViewDataSource, UICollectionViewDelegate>
@property(nonatomic) SCNView *sceneView;
@property(nonatomic) SCNNode *player, *cameraNode;
@property(nonatomic) CGFloat yaw;
@property(nonatomic) UILabel *status;
@property(nonatomic) UISegmentedControl *variantControl;
@property(nonatomic) UIButton *chooseButton, *applyButton, *defaultButton;
@property(nonatomic) UICollectionView *historyView;
@property(nonatomic) NSCache<NSString *, UIImage *> *thumbs;
@property(nonatomic) NSArray<NSDictionary *> *history;   // {path, variant, hash}
@property(nonatomic) UIImage *activeSkin;
@property(nonatomic) NSString *activeVariant, *activeHash, *playerName;
@property(nonatomic) NSData *pendingData;
@property(nonatomic) NSString *pendingVariant;
@property(nonatomic) BOOL signedIn;
@end

@implementation LauncherSkinViewController

- (UIButton *)buttonWithTitle:(NSString *)title action:(SEL)action filled:(BOOL)filled {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    b.layer.cornerRadius = 10;
    b.backgroundColor = filled ? self.view.tintColor : UIColor.secondarySystemFillColor;
    [b setTitleColor:filled ? UIColor.whiteColor : self.view.tintColor forState:UIControlStateNormal];
    [b setTitleColor:UIColor.tertiaryLabelColor forState:UIControlStateDisabled];
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [b.heightAnchor constraintEqualToConstant:40].active = YES;
    return b;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Skin";
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.thumbs = [NSCache new];

    // 3D view without any frame: the character stands on the page itself. One finger turns it, nothing else moves.
    self.yaw = 0.6;
    self.sceneView = [SCNView new];
    self.sceneView.translatesAutoresizingMaskIntoConstraints = NO;
    self.sceneView.backgroundColor = UIColor.clearColor;
    self.sceneView.opaque = NO;
    self.sceneView.antialiasingMode = SCNAntialiasingModeMultisampling4X;
    self.sceneView.scene = [SCNScene scene];
    self.sceneView.allowsCameraControl = NO;
    SCNNode *camera = [SCNNode node];
    camera.camera = [SCNCamera camera];
    camera.camera.fieldOfView = 30;
    camera.camera.projectionDirection = SCNCameraProjectionDirectionVertical;
    camera.camera.zNear = 1;
    camera.camera.zFar = 2000;
    camera.position = SCNVector3Make(0, 16, 120);   // distance is fitted to the view in viewDidLayoutSubviews
    [self.sceneView.scene.rootNode addChildNode:camera];
    self.sceneView.pointOfView = camera;
    self.cameraNode = camera;
    [self.sceneView addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(panned:)]];
    [self.view addSubview:self.sceneView];

    self.status = [UILabel new];
    self.status.numberOfLines = 0;
    self.status.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];

    self.variantControl = [[UISegmentedControl alloc] initWithItems:@[@"Classic arms", @"Slim arms"]];
    self.variantControl.selectedSegmentIndex = 0;
    self.variantControl.enabled = NO;
    [self.variantControl addTarget:self action:@selector(variantChanged) forControlEvents:UIControlEventValueChanged];

    self.chooseButton = [self buttonWithTitle:@"Add a .png…" action:@selector(actionChoose) filled:NO];
    self.applyButton = [self buttonWithTitle:@"Apply this skin" action:@selector(actionApply) filled:YES];
    self.defaultButton = [self buttonWithTitle:@"Back to default skin" action:@selector(actionReset) filled:NO];
    self.applyButton.enabled = self.defaultButton.enabled = self.chooseButton.enabled = NO;
    UIButton *nameMC = [self buttonWithTitle:@"Skin history on NameMC" action:@selector(actionNameMC) filled:NO];

    UIStackView *column = [[UIStackView alloc] initWithArrangedSubviews:@[self.status, self.variantControl, self.chooseButton, self.applyButton, self.defaultButton, nameMC]];
    column.axis = UILayoutConstraintAxisVertical;
    column.spacing = 10;
    column.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:column];

    UILabel *historyTitle = [UILabel new];
    historyTitle.text = @"Skins of your Minecraft account — tap one to preview it, then apply";
    historyTitle.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    historyTitle.textColor = UIColor.secondaryLabelColor;
    historyTitle.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:historyTitle];

    UICollectionViewFlowLayout *layout = [UICollectionViewFlowLayout new];
    layout.scrollDirection = UICollectionViewScrollDirectionHorizontal;
    layout.itemSize = CGSizeMake(56, 100);
    layout.minimumLineSpacing = 10;
    layout.sectionInset = UIEdgeInsetsMake(0, 16, 0, 16);
    self.historyView = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:layout];
    self.historyView.translatesAutoresizingMaskIntoConstraints = NO;
    self.historyView.backgroundColor = UIColor.clearColor;
    self.historyView.dataSource = self;
    self.historyView.delegate = self;
    [self.historyView registerClass:UICollectionViewCell.class forCellWithReuseIdentifier:@"Skin"];
    [self.view addSubview:self.historyView];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.historyView.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-8],
        [self.historyView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [self.historyView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [self.historyView.heightAnchor constraintEqualToConstant:100],
        [historyTitle.bottomAnchor constraintEqualToAnchor:self.historyView.topAnchor constant:-4],
        [historyTitle.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [self.sceneView.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [self.sceneView.bottomAnchor constraintEqualToAnchor:historyTitle.topAnchor constant:-8],
        [self.sceneView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [self.sceneView.widthAnchor constraintEqualToAnchor:self.view.widthAnchor multiplier:0.38],
        [column.leadingAnchor constraintEqualToAnchor:self.sceneView.trailingAnchor constant:20],
        [column.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [column.centerYAnchor constraintEqualToAnchor:self.sceneView.centerYAnchor]
    ]];
    [self reloadHistory];
    [self load];
}

#pragma mark Display

// Keeps the whole character inside the view, whatever its shape (a narrow view would otherwise crop it).
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGSize size = self.sceneView.bounds.size;
    if (size.width < 1 || size.height < 1) return;
    CGFloat halfHeight = MAX(19.5, 10.5 / (size.width / size.height));  // character: 32 tall, about 17 wide when turned
    CGFloat distance = halfHeight / tan(15 * M_PI / 180) + 6;            // 30 degrees of vertical view
    self.cameraNode.position = SCNVector3Make(0, 16, distance);
}

- (void)panned:(UIPanGestureRecognizer *)gesture {
    CGPoint move = [gesture translationInView:gesture.view];
    [gesture setTranslation:CGPointZero inView:gesture.view];
    self.yaw += move.x * 0.012;
    self.player.eulerAngles = SCNVector3Make(0, self.yaw, 0);
}

- (void)showSkin:(UIImage *)skin slim:(BOOL)slim {
    [self.player removeFromParentNode];
    self.player = nil;
    UIImage *normal = normalizedSkin(skin);
    if (!normal) return;
    CGImageRef t = normal.CGImage;
    CGFloat arm = slim ? 3 : 4;
    SCNNode *root = [SCNNode node];
    // part(x, y, texture origin u,v, size w,h,d)
    void (^add)(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat) =
        ^(CGFloat x, CGFloat y, CGFloat u, CGFloat v, CGFloat ou, CGFloat ov, CGFloat w, CGFloat h, CGFloat d, CGFloat unused) {
            SCNNode *base = playerPart(t, u, v, w, h, d, NO);
            SCNNode *outer = playerPart(t, ou, ov, w, h, d, YES);
            base.position = outer.position = SCNVector3Make(x, y, 0);
            [root addChildNode:base];
            [root addChildNode:outer];
        };
    add(0, 28, 0, 0, 32, 0, 8, 8, 8, 0);                    // head + hat
    add(0, 18, 16, 16, 16, 32, 8, 12, 4, 0);                // body + jacket
    add(-(4 + arm / 2), 18, 40, 16, 40, 32, arm, 12, 4, 0); // right arm + sleeve
    add(4 + arm / 2, 18, 32, 48, 48, 48, arm, 12, 4, 0);    // left arm + sleeve
    add(-2, 6, 0, 16, 0, 32, 4, 12, 4, 0);                  // right leg + pants
    add(2, 6, 16, 48, 0, 48, 4, 12, 4, 0);                  // left leg + pants
    root.eulerAngles = SCNVector3Make(0, self.yaw, 0);
    [self.sceneView.scene.rootNode addChildNode:root];
    self.player = root;
}

- (void)refresh {
    BOOL pending = self.pendingData != nil;
    UIImage *image = pending ? [UIImage imageWithData:self.pendingData] : self.activeSkin;
    NSString *variant = pending ? self.pendingVariant : self.activeVariant;
    BOOL slim = [variant isEqualToString:@"slim"];
    [self showSkin:image slim:slim];
    self.variantControl.selectedSegmentIndex = slim ? 1 : 0;
    self.variantControl.enabled = pending;
    self.applyButton.enabled = pending;
    self.chooseButton.enabled = self.signedIn;
    self.defaultButton.enabled = self.signedIn;
    if (pending) {
        self.status.text = @"Preview only — not applied yet.\nPress “Apply this skin” to use it.";
        self.status.textColor = UIColor.systemOrangeColor;
    } else if (self.signedIn) {
        self.status.text = self.playerName ? [NSString stringWithFormat:@"%@\nThis is your current skin.", self.playerName] : @"Your current skin";
        self.status.textColor = UIColor.labelColor;
    } else {
        self.status.textColor = UIColor.labelColor;
    }
    [self.historyView reloadData];
}

- (void)variantChanged {
    self.pendingVariant = self.variantControl.selectedSegmentIndex == 1 ? @"slim" : @"classic";
    [self refresh];
}

#pragma mark Account

// Refreshes the Microsoft token if needed, then hands it over (on the main queue).
- (void)withToken:(void (^)(NSString *token))block {
    BaseAuthenticator *account = BaseAuthenticator.current;
    if (!account || [account.authData[@"expiresAt"] longValue] == 0) {
        self.status.text = @"Sign in with a Microsoft account to change your skin.";
        return;
    }
    self.signedIn = YES;
    [account refreshTokenWithCallback:^(id status, BOOL success) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!success) {
                self.status.text = [status isKindOfClass:NSError.class] ? [status localizedDescription] : @"Sign-in failed.";
            } else if (!status) {
                NSString *xuid = account.authData[@"xuid"];
                NSString *token = [xuid isKindOfClass:NSString.class] ? [MicrosoftAuthenticator tokenDataOfProfile:xuid][@"accessToken"] : nil;
                if (token) block(token);
                else self.status.text = @"No account token. Sign in again.";
            }
        });
    }];
}

// Sends an authorised request; `done` runs on the main queue with the player profile.
- (void)send:(NSMutableURLRequest *)request token:(NSString *)token done:(void (^)(NSDictionary *profile))done {
    [request setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
    [[NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger code = [(NSHTTPURLResponse *)response statusCode];
        NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error || code >= 400) {
                self.status.text = error.localizedDescription ?: [NSString stringWithFormat:@"Mojang refused (HTTP %ld).", (long)code];
                self.status.textColor = UIColor.systemRedColor;
                [self refreshButtons];
                return;
            }
            done(json);
        });
    }] resume];
}

- (void)refreshButtons {
    self.chooseButton.enabled = self.defaultButton.enabled = self.signedIn;
    self.applyButton.enabled = self.pendingData != nil;
}

- (void)load {
    [self withToken:^(NSString *token) {
        [self send:[NSMutableURLRequest requestWithURL:[NSURL URLWithString:kProfileURL]] token:token done:^(NSDictionary *profile) {
            self.playerName = profile[@"name"];
            // Every skin the account reports goes to the history (the active one last, so it comes first).
            NSMutableArray *skins = [NSMutableArray new];
            for (NSDictionary *skin in profile[@"skins"]) {
                if ([skin[@"state"] isEqualToString:@"ACTIVE"]) [skins addObject:skin];
                else [skins insertObject:skin atIndex:0];
            }
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                UIImage *activeImage = nil;
                NSString *activeVariant = nil, *activeHash = nil;
                for (NSDictionary *skin in skins) {
                    NSString *variant = [skin[@"variant"] isEqualToString:@"SLIM"] ? @"slim" : @"classic";
                    NSString *address = [skin[@"url"] stringByReplacingOccurrencesOfString:@"http://" withString:@"https://"];
                    NSData *data = address ? [NSData dataWithContentsOfURL:[NSURL URLWithString:address]] : nil;
                    UIImage *image = data ? [UIImage imageWithData:data] : nil;
                    if (!normalizedSkin(image)) continue;
                    [self remember:data hash:address.lastPathComponent variant:variant];
                    if ([skin[@"state"] isEqualToString:@"ACTIVE"]) {
                        activeImage = image; activeVariant = variant; activeHash = address.lastPathComponent;
                    }
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    self.activeSkin = activeImage;
                    self.activeVariant = activeVariant;
                    self.activeHash = activeHash;
                    [self reloadHistory];
                    [self refresh];
                });
            });
        }];
    }];
}

#pragma mark History (kept on the iPhone, per account)

- (NSString *)historyDir {
    NSString *uuid = BaseAuthenticator.current.authData[@"profileId"] ?: @"unknown";
    return [NSString stringWithFormat:@"%s/skin_history/%@", getenv("AME_HOME"), uuid];
}

// Every skin seen on the account is kept; seeing one again moves it to the front.
- (void)remember:(NSData *)data hash:(NSString *)hash variant:(NSString *)variant {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = [self historyDir];
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@_%@.png", hash, variant]];
    if ([fm fileExistsAtPath:path]) {
        [fm setAttributes:@{NSFileModificationDate: NSDate.date} ofItemAtPath:path error:nil];
    } else {
        [data writeToFile:path atomically:YES];
    }
}

- (void)reloadHistory {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = [self historyDir];
    NSMutableArray *items = [NSMutableArray new];
    for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
        if (![name.pathExtension isEqualToString:@"png"]) continue;
        NSArray *parts = [name.stringByDeletingPathExtension componentsSeparatedByString:@"_"];
        if (parts.count != 2) continue;
        NSString *path = [dir stringByAppendingPathComponent:name];
        NSDate *date = [fm attributesOfItemAtPath:path error:nil].fileModificationDate ?: NSDate.distantPast;
        [items addObject:@{@"path": path, @"hash": parts[0], @"variant": parts[1], @"date": date}];
    }
    [items sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [b[@"date"] compare:a[@"date"]]; }];
    self.history = items;
}

- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {
    return self.history.count;
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    UICollectionViewCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"Skin" forIndexPath:indexPath];
    UIImageView *view = [cell.contentView viewWithTag:100];
    if (!view) {
        view = [[UIImageView alloc] initWithFrame:CGRectInset(cell.contentView.bounds, 6, 6)];
        view.tag = 100;
        view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        view.contentMode = UIViewContentModeScaleAspectFit;
        view.layer.magnificationFilter = kCAFilterNearest;
        [cell.contentView addSubview:view];
        cell.layer.cornerRadius = 10;
        cell.backgroundColor = UIColor.secondarySystemBackgroundColor;
    }
    NSDictionary *item = self.history[indexPath.item];
    UIImage *thumb = [self.thumbs objectForKey:item[@"path"]];
    if (!thumb) {
        thumb = frontView([UIImage imageWithContentsOfFile:item[@"path"]], [item[@"variant"] isEqualToString:@"slim"]);
        if (thumb) [self.thumbs setObject:thumb forKey:item[@"path"]];
    }
    view.image = thumb;
    BOOL isActive = [item[@"hash"] isEqualToString:self.activeHash] && [item[@"variant"] isEqualToString:self.activeVariant];
    cell.layer.borderWidth = isActive ? 2 : 0;
    cell.layer.borderColor = UIColor.systemGreenColor.CGColor;
    return cell;
}

- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *item = self.history[indexPath.item];
    NSData *data = [NSData dataWithContentsOfFile:item[@"path"]];
    if (!data) return;
    self.pendingData = data;
    self.pendingVariant = item[@"variant"];
    [self refresh];
}

- (UIContextMenuConfiguration *)collectionView:(UICollectionView *)collectionView contextMenuConfigurationForItemAtIndexPath:(NSIndexPath *)indexPath point:(CGPoint)point {
    NSDictionary *item = self.history[indexPath.item];
    UIAction *remove = [UIAction actionWithTitle:@"Remove from history" image:[UIImage systemImageNamed:@"trash"]
        identifier:nil handler:^(UIAction *action) {
            [NSFileManager.defaultManager removeItemAtPath:item[@"path"] error:nil];
            [self reloadHistory];
            [self.historyView reloadData];
        }];
    remove.attributes = UIMenuElementAttributesDestructive;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil
        actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested) { return [UIMenu menuWithChildren:@[remove]]; }];
}

#pragma mark Actions

// NameMC keeps the full skin history of a player. Download a skin there, then add it here with "Add a .png…".
- (void)actionNameMC {
    NSString *name = self.playerName ?: BaseAuthenticator.current.authData[@"username"];
    NSString *address = name.length ? [@"https://namemc.com/profile/" stringByAppendingString:
        [name stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet]] : @"https://namemc.com";
    [self presentViewController:[[SFSafariViewController alloc] initWithURL:[NSURL URLWithString:address]] animated:YES completion:nil];
}

- (void)actionChoose {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypePNG] asCopy:YES];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

// Choosing a file only previews it: nothing is sent to Mojang until "Apply".
- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSData *png = urls.firstObject ? [NSData dataWithContentsOfURL:urls.firstObject] : nil;
    UIImage *image = png ? [UIImage imageWithData:png] : nil;
    if (!normalizedSkin(image)) {
        showDialog(localize(@"Error", nil), @"A skin must be a 64x64 (or 64x32) PNG.");
        return;
    }
    self.pendingData = png;
    self.pendingVariant = self.activeVariant ?: @"classic";
    [self refresh];
}

- (void)actionApply {
    NSData *png = self.pendingData;
    NSString *variant = self.pendingVariant ?: @"classic";
    if (!png) return;
    self.applyButton.enabled = self.chooseButton.enabled = self.defaultButton.enabled = NO;
    self.status.text = @"Applying…";
    self.status.textColor = UIColor.labelColor;
    [self withToken:^(NSString *token) {
        NSString *boundary = NSUUID.UUID.UUIDString;
        NSMutableData *body = [NSMutableData new];
        NSString *head = [NSString stringWithFormat:
            @"--%@\r\nContent-Disposition: form-data; name=\"variant\"\r\n\r\n%@\r\n"
            @"--%@\r\nContent-Disposition: form-data; name=\"file\"; filename=\"skin.png\"\r\nContent-Type: image/png\r\n\r\n",
            boundary, variant, boundary];
        [body appendData:[head dataUsingEncoding:NSUTF8StringEncoding]];
        [body appendData:png];
        [body appendData:[[NSString stringWithFormat:@"\r\n--%@--\r\n", boundary] dataUsingEncoding:NSUTF8StringEncoding]];
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[kProfileURL stringByAppendingString:@"/skins"]]];
        request.HTTPMethod = @"POST";
        [request setValue:[@"multipart/form-data; boundary=" stringByAppendingString:boundary] forHTTPHeaderField:@"Content-Type"];
        request.HTTPBody = body;
        [self send:request token:token done:^(NSDictionary *profile) {
            self.pendingData = nil;
            [self load]; // reads the skin back and files it in the history
        }];
    }];
}

- (void)actionReset {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Back to the default skin?"
        message:@"Your current skin stays in the history below." preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Reset" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        [self withToken:^(NSString *token) {
            NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[kProfileURL stringByAppendingString:@"/skins/active"]]];
            request.HTTPMethod = @"DELETE";
            [self send:request token:token done:^(NSDictionary *profile) {
                self.pendingData = nil;
                [self load];
            }];
        }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
