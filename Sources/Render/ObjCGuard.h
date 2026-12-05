#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs a block and catches an Objective-C exception thrown inside it, which Swift cannot: a system framework
/// that raises one (VideoToolbox's frame processor does, under conditions of its own) would otherwise end the app.
/// Returns the exception's reason, or nil when the block ran through.
FOUNDATION_EXPORT NSString * _Nullable IGLCatchingException(NS_NOESCAPE void (^block)(void));

NS_ASSUME_NONNULL_END
