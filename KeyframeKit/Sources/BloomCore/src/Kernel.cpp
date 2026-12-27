#include "bloom/Kernel.h"

#include <algorithm>
#include <cmath>

namespace bloom {
namespace {
constexpr float kZeros[256] = {};
}

Kernel::Kernel() {
  for (int i = 0; i < kParamEnd; ++i) latest_[i] = paramSpec(i).def;
  detector_.prepare(rate_);
  memory_.prepare(rate_);
}

void Kernel::prepare(double rate) {
  std::lock_guard<std::mutex> lock(producer_);
  rate_ = rate;
  hop_ = untilHop_ = int(std::lround(rate * 0.01));
  detector_.prepare(rate);
  memory_.prepare(rate);
  engine_.prepare(rate);
  // Settings carry over. Momentary controls that are already high are stale, not new presses.
  tail_.store(head_.load());
  overflow_ = false;
  panicsSeen_ = panics_; resetsSeen_ = resets_; testsSeen_ = tests_;
  for (int i = kEnable; i < kParamEnd; ++i) engine_.setParam(i, i == kPanic ? 0.f : latest_[i].load(), clock_);
  engine_.prepare(rate);
  evidence_ = {};
  clipUntil_ = 0;
  rightOnly_ = false;
  handledInBlock_ = posted_.load();
  end();
}

void Kernel::postParam(int id, float value) {
  if (id < kEnable || id >= kParamEnd) return;
  value = sanitizeParam(id, value);
  std::lock_guard<std::mutex> lock(producer_);
  latest_[id].store(value);
  if (id == kPanic && value >= 0.5f) {
    panics_.fetch_add(1);
  } else {
    const uint32_t h = head_.load(std::memory_order_relaxed);
    if (h - tail_.load(std::memory_order_acquire) >= kQueue) {
      overflow_.store(true);
    } else {
      queue_[h % kQueue] = {id, value};
      head_.store(h + 1, std::memory_order_release);
    }
  }
  posted_.fetch_add(1);
}

void Kernel::begin(MidiSink sink, bool discontinuity) {
  const uint32_t posted = posted_.load();
  engine_.setSink(sink);
  engine_.flushPending(clock_);
  if (discontinuity) engine_.invalidateAnalysis();

  uint32_t tail = tail_.load(std::memory_order_relaxed);
  const uint32_t head = head_.load(std::memory_order_acquire);
  for (; tail != head; ++tail) engine_.setParam(queue_[tail % kQueue].id, queue_[tail % kQueue].value, clock_);
  tail_.store(tail, std::memory_order_release);
  if (overflow_.exchange(false)) {
    // Intermediate presses were lost. Take the newest settings and make the player re-enable.
    for (int i = kEnable; i < kParamEnd; ++i)
      if (i != kPanic) engine_.setParam(i, latest_[i].load(), clock_);
    engine_.disarm(clock_);
  }
  if (const uint32_t r = resets_.load(); r != resetsSeen_) { resetsSeen_ = r; engine_.disarm(clock_); }
  if (const uint32_t c = tests_.load(); c != testsSeen_) { testsSeen_ = c; engine_.testChord(clock_); }
  // Last, so Panic beats anything else that arrived for this block.
  if (const uint32_t p = panics_.load(); p != panicsSeen_) { panicsSeen_ = p; engine_.panic(clock_); }
  handledInBlock_ = posted;
}

void Kernel::applyParam(int id, float value) {
  if (id < kEnable || id >= kParamEnd) return;
  latest_[id].store(sanitizeParam(id, value), std::memory_order_relaxed);
  engine_.setParam(id, value, clock_);
}

void Kernel::process(const float* left, const float* right, int frames) {
  while (frames > 0) {
    int n = int(std::min<int64_t>(std::min(frames, untilHop_), std::max<int64_t>(1, engine_.nextTick() - clock_)));
    if (!left) n = std::min(n, 256);
    const float* x = left ? left : kZeros;
    if (engine_.takeDetectorReset()) { detector_.reset(); strum_.reset(); dynamics_.reset(); memory_.interrupt(); }
    for (int i = 0; i < n; ++i) peakL_ = std::max(peakL_, std::fabs(x[i]));
    if (left && right) for (int i = 0; i < n; ++i) peakR_ = std::max(peakR_, std::fabs(right[i]));
    detector_.push(x, n);
    strum_.push(x, n);
    clock_ += n;
    untilHop_ -= n;
    frames -= n;
    if (left) left += n;
    if (right) right += n;
    if (untilHop_ > 0) { engine_.tick(clock_); continue; }

    untilHop_ = hop_;
    if (peakL_ >= 0.999f) clipUntil_ = clock_ + int64_t(rate_);
    rightOnly_ = peakR_ > 0.003f && peakL_ < 0.05f * peakR_;
    peakL_ = peakR_ = 0;
    evidence_ = detector_.analyze(int(engine_.param(kKey)), engine_.unverified(clock_) ? Chord{} : engine_.sounding(), engine_.param(kGate));
    evidence_.strum = strum_.hop(engine_.param(kGate));
    dynamics_.hop(evidence_.rmsDb, evidence_.strum, strum_.attackDb(), engine_.param(kGate));
    evidence_.level = dynamics_.level();
    evidence_.strike = dynamics_.strike();
    evidence_.choked = dynamics_.choked();
    remember();
    engine_.onEvidence(evidence_, clock_);
    if (engine_.armed()) memory_.observe(clock_, engine_.heard(clock_), engine_.heardBass());
    if (onHop) onHop(hopContext, clock_, evidence_);
  }
}

void Kernel::remember() {
  if (engine_.param(kCapo) != capo_) { capo_ = engine_.param(kCapo); memory_.forgetAll(); }
  if (engine_.armed() && !wasArmed_) memory_.newSong();
  wasArmed_ = engine_.armed();
  if (!wasArmed_) return;
  if (wasSounding_ && !engine_.sounding().valid()) memory_.interrupt();
  wasSounding_ = engine_.sounding().valid();
  const int mode = int(engine_.param(kFollow));
  const Hint h = memory_.hop(clock_, evidence_.strum, detector_, engine_.sounding(), mode == kFollowOnBeat);
  if (mode != kFollowHeard) { evidence_.hint = h.chord; evidence_.hintBass = h.bass; }
  evidence_.turn = evidence_.strum ? h.turn : memory_.mayTurn(clock_);
  evidence_.bpm = tempo();
}

void Kernel::end() {
  const auto rx = std::memory_order_relaxed;
  sFlags_.store((engine_.armed() ? 1u : 0) | (clock_ < clipUntil_ ? 2u : 0) | (rightOnly_ ? 4u : 0), rx);
  sState_.store(int(engine_.state()), rx);
  sSounding_.store(engine_.sounding().index(), rx);
  sLive_.store(engine_.live().index(), rx);
  sBest_.store(evidence_.best.index(), rx);
  sNext_.store(engine_.armed() ? memory_.next().index() : -1, rx);
  sKnown_.store(memory_.known(), rx);
  sBass_.store(engine_.bassNote(), rx);
  sLevel_.store(dynamics_.level(), rx);
  sBpm_.store(engine_.armed() ? tempo() : 0, rx);
  sReject_.store(int(evidence_.reject), rx);
  sScore_.store(evidence_.score, rx);
  sMargin_.store(evidence_.margin, rx);
  sRms_.store(evidence_.rmsDb, rx);
  sSent_.store(engine_.eventsSent(), rx);
  sErrors_.store(engine_.sendErrors(), rx);
  sOwned_.store(engine_.ownedCount(), rx);
  // Acknowledging in begin() lets the host see a new Enable press as
  // handled while it still sees the previous block's disarmed flag.
  sHandled_.store(handledInBlock_, std::memory_order_release);
}

Status Kernel::status() const {
  Status s;
  const uint32_t handled = sHandled_.load(std::memory_order_acquire);
  const uint32_t f = sFlags_;
  s.armed = f & 1; s.clipping = f & 2; s.rightOnly = f & 4;
  s.caughtUp = handled == posted_.load();
  s.state = State(sState_.load());
  s.sounding = Chord::fromIndex(sSounding_);
  s.live = Chord::fromIndex(sLive_);
  s.best = Chord::fromIndex(sBest_);
  s.next = Chord::fromIndex(sNext_);
  s.known = sKnown_;
  s.bass = sBass_;
  s.level = sLevel_;
  s.bpm = sBpm_;
  s.reject = Reject(sReject_.load());
  s.score = sScore_; s.margin = sMargin_; s.rmsDb = sRms_;
  s.eventsSent = sSent_; s.sendErrors = sErrors_; s.ownedNotes = sOwned_;
  return s;
}

}  // namespace bloom
