# Bloom in Keyframe

Keyframe uses Josh Cirre’s Bloom engine at commit `2ca6346a065fda71e9b3ed7099b86131c30a6d46`. The [MIT license](Bloom-LICENSE.txt) is bundled in the Mac and iPad apps. The command-line library has no dependency on the audio engine.

## Source map

| Bloom checkout | KeyframeKit |
| --- | --- |
| `Core/include/bloom/*.h` | `Sources/BloomCore/include/bloom/` |
| `Core/src/*.cpp` | `Sources/BloomCore/src/` |
| `BloomAU/BloomAudioUnit.h` | `Sources/StudioBloom/include/BloomAudioUnit.h` |
| `BloomAU/BloomAudioUnit.mm` | `Sources/StudioBloom/BloomAudioUnit.mm` |
| `LICENSE` | `Bloom-LICENSE.txt` |

Seventeen of the 21 files match that revision. Keep these two changes when refreshing the snapshot.

- `Kernel.h` and `Kernel.cpp` publish the handled control count after publishing the block's arm state. A read between the first render's start and end must still see a pending Enable press.
- `BloomAudioUnit.h` and `BloomAudioUnit.mm` serialize the private Mac host's parameter writes with the unit's periodic readback. An old readback cannot clear a new press. The render thread takes no locks.

Keyframe owns `BloomPreview.h`, `BloomPreview.cpp`, the module map, `StudioBloom.h`, `StageRouter.mm` and `StageDeck.mm`. Preserve these files when refreshing the snapshot. Check for removed and newly added source files, compare the copies against the chosen commit, then update the revision here.

## Three audio paths

- **Listen** feeds a bounded chord chart and regular strokes into the C++ engine. The bridge produces events for one part at a time. Both apps render those events with the same patch loader and offline audio graph.
- **Mac Live** registers the Bloom effect privately within the host process. A guitar input drives chord detection and six MIDI slots. Monitoring the dry input has its own gain and starts off. Launching Studio installs no system plug-in.
- **iPad Live** uses the separately installed Bloom AUv3 on the guitar input. An incoming sound check creates a separate offline copy of the requested instrument and its active inserts. Performance audio must be stopped and the user must opt in from Sounds.

## Verification after updating Bloom

Run the package tests and both native app suites. `LiveGraphTests` checks the Mac effect with synthetic input. The shared `PlatformChecks/StageComparison.swift` attaches the rendered stereo PCM for each test part to the Mac and iPad test results. Compare those captures and check slot parameter identifiers, note release, tempo, dynamics, input silence and dry monitoring before testing a physical rig.
