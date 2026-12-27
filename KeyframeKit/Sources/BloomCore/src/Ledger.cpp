#include "bloom/Ledger.h"

namespace bloom {
namespace { constexpr int kMaxTries = 8; }

void NoteSet::add(const Voicing& v, int channel, int velocity) {
  for (int16_t p : v.notes)
    if (p >= 0 && !contains(channel, p) && count_ < kMaxNotes)
      notes_[count_++] = {uint8_t(channel), uint8_t(p), uint8_t(velocity)};
}

bool NoteSet::contains(int channel, int pitch) const {
  for (const Note& n : *this)
    if (n.channel == channel && n.pitch == pitch) return true;
  return false;
}

bool Ledger::send(const MidiSink& sink, int status, int pitch, int velocity, int64_t t) {
  const uint8_t bytes[3] = {uint8_t(status), uint8_t(pitch), uint8_t(velocity)};
  const bool ok = sink.send(sink.context, t, bytes);
  if (ok) ++sent_; else ++errors_;
  return ok;
}

bool Ledger::owns(int channel, int pitch) const {
  for (int i = 0; i < count_; ++i)
    if (notes_[i].channel == channel && notes_[i].pitch == pitch) return true;
  return false;
}

bool Ledger::ownsAny(int channel) const {
  for (int i = 0; i < count_; ++i)
    if (notes_[i].channel == channel) return true;
  return false;
}

void Ledger::sync(const NoteSet& target, const MidiSink& sink, int64_t t) {
  if (!sink.send) return;
  int kept = 0;
  bool clean = true;
  for (int i = 0; i < count_; ++i) {
    Note n = notes_[i];
    if (!target.contains(n.channel, n.pitch)) {
      // Give up eventually so a host that always reports an error cannot block the pad.
      if (send(sink, 0x80 | n.channel, n.pitch, 0, t) || ++n.tries >= kMaxTries) continue;
      clean = false;
    }
    notes_[kept++] = n;
  }
  count_ = kept;
  if (!clean) return;
  // Before the note-ons, so a new note starts at the right pitch and level.
  for (int c = 0; c < 16; ++c) {
    const int v = target.bend(c);
    if (v < 0 || v == bends_[c]) continue;
    if (send(sink, 0xE0 | c, v & 127, v >> 7, t) || ++bendTries_[c] >= kMaxTries) {
      bends_[c] = int16_t(v);
      bendTries_[c] = 0;
    }
  }
  for (int c = 0; c < 16; ++c)
    for (int k = 0; k < kControls; ++k) {
      const int v = target.control(c, k);
      if (v < 0 || v == controls_[c][k]) continue;
      if (send(sink, 0xB0 | c, kControlNumber[k], v, t) || ++controlTries_[c][k] >= kMaxTries) {
        controls_[c][k] = int16_t(v);
        controlTries_[c][k] = 0;
      }
    }
  for (const auto& n : target) {
    if (owns(n.channel, n.pitch)) continue;
    // Owned even on error: the host may have delivered it, so it still gets a note-off.
    send(sink, 0x90 | n.channel, n.pitch, n.velocity, t);
    notes_[count_++] = {n.channel, n.pitch, 0};
  }
}

}  // namespace bloom
