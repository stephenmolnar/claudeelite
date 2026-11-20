#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs `tryBlock` inside an Objective-C @try/@catch so that an NSException
/// raised by a C/ObjC API (e.g. -[AVAudioNode installTapOnBus:...] during a
/// mid-flight Bluetooth format transition) is converted into a Swift-visible
/// NSError instead of aborting the process. Returns YES on clean completion.
@interface CEObjC : NSObject
+ (BOOL)catchException:(void (^)(void))tryBlock error:(NSError * _Nullable * _Nullable)error;
@end

NS_ASSUME_NONNULL_END
