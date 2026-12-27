#include "bloom/Detector.h"

#include <algorithm>
#include <cmath>

namespace bloom {
namespace {
constexpr float kPi = 3.14159265358979f;
constexpr int kLowMidi = 39, kHighMidi = 88, kBassHighMidi = 57;
constexpr int kPerSemitone = 3;
constexpr int kBins = (kHighMidi - kLowMidi) * kPerSemitone + 1;
constexpr int kBassBins = (kBassHighMidi - kLowMidi) * kPerSemitone + 1;

float midiHz(float m) { return 440.f * std::exp2((m - 69.f) / 12.f); }

struct Dot { float re, im; };
/// Eight-lane dot product. Written out so it vectorizes without relaxed float flags.
Dot dot(const float* x, const float* c, const float* s, int n) {
  float re[8] = {}, im[8] = {};
  int i = 0;
  for (; i + 8 <= n; i += 8)
    for (int k = 0; k < 8; ++k) { re[k] += x[i + k] * c[i + k]; im[k] += x[i + k] * s[i + k]; }
  Dot d{0, 0};
  for (int k = 0; k < 8; ++k) { d.re += re[k]; d.im += im[k]; }
  for (; i < n; ++i) { d.re += x[i] * c[i]; d.im += x[i] * s[i]; }
  return d;
}

struct Peak { float midi, amp; };
/// Interpolated local maxima, ascending in pitch.
int findPeaks(const float* m, int n, float floor, Peak* out, int maxOut) {
  int count = 0;
  for (int i = 1; i + 1 < n && count < maxOut; ++i) {
    if (m[i] < floor || m[i] < m[i - 1] || m[i] <= m[i + 1]) continue;
    const float den = m[i - 1] - 2 * m[i] + m[i + 1];
    const float d = den < 0 ? 0.5f * (m[i - 1] - m[i + 1]) / den : 0.f;
    out[count++] = {kLowMidi + (i + d) / kPerSemitone, m[i]};
  }
  return count;
}

int pitchClass(float midi) { return (int(std::lround(midi)) % 12 + 12) % 12; }
}  // namespace

void Detector::buildKernels(std::vector<Kernel>& ks, std::vector<float>& table, int bins, float maxMs, float q) {
  ks.clear();
  table.clear();
  const int maxLen = int(maxMs * 0.001f * decRate_);
  for (int b = 0; b < bins; ++b) {
    const float hz = midiHz(kLowMidi + float(b) / kPerSemitone);
    const int len = std::min(maxLen, int(q / hz * decRate_));
    const Kernel k{int(table.size()), len};
    std::vector<float> w(len);
    float sum = 0;
    for (int i = 0; i < len; ++i) sum += w[i] = 0.5f - 0.5f * std::cos(2 * kPi * (i + 0.5f) / len);
    const double w0 = 2.0 * M_PI * hz / decRate_;
    for (int i = 0; i < len; ++i) table.push_back(float(2 * w[i] / sum * std::cos(w0 * i)));
    for (int i = 0; i < len; ++i) table.push_back(float(2 * w[i] / sum * std::sin(w0 * i)));
    ks.push_back(k);
  }
}

void Detector::prepare(double rate) {
  rate_ = rate;
  factor_ = std::max(1, int(std::lround(rate / 6000)));
  decRate_ = rate / factor_;

  // 50 Hz second-order Butterworth high-pass: removes DC and rumble, keeps low E at 82 Hz.
  const double w = 2 * M_PI * 50 / rate, c = std::cos(w), al = std::sin(w) / std::sqrt(2.0), a0 = 1 + al;
  b0_ = float((1 + c) / 2 / a0); b1_ = float(-(1 + c) / a0); b2_ = b0_;
  a1_ = float(-2 * c / a0); a2_ = float((1 - al) / a0);

  const int taps = 12 * factor_;
  fir_.assign(taps, 0);
  double sum = 0;
  for (int i = 0; i < taps; ++i) {
    const double x = i - (taps - 1) / 2.0, fc = 2400.0 / rate;
    const double sinc = x == 0 ? 2 * fc : std::sin(2 * M_PI * fc * x) / (M_PI * x);
    const double r = 2 * M_PI * i / (taps - 1);
    sum += fir_[i] = float(sinc * (0.42 - 0.5 * std::cos(r) + 0.08 * std::cos(2 * r)));
  }
  for (float& v : fir_) v = float(v / sum);
  firBuf_.assign(2 * taps, 0);

  buildKernels(kernels_, table_, kBins, cfg_.chromaWindowMs, 34.f);
  buildKernels(bassKernels_, bassTable_, kBassBins, cfg_.bassWindowMs, 1e6f);
  printTable_.clear();
  for (int k = 0; k < kPrints; ++k) {
    const int len = printLength_[k] = int((30 + 10 * k) * 0.001 * decRate_);
    printOffset_[k] = int(printTable_.size());
    for (int b = 0; b < kPrintBins; ++b) {
      const double w0 = 2 * M_PI * midiHz(float(kLowMidi + b)) / decRate_;
      const auto win = [&](int i) { return 0.5 - 0.5 * std::cos(2 * M_PI * (i + 0.5) / len); };
      for (int i = 0; i < len; ++i) printTable_.push_back(float(win(i) * std::cos(w0 * i)));
      for (int i = 0; i < len; ++i) printTable_.push_back(float(win(i) * std::sin(w0 * i)));
    }
  }
  mag_.assign(kBins, 0);
  bassMag_.assign(kBassBins, 0);

  const int n = int(std::max(cfg_.bassWindowMs, cfg_.chromaWindowMs) * 0.001 * decRate_) + 1;
  ring_.assign(n, 0);
  line_.assign(n, 0);
  powerWin_.assign(int(cfg_.chromaWindowMs * 0.001f * decRate_), 0);
  float ps = 0;
  for (size_t i = 0; i < powerWin_.size(); ++i)
    ps += powerWin_[i] = 0.5f - 0.5f * std::cos(2 * kPi * (i + 0.5f) / powerWin_.size());
  for (float& v : powerWin_) v /= ps;
  reset();
}

void Detector::reset() {
  z1_ = z2_ = 0;
  phase_ = firPos_ = ringPos_ = 0;
  std::fill(firBuf_.begin(), firBuf_.end(), 0.f);
  std::fill(ring_.begin(), ring_.end(), 0.f);
  std::fill(std::begin(energy_), std::end(energy_), 0.0);
  std::fill(std::begin(energyCount_), std::end(energyCount_), int64_t(0));
  std::fill(std::begin(chroma_), std::end(chroma_), 0.f);
}

void Detector::push(const float* x, int n) {
  const int taps = int(fir_.size());
  for (int i = 0; i < n; ++i) {
    // A NaN from upstream would otherwise poison the filter state permanently.
    const float in = std::isfinite(x[i]) ? x[i] : 0.f;
    float y = b0_ * in + z1_;
    z1_ = b1_ * in - a1_ * y + z2_;
    z2_ = b2_ * in - a2_ * y;
    if (std::fabs(z1_) < 1e-20f) z1_ = 0;
    if (std::fabs(z2_) < 1e-20f) z2_ = 0;
    energy_[0] += double(y) * y;
    ++energyCount_[0];
    firBuf_[firPos_] = firBuf_[firPos_ + taps] = y;
    firPos_ = (firPos_ + 1) % taps;
    if (++phase_ >= factor_) {
      phase_ = 0;
      ring_[ringPos_] = dot(&firBuf_[firPos_], fir_.data(), fir_.data(), taps).re;
      ringPos_ = (ringPos_ + 1) % int(ring_.size());
    }
  }
}

void Detector::magnitudes(const std::vector<Kernel>& ks, const std::vector<float>& table, float* out, int count) {
  const float* end = line_.data() + line_.size();
  for (int b = 0; b < count; ++b) {
    const Kernel& k = ks[b];
    const Dot d = dot(end - k.length, &table[k.offset], &table[k.offset + k.length], k.length);
    out[b] = std::sqrt(d.re * d.re + d.im * d.im);
  }
}

bool Detector::fingerprint(int k, float* out) const {
  float recent[512];
  const int len = std::min(printLength_[k], 512), size = int(ring_.size());
  for (int i = 0; i < len; ++i) recent[i] = ring_[(ringPos_ - len + i + size) % size];
  float norm = 0;
  for (int b = 0; b < kPrintBins; ++b) {
    const float* table = &printTable_[printOffset_[k] + 2 * b * printLength_[k]];
    const Dot d = dot(recent, table, table + printLength_[k], len);
    const float mag = std::sqrt(d.re * d.re + d.im * d.im);
    norm += mag;
    out[b] = std::sqrt(mag);  // flattens the loudest partials
  }
  if (norm < 1e-5f) return false;
  norm = 1 / std::sqrt(norm);
  for (int b = 0; b < kPrintBins; ++b) out[b] *= norm;
  return true;
}

Evidence Detector::analyze(int key, Chord current, float gateDb) {
  Evidence e;
  double en = 0;
  int64_t cnt = 0;
  for (int i = 0; i < 3; ++i) { en += energy_[i]; cnt += energyCount_[i]; }
  for (int i = 3; i > 0; --i) { energy_[i] = energy_[i - 1]; energyCount_[i] = energyCount_[i - 1]; }
  energy_[0] = 0;
  energyCount_[0] = 0;
  e.rmsDb = cnt ? float(10 * std::log10(en / double(cnt) + 1e-12)) : -120.f;
  if (e.rmsDb < gateDb) return e;

  std::rotate_copy(ring_.begin(), ring_.begin() + ringPos_, ring_.end(), line_.begin());
  magnitudes(kernels_, table_, mag_.data(), kBins);
  magnitudes(bassKernels_, bassTable_, bassMag_.data(), kBassBins);

  const float top = *std::max_element(mag_.begin(), mag_.end());
  Peak peaks[64];
  const int np = findPeaks(mag_.data(), kBins, 0.04f * top, peaks, 64);

  // Tonality: sinusoids put their power in a few peaks, scratches and noise do not.
  float power = 1e-12f, tonal = 0;
  const float* tail = line_.data() + line_.size() - powerWin_.size();
  for (size_t i = 0; i < powerWin_.size(); ++i) power += powerWin_[i] * tail[i] * tail[i];
  for (int i = 0; i < np; ++i) tonal += 0.5f * peaks[i].amp * peaks[i].amp;
  e.tonality = std::min(1.f, tonal / power);

  // Pitch-class profile. Peaks that sit on a 3rd, 5th, 6th or 7th harmonic of a lower peak are
  // mostly discounted, so a single string cannot supply its own fifth and third.
  std::fill(std::begin(chroma_), std::end(chroma_), 0.f);
  static const struct { float semis; } harmonics[] = {{19.02f}, {27.86f}, {31.02f}, {33.69f}};
  for (int i = 0; i < np; ++i) {
    float weight = 1;
    for (int j = 0; j < i; ++j)
      for (const auto& h : harmonics)
        if (std::fabs(peaks[i].midi - peaks[j].midi - h.semis) < 0.5f && peaks[j].amp > 0.2f * peaks[i].amp)
          weight = 0.15f;
    chroma_[pitchClass(peaks[i].midi)] += weight * std::sqrt(peaks[i].amp / top);
  }
  float maxC = 1e-9f, norm = 0;
  for (float c : chroma_) maxC = std::max(maxC, c);
  for (float& c : chroma_) { c /= maxC; norm += c * c; }
  norm = std::sqrt(norm);

  int bass = -1;
  {
    Peak low[16];
    const float bassTop = *std::max_element(bassMag_.begin(), bassMag_.end());
    const int nb = findPeaks(bassMag_.data(), kBassBins, std::max(0.3f * bassTop, 0.1f * top), low, 16);
    if (nb) { bass = pitchClass(low[0].midi); e.bass = int(std::lround(low[0].midi)); e.bassAmp = low[0].amp; }
  }

  struct Ranked { float score = -1; int index = -1; bool third = false; } best, second;
  for (int idx = 0; idx < 24; ++idx) {
    const Chord ch = Chord::fromIndex(idx);
    const bool major = ch.quality == Quality::Major;
    const int r = ch.root;
    const auto c = [&](int iv) { return chroma_[(r + iv) % 12]; };
    const int third = major ? 4 : 3;
    // Extensions fold into the parent triad: 7, maj7 and add9 for major, 7 for minor.
    static const int majorExt[] = {-1, 10, 11, 2}, minorExt[] = {-1, 10};
    const int* ext = major ? majorExt : minorExt;
    const int extCount = major ? 4 : 2;
    float s = 0;
    for (int x = 0; x < extCount; ++x) {
      float num = c(0) + 0.8f * c(third) + 0.9f * c(7), len = 1 + 0.64f + 0.81f;
      if (ext[x] >= 0) { num += 0.6f * c(ext[x]); len += 0.36f; }
      s = std::max(s, num / (norm * std::sqrt(len)) - (ext[x] >= 0 ? 0.02f : 0.f));
    }
    if (bass >= 0) {
      const int iv = (bass - r + 12) % 12;
      if (iv == 0) s += cfg_.bassBonus;
      else if (iv != third && iv != 7) s -= cfg_.bassBonus;
    }
    if (key > 0) {
      const int deg = (r - (key - 1) + 12) % 12;
      if (major ? (deg == 0 || deg == 5 || deg == 7) : (deg == 2 || deg == 4 || deg == 9)) s += cfg_.keyBonus;
    }
    if (current.valid() && idx == current.index()) s += cfg_.switchPenalty;
    const bool complete = c(third) >= 0.2f && c(0) >= 0.2f;
    if (!complete) s -= 0.15f;  // still ranked, so a missing third shows up as ambiguity
    const Ranked k{s, idx, complete};
    if (k.score > best.score) { second = best; best = k; }
    else if (k.score > second.score) second = k;
  }

  e.best = Chord::fromIndex(best.index);
  e.runnerUp = Chord::fromIndex(second.index);
  e.score = std::clamp(best.score, 0.f, 1.f);
  e.margin = std::max(0.f, best.score - second.score);
  if (e.tonality < cfg_.minTonality) e.reject = Reject::NotTonal;
  else if (!best.third) e.reject = Reject::NoThird;
  else if (e.score < cfg_.minScore) e.reject = Reject::LowScore;
  else if (e.margin < cfg_.minMargin) e.reject = Reject::Ambiguous;
  else { e.reject = Reject::None; e.chord = e.best; }
  return e;
}

}  // namespace bloom
