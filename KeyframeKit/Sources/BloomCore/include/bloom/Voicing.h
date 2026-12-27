#pragma once
#include <array>
#include "bloom/Types.h"

namespace bloom {

constexpr int kVoices = 3;
constexpr int kLowNote = 48, kHighNote = 76, kCenterNote = 60;

/// Register and size of a part.
struct PartSpec { int low, high, center, voices; };

inline PartSpec partSpec(Part part) {
  switch (part) {
    case kStrings: return {67, 88, 77, 2};
    case kSynth: return {60, 84, 72, 3};
    case kSteel: return {62, 79, 70, 1};
    // One octave from the low E of a bass, so every root has exactly one place.
    case kBass: return {28, 39, 33, 1};
    default: return {kLowNote, kHighNote, kCenterNote, kVoices};
  }
}

/// Ascending MIDI notes with distinct pitch classes. Unused voices are -1; notes[0] < 0 means empty.
struct Voicing {
  std::array<int16_t, kVoices> notes{{-1, -1, -1}};
  bool empty() const { return notes[0] < 0; }
  bool contains(int n) const { return n >= 0 && (notes[0] == n || notes[1] == n || notes[2] == n); }
  bool operator==(const Voicing& o) const { return notes == o.notes; }
};

/// Deterministic voice leading: most retained notes, then least movement, then nearest the
/// center, then lexicographic. An empty `previous` picks the voicing nearest the part's center.
/// Pad and synth play the full triad, strings any two chord tones, and bass the root.
/// Steel has its own rule below.
Voicing chooseVoicing(Chord chord, const Voicing& previous, Part part = kPad);

/// The bass note for a chord. `played` is the pitch class of the guitar's lowest note, or -1. A fifth
/// down there is a way to finger the chord, not a bass line, so it still gives the root.
Voicing bassVoicing(Chord chord, int played);

/// The next note of a slow line: one step up or down the chord's own five-note scale, which stays
/// in the key for the usual chords of a major key. Turns around at the ends. Updates `up`.
int nextLineNote(Chord chord, int from, int low, int high, bool& up);

/// The chord tone a steel line lands on, nearest to `last`. `approach` is how it gets there:
/// +2 bends up a whole step, -2 bends down one, 0 is struck straight. Tones whose approach note
/// would clash (such as a minor third from below) are skipped.
int chooseSteelNote(Chord chord, int last, int approach);

}  // namespace bloom
