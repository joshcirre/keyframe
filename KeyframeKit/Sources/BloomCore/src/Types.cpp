#include "bloom/Types.h"

#include <cmath>
#include <cstring>

namespace bloom {

float sanitizeParam(int id, float v) {
  const ParamSpec s = paramSpec(id);
  if (!std::isfinite(v)) return s.def;
  if (v < s.min) v = s.min;
  if (v > s.max) v = s.max;
  if (id == kTempo && v < kMinTempo) return 0;
  return s.integral ? std::round(v) : v;
}

void chordName(Chord c, char out[8]) {
  static const char* names[12] = {"C", "C♯", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"};
  std::strcpy(out, c.valid() ? names[c.root] : "—");
  if (c.valid() && c.quality == Quality::Minor) std::strcat(out, "m");
}

Chord parseChord(const char* s) {
  static const int pcs[7] = {9, 11, 0, 2, 4, 5, 7};
  if (!s || *s < 'A' || *s > 'G') return {};
  int pc = pcs[*s++ - 'A'];
  if (*s == '#') { ++pc; ++s; }
  else if (*s == 'b') { --pc; ++s; }
  Quality q = Quality::Major;
  if (*s == 'm') { q = Quality::Minor; ++s; }
  if (*s) return {};
  return {int8_t((pc + 12) % 12), q};
}

}  // namespace bloom
