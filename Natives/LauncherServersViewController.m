#import "LauncherServersViewController.h"
#import "PLProfiles.h"
#import "utils.h"

static NSString *const kServers = @"favoriteServers";

@implementation LauncherServersViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    self.title = @"Favorite servers";
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAdd target:self action:@selector(actionAdd)];
}

- (NSArray<NSDictionary *> *)servers {
    return [NSUserDefaults.standardUserDefaults arrayForKey:kServers] ?: @[];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.servers.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return [NSString stringWithFormat:@"Tap a server to play on it with profile “%@”. The Play button still starts the game normally.",
        PLProfiles.current.selectedProfileName];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"Server"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"Server"];
    NSDictionary *server = self.servers[indexPath.row];
    cell.textLabel.text = server[@"name"];
    cell.detailTextLabel.text = server[@"address"];
    cell.imageView.image = [UIImage systemImageNamed:@"server.rack"];
    return cell;
}

- (void)actionAdd {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Add a server" message:nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) { field.placeholder = @"Name"; }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"Address (play.example.net)";
        field.keyboardType = UIKeyboardTypeURL;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"OK", nil) style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *address = [alert.textFields[1].text stringByReplacingOccurrencesOfString:@" " withString:@""];
        if (!address.length) return;
        NSString *name = alert.textFields[0].text.length ? alert.textFields[0].text : address;
        [NSUserDefaults.standardUserDefaults setObject:[self.servers arrayByAddingObject:@{@"name": name, @"address": address}] forKey:kServers];
        [self.tableView reloadData];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)style forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (style != UITableViewCellEditingStyleDelete) return;
    NSMutableArray *servers = self.servers.mutableCopy;
    [servers removeObjectAtIndex:indexPath.row];
    [NSUserDefaults.standardUserDefaults setObject:servers forKey:kServers];
    [tableView reloadData];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    UINavigationController *launcher = self.navigationController;
    if ([launcher valueForKey:@"task"]) return; // a download or launch is already running
    // Read by Tools.getMinecraftArgs; cleared again by the Play button.
    setenv("AME_QUICKPLAY_SERVER", [self.servers[indexPath.row][@"address"] UTF8String], 1);
    [launcher performSelector:@selector(launchMinecraft:) withObject:[tableView cellForRowAtIndexPath:indexPath]];
}

@end
