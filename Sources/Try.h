#import <Foundation/Foundation.h>

/// Runs the block and returns the NSException it raised, or nil if it raised none.
/// Swift cannot catch an NSException, and an uncaught one ends the app. AVAudioEngine raises
/// them (for example from installTap while a Bluetooth headset is still connecting).
NSException * _Nullable ChinwagTry(void (NS_NOESCAPE ^ _Nonnull block)(void));
