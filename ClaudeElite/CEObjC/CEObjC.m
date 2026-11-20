#import "CEObjC.h"

@implementation CEObjC
+ (BOOL)catchException:(void (^)(void))tryBlock error:(NSError * _Nullable *)error {
    @try {
        tryBlock();
        return YES;
    } @catch (NSException *exception) {
        if (error) {
            *error = [NSError errorWithDomain:(exception.name ?: @"CEObjCException")
                                         code:0
                                     userInfo:@{ NSLocalizedDescriptionKey: (exception.reason ?: @"") }];
        }
        return NO;
    }
}
@end
