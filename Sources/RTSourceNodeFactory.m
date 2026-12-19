#import "RTSourceNodeFactory.h"

AVAudioSourceNode * _Nullable PoiseMakeRTSourceNode(
    AVAudioFormat * _Nonnull format,
    void * _Nonnull ctx,
    PoiseRTRenderFn _Nonnull renderFn
) {
    return [[AVAudioSourceNode alloc] initWithFormat:format
                                         renderBlock:^OSStatus(
        BOOL * _Nonnull isSilence,
        const AudioTimeStamp * _Nonnull timestamp,
        AVAudioFrameCount frameCount,
        AudioBufferList * _Nonnull outputData
    ) {
        (void)isSilence;
        (void)timestamp;
        return renderFn(ctx, frameCount, outputData);
    }];
}
