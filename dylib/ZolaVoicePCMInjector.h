#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface ZVPCMInjector : NSObject

/// Install all pure objc/runtime.h audio & VoiceBoard hooks (safe to call repeatedly).
+ (BOOL)installHooks;

/// Whether a voice pack is currently armed, injecting, bursting, or awaiting send completion.
+ (BOOL)isVoicePackSendInProgress;

/// Decode audio file at filePath off the main thread into 48kHz Mono Float32 PCM,
/// arm one-shot injection, and optionally auto-trigger native VoiceBoard recording + burst send.
/// Completion is always invoked on the main thread:
///   - autoTriggered == YES: native recording started automatically (no manual hold needed).
///   - autoTriggered == NO && error == nil: voice pack is armed; user may short-press native mic button.
///   - error != nil: decode/preparation failed.
+ (void)prepareAndSendVoicePackAtURL:(NSURL *)fileURL
                      chatController:(nullable UIViewController *)chatController
                          completion:(void (^)(BOOL autoTriggered, NSString * _Nullable errorMessage))completion;

/// Cancel any armed voice pack and immediately restore native microphone capture.
+ (void)cancelAndReset;

@end

NS_ASSUME_NONNULL_END
