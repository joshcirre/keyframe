// Shared value types. Everything in Core is portable C++17 with no Apple dependencies.
#pragma once
#include <cstdint>

namespace bloom {

enum class Quality : uint8_t { Major, Minor };

/// A major or minor triad at sounding (concert) pitch. root is 0-11 with C = 0, or -1 for none.
struct Chord {
  int8_t root = -1;
  Quality quality = Quality::Major;

  bool valid() const { return root >= 0; }
  int index() const { return root < 0 ? -1 : root + (quality == Quality::Minor ? 12 : 0); }
  static Chord fromIndex(int i) {
    if (i < 0 || i > 23) return {};
    return {int8_t(i % 12), i >= 12 ? Quality::Minor : Quality::Major};
  }
  bool operator==(const Chord& o) const { return index() == o.index(); }
  bool operator!=(const Chord& o) const { return !(*this == o); }
};

/// What a slot plays. Persisted by hosts as a parameter value: never renumber, only append.
enum Part : int { kPad, kStrings, kSynth, kSteel, kBass, kParts };

constexpr int kSlots = 6;

/// AU parameter addresses. These are persisted by hosts: never renumber, only append.
/// kChannel and kVelocity belong to slot 0. They are older than the other slots.
enum ParamID : int {
  kEnable = 1, kHold, kPanic, kKey, kCapo, kGate, kConfirmation, kSilenceRelease, kChannel, kVelocity,
  kSlotOn = 11,        // 11-16, one per slot
  kSlotPart = 17,      // 17-22, one per slot
  kSlotChannel = 23,   // 23-27, slots 1-5
  kSlotVelocity = 28,  // 28-32, slots 1-5
  kBendRange = 33,
  kFollow = 34,
  kTempo = 35,         // beats per minute, or 0 to learn it
  kSlotEntry = 36,     // 36-41, one per slot
  kDynamics = 42,      // percent
  kSwell = 43,         // the controller that carries it, see Swell
  kEnding = 44,
  kFade = 45,          // seconds
  kBassNote = 46,      // 0: always the root, 1: the bass note that is played
  kSlotStyle = 47,     // 47-52, one per slot
  kParamEnd = kSlotStyle + kSlots
};

/// How early to change chords. Values are persisted.
enum FollowMode : int { kFollowHeard, kFollowFast, kFollowOnBeat, kFollowModes };

/// When a slot plays a chord that was recognized after its strum. Auto depends on the part.
/// Values are persisted.
enum Entry : int { kEntryAuto, kEntryAtOnce, kEntryOnBeat, kEntries };

/// How a slot plays its notes. Values are persisted. Steel only has Simple, and Line is for pads and
/// strings. The tempo-based ones follow the strums while no tempo is known.
enum Style : int {
  kStyleSimple,     // held, or for a synth a pulse on each strum
  kStyleStrums,     // struck again with the strums on the beat and the pushes between beats
  kStyleEighths, kStyleArpeggio, kStyleFastArpeggio,
  kStyleLine,       // held, while the top note moves every two beats
  kStyles
};
/// The MIDI controller that carries dynamics to held parts. Values are persisted.
enum Swell : int { kSwellExpression, kSwellVolume, kSwellMod, kSwellBrightness, kSwells };
/// What happens when the guitar stops. Values are persisted.
enum Ending : int {
  kEndingFollow,  // fade when the chord rings out, stop when it is choked
  kEndingFade,    // always fade
  kEndingCut,     // stop after the silence release time
  kEndings
};
constexpr float kMinTempo = 20, kMaxTempo = 300;

inline int entryParam(int slot) { return kSlotEntry + slot; }
inline int styleParam(int slot) { return kSlotStyle + slot; }
inline int onParam(int slot) { return kSlotOn + slot; }
inline int partParam(int slot) { return kSlotPart + slot; }
inline int channelParam(int slot) { return slot == 0 ? int(kChannel) : kSlotChannel + slot - 1; }
inline int velocityParam(int slot) { return slot == 0 ? int(kVelocity) : kSlotVelocity + slot - 1; }

struct ParamSpec { float min, max, def; bool integral; };

/// Domain and default for each address (section 4 of the PRD). Only slot 0 starts on, as a pad, so
/// that older sessions sound the same.
inline ParamSpec paramSpec(int id) {
  switch (id) {
    case kEnable: case kHold: case kPanic: return {0, 1, 0, true};
    case kKey: return {0, 12, 8, true};  // 0 auto, 1 = C ... 8 = G
    case kCapo: return {0, 11, 0, true};
    case kGate: return {-80, -25, -55, false};
    case kConfirmation: return {30, 250, 70, false};
    case kSilenceRelease: return {200, 3000, 750, false};
    case kChannel: return {1, 16, 1, true};
    case kVelocity: return {1, 127, 64, true};
    case kFollow: return {0, kFollowModes - 1, kFollowOnBeat, true};
    case kTempo: return {0, kMaxTempo, 0, false};
    case kBendRange: return {2, 48, 2, true};
    case kDynamics: return {0, 100, 60, true};
    case kSwell: return {0, kSwells - 1, kSwellExpression, true};
    case kEnding: return {0, kEndings - 1, kEndingFollow, true};
    case kFade: return {1, 20, 4, false};
    case kBassNote: return {0, 1, 1, true};
    default: break;
  }
  if (id >= kSlotOn && id < kSlotOn + kSlots) return {0, 1, id == kSlotOn ? 1.f : 0.f, true};
  if (id >= kSlotPart && id < kSlotPart + kSlots) {
    constexpr int parts[kSlots] = {kPad, kStrings, kSynth, kSteel, kBass, kPad};
    return {0, kParts - 1, float(parts[id - kSlotPart]), true};
  }
  if (id >= kSlotChannel && id < kSlotVelocity) return {1, 16, float(id - kSlotChannel + 2), true};
  if (id >= kSlotVelocity && id < kBendRange) return {1, 127, 64, true};
  if (id >= kSlotEntry && id < kSlotEntry + kSlots) return {0, kEntries - 1, kEntryAuto, true};
  if (id >= kSlotStyle && id < kSlotStyle + kSlots) return {0, kStyles - 1, kStyleSimple, true};
  return {0, 0, 0, false};
}

/// Clamp to the domain. Non-finite values fall back to the default.
float sanitizeParam(int id, float value);

enum class Reject : uint8_t { None, BelowGate, NotTonal, NoThird, LowScore, Ambiguous };

/// One analysis hop. `chord` is only set when the frame is credible.
struct Evidence {
  Chord chord;
  Chord best;       // top-ranked template even when rejected, for diagnostics
  Chord runnerUp;
  float score = 0;  // relative score, not a calibrated probability
  float margin = 0;
  float tonality = 0;
  float rmsDb = -120;
  Reject reject = Reject::BelowGate;
  int bass = -1;       // MIDI note of the lowest string that sounds, -1 when unclear
  float bassAmp = 0;   // and its strength
  bool strum = false;  // a new pick attack landed in this hop, pitched or not
  Chord hint;          // from SongMemory: earlier than `chord` can know, checked against it later
  int hintBass = -1;   // the bass note that belongs to `hint`, -1 for its root
  bool turn = false;   // the chord may be changing about now, but it is not known to what
  float level = -1;    // how hard the guitar is played, 0-1 of its loudest. -1 when unknown
  float strike = -1;   // the same for the latest strum alone
  bool choked = false; // the strings were stopped by hand and have been silent since
  float bpm = 0;       // set or learned tempo, 0 when unknown
};

/// Writes "C", "F♯", "B♭m", ... or "—". Buffer needs 8 bytes.
void chordName(Chord c, char out[8]);
/// Accepts "Bb", "F#m", "Em". Extensions are not parsed. Returns an invalid chord on failure.
Chord parseChord(const char* text);
/// Fretted shape for a sounding chord. Display only: never feeds MIDI.
inline Chord shapeForCapo(Chord c, int capo) {
  if (c.valid()) c.root = int8_t(((c.root - capo) % 12 + 12) % 12);
  return c;
}

}  // namespace bloom
