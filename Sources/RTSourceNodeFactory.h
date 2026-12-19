#ifndef POISE_RT_SOURCE_NODE_FACTORY_H
#define POISE_RT_SOURCE_NODE_FACTORY_H

#import <AVFAudio/AVFAudio.h>

NS_ASSUME_NONNULL_BEGIN

typedef OSStatus (*PoiseRTRenderFn)(
    void * _Nonnull ctx,
    AVAudioFrameCount frameCount,
    AudioBufferList * _Nonnull audioBufferList
);

/// Constructs an `AVAudioSourceNode` whose render block is compiled directly by Clang,
/// capturing ONLY plain-data C pointers (`ctx` and `renderFn`) — zero Swift closure
/// reabstraction thunks, zero Swift/ObjC ARC retain/release traffic on the Core Audio RT
/// thread, zero manual ObjC Block ABI forgery, and full arm64/arm64e PAC safety.
AVAudioSourceNode * _Nullable PoiseMakeRTSourceNode(
    AVAudioFormat * _Nonnull format,
    void * _Nonnull ctx,
    PoiseRTRenderFn _Nonnull renderFn
);

NS_ASSUME_NONNULL_END

#endif /* POISE_RT_SOURCE_NODE_FACTORY_H */
