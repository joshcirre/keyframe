#include "bloom/Engine.h"

#include <cmath>

namespace bloom {
namespace {
constexpr double kUncertainReleaseMs = 1200;  // above gate with no credible chord
constexpr double kFreshMs = 150;              // evidence age allowed at Hold release
constexpr double kHintMs = 200;               // time for the detector to hear a hinted chord
constexpr double kGapMs = 30;                 // unknown hops tolerated while confirming
constexpr double kPulseMs = 150;              // synth note length
constexpr double kBendDelayMs = 40, kBendMs = 160;  // steel: strike, then slide
constexpr double kBendIdleMs = 3000;          // lets release tails end before centering the bend
constexpr int kBendSteps = 2;                 // steel moves by whole steps
constexpr double kInTimeMs = 25;               // later than this after the strum is heard as late
constexpr double kPlayingMs = 2500, kCountedMs = 10000;  // how long a strum gives the beat, alone or with a tempo
constexpr double kLoosePulseMs = 400;          // without a tempo, for parts that are not a synth
constexpr double kBassWaitMs = 100;            // older notes have left the bass window
constexpr double kBassSureMs = 60, kOddBassSureMs = 80;  // the second for notes outside the chord
constexpr double kBassLateMs = 600;            // a bass note that shows up later was there before
constexpr float kBassShare = 0.6f;
constexpr double kChokeWaitMs = 200, kChokeMs = 300;
constexpr float kSwellDepth = 0.8f;            // share of the level that dynamics can take away
constexpr int64_t kNotIdle = INT64_MIN, kNever = INT64_MAX / 2;
}  // namespace

Engine::Engine() {
  for (int i = 0; i < kParamEnd; ++i) params_[i] = paramSpec(i).def;
  for (auto& i : bendIdleSince_) i = kNotIdle;
}

void Engine::prepare(double rate) {
  rate_ = rate;
  sink_ = {};
  panicAt_ = -1;
  disarm(0);
}

void Engine::clearTracker() {
  cand_ = {};
  confirmed_ = false;
  above_ = false;
  belowSince_ = lastEvidence_ = -1;
  uncertain_ = 0;
}

void Engine::invalidateAnalysis() {
  clearTracker();
  hintUntil_ = -1;
  detectorReset_ = true;
}

void Engine::disarm(int64_t t) {
  armed_ = frozen_ = waiting_ = false;
  testUntil_ = strumAt_ = strumBefore_ = -1;
  invalidateAnalysis();
  release(t);
}

void Engine::panic(int64_t t) {
  panicAt_ = t;
  disarm(t);
  for (auto& i : bendIdleSince_) i = t - ms(kBendIdleMs);  // no waiting for tails
  centerIdleBends(t);
}

void Engine::testChord(int64_t t) {
  if (armed_ || t == panicAt_) return;
  voice({7, Quality::Major}, t);
  testUntil_ = t + ms(1000);
}

void Engine::setParam(int id, float value, int64_t t) {
  if (id < kEnable || id >= kParamEnd) return;
  value = sanitizeParam(id, value);
  const bool changed = value != params_[id];
  const bool high = value >= 0.5f;
  params_[id] = value;

  for (int s = 0; s < kSlots; ++s) {
    if (!changed) break;
    if (id == onParam(s) || id == partParam(s) || id == styleParam(s)) return slotChanged(s, t);
    if (id == channelParam(s)) {
      // Owned notes and bends remember their channel, so cleanup still goes to the old one.
      disarm(t);
      slots_[s] = {};
      return;
    }
  }

  switch (id) {
    case kEnable: {
      const bool edge = high && !enableHigh_;
      enableHigh_ = high;
      if (!high) {
        if (armed_) disarm(t);
      } else if (edge && !panicHigh_ && t != panicAt_) {
        disarm(t);  // drops any test chord and stale evidence
        armed_ = true;
      }
      break;
    }
    case kHold: {
      const bool edge = high != holdHigh_;
      holdHigh_ = high;
      if (!edge || !armed_) break;
      if (high) {
        if (fadeAt_ >= 0) {  // caught before it is gone
          accepted_ = voiced_;
          fadeAt_ = -1;
        }
        // Never freeze a chord that is still only a guess: wait for the detector.
        (accepted_.valid() && !unverified(t) ? frozen_ : waiting_) = true;
      } else {
        const bool wasFrozen = frozen_;
        frozen_ = waiting_ = false;
        if (!wasFrozen) break;
        if (cand_.valid() && confirmed_ && above_ && t - candSupport_ <= ms(kFreshMs)) {
          if (cand_ != accepted_) commit(cand_, heardBass(), t);
        } else {
          finish(t);
        }
      }
      break;
    }
    case kPanic: {
      const bool edge = high && !panicHigh_;
      panicHigh_ = high;
      if (edge) panic(t);
      break;
    }
    case kKey:
      if (changed) disarm(t);
      break;
    default: break;
  }
}

void Engine::track(const Evidence& e, bool above, int64_t t) {
  const Chord c = above ? e.chord : Chord{};
  if (c.valid()) {
    const int64_t gap = t - candSupport_;
    if (c != cand_ || gap > ms(confirmed_ ? kFreshMs : kGapMs)) {
      cand_ = c;
      candSince_ = t;
      confirmed_ = false;
    }
    candSupport_ = t;
    if (t - candSince_ >= ms(params_[kConfirmation])) confirmed_ = true;
  } else if (cand_.valid() && t - candSupport_ > ms(kFreshMs)) {
    cand_ = {};
    confirmed_ = false;
  }

  // Only confirmed harmony counts as continued playing, so lucky noise frames cannot
  // keep an old chord alive.
  if (c.valid() && confirmed_) uncertain_ = 0;
  else if (above && lastEvidence_ >= 0) uncertain_ += t - lastEvidence_;

  if (above) belowSince_ = -1;
  else if (belowSince_ < 0) belowSince_ = t;
  above_ = above;
  lastEvidence_ = t;
}

void Engine::onEvidence(const Evidence& e, int64_t t) {
  const bool above = e.rmsDb >= params_[kGate];
  bendNow_ = now_ = t;
  bpm_ = e.bpm;
  turn_ = e.turn;
  if (bpm_ <= 0) running_ = false;
  if (e.strum) { strumBefore_ = strumAt_; strumAt_ = t; }
  track(e, above, t);
  trackBass(e, t);
  trackLevel(e, t);

  if (testUntil_ >= 0 && t >= testUntil_) {
    testUntil_ = -1;
    release(t);
  }
  if (armed_ && !frozen_) {
    if (e.strum) keepTime(t);
    const Chord sure = heard(t);
    if (sure.valid() && sure == accepted_) {
      hintUntil_ = -1;
      if (waiting_) { waiting_ = false; frozen_ = true; }
    }
    if (sure.valid() && sure != accepted_ && !(unverified(t) && sure == hintFrom_)) {
      hintUntil_ = -1;
      commit(sure, heardBass(), t);
      if (waiting_) { waiting_ = false; frozen_ = true; }
    } else if (above && e.hint.valid() && e.hint != accepted_ && !waiting_) {
      hintFrom_ = accepted_;
      hintUntil_ = t + ms(kHintMs);
      uncertain_ = 0;  // doubt about the last chord says nothing about this one
      commit(e.hint, e.hintBass, t);
    } else if (accepted_.valid()) {
      const bool silent = belowSince_ >= 0 && t - belowSince_ >= ms(params_[kSilenceRelease]);
      if (silent || uncertain_ >= ms(kUncertainReleaseMs)) finish(t);
      else if (e.strum && !e.turn) strummed(t);
    }
    if (voiced_.valid() && ((chokedAt_ >= 0 && t - chokedAt_ >= ms(kChokeMs)) || (fadeAt_ >= 0 && cut_ <= 0))) release(t);
  }
  if ((e.strum && !(e.turn && !frozen_)) || (enterAt_ >= 0 && t >= enterAt_)) enter(t);
  tick(t);
  centerIdleBends(t);
  sync(t);  // retries anything the host could not take earlier
}

void Engine::commit(Chord c, int bass, int64_t t) {
  accepted_ = c;
  ++commits_;
  bassPlayed_ = params_[kBassNote] >= 0.5f ? bass : -1;
  bassPending_ = false;
  bassShare_ = 0;
  voice(c, t);
}

void Engine::finish(int64_t t) {
  bool held = false;
  for (int i = 0; i < kSlots; ++i) held |= on(i) && !pulsed(i) && !slots_[i].resting && !slots_[i].voicing.empty();
  if (!held || int(params_[kEnding]) == kEndingCut) return release(t);
  accepted_ = {};
  hintUntil_ = -1;
  fadeAt_ = t;
  enterAt_ = -1;
  running_ = bassPending_ = false;
  for (int i = 0; i < kSlots; ++i) {
    Slot& s = slots_[i];
    if (pulsed(i)) s.pulseUntil = -1;
    if (!s.resting) continue;
    if (part(i) == kSteel) s.bendFrom = float(s.bendTo = unmoved(s));
    s.voicing = {};
    s.resting = false;
  }
  sync(t);
}

void Engine::release(int64_t t) {
  accepted_ = {};
  voiced_ = {};
  enterAt_ = fadeAt_ = chokedAt_ = -1;
  running_ = bassPending_ = false;
  bassPlayed_ = -1;
  for (Slot& s : slots_) {
    if (s.resting) s.bendTo = unmoved(s);
    s.voicing = {};
    s.resting = false;
    s.pulseUntil = -1;
    s.line = -1;
    s.bendFrom = float(s.bendTo);  // the next note starts from where this one was heading
  }
  sync(t);
}

// MARK: Dynamics

void Engine::trackLevel(const Evidence& e, int64_t t) {
  strike_ = e.strike;
  if (frozen_) { chokedAt_ = -1; cut_ = cutSent_ = 1; return; }
  level_ = e.level;
  const bool silent = ledger_.count() == 0;
  const float depth = params_[kDynamics] / 100;
  if (level_ < 0) swell_ = -1;
  else {
    const float want = 1 - kSwellDepth * depth * (1 - level_);
    swell_ = silent || swell_ < 0 ? want : swell_ + 0.04f * (want - swell_);
  }
  if (!e.choked || int(params_[kEnding]) != kEndingFollow) chokedAt_ = -1;
  else if (chokedAt_ < 0) chokedAt_ = t;

  const float fade = fadeAt_ < 0 ? 1 : 1 - float(double(t - fadeAt_) / (params_[kFade] * rate_));
  const float choke = chokedAt_ < 0 ? 1 : 1 - float(double(t - chokedAt_ - ms(kChokeWaitMs)) / double(ms(kChokeMs - kChokeWaitMs)));
  const float cut = fade < choke ? fade : choke;
  cut_ = silent ? 1 : cut < 0 ? 0 : cut < cut_ + 0.08f ? (cut < 1 ? cut : 1) : cut_ + 0.08f;  // comes back smoothly
  if (++hops_ % 2 && !silent) return;  // 50 messages a second are enough
  swellSent_ = swell_;
  cutSent_ = cut_;
}

float Engine::touch(float level) const {
  return level < 0 ? 1 : std::exp2(params_[kDynamics] / 50 * (level - 0.5f));
}

void Engine::controls(NoteSet& notes, int64_t t) const {
  for (int c = 0; c < 16; ++c) {
    bool used = false, swelling = false;
    for (int i = 0; i < kSlots; ++i) {
      if (!voiced_.valid() || !on(i) || channel(i) != c) continue;
      used = true;
      swelling |= swells(i);
    }
    float value[kControls] = {-1, -1, -1, -1};
    // A test chord is only about routing, so it leaves levels alone.
    if (armed_ && swelling && swellSent_ >= 0 && params_[kDynamics] > 0) {
      const int k = int(params_[kSwell]);
      value[k] = swellSent_ * (k == kSwellVolume || k == kSwellBrightness ? 100 : 127);
    }
    if (armed_ && used && cutSent_ < 1) value[0] = (value[0] < 0 ? 127 : value[0]) * cutSent_;
    bool sounding = false;
    for (const auto& n : notes) sounding |= n.channel == c;
    const bool idle = bendIdleSince_[c] != kNotIdle && t - bendIdleSince_[c] >= ms(kBendIdleMs);
    for (int k = 0; k < kControls; ++k) {
      if (value[k] >= 0) notes.control(c, k, int(value[k] + 0.5f));
      // Not while a release tail rings, which would jump in level.
      else if (ledger_.moved(c, k) && (sounding || idle)) notes.control(c, k, kControlRest[k]);
    }
  }
}

// MARK: Bass note

int Engine::heardBass() const {
  if (bassHeard_ < 0 || !cand_.valid() || params_[kBassNote] < 0.5f) return -1;
  const int up = (bassHeard_ - cand_.root + 120) % 12;
  return up == 0 || up == 7 ? -1 : bassHeard_ % 12;
}

void Engine::trackBass(const Evidence& e, int64_t t) {
  if (e.strum) bassHeard_ = bassRaw_ = -1;
  if (strumAt_ < 0 || t - strumAt_ < ms(kBassWaitMs) || !cand_.valid()) return;
  if (e.bass != bassRaw_) { bassRaw_ = e.bass; bassSince_ = t; }
  if (bassRaw_ < 0) return;
  const int up = (bassRaw_ - cand_.root + 120) % 12;
  const bool inChord = up == 0 || up == 7 || up == (cand_.quality == Quality::Major ? 4 : 3);
  if (t - bassSince_ < ms(inChord ? kBassSureMs : kOddBassSureMs)) return;
  bassHeard_ = bassRaw_;
  const Chord sure = heard(t);
  if (!armed_ || frozen_ || !sure.valid() || sure != accepted_) return;
  bassWant_ = heardBass();
  bassPending_ = false;
  const float share = e.bassAmp / std::pow(10.f, e.rmsDb / 20);
  if (bassWant_ == bassPlayed_) { bassShare_ = share; return; }
  // When a low string dies away, one that was struck with it is left over as the lowest. It is
  // weaker than a new bass note would be, and it is not new.
  if (share < kBassShare * bassShare_ || t - strumAt_ > ms(kBassLateMs)) return;
  bassPending_ = true;
  bool wait = false;
  for (int i = 0; i < kSlots; ++i) wait |= part(i) == kBass && on(i) && !slots_[i].resting && abrupt(i);
  if (!wait) applyBass(t);
}

void Engine::applyBass(int64_t t) {
  if (!bassPending_) return;
  bassPending_ = false;
  bassPlayed_ = bassWant_;
  unsigned mask = 0;
  for (int i = 0; i < kSlots; ++i) {
    if (part(i) != kBass || !on(i)) continue;
    slots_[i].voicing = bassVoicing(voiced_, bassPlayed_);
    if (!slots_[i].resting && !clocked(i)) mask |= 1u << i;
  }
  if (mask) strike(mask, t, touch(strike_));
}

bool Engine::sharesChannel(int slot) const {
  for (int i = 0; i < kSlots; ++i)
    if (i != slot && on(i) && channel(i) == channel(slot)) return true;
  return false;
}

float Engine::bendAt(const Slot& s, int64_t t) const {
  const float x = float(double(t - s.bendStart - ms(kBendDelayMs)) / double(ms(kBendMs)));
  if (x <= 0) return s.bendFrom;
  if (x >= 1) return float(s.bendTo);
  return s.bendFrom + (float(s.bendTo) - s.bendFrom) * x * x * (3 - 2 * x);
}

void Engine::voiceSlot(int i, int64_t t) {
  Slot& s = slots_[i];
  if (part(i) == kBass) {
    s.voicing = bassVoicing(voiced_, bassPlayed_);
    return;
  }
  if (part(i) != kSteel) {
    s.voicing = chooseVoicing(voiced_, style(i) == kStyleLine ? sounding(i) : s.voicing, part(i));
    s.line = -1;
    s.lineAt = t;
    return;
  }
  if (!on(i)) {  // keeps its bend, which the channel may still have
    s.voicing = {};
    return;
  }
  // The bend alternates between center and a whole step up. Each new note is struck at the bend
  // the channel already has and slides to the other one, so ringing notes never jump in pitch.
  const bool bends = !sharesChannel(i);
  const int last = s.voicing.empty() ? partSpec(kSteel).center : s.voicing.notes[0] + s.bendTo;
  s.bendFrom = bends ? bendAt(s, t) : 0;
  if (s.resting) s.bendTo = unmoved(s);  // the slide it was chosen for never happened
  const int to = bends && s.bendTo == 0 ? kBendSteps : 0;
  const int note = chooseSteelNote(voiced_, last, bends ? to - s.bendTo : 0);
  s.bendTo = to;
  s.bendStart = t;
  s.voicing = {};
  if (note >= 0) s.voicing.notes[0] = int16_t(note - to);
}

Style Engine::style(int i) const {
  const Style s = Style(int(params_[styleParam(i)]));
  if (part(i) == kSteel || (s == kStyleLine && part(i) != kPad && part(i) != kStrings)) return kStyleSimple;
  return s;
}

int Engine::grid(int i) const {
  switch (style(i)) {
    case kStyleEighths: case kStyleArpeggio: return 2;
    case kStyleFastArpeggio: return 1;
    default: return 0;
  }
}

int64_t Engine::pulseLength(int i) const {
  const double most = part(i) == kSynth ? ms(kPulseMs) : ms(kLoosePulseMs);
  if (!clocked(i)) return int64_t(most);
  const double gate = 0.85 * grid(i) * sixteenth();
  return int64_t(part(i) == kSynth && gate > most ? most : gate);
}

Voicing Engine::sounding(int i) const {
  const Slot& s = slots_[i];
  const Style how = style(i);
  Voicing v = s.voicing;
  if (v.empty()) return v;
  if (how == kStyleLine && s.line >= 0) {
    v.notes[v.notes[2] >= 0 ? 2 : 1] = int16_t(s.line);
  } else if (how == kStyleArpeggio || how == kStyleFastArpeggio) {
    static constexpr int order[8] = {0, 1, 2, 3, 2, 1, 2, 1};
    int16_t up[4] = {v.notes[0], v.notes[1], v.notes[2], int16_t(v.notes[0] + 12)};
    if (part(i) == kBass) {  // root, fifth and octave. A slash note only has its octave
      up[2] = up[3];
      up[1] = up[3] = bassPlayed_ < 0 ? int16_t(up[0] + 7) : up[0];
    } else if (up[2] < 0) {
      up[2] = up[3];
      up[3] = up[1];
    }
    v = {};
    v.notes[0] = up[order[s.step % 8]];
  }
  return v;
}

void Engine::voice(Chord c, int64_t t) {
  voiced_ = c;
  fadeAt_ = -1;
  if (armed_ && bpm_ > 0) {
    const bool struck = strumAt_ >= 0 && double(t - strumAt_) < 4 * sixteenth();
    if (struck || !running_) startClock(struck ? strumAt_ : t, t);
  }
  unsigned again = 0;
  for (int i = 0; i < kSlots; ++i) {
    Slot& s = slots_[i];
    voiceSlot(i, t);
    s.pulseUntil = t + pulseLength(i);
    s.struck = t;
    s.step = 0;
    s.gain = armed_ && !swells(i) ? touch(strike_) : 1;
    s.resting = false;
    if (restrikes(i)) again |= 1u << i;
    if (armed_ && abrupt(i) && !inTime(t)) rest(i, t);
  }
  sync(t, again);
  sync(t);
}

bool Engine::abrupt(int i) const {
  const int entry = int(params_[entryParam(i)]);
  if (entry != kEntryAuto) return entry == kEntryOnBeat;
  return part(i) == kBass || restrikes(i);
}

bool Engine::inTime(int64_t t) const {
  if (strumAt_ < 0) return true;  // nothing to be late for
  const int64_t late = t - strumAt_;
  return late <= ms(kInTimeMs) || late > ms(bpm_ > 0 ? kCountedMs : kPlayingMs);
}

void Engine::rest(int i, int64_t t) {
  slots_[i].resting = true;
  slots_[i].pulseUntil = -1;
  slots_[i].bendStart = kNever;  // released notes keep their pitch
  if (bpm_ <= 0) { enterAt_ = -1; return; }
  // Chords change on beats, so the beat is counted from the strum that brought this one.
  const int64_t beat = ms(60000.0 / bpm_);
  enterAt_ = strumAt_ + ((t - strumAt_) / beat + 1) * beat;
}

void Engine::enter(int64_t t) {
  enterAt_ = -1;
  if (!frozen_) applyBass(t);
  bool any = false;
  for (int i = 0; i < kSlots; ++i) {
    Slot& s = slots_[i];
    if (!s.resting) continue;
    s.resting = false;
    any = true;
    if (part(i) == kSteel) s.bendStart = t;
    if (pulsed(i)) s.pulseUntil = frozen_ ? -1 : t + pulseLength(i);
    if (!swells(i)) s.gain = touch(strike_);
    s.struck = t;
  }
  if (any) sync(t);
}

void Engine::strike(unsigned slots, int64_t t, float gain) {
  for (int i = 0; i < kSlots; ++i) if (slots >> i & 1) slots_[i].pulseUntil = -1;
  sync(t, slots);
  for (int i = 0; i < kSlots; ++i) {
    if (!(slots >> i & 1)) continue;
    Slot& s = slots_[i];
    ++s.step;
    s.gain = gain;
    s.struck = t;
    s.pulseUntil = t + pulseLength(i);
  }
  sync(t);
}

/// A strum that does not change the chord.
void Engine::strummed(int64_t t) {
  applyBass(t);
  // The strums a drummer would mark: those on a beat, and those that push after a beat left empty.
  bool marked = t - strumBefore_ >= ms(300);
  if (running_) {
    const double p = sixteenth(), last = tick_ - p;
    const int nearest = double(t) - last < p / 2 ? count_ - 1 : count_;
    marked = nearest % 4 == 0 || double(t - strumBefore_) >= 3.6 * p;
  }
  unsigned mask = 0;
  bool lines = false;
  for (int i = 0; i < kSlots; ++i) {
    const Slot& s = slots_[i];
    if (!on(i) || s.resting || s.struck == t) continue;
    if (style(i) == kStyleStrums ? marked : pulsed(i) && !clocked(i)) mask |= 1u << i;
    lines |= style(i) == kStyleLine && bpm_ <= 0 && t - s.lineAt >= ms(1500);
  }
  if (lines) moveLines(t);
  if (mask) strike(mask, t, touch(strike_));
}

void Engine::moveLines(int64_t t) {
  for (int i = 0; i < kSlots; ++i) {
    Slot& s = slots_[i];
    if (style(i) != kStyleLine || !on(i) || s.resting || s.voicing.empty()) continue;
    const Voicing v = sounding(i);
    const int top = v.notes[2] >= 0 ? 2 : 1;
    s.line = nextLineNote(voiced_, v.notes[top], v.notes[top - 1] + 3, partSpec(part(i)).high, s.lineUp);
    s.lineAt = t;
  }
}

void Engine::startClock(int64_t at, int64_t t) {
  if (!running_) stretch_ = 1;
  running_ = true;
  keptAt_ = at;
  count_ = 1;
  tick_ = double(at) + sixteenth();
  carry_ = 0;
  for (; tick_ <= double(t); tick_ += sixteenth()) ++count_;
}

void Engine::keepTime(int64_t t) {
  if (bpm_ <= 0 || !accepted_.valid()) return;
  if (!running_) return startClock(t, t);
  const double p = sixteenth(), at = count_ - (tick_ - double(t)) / p;  // in sixteenths
  // Most strums are eighths, so those catch from further away than the sixteenths between them.
  double off = at - 2 * std::floor(at / 2 + 0.5);
  if (std::fabs(off) > 0.6) {
    off = at - std::floor(at + 0.5);
    if (std::fabs(off) > 0.3) return;
  }
  const double passed = double(t - keptAt_) / p;
  keptAt_ = t;
  if (passed > 1.5 && passed < 20) {
    stretch_ *= 1 + 0.15 * off / passed;
    stretch_ = stretch_ < 0.92 ? 0.92 : stretch_ > 1.08 ? 1.08 : stretch_;
  }
  if (off < 0) {  // early: play it with the strum
    carry_ = -0.4 * off * p;
    tick_ = double(t);
  } else {
    tick_ += 0.6 * off * p;
  }
}

void Engine::tick(int64_t t) {
  if (!running_ || double(t) < tick_) return;
  now_ = t;
  int now = count_;
  while (double(t) >= tick_) {
    now = count_++;
    tick_ += sixteenth() + carry_;
    carry_ = 0;
  }
  if (frozen_ || !accepted_.valid() || turn_ || t - strumAt_ > ms(kCountedMs)) return;
  if (now % 4 == 0) applyBass(t);
  unsigned mask = 0;
  for (int i = 0; i < kSlots; ++i) {
    Slot& s = slots_[i];
    if (!on(i) || !clocked(i) || now % grid(i) || double(t - s.struck) < 0.5 * grid(i) * sixteenth()) continue;
    s.resting = false;
    mask |= 1u << i;
  }
  if (now % 8 == 0) moveLines(t);
  if (mask) strike(mask, t, touch(level_) * (now % 4 == 0 ? 1.f : now % 2 == 0 ? 0.85f : 0.75f));
  else sync(t);
}

void Engine::slotChanged(int i, int64_t t) {
  // A slot joins or leaves the current chord at once, also under Hold.
  slots_[i].pulseUntil = -1;  // a synth waits for the next strum
  if (part(i) != kSteel) slots_[i].bendFrom = float(slots_[i].bendTo = 0);
  slots_[i].voicing = {};
  slots_[i].resting = false;
  slots_[i].line = -1;
  slots_[i].step = 0;
  slots_[i].gain = swells(i) ? 1 : touch(level_);
  if (voiced_.valid()) voiceSlot(i, t);
  // A slot switched on mid-chord also comes in with the music.
  if (armed_ && !frozen_ && voiced_.valid() && fadeAt_ < 0 && on(i) && !pulsed(i) && abrupt(i) && !inTime(t)) rest(i, t);
  // Bend moves a whole channel. A steel slot that now shares its channel goes on unbent.
  for (int k = 0; k < kSlots; ++k) {
    Slot& s = slots_[k];
    if (part(k) != kSteel || !on(k) || !sharesChannel(k)) continue;
    if (!s.voicing.empty()) s.voicing.notes[0] = int16_t(s.voicing.notes[0] + s.bendTo);
    s.bendFrom = float(s.bendTo = 0);
  }
  sync(t);
}

void Engine::centerIdleBends(int64_t t) {
  bool due = false;
  for (int c = 0; c < 16; ++c) {
    if ((!ledger_.bent(c) && !ledger_.moved(c)) || ledger_.ownsAny(c)) { bendIdleSince_[c] = kNotIdle; continue; }
    if (bendIdleSince_[c] == kNotIdle) bendIdleSince_[c] = t;
    if (t - bendIdleSince_[c] < ms(kBendIdleMs)) continue;
    due = true;
    for (int i = 0; i < kSlots; ++i)
      if (channel(i) == c) {
        Slot& s = slots_[i];
        if (s.resting && part(i) == kSteel && !s.voicing.empty()) s.voicing.notes[0] = int16_t(s.voicing.notes[0] + s.bendTo);
        s.bendFrom = float(s.bendTo = 0);
      }
  }
  if (due) sync(t);
}

void Engine::sync(int64_t t, unsigned without) {
  NoteSet notes;
  for (int c = 0; c < 16; ++c)
    if (ledger_.bent(c) && bendIdleSince_[c] != kNotIdle && t - bendIdleSince_[c] >= ms(kBendIdleMs)) notes.bend(c, kBendCenter);
  for (int i = 0; i < kSlots; ++i) {
    if (!on(i)) continue;
    const Slot& s = slots_[i];
    const int ch = channel(i);
    if (part(i) == kSteel && !sharesChannel(i)) {
      if (!s.voicing.empty() && !(without >> i & 1)) {
        const float v = kBendCenter + bendAt(s, bendNow_) / params_[kBendRange] * kBendCenter;
        notes.bend(ch, v >= 16383 ? 16383 : int(v + 0.5f));
      }
    } else if (ledger_.bent(ch)) {
      notes.bend(ch, kBendCenter);
    }
    if (s.resting || (pulsed(i) && now_ >= s.pulseUntil) || (without >> i & 1)) continue;
    const float velocity = params_[velocityParam(i)] * s.gain + 0.5f;
    notes.add(sounding(i), ch, velocity < 1 ? 1 : velocity > 127 ? 127 : int(velocity));
  }
  controls(notes, t);
  ledger_.sync(notes, sink_, t);
}

State Engine::state() const {
  if (testUntil_ >= 0) return State::TestChord;
  if (!armed_) return State::Off;
  if (frozen_) return State::Held;
  if (waiting_) return State::WaitingToHold;
  if (fadeAt_ >= 0) return State::Fading;
  return accepted_.valid() ? State::Following : State::Listening;
}

}  // namespace bloom
