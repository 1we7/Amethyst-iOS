#import <UIKit/UIKit.h>

// Accent colour and light/dark mode chosen in Settings > Extras ("default" keeps the stock look).
void ThemeApply(void);

UIViewController *TopViewController(void);

// amethyst://launch?profile=NAME&server=ADDRESS  and  amethyst://modrinth/<type>/<slug>
void ExtrasHandleURL(NSURL *url);
void ExtrasHandleShortcut(UIApplicationShortcutItem *item);

// Long-press menu of the app icon: favourite servers and profiles.
void ExtrasUpdateShortcuts(void);

// When "Open Modrinth links" is on: offers to open a Modrinth link found in the clipboard.
void ExtrasCheckClipboard(void);
