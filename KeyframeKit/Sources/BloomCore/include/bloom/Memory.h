// Learns the song while it is played, to follow it sooner than the detector alone can.
//
// Sounds: how each recent chord sounds in the first 30-80 ms after a strum. With a handful of
// known chords, matching against those is much quicker than recognizing any chord from scratch.
// Song: which chord followed which, and after how long. Every prediction is first made silently.
// Only a run of correct ones earns the right to act on a strum before its chord can be heard, and
// one miss takes it away again.
//
// Everything is learned from what the detector later confirms, never from its own guesses.
// Fixed storage, no allocation after construction.
#pragma once
#include <cstdint>
#include "bloom/Detector.h"
#include "bloom/Types.h"

namespace bloom {

struct Hint {
  Chord chord;         // invalid when there is nothing to suggest
  int bass = -1;       // its bass note when that is not the root
  bool guess = false;  // from the song alone, on the strum itself
  bool turn = false;   // a change is likely on this strum, but not certain enough to guess
};

class SongMemory {
 public:
  void prepare(double sampleRate);
  /// Forgets the sounds too, e.g. when the capo moves and every shape changes pitch.
  void forgetAll();
  /// Forgets the order of chords: another song starts.
  void newSong();
  /// The music stopped or audio was lost. Timing does not carry across.
  void interrupt();

  /// Every 10 ms, before the engine. `playing` is the sounding chord.
  Hint hop(int64_t t, bool strum, const Detector& detector, Chord playing, bool allowGuess);
  /// Every 10 ms, after the engine. `heard` is the chord the detector is sure of right now, if any.
  /// `bass` is the bass note that goes with it, -1 for the root.
  void observe(int64_t t, Chord heard, int bass);
  /// True when a change is likely at this moment.
  bool mayTurn(int64_t t) const;

  /// The next chord, once predictions have earned trust.
  Chord next() const { return trusted() && predicted_.sure ? predicted_.chord : Chord{}; }
  /// Either the last few predictions were all right, or this exact turn has come often enough.
  bool trusted() const {
    return streak_ >= kTrust || (streak_ >= kSeenStreak && predicted_.seen >= kSeen);
  }
  /// Beats per minute between 70 and 140, or 0 when unclear.
  float bpm() const { return bpm_; }
  int known() const;

 private:
  static constexpr int kSounds = 8, kVariants = 2, kHistory = 128, kStrums = 24, kStrangers = 4;
  static constexpr int kTrust = 3;  // correct predictions in a row before one acts
  static constexpr int kSeen = 2, kSeenStreak = 2;  // fewer for a turn that has come this often

  struct Print { float v[Detector::kPrintBins]; };
  struct Variant {
    Print mean[Detector::kPrints];
    float fit[Detector::kPrints], spread[Detector::kPrints];  // similarity of its own strums
    int count = 0, bass = -1;
  };
  struct Sound { Chord chord; Variant variants[kVariants]; int64_t used = 0; };
  struct Stranger { Print print[Detector::kPrints]; int64_t used = 0; };
  struct Change { Chord chord; int64_t t; int bass; };
  struct Prediction { Chord chord; int64_t t = 0; bool sure = false; int seen = 0, bass = -1; };

  int64_t ms(double v) const { return int64_t(v * rate_ / 1000.0 + 0.5); }
  static float similarity(const Print& a, const Print& b);
  Hint recognize(int k, Chord playing);
  void learn(Chord c, int bass, int64_t t);
  void settle(Chord heard, int bass);
  void changed(Chord c, int bass, int64_t t);
  void predict();
  void updateTempo(int64_t t);
  int64_t tolerance() const;
  const Change& past(int back) const { return history_[(head_ - 1 - back + 2 * kHistory) % kHistory]; }

  double rate_ = 48000;
  Sound sounds_[kSounds];
  Stranger strangers_[kStrangers];  // strums once taken for a chord that nothing confirmed

  // The strum being listened to.
  int64_t strumAt_ = -1;
  int hops_ = 0, prints_ = 0;
  Print current_[Detector::kPrints];
  bool settled_ = true;
  Chord suggested_;  // by sound, for this strum

  Change history_[kHistory];
  int head_ = 0, size_ = 0;
  Prediction predicted_;
  int streak_ = 0;

  int64_t strums_[kStrums] = {};
  int strumCount_ = 0;
  float bpm_ = 0;
};

}  // namespace bloom
