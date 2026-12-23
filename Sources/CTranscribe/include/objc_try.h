// Runs a block and hands back the reason when it raised an Objective-C exception, which Swift can't catch.
// AVAudioEngine raises one when the microphone's format changes while an engine is being put together (FaceTime
// starting a call, a headset changing mode): VeloDive quit over that until 23 Dec 2026.
#pragma once
#ifdef __OBJC__
#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSString *_Nullable VDCatch(void (NS_NOESCAPE ^block)(void));
NS_ASSUME_NONNULL_END
#endif
