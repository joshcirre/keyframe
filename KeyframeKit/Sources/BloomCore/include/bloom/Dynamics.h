// How hard the guitar is being played, relative to the hardest it has been played. Pickups and
// interfaces differ, so nothing here is an absolute level. Also notices strings stopped by hand.
#pragma once
#include <cstdint>

namespace bloom {

class Dynamics {
 public:
  Dynamics() { reset(); }
  void reset();
  /// Every 10 ms. `attackDb` only matters on a strum.
  void hop(float rmsDb, bool strum, float attackDb, float gateDb);

  /// 0-1, moves with the last second or two of strums. -1 before the first one.
  float level() const { return strums_ ? scaled(average_) : -1; }
  /// 0-1 for the latest strum. An estimate from its first milliseconds until it has sounded.
  float strike() const;
  /// The strings were ringing, were stopped, and nothing has been struck since.
  bool choked() const { return choked_; }

 private:
  static constexpr int kPeakHops = 8, kHistory = 13, kRecent = 4;
  float scaled(float db) const;
  void finish();

  float average_ = -120, loudest_ = -120;
  float recent_[kRecent] = {};
  int strums_ = 0;  // counted, up to kRecent
  float peak_ = -120, attack_ = 0, usualAttack_ = 0;  // attack minus peak, learned
  int since_ = 1 << 20, gap_ = 1 << 20;  // hops since the strum, and between the last two
  bool open_ = false;                    // still finding its peak
  float past_[kHistory];
  float quietest_ = 0;
  bool choked_ = false;
};

}  // namespace bloom
