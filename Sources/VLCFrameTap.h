#import <Foundation/Foundation.h>
#import <MobileVLCKit/MobileVLCKit.h>

NS_ASSUME_NONNULL_BEGIN
/// Receives decoded frames (RGBA) from VLC at the moment they are due on screen.
@interface VLCFrameTap : NSObject
/// Called on VLC's video thread. The pointer is only valid during the call.
@property (nonatomic, copy, nullable) void (^onFrame)(const void *pixels, int width, int height, int stride);
/// YES if this VLC build exposes frame access.
+ (BOOL)isAvailable;
/// Must be called before play. Returns NO if this VLC build doesn't expose frame access.
- (BOOL)attachToPlayer:(VLCMediaPlayer *)player;
@end
NS_ASSUME_NONNULL_END
