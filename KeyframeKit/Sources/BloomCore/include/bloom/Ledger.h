// Note diff and ownership. Knows which notes Bloom has turned on, per channel, and moves them to
// a requested set with explicit note-offs first. Never touches notes it does not own.
#pragma once
#include <cstdint>
#include "bloom/Voicing.h"

namespace bloom {

/// Destination for MIDI, valid only during a render call. send returns false if not accepted.
struct MidiSink {
  void* context = nullptr;
  bool (*send)(void* context, int64_t time, const uint8_t bytes[3]) = nullptr;
};

constexpr int kMaxNotes = kSlots * kVoices;
constexpr int kBendCenter = 8192;
/// Controllers Bloom may move, in the order of Swell, and the values an instrument starts from.
constexpr int kControls = 4;
constexpr uint8_t kControlNumber[kControls] = {11, 7, 1, 74}, kControlRest[kControls] = {127, 100, 0, 64};

/// The notes that should be sounding, across all channels. Adding the same channel and pitch
/// twice keeps one note, so slots may share a channel. Also carries the pitch bend and controllers
/// wanted on each channel.
class NoteSet {
 public:
  struct Note { uint8_t channel, pitch, velocity; };
  void add(const Voicing& v, int channel, int velocity);  // channel is 0-15
  bool contains(int channel, int pitch) const;
  void bend(int channel, int value) { bends_[channel] = int16_t(value); }  // 0-16383
  int bend(int channel) const { return bends_[channel]; }                  // -1 leaves it alone
  const Note* begin() const { return notes_; }
  const Note* end() const { return notes_ + count_; }

  NoteSet() { for (auto& c : controls_) for (int16_t& v : c) v = -1; }
  void control(int channel, int which, int value) { controls_[channel][which] = int16_t(value); }  // 0-127
  int control(int channel, int which) const { return controls_[channel][which]; }                 // -1 leaves it alone

 private:
  Note notes_[kMaxNotes];
  int count_ = 0;
  int16_t bends_[16] = {-1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1};
  int16_t controls_[16][kControls];
};

class Ledger {
 public:
  Ledger() { for (auto& c : controls_) for (int16_t& v : c) v = -1; }
  /// Without a sink nothing changes and cleanup stays pending. New notes wait
  /// until every obsolete note-off has been taken.
  void sync(const NoteSet& target, const MidiSink& sink, int64_t t);
  bool owns(int channel, int pitch) const;
  bool ownsAny(int channel) const;
  int count() const { return count_; }
  /// True when Bloom has moved a channel's bend and not put it back.
  bool bent(int channel) const { return bends_[channel] >= 0 && bends_[channel] != kBendCenter; }
  /// The same for a controller.
  bool moved(int channel, int which) const {
    return controls_[channel][which] >= 0 && controls_[channel][which] != kControlRest[which];
  }
  bool moved(int channel) const {
    for (int k = 0; k < kControls; ++k) if (moved(channel, k)) return true;
    return false;
  }
  uint32_t sent() const { return sent_; }
  uint32_t errors() const { return errors_; }

 private:
  struct Note { uint8_t channel, pitch, tries; };
  bool send(const MidiSink& sink, int status, int pitch, int velocity, int64_t t);
  Note notes_[kMaxNotes];
  int count_ = 0;
  int16_t bends_[16] = {-1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1};  // -1 never sent
  uint8_t bendTries_[16] = {};
  int16_t controls_[16][kControls];
  uint8_t controlTries_[16][kControls] = {};
  uint32_t sent_ = 0, errors_ = 0;
};

}  // namespace bloom
