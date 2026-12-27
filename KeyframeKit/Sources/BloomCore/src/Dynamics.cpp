#include "bloom/Dynamics.h"

#include <algorithm>
#include <cmath>

namespace bloom {
namespace {
constexpr float kRangeDb = 15;         // from the hardest playing down to level 0
constexpr float kHeadroomDb = 6;       // the first strum is not taken for the hardest
constexpr float kMemoryHops = 120;     // how long strums count
constexpr float kForgetDb = 1.f / 6000;  // loudest, per hop: 1 dB a minute
constexpr int kRingHops = 300;         // after this, a chord left ringing gets softer...
constexpr float kRingDb = 0.03f;       // ...by at most 3 dB a second
constexpr float kChokeDb = 18;         // fall within 120 ms. Strings never fade that fast by themselves
}  // namespace

void Dynamics::reset() {
  // Keeps what was learned about loudness: it belongs to the guitar, not to the moment.
  open_ = choked_ = false;
  since_ = 1 << 20;
  std::fill(past_, past_ + kHistory, -120.f);
}

float Dynamics::scaled(float db) const { return std::clamp(1 + (db - loudest_) / kRangeDb, 0.f, 1.f); }

float Dynamics::strike() const {
  if (!strums_) return -1;
  if (!open_ || since_ >= 4) return scaled(peak_);
  // Only the pick has been heard. Lean on it as far as it can be trusted.
  return scaled(average_ + 0.5f * (attack_ - usualAttack_ - average_));
}

void Dynamics::finish() {
  open_ = false;
  if (peak_ < -100) return;
  if (!strums_) {
    average_ = peak_;
    loudest_ = std::max(loudest_, peak_ + kHeadroomDb);
    usualAttack_ = attack_ - peak_;
  }
  average_ += (1 - std::exp(-float(std::min(gap_, 1000)) / kMemoryHops)) * (std::min(peak_, loudest_ + 3) - average_);
  usualAttack_ += 0.1f * (attack_ - peak_ - usualAttack_);
  std::copy(recent_ + 1, recent_ + kRecent, recent_);
  recent_[kRecent - 1] = peak_;
  strums_ = std::min(strums_ + 1, kRecent);
  // Two strums have to agree, so that a bump or a plug does not count as playing hard.
  if (strums_ >= 2) {
    float top = -120, second = -120;
    for (int i = kRecent - strums_; i < kRecent; ++i) {
      if (recent_[i] > top) { second = top; top = recent_[i]; }
      else second = std::max(second, recent_[i]);
    }
    loudest_ = std::max(loudest_, second);
  }
}

void Dynamics::hop(float rms, bool strum, float attack, float gate) {
  if (strum) {
    if (open_) finish();
    gap_ = since_;
    since_ = 0;
    peak_ = -120;
    attack_ = attack;
    open_ = true;
    choked_ = false;
  } else {
    since_ = std::min(since_ + 1, 1 << 20);
  }
  if (open_) {
    peak_ = std::max(peak_, rms);
    if (since_ >= kPeakHops) finish();
  } else if (strums_ && rms > gate) {
    if (since_ > kRingHops && rms < average_) average_ = std::max(rms, average_ - kRingDb);
    if (rms > average_) average_ += 0.02f * (rms - average_);  // played without a clear attack
    loudest_ -= kForgetDb;
  }

  if (since_ > kHistory && past_[0] > gate && past_[0] - rms >= kChokeDb) { choked_ = true; quietest_ = rms; }
  if (choked_) {
    quietest_ = std::min(quietest_, rms);
    if (rms > quietest_ + 9 && rms > gate) choked_ = false;  // sounding again
  }
  std::copy(past_ + 1, past_ + kHistory, past_);
  past_[kHistory - 1] = rms;
}

}  // namespace bloom
