#include "bloom/Voicing.h"

#include <cstdlib>
#include <tuple>

namespace bloom {

Voicing chooseVoicing(Chord chord, const Voicing& prev, Part part) {
  Voicing best;
  if (!chord.valid()) return best;
  const PartSpec spec = partSpec(part);
  if (part == kBass) {
    return bassVoicing(chord, -1);
  }
  const int third = chord.quality == Quality::Major ? 4 : 3;
  bool tone[12] = {};
  tone[chord.root] = tone[(chord.root + third) % 12] = tone[(chord.root + 7) % 12] = true;

  std::tuple<int, int, int> bestCost{};
  const auto consider = [&](const Voicing& v) {
    int lost = 0, movement = 0, sum = 0;
    for (int i = 0; i < spec.voices; ++i) {
      sum += v.notes[i];
      if (prev.empty()) continue;
      lost += !prev.contains(v.notes[i]);
      movement += std::abs(v.notes[i] - prev.notes[i]);
    }
    const auto cost = std::make_tuple(lost, movement, std::abs(sum - spec.voices * spec.center));
    if (best.empty() || cost < bestCost) { best = v; bestCost = cost; }
  };
  // Ascending loops mean the first of equal candidates is lexicographically smallest.
  for (int a = spec.low; a <= spec.high; ++a) {
    if (!tone[a % 12]) continue;
    for (int b = a + 1; b < a + 12 && b <= spec.high; ++b) {
      if (!tone[b % 12]) continue;
      if (spec.voices == 2) { consider({{{int16_t(a), int16_t(b), -1}}}); continue; }
      for (int c = b + 1; c < a + 12 && c <= spec.high; ++c)
        if (tone[c % 12]) consider({{{int16_t(a), int16_t(b), int16_t(c)}}});
    }
  }
  return best;
}

Voicing bassVoicing(Chord chord, int played) {
  Voicing v;
  if (!chord.valid()) return v;
  const int low = partSpec(kBass).low;
  const int pc = played < 0 || (played - chord.root + 12) % 12 == 7 ? chord.root : played;
  v.notes[0] = int16_t(low + (pc - low % 12 + 12) % 12);
  return v;
}

int nextLineNote(Chord chord, int from, int low, int high, bool& up) {
  static const bool major[12] = {1, 0, 1, 0, 1, 0, 0, 1, 0, 1, 0, 0}, minor[12] = {1, 0, 0, 1, 0, 1, 0, 1, 0, 0, 1, 0};
  const bool* scale = chord.quality == Quality::Major ? major : minor;
  for (int turn = 0; turn < 2; ++turn, up = !up)
    for (int n = from + (up ? 1 : -1); n >= low && n <= high; n += up ? 1 : -1)
      if (scale[(n - chord.root + 120) % 12]) return n;
  return from;
}

int chooseSteelNote(Chord chord, int last, int approach) {
  if (!chord.valid()) return -1;
  const PartSpec spec = partSpec(kSteel);
  const bool minor = chord.quality == Quality::Minor;
  int best = -1;
  for (int n = spec.low; n <= spec.high; ++n) {
    const int degree = (n - chord.root + 12) % 12;
    if (degree != 0 && degree != 7 && degree != (minor ? 3 : 4)) continue;
    if (degree == 3 && approach > 0) continue;  // from the flat second
    if (degree == 4 && approach < 0) continue;  // from the sharp fourth
    if (best < 0 || std::abs(n - last) < std::abs(best - last)) best = n;
  }
  return best;
}

}  // namespace bloom
