// Glue between a host adapter and the engine: owns the sample clock, analysis hops, a control
// queue from other threads, and a lock-free status snapshot for the UI.
//
// Threading: prepare() must not overlap render. post*() and status() may be called from any
// thread. Everything else is render-thread only and does not allocate, lock or block.
#pragma once
#include <atomic>
#include <cstdint>
#include <mutex>
#include "bloom/Detector.h"
#include "bloom/Dynamics.h"
#include "bloom/Engine.h"
#include "bloom/Memory.h"
#include "bloom/Strum.h"

namespace bloom {

struct Status {
  State state = State::Off;
  bool armed = false, caughtUp = false, clipping = false, rightOnly = false, outputAvailable = false;
  Chord sounding, live, best;
  Chord next;       // predicted, once the song has been learned
  float bpm = 0;    // 0 when unclear
  int bass = -1;    // pitch class of the bass note when it is not the root
  float level = -1; // how hard the guitar is played, 0-1
  int known = 0;    // chords learned by sound
  Reject reject = Reject::BelowGate;
  float score = 0, margin = 0, rmsDb = -120;
  uint32_t eventsSent = 0, sendErrors = 0;
  int ownedNotes = 0;
};

class Kernel {
 public:
  Kernel();

  void prepare(double sampleRate);

  // Any thread.
  void postParam(int id, float value);
  float latestParam(int id) const { return latest_[id].load(std::memory_order_relaxed); }
  void postReset() { resets_.fetch_add(1); posted_.fetch_add(1); }
  void postTestChord() { tests_.fetch_add(1); posted_.fetch_add(1); }
  Status status() const;

  // Render thread, in order: begin, any mix of process/applyParam/disarm, end.
  void begin(MidiSink sink, bool discontinuity);
  /// left may be null for silence. right is only inspected for the wrong-channel warning.
  void process(const float* left, const float* right, int frames);
  void applyParam(int id, float value);
  void bypass() { if (engine_.armed()) engine_.disarm(clock_); }
  void end();

  int64_t clock() const { return clock_; }
  const SongMemory& memory() const { return memory_; }
  const Engine& engine() const { return engine_; }
  const Evidence& lastEvidence() const { return evidence_; }

  /// Replay hook, called after every analysis hop.
  void (*onHop)(void* context, int64_t t, const Evidence& e) = nullptr;
  void* hopContext = nullptr;

 private:
  void remember();
  float tempo() const { return engine_.param(kTempo) > 0 ? engine_.param(kTempo) : memory_.bpm(); }
  struct Msg { int id; float value; };
  static constexpr uint32_t kQueue = 256;

  Detector detector_;
  StrumDetector strum_;
  Dynamics dynamics_;
  SongMemory memory_;
  bool wasArmed_ = false, wasSounding_ = false;
  float capo_ = 0;
  Engine engine_;
  Evidence evidence_;
  double rate_ = 48000;
  int hop_ = 480, untilHop_ = 480;
  int64_t clock_ = 0, clipUntil_ = 0;
  float peakL_ = 0, peakR_ = 0;
  bool rightOnly_ = false;

  std::mutex producer_;  // serializes non-render producers only
  Msg queue_[kQueue];
  std::atomic<uint32_t> head_{0}, tail_{0};
  std::atomic<bool> overflow_{false};
  std::atomic<float> latest_[kParamEnd];
  // Panic never travels through the queue, so it cannot be dropped or delayed by other traffic.
  std::atomic<uint32_t> panics_{0}, resets_{0}, tests_{0}, posted_{0};
  uint32_t panicsSeen_ = 0, resetsSeen_ = 0, testsSeen_ = 0;
  uint32_t handledInBlock_ = 0;  // Only publish this after the block's arm state is visible.

  // Snapshot fields are independent relaxed atomics: a torn read is one stale UI frame.
  std::atomic<uint32_t> sFlags_{0}, sSent_{0}, sErrors_{0}, sHandled_{0};
  std::atomic<int> sState_{0}, sSounding_{-1}, sLive_{-1}, sBest_{-1}, sReject_{0}, sOwned_{0}, sNext_{-1}, sKnown_{0}, sBass_{-1};
  std::atomic<float> sScore_{0}, sBpm_{0}, sLevel_{-1}, sMargin_{0}, sRms_{-120};
};

}  // namespace bloom
