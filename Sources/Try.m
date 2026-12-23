#import "Try.h"

NSException * _Nullable ChinwagTry(void (NS_NOESCAPE ^ _Nonnull block)(void)) {
    @try { block(); } @catch (NSException *e) { return e; }
    return nil;
}
