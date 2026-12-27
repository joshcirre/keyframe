#import <AVFoundation/AVFoundation.h>
#import "BloomAudioUnit.h"

NS_ASSUME_NONNULL_BEGIN

/// Single control thread, single real-time audio thread. All layers are
/// interleaved signed 16-bit stereo at 44.1 kHz with the same frame count.
@interface KFStageDeck : NSObject
- (AVAudioSourceNode *)makeSource;
- (BOOL)openOutput:(NSString *)uid;
@property (nonatomic, readonly) BOOL outputRunning;
- (void)closeOutput;
- (BOOL)queue:(NSArray<NSData *> *)layers levels:(NSArray<NSNumber *> *)levels
         pans:(NSArray<NSNumber *> *)pans fade:(double)seconds align:(BOOL)align;
- (void)adjust:(NSArray<NSNumber *> *)levels;
- (void)silence;
@property (nonatomic, readonly) NSUInteger playhead;
@end

/// Routes a channelized Bloom output and one optional controller to a fixed
/// bank of prepared instruments. Slots 1–6 are Bloom, 0 is keyboard, -1 is off.
@interface KFStageRouter : NSObject
- (nullable instancetype)initWithUnits:(NSArray<AUAudioUnit *> *)units;
@property (nonatomic, readonly) AUMIDIOutputEventBlock output;
@property (nonatomic, readonly) AUHostMusicalContextBlock context;
@property (nonatomic, readonly) AUHostTransportStateBlock transport;
- (AVAudioSourceNode *)makeClock:(double)rate NS_SWIFT_NAME(makeClock(rate:));
@property (nonatomic, readonly) uint32_t attacks;
- (void)route:(NSInteger)index slot:(NSInteger)slot transpose:(NSInteger)semitones;
- (void)clock:(NSInteger)bpm numerator:(NSInteger)top denominator:(NSInteger)bottom restart:(BOOL)restart;
- (void)keyboard:(uint8_t)status first:(uint8_t)a second:(uint8_t)b;
- (BOOL)attachKeyboard:(uint32_t)endpoint;
- (void)detachKeyboard;
- (void)releaseKeys;
- (void)panic;
@end

NS_ASSUME_NONNULL_END
