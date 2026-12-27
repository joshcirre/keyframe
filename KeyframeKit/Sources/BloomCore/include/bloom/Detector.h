// Baseline chord detector: decimate, constant-Q style peak spectrum, pitch-class profile with
// overtones discounted, then major/minor template match with an explicit "unknown" result.
// Replaceable: the engine only depends on Evidence.
#pragma once
#include <cstdint>
#include <vector>
#include "bloom/Types.h"

namespace bloom {

struct DetectorConfig {
  float minScore = 0.72f;
  float minMargin = 0.10f;
  float switchPenalty = 0.03f;   // extra margin needed to leave the established chord
  float minTonality = 0.30f;     // share of signal power explained by spectral peaks
  float chromaWindowMs = 110.f;  // longest window used for pitch classes
  float bassWindowMs = 160.f;
  float keyBonus = 0.03f;
  float bassBonus = 0.05f;
};

class Detector {
 public:
  explicit Detector(DetectorConfig config = {}) : cfg_(config) {}

  /// Allocates. Call off the render thread.
  void prepare(double sampleRate);
  void reset();
  /// Real-time safe. Feeds any number of mono samples.
  void push(const float* x, int n);
  /// Real-time safe, bounded work. key: 0 auto, 1-12. current: chord to favor staying on.
  Evidence analyze(int key, Chord current, float gateDb);

  /// Shape of the spectrum over just the last 30-80 ms (k = 0-5), scaled to unit length. For
  /// comparing strums with each other, not for naming chords. False when there is no signal.
  static constexpr int kPrints = 6, kPrintBins = 48;
  bool fingerprint(int k, float* out) const;

  const float* chroma() const { return chroma_; }

 private:
  struct Kernel { int offset, length; };

  void magnitudes(const std::vector<Kernel>& ks, const std::vector<float>& table, float* out, int count);
  void buildKernels(std::vector<Kernel>& ks, std::vector<float>& table, int bins, float maxMs, float q);

  DetectorConfig cfg_;
  double rate_ = 48000, decRate_ = 6000;
  int factor_ = 8, phase_ = 0;

  // High-pass biquad on the analysis copy.
  float b0_ = 1, b1_ = 0, b2_ = 0, a1_ = 0, a2_ = 0, z1_ = 0, z2_ = 0;

  std::vector<float> fir_, firBuf_;  // firBuf_ is double-length for contiguous reads
  int firPos_ = 0;
  std::vector<float> ring_, line_, powerWin_;
  int ringPos_ = 0;

  std::vector<Kernel> kernels_, bassKernels_;
  std::vector<float> table_, bassTable_;
  std::vector<float> mag_, bassMag_;
  int printLength_[kPrints] = {}, printOffset_[kPrints] = {};
  std::vector<float> printTable_;

  double energy_[4] = {};  // per-push-group energy for a ~30 ms RMS
  int64_t energyCount_[4] = {};
  float chroma_[12] = {};
};

}  // namespace bloom
