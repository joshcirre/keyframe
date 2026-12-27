#include "bloom/Memory.h"

#include <algorithm>
#include <cmath>
#include <cstring>

namespace bloom {
namespace {
constexpr int kFirstPrint = 3;         // hops after the strum: 30 ms
constexpr double kSettleMs = 180;      // the detector has made up its mind by now
constexpr double kSettleEarlyMs = 120; // enough when another strum cuts the wait short
constexpr int kMinCount = 2;           // strums heard before a sound is used
constexpr float kExpectedBonus = 0.02f;
constexpr float kStay = 0.04f;         // extra margin to leave the sounding chord...
constexpr float kStayCount = 4;        // ...shrinking once the new one has been heard this often
constexpr int kMaxContext = 6;
}  // namespace

void SongMemory::prepare(double rate) {
  rate_ = rate;
  forgetAll();
}

void SongMemory::forgetAll() {
  for (Sound& s : sounds_) s = {};
  for (Stranger& s : strangers_) s = {};
  newSong();
}

void SongMemory::newSong() {
  head_ = size_ = 0;
  streak_ = 0;
  predicted_ = {};
  strumCount_ = 0;
  bpm_ = 0;
  strumAt_ = -1;
  settled_ = true;
}

void SongMemory::interrupt() {
  strumAt_ = -1;
  settled_ = true;
  predicted_ = {};
  if (size_ > 0 && past(0).chord.valid()) {  // an invalid chord never matches, so contexts stop here
    history_[head_] = {{}, 0, -1};
    head_ = (head_ + 1) % kHistory;
    size_ = std::min(size_ + 1, kHistory);
  }
}

int SongMemory::known() const {
  int n = 0;
  for (const Sound& s : sounds_) n += s.chord.valid() && s.variants[0].count >= kMinCount;
  return n;
}

float SongMemory::similarity(const Print& a, const Print& b) {
  float d = 0, n = 1e-12f;
  for (int i = 0; i < Detector::kPrintBins; ++i) { d += a.v[i] * b.v[i]; n += b.v[i] * b.v[i]; }
  return d / std::sqrt(n);  // `a` has unit length
}

int64_t SongMemory::tolerance() const {
  // Less than half the distance between strums, so the neighbor of a downbeat is never meant.
  int64_t gap = ms(260);
  const int n = std::min(strumCount_, 8);
  for (int i = 1; i < n; ++i)
    gap = std::min(gap, strums_[(strumCount_ - i) % kStrums] - strums_[(strumCount_ - i - 1) % kStrums]);
  return int64_t(0.35 * double(gap));
}

Hint SongMemory::hop(int64_t t, bool strum, const Detector& detector, Chord playing, bool allowGuess) {
  if (strum) {
    if (!settled_ && t - strumAt_ < ms(kSettleEarlyMs)) settled_ = true;  // too short to learn from
    strumAt_ = t;
    hops_ = prints_ = 0;
    suggested_ = {};
    settled_ = false;
    strums_[strumCount_ % kStrums] = t;
    if (++strumCount_ >= 2 * kStrums) strumCount_ -= kStrums;
    updateTempo(t);
    const bool due = predicted_.sure && std::llabs(t - predicted_.t) <= tolerance();
    if (due && allowGuess && trusted() && playing.valid() && predicted_.chord != playing) return {predicted_.chord, predicted_.bass, true};
    Hint h;
    h.turn = playing.valid() && mayTurn(t);
    return h;
  }
  if (strumAt_ < 0 || settled_) return {};
  ++hops_;
  const int k = hops_ - kFirstPrint;
  if (k < 0 || k >= Detector::kPrints || prints_ != k) return {};
  if (!detector.fingerprint(k, current_[k].v)) { prints_ = -1; return {}; }
  ++prints_;
  return recognize(k, playing);
}

bool SongMemory::mayTurn(int64_t t) const {
  if (predicted_.chord.valid() && std::llabs(t - predicted_.t) <= tolerance()) return true;
  if (predicted_.sure && trusted()) return false;  // the next change is known to come later
  // Otherwise: as long after the last change as one of the recent chords lasted.
  for (int i = 0; i < 4 && i + 1 < size_ && past(i).chord.valid() && past(i + 1).chord.valid(); ++i)
    if (std::llabs((t - past(0).t) - (past(i).t - past(i + 1).t)) <= tolerance()) return true;
  return false;
}

Hint SongMemory::recognize(int k, Chord playing) {
  if (known() < 2) return {};
  const bool due = predicted_.sure && std::llabs(strumAt_ - predicted_.t) <= tolerance();
  float best = -1, second = -1, stay = -1;
  int count = 0, bass = -1;
  Chord chord;
  bool familiar = false;
  for (const Sound& s : sounds_) {
    if (!s.chord.valid()) continue;
    float score = -1;
    bool fits = false;
    int heard = 0, low = -1;
    for (const Variant& v : s.variants) {
      if (!v.count) continue;  // one strum is enough to compete, not to win
      const float sim = similarity(current_[k], v.mean[k]);
      if (sim <= score) continue;
      score = sim;
      heard = v.count;
      low = v.bass;
      fits = heard >= kMinCount && sim >= v.fit[k] - 3 * std::max(v.spread[k], 0.004f);
    }
    if (score < 0) continue;
    if (s.chord == playing) stay = score;
    if (due && streak_ > 0 && s.chord == predicted_.chord) score += kExpectedBonus;
    if (score > best) { second = best; best = score; chord = s.chord; familiar = fits; count = heard; bass = low; }
    else second = std::max(second, score);
  }
  // A new chord resembles something, but not as closely as that chord resembles itself.
  const float need = 0.03f - 0.003f * float(k);
  if (!familiar || best - second < need || chord == playing) return {};
  // Most strums change nothing, and relatives share strings: on an upstroke Em7 and G are the
  // same four notes. So leaving the sounding chord takes more, and takes knowing how it sounds.
  if (playing.valid() && (stay < 0 || best - stay < need + kStay * std::min(1.f, kStayCount / float(count)))) return {};
  for (const Stranger& x : strangers_)
    if (x.used && similarity(current_[k], x.print[k]) > best) return {};
  suggested_ = chord;
  return {chord, bass};
}

void SongMemory::observe(int64_t t, Chord heard, int bass) {
  if (strumAt_ >= 0 && !settled_ && t - strumAt_ >= ms(kSettleMs)) settle(heard, bass);
  // The change that was predicted did not come.
  if (predicted_.chord.valid() && t - predicted_.t > tolerance() + ms(2 * kSettleMs)) {
    streak_ = 0;
    predicted_ = {};
  }
}

void SongMemory::settle(Chord heard, int bass) {
  settled_ = true;
  if (!heard.valid()) {
    // The detector cannot name this one. Remember it, so the same mistake is not made twice.
    if (!suggested_.valid() || prints_ != Detector::kPrints) return;
    Stranger* x = &strangers_[0];
    for (Stranger& s : strangers_) if (s.used < x->used) x = &s;
    std::copy(current_, current_ + Detector::kPrints, x->print);
    x->used = strumAt_;
    return;
  }
  if (prints_ == Detector::kPrints) learn(heard, bass, strumAt_);
  if (size_ == 0 || past(0).chord != heard) changed(heard, bass, strumAt_);
}

void SongMemory::learn(Chord c, int bass, int64_t t) {
  Sound* slot = nullptr;
  for (Sound& s : sounds_) if (s.chord == c) slot = &s;
  if (!slot) {
    slot = &sounds_[0];
    for (Sound& s : sounds_) {
      if (!s.chord.valid()) { slot = &s; break; }
      if (s.used < slot->used) slot = &s;
    }
    *slot = {};
    slot->chord = c;
  }
  slot->used = t;
  // Down and up strokes sound different, so each chord keeps two averages.
  constexpr int last = Detector::kPrints - 1;
  Variant* v = &slot->variants[0];
  if (v->count) {
    const float a = similarity(current_[last], v->mean[last]);
    Variant& other = slot->variants[1];
    if (other.count ? similarity(current_[last], other.mean[last]) > a : a < 0.95f) v = &other;
  }
  const float rate = std::max(0.12f, 1.f / float(v->count + 1));
  for (int k = 0; k < Detector::kPrints; ++k) {
    if (v->count) {
      const float sim = similarity(current_[k], v->mean[k]);
      if (v->count == 1) { v->fit[k] = sim; v->spread[k] = 0.02f; }
      else {
        v->spread[k] += rate * (std::fabs(sim - v->fit[k]) - v->spread[k]);
        v->fit[k] += rate * (sim - v->fit[k]);
      }
    } else {
      v->mean[k] = {};
    }
    for (int i = 0; i < Detector::kPrintBins; ++i) v->mean[k].v[i] += rate * (current_[k].v[i] - v->mean[k].v[i]);
  }
  ++v->count;
  v->bass = bass;
}

void SongMemory::changed(Chord c, int bass, int64_t t) {
  if (predicted_.chord.valid()) {
    const bool right = predicted_.chord == c && std::llabs(t - predicted_.t) <= tolerance();
    streak_ = right ? streak_ + 1 : 0;
  }
  history_[head_] = {c, t, bass};
  head_ = (head_ + 1) % kHistory;
  size_ = std::min(size_ + 1, kHistory);
  predict();
}

void SongMemory::predict() {
  predicted_ = {};
  // Find earlier places where the last few chords were the same, longest match first.
  int longest = 0, at = 0, seen = 0;
  bool agree = true;
  for (int i = 1; i < size_; ++i) {
    int n = 0;
    while (n < kMaxContext && i + n < size_ && past(n).chord.valid() && past(n).chord == past(i + n).chord) ++n;
    if (n < 2 || !past(i - 1).chord.valid()) continue;
    if (n > longest) { longest = n; at = i; seen = 1; agree = true; }
    else if (n == longest) {
      if (past(i - 1).chord == past(at - 1).chord) ++seen; else agree = false;
    }
  }
  if (!longest) return;
  // Same length as last time, corrected for how much faster or slower this pass is.
  const double now = double(past(0).t - past(longest - 1).t), then = double(past(at).t - past(at + longest - 1).t);
  const double ratio = then > 0 ? std::clamp(now / then, 0.85, 1.18) : 1;
  predicted_.chord = past(at - 1).chord;
  predicted_.t = past(0).t + int64_t(double(past(at - 1).t - past(at).t) * ratio);
  predicted_.bass = past(at - 1).bass;
  predicted_.sure = agree;
  predicted_.seen = seen;
}

void SongMemory::updateTempo(int64_t t) {
  const int n = std::min(strumCount_, kStrums);
  if (n < 8) { bpm_ = 0; return; }
  // The eighth note whose grid best fits the distances from this strum back to the others.
  float best = 0, bpm = 0;
  for (float b = 70; b < 140; b += 0.5f) {
    const double eighth = rate_ * 30 / b;
    float fit = 0;
    int used = 0;
    for (int i = 1; i < n; ++i) {
      const double beats = double(t - strums_[(strumCount_ - 1 - i) % kStrums]) / eighth;
      if (beats > 24) break;
      fit += float(std::cos(2 * M_PI * beats));
      ++used;
    }
    if (used >= 7 && fit / used > best) { best = fit / used; bpm = b; }
  }
  bpm_ = best > 0.7f ? bpm : 0;
}

}  // namespace bloom
