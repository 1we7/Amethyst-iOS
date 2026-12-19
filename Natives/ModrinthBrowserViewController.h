// "Mods" tab: browse Modrinth and install mods, modpacks, resource packs and shaders from inside the app.
#import <UIKit/UIKit.h>

// Minecraft version and mod loader behind a profile's "lastVersionId" (nil when unknown).
// Opens a Modrinth project page (by slug or id) over the current screen.
void ModrinthOpenProject(NSString *slug, UIViewController *from);

void ModrinthResolveVersion(NSString *versionId, NSString **mc, NSString **loader);

@interface ModrinthBrowserViewController : UITableViewController <UISearchResultsUpdating>
@end
