#import <UIKit/UIKit.h>

// Game directory of the selected profile (same computation as JavaLauncher).
NSString *ProfileCurrentGameDir(void);

// Play time, counted per profile while the game is on screen.
void PlayTimeStart(void);
NSString *PlayTimeText(NSString *profileName); // nil if never played

// Imports .jar mods, resource packs and shader packs picked in Files into the selected profile.
void ProfileImportFiles(UIViewController *from);

// Statistics (Settings > Extras): {profile: {days: {yyyy-MM-dd: seconds}, fpsSum, fpsN}}.
NSString *StatsDayKey(NSDate *date);
NSDictionary *StatsLoad(void);
void StatsReset(void);

// Copies a profile with its mods, config and settings (not its worlds) into its own game directory.
void ProfileDuplicate(NSString *name, UIViewController *from, void (^done)(void));
