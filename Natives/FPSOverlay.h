// Debug overlay: FPS, 1% low, 0.1% low and frame time, measured from the frames the game presents.
#import <UIKit/UIKit.h>

@interface FPSOverlay : NSObject
/// Starts counting frames and shows a small label in `parent` (top-left). Safe to call once per game launch.
+ (void)startInView:(UIView *)parent;
+ (void)stop;
+ (void)watchHeatInView:(UIView *)parent; // small 2 s notice when the iPhone gets hot
@end
