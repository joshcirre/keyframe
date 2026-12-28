# Switchboard setup

Open **Studio** on Mac or tap **Edit** in the iPhone or iPad player. The first time you open a set, you’ll see Board. Each device remembers your last view. All three views work on the same set. Switching views keeps your current part and edits and lets playback continue.

| View | Use it to | Mac shortcut |
| --- | --- | --- |
| **Board** | Choose one song, read the selected part and adjust its layers. | ⌘1 |
| **Run sheet** | Review the playing order, keys and tempo changes between songs. | ⌘2 |
| **Grid** | Compare the same layer across parts. Select a cell to edit it. | ⌘3 |

The five small keys on a part pad follow the layers in order. On a guitar set the first key represents dry guitar. The remaining keys show which layers are on. A count beside the keys indicates extra layers. Scroll sideways to reach longer arrangements.

## Mac

Try **Listen** in Board, move to another part, then open Grid to compare levels. **S** solos a layer. Click the name of a layer to inspect its sound, or **+ Layer** to browse. **Previous**, **Next** and **Jump** follow the same order in every view. **Stage** opens the performance screen. See the [Studio guide](Studio.md) for editing, auditioning and sending a set.

## iPhone and iPad

To try a disposable set with Xcode, run `./iOS/Rehearse.command switchboard` from the project root and choose **Play → Edit**. The rehearsal uses the same import path as a Mac set and starts on Chorus with four Apple sampler channels. It runs offline in a dedicated simulator and leaves your library alone.

- **Browse** using the set order or the song title menu. A border marks the part you’re looking at. The speaker shows the part currently playing. You can check another song while the current one plays.
- **Recall** by tapping a part pad. This also sends the part’s configured MIDI messages. To edit without playing it, tap its pencil or press and hold the pad.
- **Adjust a part** by moving a saved level in Board or tapping a value to open the mix editor. A dash keeps the live level, **Off** mutes the channel and **0%** saves a zero level. A change to a saved mix takes effect on the next recall. Tap **Apply** to hear a pending change now. Tap the channel name to edit the channel itself.
- **Reorder** moves individual presets in the order the controller will use. Song headings group adjacent parts. Newly imported sets also keep each occurrence of a repeated song separate and show any supplied chart details. Earlier sessions continue to work without charts.
- **Perform** returns to the live controls. On iPhone Duo in book position, the parts sit on the left and the mix on the right. In tabletop position, the mix is below the fold.

For a quick check, open a part in Grid, change a channel and choose **Cancel**. Its previous value should remain. Save the same change and switch to Board. The new value should be visible there while the live channel keeps playing as before. Recall the part to hear the change.
