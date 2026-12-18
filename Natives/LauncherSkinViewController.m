#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "LauncherSkinViewController.h"
#import "authenticator/BaseAuthenticator.h"
#import "ios_uikit_bridge.h"
#import "utils.h"

static NSString *const kProfileURL = @"https://api.minecraftservices.com/minecraft/profile";

// Front view of the player, assembled from the parts of the skin texture.
static UIImage *frontView(UIImage *skin, BOOL slim) {
    CGImageRef texture = skin.CGImage;
    if (!texture || CGImageGetWidth(texture) != 64) return nil;
    BOOL tall = CGImageGetHeight(texture) == 64; // old 64x32 skins have no separate left limbs
    CGFloat arm = slim ? 3 : 4, scale = 10;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(16 * scale, 32 * scale) format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextSetInterpolationQuality(ctx.CGContext, kCGInterpolationNone);
        void (^part)(CGRect, CGFloat, CGFloat) = ^(CGRect from, CGFloat x, CGFloat y) {
            CGImageRef piece = CGImageCreateWithImageInRect(texture, from);
            if (!piece) return;
            [[UIImage imageWithCGImage:piece] drawInRect:CGRectMake(x * scale, y * scale, from.size.width * scale, from.size.height * scale)];
            CGImageRelease(piece);
        };
        part(CGRectMake(8, 8, 8, 8), 4, 0);                 // head
        part(CGRectMake(40, 8, 8, 8), 4, 0);                // hat layer
        part(CGRectMake(20, 20, 8, 12), 4, 8);              // body
        part(CGRectMake(44, 20, arm, 12), 4 - arm, 8);      // right arm
        part(tall ? CGRectMake(36, 52, arm, 12) : CGRectMake(44, 20, arm, 12), 12, 8);
        part(CGRectMake(4, 20, 4, 12), 4, 20);              // right leg
        part(tall ? CGRectMake(20, 52, 4, 12) : CGRectMake(4, 20, 4, 12), 8, 20);
    }];
}

@interface LauncherSkinViewController () <UIDocumentPickerDelegate>
@property(nonatomic) UIImageView *preview;
@property(nonatomic) UILabel *status;
@property(nonatomic) UIStackView *buttons;
@property(nonatomic) BOOL slim;
@end

@implementation LauncherSkinViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Skin";
    self.view.backgroundColor = UIColor.systemBackgroundColor;

    self.preview = [UIImageView new];
    self.preview.contentMode = UIViewContentModeScaleAspectFit;
    self.status = [UILabel new];
    self.status.numberOfLines = 0;
    self.status.textAlignment = NSTextAlignmentCenter;

    UIButton *change = [UIButton buttonWithType:UIButtonTypeSystem];
    [change setTitle:@"Choose a new skin (.png)" forState:UIControlStateNormal];
    [change addTarget:self action:@selector(actionChoose) forControlEvents:UIControlEventTouchUpInside];
    UIButton *reset = [UIButton buttonWithType:UIButtonTypeSystem];
    [reset setTitle:@"Back to default skin" forState:UIControlStateNormal];
    [reset addTarget:self action:@selector(actionReset) forControlEvents:UIControlEventTouchUpInside];
    self.buttons = [[UIStackView alloc] initWithArrangedSubviews:@[change, reset]];
    self.buttons.axis = UILayoutConstraintAxisVertical;
    self.buttons.spacing = 16;
    self.buttons.hidden = YES;

    UIStackView *right = [[UIStackView alloc] initWithArrangedSubviews:@[self.status, self.buttons]];
    right.axis = UILayoutConstraintAxisVertical;
    right.spacing = 24;
    // Side by side: the app is in landscape.
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[self.preview, right]];
    stack.spacing = 32;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.centerYAnchor],
        [self.preview.widthAnchor constraintEqualToConstant:100],
        [self.preview.heightAnchor constraintEqualToConstant:200],
        [right.widthAnchor constraintEqualToConstant:260]
    ]];
    [self load];
}

// Refreshes the Microsoft token if needed, then hands it over (on the main queue).
- (void)withToken:(void (^)(NSString *token))block {
    BaseAuthenticator *account = BaseAuthenticator.current;
    if (!account || [account.authData[@"expiresAt"] longValue] == 0) {
        self.status.text = @"Sign in with a Microsoft account to change your skin.";
        return;
    }
    self.status.text = @"Connecting…";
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
                self.buttons.hidden = NO;
                return;
            }
            done(json);
        });
    }] resume];
}

- (void)load {
    [self withToken:^(NSString *token) {
        [self send:[NSMutableURLRequest requestWithURL:[NSURL URLWithString:kProfileURL]] token:token done:^(NSDictionary *profile) {
            self.buttons.hidden = NO;
            NSDictionary *active = nil;
            for (NSDictionary *skin in profile[@"skins"]) if ([skin[@"state"] isEqualToString:@"ACTIVE"]) active = skin;
            self.status.text = profile[@"name"];
            self.preview.image = nil;
            if (!active) return;
            self.slim = [active[@"variant"] isEqualToString:@"SLIM"];
            NSString *address = [active[@"url"] stringByReplacingOccurrencesOfString:@"http://" withString:@"https://"];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSData *data = [NSData dataWithContentsOfURL:[NSURL URLWithString:address]];
                UIImage *image = data ? frontView([UIImage imageWithData:data], self.slim) : nil;
                dispatch_async(dispatch_get_main_queue(), ^{ self.preview.image = image; });
            });
        }];
    }];
}

- (void)actionChoose {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypePNG] asCopy:YES];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSData *png = urls.firstObject ? [NSData dataWithContentsOfURL:urls.firstObject] : nil;
    CGImageRef image = png ? [UIImage imageWithData:png].CGImage : NULL;
    size_t width = image ? CGImageGetWidth(image) : 0, height = image ? CGImageGetHeight(image) : 0;
    if (width != 64 || (height != 64 && height != 32)) {
        showDialog(localize(@"Error", nil), @"A skin must be a 64x64 (or 64x32) PNG.");
        return;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Arm width" message:nil preferredStyle:UIAlertControllerStyleAlert];
    for (NSString *variant in @[@"classic", @"slim"]) {
        [alert addAction:[UIAlertAction actionWithTitle:variant.capitalizedString style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [self upload:png variant:variant];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)upload:(NSData *)png variant:(NSString *)variant {
    self.buttons.hidden = YES;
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
        [self send:request token:token done:^(NSDictionary *profile) { [self load]; }];
    }];
}

- (void)actionReset {
    [self withToken:^(NSString *token) {
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[kProfileURL stringByAppendingString:@"/skins/active"]]];
        request.HTTPMethod = @"DELETE";
        [self send:request token:token done:^(NSDictionary *profile) { [self load]; }];
    }];
}

@end
