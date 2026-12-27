#import <AudioToolbox/AudioToolbox.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, BloomState) {
  BloomStateOff, BloomStateListening, BloomStateFollowing, BloomStateWaitingToHold, BloomStateHeld, BloomStateTestChord,
  BloomStateFading
};

/// Immutable copy of what the render thread last published. Safe to read from any thread.
@interface BloomSnapshot : NSObject
@property (nonatomic, readonly) BloomState state;
@property (nonatomic, readonly) NSString *sounding;       // "G", "G/B" or "—" when nothing sounds
@property (nonatomic, readonly) NSString *soundingShape;  // capo-relative shape
@property (nonatomic, readonly) NSString *live;
@property (nonatomic, readonly) NSString *next;           // predicted chord, "—" until the song is learned
@property (nonatomic, readonly) float bpm;                // 0 when unclear
@property (nonatomic, readonly) float playing;            // how hard, 0-1 of the loudest. -1 when unknown
@property (nonatomic, readonly) NSInteger knownChords;    // learned by sound
@property (nonatomic, readonly) NSString *bestGuess;      // may be rejected, diagnostics only
@property (nonatomic, readonly) NSString *rejection;
@property (nonatomic, readonly) float score, margin, levelDb;
@property (nonatomic, readonly) BOOL clipping, rightOnly, outputAvailable, rendering;
@property (nonatomic, readonly) uint32_t eventsSent, sendErrors;
@end

/// Transparent audio effect with one MIDI output that follows the harmony of its input.
@interface BloomAudioUnit : AUAudioUnit
- (BloomSnapshot *)snapshot;
/// Keyframe's serial host queue, never the render thread.
- (void)setHostParameter:(AUParameter *)parameter value:(AUValue)value NS_SWIFT_NAME(setHostParameter(_:value:));
#if BLOOM_DEBUG_TOOLS
/// M0 routing check: asks the render thread for one second of G major on every slot that is on. Only while disarmed.
- (void)requestTestChord;
#endif
@end

NS_ASSUME_NONNULL_END
