#include "bloom/Strum.h"

#include <algorithm>
#include <cmath>

namespace bloom {
namespace { constexpr float kRiseDb = 6; }

void StrumDetector::reset() { *this = {}; }

void StrumDetector::push(const float* x, int n) {
  for (int i = 0; i < n; ++i) {
    const float v = std::isfinite(x[i]) ? x[i] : 0.f;
    // Second difference: rises 12 dB per octave, which favors the pick over the strings.
    const float d = v - 2 * last_ + before_;
    before_ = last_;
    last_ = v;
    high_ += double(d) * d;
    full_ += double(v) * v;
  }
  count_ += n;
}

bool StrumDetector::hop(float gateDb) {
  const auto db = [&](double e) { return float(10 * std::log10(e / double(std::max<int64_t>(count_, 1)) + 1e-12)); };
  const float high = db(high_), full = db(full_);
  high_ = full_ = 0;
  count_ = 0;
  const float before = *std::max_element(past_, past_ + kHistory);
  std::copy(past_ + 1, past_ + kHistory, past_);
  past_[kHistory - 1] = high;
  if (wait_ > 0) { --wait_; return false; }
  if (full < gateDb || high - before < kRiseDb) return false;
  wait_ = kRefractory;
  return true;
}

}  // namespace bloom
