#import "ObjCGuard.h"

NSString * _Nullable IGLCatchingException(NS_NOESCAPE void (^block)(void)) {
    @try {
        block();
        return nil;
    } @catch (NSException *exception) {
        return exception.reason ?: exception.name ?: @"exception";
    }
}
