#import "BloomAudioUnit.h"

#import <AVFoundation/AVFoundation.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <memory>
#include <vector>

#include "bloom/Kernel.h"

using bloom::Kernel;

namespace {

constexpr int kMaxChannels = 2;
constexpr double kReconcileHz = 15;
NSString *const kStateVersionKey = @"bloomStateVersion";
NSString *const kStateParamsKey = @"bloomParameters";

/// Everything the render block touches. Plain memory, so no Objective-C messaging or reference
/// counting on the audio thread.
struct RenderContext {
  Kernel kernel;
  std::atomic<void *> midiBlock{nullptr};  // AUMIDIOutputEventBlock, kept alive by the audio unit
  std::atomic<bool> bypass{false};
  std::vector<float> storage[kMaxChannels];
  AUAudioFrameCount maxFrames = 0;
  int channels = 0;
  double rate = 48000, expectedTime = 0, lastTime = -1;
  bool haveTime = false;
  std::atomic<uint32_t> renders{0};
};

struct SinkContext {
  void *block;
  int64_t clockStart;
  AUEventSampleTime hostStart;
  int64_t frames;
};

bool sendMidi(void *raw, int64_t t, const uint8_t bytes[3]) {
  const auto &c = *static_cast<const SinkContext *>(raw);
  const int64_t offset = std::clamp<int64_t>(t - c.clockStart, 0, std::max<int64_t>(0, c.frames - 1));
  __unsafe_unretained AUMIDIOutputEventBlock block = (__bridge __unsafe_unretained AUMIDIOutputEventBlock)c.block;
  return block(c.hostStart + offset, 0, 3, bytes) == noErr;
}

OSStatus render(RenderContext &c, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, AUAudioFrameCount frames,
                AudioBufferList *output, const AURenderEvent *events, __unsafe_unretained AURenderPullInputBlock pull) {
  if (frames > c.maxFrames) return kAudioUnitErr_TooManyFramesToProcess;
  const int channels = c.channels;
  if (int(output->mNumberBuffers) < channels) return kAudioUnitErr_FormatNotSupported;

  struct { UInt32 count; AudioBuffer buffers[kMaxChannels]; } input;
  input.count = UInt32(channels);
  for (int i = 0; i < channels; ++i) input.buffers[i] = {1, UInt32(frames * sizeof(float)), c.storage[i].data()};
  auto *inputList = reinterpret_cast<AudioBufferList *>(&input);

  AudioUnitRenderActionFlags pullFlags = 0;
  const OSStatus status = pull ? pull(&pullFlags, ts, frames, 0, inputList) : kAudioUnitErr_NoConnection;
  const bool silent = status != noErr || (pullFlags & kAudioUnitRenderAction_OutputIsSilence);

  const bool timeValid = ts->mFlags & kAudioTimeStampSampleTimeValid;
  const double now = timeValid ? ts->mSampleTime : c.expectedTime;
  // Some hosts repeat a timestamp while stopped, so only a real jump counts.
  const bool jump = c.haveTime && timeValid && now != c.lastTime && std::fabs(now - c.expectedTime) > 0.1 * c.rate;
  c.haveTime = true;
  c.lastTime = now;
  c.expectedTime = now + frames;

  SinkContext sink{c.midiBlock.load(std::memory_order_acquire), c.kernel.clock(), AUEventSampleTime(now), int64_t(frames)};
  c.kernel.begin(sink.block ? bloom::MidiSink{&sink, sendMidi} : bloom::MidiSink{}, jump);
  if (c.bypass.load(std::memory_order_relaxed)) c.kernel.bypass();

  const float *left = silent ? nullptr : static_cast<const float *>(input.buffers[0].mData);
  const float *right = silent || channels < 2 ? nullptr : static_cast<const float *>(input.buffers[1].mData);
  int done = 0;
  const auto advance = [&](int to) {
    if (to <= done) return;
    c.kernel.process(left ? left + done : nullptr, right ? right + done : nullptr, to - done);
    done = to;
  };
  for (const AURenderEvent *e = events; e; e = e->head.next) {
    if (e->head.eventType != AURenderEventParameter && e->head.eventType != AURenderEventParameterRamp) continue;
    advance(int(std::clamp<int64_t>(e->head.eventSampleTime - AUEventSampleTime(now), done, frames)));
    c.kernel.applyParam(int(e->parameter.parameterAddress), e->parameter.value);
  }
  advance(int(frames));
  c.kernel.end();
  c.renders.fetch_add(1, std::memory_order_relaxed);

  // Timers and note-offs have run even when the input failed. The dry path reports the error.
  if (status != noErr) return status;
  for (int i = 0; i < channels; ++i) {
    AudioBuffer &out = output->mBuffers[i];
    if (!out.mData) out.mData = input.buffers[i].mData;
    else if (out.mData != input.buffers[i].mData) std::memcpy(out.mData, input.buffers[i].mData, frames * sizeof(float));
    out.mDataByteSize = UInt32(frames * sizeof(float));
  }
  if (pullFlags & kAudioUnitRenderAction_OutputIsSilence) *flags |= kAudioUnitRenderAction_OutputIsSilence;
  return noErr;
}

NSString *name(bloom::Chord c, int bass = -1) {
  char text[8];
  bloom::chordName(c, text);
  if (!c.valid() || bass < 0) return @(text);
  char low[8];
  bloom::chordName({int8_t(bass), bloom::Quality::Major}, low);
  return [NSString stringWithFormat:@"%@/%@", @(text), @(low)];
}

}  // namespace

@interface BloomSnapshot ()
- (instancetype)initWithStatus:(const bloom::Status &)s capo:(int)capo output:(BOOL)output rendering:(BOOL)rendering;
@end

@implementation BloomSnapshot
- (instancetype)initWithStatus:(const bloom::Status &)s capo:(int)capo output:(BOOL)output rendering:(BOOL)rendering {
  if ((self = [super init])) {
    _state = BloomState(int(s.state));
    // The routing test sounds G without any accepted harmony.
    const bloom::Chord sounding = s.state == bloom::State::TestChord ? bloom::Chord{7, bloom::Quality::Major} : s.sounding;
    _sounding = name(sounding, s.bass);
    _soundingShape = name(bloom::shapeForCapo(sounding, capo), s.bass < 0 ? -1 : (s.bass - capo + 12) % 12);
    _live = name(s.live);
    _bestGuess = name(s.best);
    _next = name(s.next);
    _bpm = s.bpm;
    _playing = s.level;
    _knownChords = s.known;
    static NSString *const reasons[] = {@"Accepted", @"Below gate", @"Noise or scratch", @"No clear third", @"Weak match", @"Ambiguous"};
    _rejection = reasons[int(s.reject)];
    _score = s.score; _margin = s.margin; _levelDb = s.rmsDb;
    _clipping = s.clipping; _rightOnly = s.rightOnly;
    _outputAvailable = output; _rendering = rendering;
    _eventsSent = s.eventsSent; _sendErrors = s.sendErrors;
  }
  return self;
}
@end

@implementation BloomAudioUnit {
  std::shared_ptr<RenderContext> _context;
  AUAudioUnitBus *_inputBus, *_outputBus;
  AUAudioUnitBusArray *_inputBusses, *_outputBusses;
  AUParameterTree *_tree;
  // Every block the host has supplied. The render thread may still be inside an old one, so they
  // are only released with the audio unit.
  NSMutableArray *_midiBlocks;
  dispatch_source_t _reconcile;
  uint32_t _rendersSeen;
  CFAbsoluteTime _renderSeenAt;
}

- (instancetype)initWithComponentDescription:(AudioComponentDescription)description
                                     options:(AudioComponentInstantiationOptions)options
                                       error:(NSError **)outError {
  if (!(self = [super initWithComponentDescription:description options:options error:outError])) return nil;
  _context = std::make_shared<RenderContext>();
  _midiBlocks = [NSMutableArray array];

  AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:48000 channels:2];
  _inputBus = [[AUAudioUnitBus alloc] initWithFormat:format error:outError];
  _outputBus = [[AUAudioUnitBus alloc] initWithFormat:format error:outError];
  if (!_inputBus || !_outputBus) return nil;
  _inputBus.maximumChannelCount = _outputBus.maximumChannelCount = kMaxChannels;
  _inputBusses = [[AUAudioUnitBusArray alloc] initWithAudioUnit:self busType:AUAudioUnitBusTypeInput busses:@[ _inputBus ]];
  _outputBusses = [[AUAudioUnitBusArray alloc] initWithAudioUnit:self busType:AUAudioUnitBusTypeOutput busses:@[ _outputBus ]];
  self.maximumFramesToRender = 4096;
  [self buildParameterTree];
  return self;
}

- (void)dealloc {
  if (_reconcile) dispatch_source_cancel(_reconcile);
}

- (void)buildParameterTree {
  NSArray *keys = @[ @"Auto", @"C", @"D♭", @"D", @"E♭", @"E", @"F", @"G♭", @"G", @"A♭", @"A", @"B♭", @"B" ];
  NSArray *follow = @[ @"When sure", @"Fast", @"On the beat" ];
  NSArray *entries = @[ @"Auto", @"At once", @"On the beat" ];
  NSArray *swells = @[ @"Expression (CC 11)", @"Volume (CC 7)", @"Mod wheel (CC 1)", @"Brightness (CC 74)" ];
  NSArray *endings = @[ @"Follow my hands", @"Always fade", @"Stop" ];
  NSArray *basses = @[ @"Root", @"My lowest note" ];
  NSArray *styles = @[ @"Simple", @"With strums", @"Eighths", @"Arpeggio", @"Fast arpeggio", @"Moving line" ];
  struct Def { int id; NSString *identifier, *title; AudioUnitParameterUnit unit; NSArray *strings; };
  std::vector<Def> defs = {
      {bloom::kEnable, @"enable", @"Enable", kAudioUnitParameterUnit_Boolean, nil},
      {bloom::kHold, @"hold", @"Hold", kAudioUnitParameterUnit_Boolean, nil},
      {bloom::kPanic, @"panic", @"Panic", kAudioUnitParameterUnit_Boolean, nil},
      {bloom::kKey, @"key", @"Key", kAudioUnitParameterUnit_Indexed, keys},
      {bloom::kCapo, @"capo", @"Capo", kAudioUnitParameterUnit_Indexed, nil},
      {bloom::kGate, @"gate", @"Gate", kAudioUnitParameterUnit_Decibels, nil},
      {bloom::kConfirmation, @"confirmation", @"Confirmation", kAudioUnitParameterUnit_Milliseconds, nil},
      {bloom::kSilenceRelease, @"silenceRelease", @"Silence release", kAudioUnitParameterUnit_Milliseconds, nil},
      {bloom::kChannel, @"midiChannel", @"Slot 1 channel", kAudioUnitParameterUnit_Indexed, nil},
      {bloom::kVelocity, @"velocity", @"Slot 1 velocity", kAudioUnitParameterUnit_Indexed, nil},
      {bloom::kBendRange, @"bendRange", @"Steel bend range", kAudioUnitParameterUnit_RelativeSemiTones, nil},
      {bloom::kFollow, @"follow", @"Chord changes", kAudioUnitParameterUnit_Indexed, follow},
      {bloom::kTempo, @"tempo", @"Tempo", kAudioUnitParameterUnit_BPM, nil},
      {bloom::kDynamics, @"dynamics", @"Dynamics", kAudioUnitParameterUnit_Percent, nil},
      {bloom::kSwell, @"swell", @"Swell with", kAudioUnitParameterUnit_Indexed, swells},
      {bloom::kEnding, @"ending", @"Endings", kAudioUnitParameterUnit_Indexed, endings},
      {bloom::kFade, @"fade", @"Fade time", kAudioUnitParameterUnit_Seconds, nil},
      {bloom::kBassNote, @"bassNote", @"Bass plays", kAudioUnitParameterUnit_Indexed, basses},
  };
  NSArray *parts = @[ @"Pad", @"Strings", @"Synth", @"Steel", @"Bass" ];
  for (int s = 0; s < bloom::kSlots; ++s) {
    NSString *id = [NSString stringWithFormat:@"slot%d", s + 1], *title = [NSString stringWithFormat:@"Slot %d", s + 1];
    defs.push_back({bloom::onParam(s), [id stringByAppendingString:@"On"], title, kAudioUnitParameterUnit_Boolean, nil});
    defs.push_back({bloom::partParam(s), [id stringByAppendingString:@"Part"], [title stringByAppendingString:@" part"], kAudioUnitParameterUnit_Indexed, parts});
    defs.push_back({bloom::entryParam(s), [id stringByAppendingString:@"Entry"], [title stringByAppendingString:@" late chords"], kAudioUnitParameterUnit_Indexed, entries});
    defs.push_back({bloom::styleParam(s), [id stringByAppendingString:@"Style"], [title stringByAppendingString:@" style"], kAudioUnitParameterUnit_Indexed, styles});
    if (s == 0) continue;  // slot 1 uses the original channel and velocity
    defs.push_back({bloom::channelParam(s), [id stringByAppendingString:@"Channel"], [title stringByAppendingString:@" channel"], kAudioUnitParameterUnit_Indexed, nil});
    defs.push_back({bloom::velocityParam(s), [id stringByAppendingString:@"Velocity"], [title stringByAppendingString:@" velocity"], kAudioUnitParameterUnit_Indexed, nil});
  }
  NSMutableArray *parameters = [NSMutableArray array];
  for (const Def &d : defs) {
    const bloom::ParamSpec spec = bloom::paramSpec(d.id);
    AUParameter *p = [AUParameterTree createParameterWithIdentifier:d.identifier name:d.title address:AUParameterAddress(d.id)
                                                                min:spec.min max:spec.max unit:d.unit unitName:nil
                                                              flags:kAudioUnitParameterFlag_IsReadable | kAudioUnitParameterFlag_IsWritable
                                                       valueStrings:d.strings dependentParameters:nil];
    p.value = spec.def;
    [parameters addObject:p];
  }
  _tree = [AUParameterTree createTreeWithChildren:parameters];

  const std::shared_ptr<RenderContext> context = _context;
  _tree.implementorValueObserver = ^(AUParameter *p, AUValue v) { context->kernel.postParam(int(p.address), v); };
  _tree.implementorValueProvider = ^AUValue(AUParameter *p) {
    return p.address >= bloom::kEnable && p.address < bloom::kParamEnd ? context->kernel.latestParam(int(p.address)) : 0;
  };
  _tree.implementorStringFromValueCallback = ^NSString *(AUParameter *p, const AUValue *valuePtr) {
    const float v = bloom::sanitizeParam(int(p.address), valuePtr ? *valuePtr : p.value);
    if (p.address >= bloom::kSlotOn && p.address < bloom::kSlotPart) return v >= 0.5f ? @"On" : @"Off";
    if (p.address >= bloom::kSlotPart && p.address < bloom::kSlotChannel) return parts[NSUInteger(v)];
    if (p.address >= bloom::kSlotEntry && p.address < bloom::kSlotEntry + bloom::kSlots) return entries[NSUInteger(v)];
    if (p.address >= bloom::kSlotStyle && p.address < bloom::kSlotStyle + bloom::kSlots) return styles[NSUInteger(v)];
    switch (p.address) {
      case bloom::kDynamics: return v == 0 ? @"Off" : [NSString stringWithFormat:@"%.0f %%", v];
      case bloom::kSwell: return swells[NSUInteger(v)];
      case bloom::kEnding: return endings[NSUInteger(v)];
      case bloom::kFade: return [NSString stringWithFormat:@"%g s", std::round(v * 10) / 10];
      case bloom::kBassNote: return basses[NSUInteger(v)];
      case bloom::kTempo: return v == 0 ? @"Learned" : [NSString stringWithFormat:@"%g BPM", std::round(v * 10) / 10];
      case bloom::kEnable: case bloom::kHold: return v >= 0.5f ? @"On" : @"Off";
      case bloom::kPanic: return v >= 0.5f ? @"Panic" : @"Ready";
      case bloom::kKey: return keys[NSUInteger(v)];
      case bloom::kCapo: return v == 0 ? @"No capo" : [NSString stringWithFormat:@"Fret %d", int(v)];
      case bloom::kGate: return [NSString stringWithFormat:@"%.0f dBFS", v];
      case bloom::kConfirmation: case bloom::kSilenceRelease: return [NSString stringWithFormat:@"%.0f ms", v];
      case bloom::kFollow: return follow[NSUInteger(v)];
      case bloom::kBendRange: return [NSString stringWithFormat:@"±%d semitones", int(v)];
      default: return [NSString stringWithFormat:@"%d", int(v)];
    }
  };
}

- (AUParameterTree *)parameterTree { return _tree; }
- (AUAudioUnitBusArray *)inputBusses { return _inputBusses; }
- (AUAudioUnitBusArray *)outputBusses { return _outputBusses; }
- (NSArray<NSNumber *> *)channelCapabilities { return @[ @1, @1, @2, @2 ]; }
- (BOOL)canProcessInPlace { return YES; }
- (NSTimeInterval)latency { return 0; }
- (NSArray<NSString *> *)MIDIOutputNames { return @[ @"Bloom Chords" ]; }

- (void)setMIDIOutputEventBlock:(AUMIDIOutputEventBlock)block {
  [super setMIDIOutputEventBlock:block];
  [self publishMIDIBlock:block];
}

- (void)publishMIDIBlock:(AUMIDIOutputEventBlock)block {
  @synchronized(_midiBlocks) {
    id copied = [block copy];
    if (copied && ![_midiBlocks containsObject:copied]) [_midiBlocks addObject:copied];
    _context->midiBlock.store((__bridge void *)copied, std::memory_order_release);
  }
}

- (BOOL)shouldBypassEffect { return _context->bypass; }
- (void)setShouldBypassEffect:(BOOL)bypass { _context->bypass = bypass; }

- (BOOL)allocateRenderResourcesAndReturnError:(NSError **)outError {
  AVAudioFormat *in = _inputBus.format, *out = _outputBus.format;
  if (in.channelCount != out.channelCount || in.channelCount < 1 || in.channelCount > kMaxChannels ||
      in.sampleRate != out.sampleRate || in.sampleRate < 8000 || in.commonFormat != AVAudioPCMFormatFloat32) {
    if (outError) *outError = [NSError errorWithDomain:NSOSStatusErrorDomain code:kAudioUnitErr_FormatNotSupported userInfo:nil];
    return NO;
  }
  if (![super allocateRenderResourcesAndReturnError:outError]) return NO;
  RenderContext &c = *_context;
  c.channels = int(in.channelCount);
  c.maxFrames = self.maximumFramesToRender;
  for (auto &s : c.storage) s.assign(c.maxFrames, 0.f);
  c.rate = in.sampleRate;
  c.haveTime = false;
  // Starts disarmed. Notes from before a reallocation are released on the first render.
  c.kernel.prepare(c.rate);
  if (self.MIDIOutputEventBlock) [self publishMIDIBlock:self.MIDIOutputEventBlock];
  [self startReconciling];
  return YES;
}

- (void)deallocateRenderResources {
  // Not a render call, so no MIDI here. The ledger survives for the next first render.
  if (_reconcile) { dispatch_source_cancel(_reconcile); _reconcile = nil; }
  [super deallocateRenderResources];
}

- (void)reset {
  [super reset];
  _context->kernel.postReset();
}

- (AUInternalRenderBlock)internalRenderBlock {
  RenderContext *context = _context.get();
  return ^OSStatus(AudioUnitRenderActionFlags *flags, const AudioTimeStamp *timestamp, AUAudioFrameCount frames, NSInteger,
                   AudioBufferList *output, const AURenderEvent *events, AURenderPullInputBlock pull) {
    return render(*context, flags, timestamp, frames, output, events, pull);
  };
}

#pragma mark - Control readback

// After Panic, a channel change or a restore, the engine is off while the host still shows
// Enable at 1. Write the truth back so host UI and toggle mappings agree. Runs without the view.
- (void)startReconciling {
  if (_reconcile) return;
  _reconcile = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
  dispatch_source_set_timer(_reconcile, DISPATCH_TIME_NOW, uint64_t(NSEC_PER_SEC / kReconcileHz), NSEC_PER_MSEC * 10);
  __weak BloomAudioUnit *weakSelf = self;
  dispatch_source_set_event_handler(_reconcile, ^{ [weakSelf reconcileControls]; });
  dispatch_resume(_reconcile);
}

// Keyframe changes cues on a host queue. A fresh press must not land between
// the timer's status check and its write-back. Neither path runs in render().
- (void)setHostParameter:(AUParameter *)parameter value:(AUValue)value {
  @synchronized(_tree) {
    if (parameter.value != value) [parameter setValue:value originator:nil];
  }
}

- (void)reconcileControls {
  @synchronized(_tree) {
    const bloom::Status s = _context->kernel.status();
    if (!s.caughtUp) return;  // a press is still on its way to the render thread
    const auto lower = [&](int id) {
      if (_context->kernel.latestParam(id) >= 0.5f) [_tree parameterWithAddress:AUParameterAddress(id)].value = 0;
    };
    lower(bloom::kPanic);
    if (!s.armed) { lower(bloom::kEnable); lower(bloom::kHold); }
  }
}

#pragma mark - State

- (NSDictionary<NSString *, id> *)fullState {
  NSMutableDictionary *state = [[super fullState] mutableCopy] ?: [NSMutableDictionary dictionary];
  // The framework's own blob would include Enable, Hold and Panic.
  [state removeObjectForKey:@(kAUPresetDataKey)];
  NSMutableDictionary *values = [NSMutableDictionary dictionary];
  for (int id = bloom::kKey; id < bloom::kParamEnd; ++id) values[@(id).stringValue] = @(_context->kernel.latestParam(id));
  state[kStateVersionKey] = @1;
  state[kStateParamsKey] = values;
  return state;
}

- (void)setFullState:(NSDictionary<NSString *, id> *)state {
  // Missing or malformed fields take their defaults and unknown ones are ignored.
  id values = [state isKindOfClass:NSDictionary.class] ? state[kStateParamsKey] : nil;
  if (![values isKindOfClass:NSDictionary.class]) values = @{};
  for (int id = bloom::kKey; id < bloom::kParamEnd; ++id) {
    NSNumber *n = values[@(id).stringValue];
    const float v = [n isKindOfClass:NSNumber.class] ? n.floatValue : bloom::paramSpec(id).def;
    [_tree parameterWithAddress:AUParameterAddress(id)].value = bloom::sanitizeParam(id, v);
  }
  for (int id : {bloom::kEnable, bloom::kHold, bloom::kPanic}) [_tree parameterWithAddress:AUParameterAddress(id)].value = 0;
  _context->kernel.postReset();
}

#pragma mark - UI

- (BloomSnapshot *)snapshot {
  const uint32_t renders = _context->renders;
  const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
  if (renders != _rendersSeen) { _rendersSeen = renders; _renderSeenAt = now; }
  return [[BloomSnapshot alloc] initWithStatus:_context->kernel.status()
                                          capo:int(_context->kernel.latestParam(bloom::kCapo))
                                        output:_context->midiBlock.load() != nullptr
                                     rendering:now - _renderSeenAt < 0.5];
}

#if BLOOM_DEBUG_TOOLS
- (void)requestTestChord { _context->kernel.postTestChord(); }
#endif

@end
