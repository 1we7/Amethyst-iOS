#import <UIKit/UIKit.h>

// Game directory of the selected profile (same computation as JavaLauncher).
NSString *ProfileCurrentGameDir(void);

// Play time, counted per profile while the game is on screen.
void PlayTimeStart(void);
NSString *PlayTimeText(NSString *profileName); // nil if never played

// Copies a profile with its mods, config and settings (not its worlds) into its own game directory.
void ProfileDuplicate(NSString *name, UIViewController *from, void (^done)(void));
