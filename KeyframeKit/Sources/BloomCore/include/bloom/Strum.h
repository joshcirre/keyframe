// Finds pick attacks from the level of the high frequencies, where a new stroke stands out even
// while older strings still ring. Reports muted scratches too: they are part of the rhythm.
#pragma once
#include <cstdint>

namespace bloom {

class StrumDetector {
 public:
  void reset();
  /// Real-time safe. Feeds any number of mono samples.
  void push(const float* x, int n);
  /// Call every 10 ms. True when an attack began in the audio since the last call.
  bool hop(float gateDb);
  /// Level of the pick in the hop just finished. Only meaningful on a strum.
  float attackDb() const { return past_[kHistory - 1]; }

 private:
  static constexpr int kHistory = 4;     // hops compared against
  static constexpr int kRefractory = 8;  // hops before another attack counts
  float last_ = 0, before_ = 0;
  double high_ = 0, full_ = 0;
  int64_t count_ = 0;
  float past_[kHistory] = {-120, -120, -120, -120};
  int wait_ = 0;
};

}  // namespace bloom
