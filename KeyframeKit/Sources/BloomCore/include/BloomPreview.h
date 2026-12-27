#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

// Bounded test performance. No arbitrary MIDI, audio or files from the sender.
typedef struct { int root, minor, bass; } KFChord;
typedef struct { int frame; uint8_t status, a, b; } KFEvent;
int KFRehearse(const KFChord *chords, int count, int frames, double bpm, int part, int style,
               int velocity, int dynamics, KFEvent *out, int capacity);
#ifdef __cplusplus
}
#endif
