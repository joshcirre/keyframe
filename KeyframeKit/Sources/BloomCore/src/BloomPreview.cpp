#include "BloomPreview.h"
#include "bloom/Engine.h"
#include <algorithm>
#include <cmath>

namespace {
struct Track {
    KFEvent *events;
    int capacity, count = 0;
    bool full = false;
    static bool send(void *raw, int64_t frame, const uint8_t bytes[3]) {
        auto &track = *static_cast<Track *>(raw);
        if (track.count == track.capacity) { track.full = true; return false; }
        track.events[track.count++] = {int(frame), bytes[0], bytes[1], bytes[2]};
        return true;
    }
};
}

// Exercise the same state machine as a live guitar. Substitute a known
// concert-pitch chord at the detector boundary so the test is repeatable on
// both devices. Bloom still owns voicing, sync, dynamics, expression and bends.
int KFRehearse(const KFChord *chords, int count, int frames, double bpm, int part, int style,
               int velocity, int dynamics, KFEvent *out, int capacity) {
    constexpr int rate = 44100;
    if (!chords || !out || count < 1 || count > 16 || capacity <= 0 ||
        !(bpm >= 20 && bpm <= 300) || frames < 1024 || frames > 12 * rate ||
        part < 0 || part >= bloom::kParts || style < 0 || style >= bloom::kStyles) return -1;
    for (int n = 0; n < count; ++n) {
        if (chords[n].root < 0 || chords[n].root > 11 || chords[n].bass < 0 || chords[n].bass > 11) return -1;
    }
    Track track{out, capacity};
    bloom::Engine engine;
    engine.prepare(rate);
    engine.setSink({&track, Track::send});
    engine.setParam(bloom::partParam(0), float(part), 0);
    engine.setParam(bloom::styleParam(0), float(style), 0);
    engine.setParam(bloom::kVelocity, float(velocity), 0);
    engine.setParam(bloom::kDynamics, float(dynamics), 0);
    engine.setParam(bloom::kTempo, float(bpm), 0);
    engine.setParam(bloom::kEnable, 1, 0);
    // Feed five-millisecond analysis hops and a downstroke on each beat.
    const int stop = frames - std::min(frames / 8, rate / 5);
    int previous = -1, beat = -1;
    for (int t = 0; t < stop; t += 220) {
        const int i = int(int64_t(t) * count / frames);
        const auto &chord = chords[i];
        const int nextBeat = int(t * bpm / (60.0 * rate));
        bloom::Evidence e;
        e.chord = bloom::Chord::fromIndex(chord.root + (chord.minor ? 12 : 0));
        e.strum = previous != i || nextBeat != beat;
        e.reject = bloom::Reject::None;
        e.score = e.margin = e.tonality = 1;
        e.rmsDb = -19;
        e.level = e.strike = nextBeat % 2 == 0 ? 0.9f : 0.72f;
        e.bpm = float(bpm);
        e.bass = 36 + chord.bass;
        e.bassAmp = 1;
        // A known chart change is available on the attack, before confirmation.
        if (previous != i) {
            e.hint = e.chord;
            e.hintBass = chord.bass == chord.root ? -1 : chord.bass;
        }
        engine.onEvidence(e, t);
        previous = i;
        beat = nextBeat;
    }
    engine.disarm(stop);
    return track.full ? -1 : track.count;
}
