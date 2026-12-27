// Musical state machine and MIDI ownership. Takes per-hop evidence plus control edges, all stamped
// with a monotonic sample clock, and emits note changes. No allocation, locks or I/O.
#pragma once
#include <cstdint>
#include "bloom/Ledger.h"
#include "bloom/Types.h"
#include "bloom/Voicing.h"

namespace bloom {

enum class State : uint8_t { Off, Listening, Following, WaitingToHold, Held, TestChord, Fading };

class Engine {
 public:
  Engine();

  /// New stream or rate. Disarms and drops analysis, but keeps owned notes so that their
  /// note-offs go out on the next render that has a sink.
  void prepare(double sampleRate);

  void setSink(MidiSink sink) { sink_ = sink; }
  void setParam(int id, float value, int64_t t);
  void onEvidence(const Evidence& e, int64_t t);
  /// Plays what is due on the beat. Call at nextTick(), or later if that is not possible.
  void tick(int64_t t);
  int64_t nextTick() const { return running_ ? int64_t(tick_ + 0.999) : INT64_MAX / 2; }
  void panic(int64_t t);
  /// Flush and require a new Enable press, e.g. bypass, session restore or host reset.
  void disarm(int64_t t);
  /// Drop analysis after a time discontinuity. Sounding notes stay under their normal timeouts.
  void invalidateAnalysis();
  /// M0 routing check: G major for one second on every slot that is on. Ignored while armed.
  void testChord(int64_t t);
  /// Sends note-offs left over from a period without a sink.
  void flushPending(int64_t t) { sync(t); }

  /// True once after anything that makes buffered audio stale.
  bool takeDetectorReset() { const bool r = detectorReset_; detectorReset_ = false; return r; }

  State state() const;
  bool armed() const { return armed_; }
  /// Accepted harmony, or none when nothing is sounding.
  Chord sounding() const { return accepted_; }
  /// Current live candidate, tracked in every state including Hold and Off.
  Chord live() const { return cand_; }
  /// The live candidate when it is confirmed and current, i.e. what the detector is sure of.
  Chord heard(int64_t t) const { return confirmed_ && above_ && candSupport_ == t ? cand_ : Chord{}; }
  /// Pitch class of the bass note that is being played on the guitar, -1 when it is the root or unclear.
  int heardBass() const;
  /// The same for the bass part.
  int bassNote() const { return accepted_.valid() ? bassPlayed_ : -1; }
  /// True while a hinted chord is sounding that the detector has not yet confirmed or refuted.
  bool unverified(int64_t t) const { return t < hintUntil_; }
  /// Current notes of a slot. Empty for a steel slot that is off. A steel slot reports the
  /// key it struck, which sounds bent.
  const Voicing& voicing(int slot) const { return slots_[slot].voicing; }
  bool bent(int channel) const { return ledger_.bent(channel); }
  bool moved(int channel) const { return ledger_.moved(channel); }
  int ownedCount() const { return ledger_.count(); }
  bool owns(int channel, int pitch) const { return ledger_.owns(channel, pitch); }
  uint32_t eventsSent() const { return ledger_.sent(); }
  uint32_t sendErrors() const { return ledger_.errors(); }
  uint32_t commits() const { return commits_; }
  float param(int id) const { return params_[id]; }

 private:
  int64_t ms(double v) const { return int64_t(v * rate_ / 1000.0 + 0.5); }
  void clearTracker();
  void track(const Evidence& e, bool above, int64_t t);
  void commit(Chord c, int bass, int64_t t);
  void release(int64_t t);
  void finish(int64_t t);  // the music stopped: fade or release
  struct Slot {
    Voicing voicing;
    bool resting = false;     // chosen, but not to be heard until enter()
    int64_t pulseUntil = -1;  // synth: sounding until then
    // Steel: bend in semitones moves from one value to the other, starting at bendStart.
    float bendFrom = 0;
    int bendTo = 0;
    int64_t bendStart = 0;
    float gain = 1;           // on the velocity
    int64_t struck = -1;
    int step = 0;             // arpeggio: strikes since the chord came
    int line = -1;            // moving line: its note, -1 while it is still on the chord
    bool lineUp = true;
    int64_t lineAt = 0;
  };
  bool on(int slot) const { return params_[onParam(slot)] >= 0.5f; }
  Part part(int slot) const { return Part(int(params_[partParam(slot)])); }
  Style style(int slot) const;
  int grid(int slot) const;  // sixteenths between strikes, 0 when it does not follow the tempo
  bool clocked(int slot) const { return grid(slot) > 0 && bpm_ > 0; }
  bool pulsed(int slot) const { return part(slot) == kSynth || grid(slot) > 0; }  // silent between strikes
  bool restrikes(int slot) const { return pulsed(slot) || part(slot) == kSteel || style(slot) == kStyleStrums; }
  bool swells(int slot) const { return (part(slot) == kPad || part(slot) == kStrings) && !restrikes(slot); }
  int64_t pulseLength(int slot) const;
  float touch(float level) const;
  Voicing sounding(int slot) const;
  int channel(int slot) const { return int(params_[channelParam(slot)]) - 1; }
  bool sharesChannel(int slot) const;
  float bendAt(const Slot& s, int64_t t) const;
  void voiceSlot(int slot, int64_t t);
  void slotChanged(int slot, int64_t t);
  void voice(Chord c, int64_t t);
  void strummed(int64_t t);
  void strike(unsigned slots, int64_t t, float gain);
  void moveLines(int64_t t);
  // The beat, in sixteenths. Chord changes set it, strums keep it in place.
  double sixteenth() const { return rate_ * 15 / bpm_ * stretch_; }
  void startClock(int64_t at, int64_t t);
  void keepTime(int64_t t);
  void trackBass(const Evidence& e, int64_t t);
  void applyBass(int64_t t);
  void trackLevel(const Evidence& e, int64_t t);
  // Abrupt parts sound wrong just after a strum. When a chord is known too late for its own
  // strum they rest, and enter with the next strum or beat.
  bool abrupt(int slot) const;
  bool inTime(int64_t t) const;
  static int unmoved(const Slot& s) { return s.bendFrom >= 1 ? 2 : 0; }
  void rest(int slot, int64_t t);
  void enter(int64_t t);
  void centerIdleBends(int64_t t);
  /// Slots in the bit mask `without` are left out, so that their notes sound again on the next call.
  void sync(int64_t t, unsigned without = 0);
  void controls(NoteSet& notes, int64_t t) const;

  double rate_ = 48000;
  MidiSink sink_;
  float params_[kParamEnd];

  bool armed_ = false, frozen_ = false, waiting_ = false;
  bool enableHigh_ = false, holdHigh_ = false, panicHigh_ = false;
  bool detectorReset_ = true;
  int64_t panicAt_ = -1;
  int64_t testUntil_ = -1;

  // Candidate tracker.
  Chord cand_;
  bool confirmed_ = false, above_ = false;
  int64_t candSince_ = 0, candSupport_ = 0;
  int64_t belowSince_ = -1, lastEvidence_ = -1, uncertain_ = 0;

  Chord hintFrom_;  // the chord a hint replaced: old audio still suggests it for a moment
  int64_t hintUntil_ = -1;

  Chord accepted_;
  Chord voiced_;  // what the slots play: the accepted chord or the test chord
  Slot slots_[kSlots];
  int64_t strumAt_ = -1;  // latest strum
  int64_t enterAt_ = -1;  // next beat for resting slots, -1 to wait for a strum
  float bpm_ = 0;
  int64_t strumBefore_ = -1;
  bool turn_ = false;

  bool running_ = false;
  double tick_ = 0, carry_ = 0;  // next sixteenth, and a correction for the one after
  double stretch_ = 1;           // the player against the known tempo
  int64_t keptAt_ = 0;           // last strum that agreed with the beat
  int count_ = 0;                // its number since the chord changed

  int bassPlayed_ = -1, bassWant_ = -1;  // pitch classes, -1 for the root
  bool bassPending_ = false;
  int bassRaw_ = -1, bassHeard_ = -1;    // MIDI notes
  int64_t bassSince_ = 0;
  float bassShare_ = 0;                  // of the sound, when this bass note was accepted

  float level_ = -1, strike_ = -1;
  float swell_ = -1, swellSent_ = -1;  // share of full level for held parts, -1 when unknown
  float cut_ = 1, cutSent_ = 1;        // falls to 0 at an ending
  int64_t fadeAt_ = -1, chokedAt_ = -1;
  int hops_ = 0;
  int64_t now_ = 0;  // last hop or beat. Pulses end by this, not at block boundaries
  int64_t bendIdleSince_[16];
  int64_t bendNow_ = 0;  // moves only with analysis hops, so output does not depend on block size
  Ledger ledger_;
  uint32_t commits_ = 0;
};

}  // namespace bloom
