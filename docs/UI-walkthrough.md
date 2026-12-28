# Keyframe native walkthrough

This review covers the iPad and iPhone player, the remote, the Mac app and its supporting editors. The design keeps **Play** as the first action. It separates the controls a player reaches for in the middle of a song from the ones used to prepare a show.

## What the current apps support

- The iPad player recalls sounds and mixes, routes instruments and audio inputs, and hosts effects. This checkout has no iPad loop recorder or Freeze/Hold control. Backing-track and zone editor captures come from standalone Mac test windows.
- To prepare an iPad show, use [Studio](Studio.md) on the Mac. Studio and the KeyframeKit tools work with the same library format. The Mac **Songs** and **Setlist** windows edit a local Mac session. A Mac song section and a preset are separate records.
- The short code and copy action remain available. The earlier review flagged pairing for a separate security check before public distribution. This pass leaves that protocol unchanged.

## Choose a theme

Use the palette button on Start or **Edit → Settings → Appearance**. Choose one of the eight themes, then switch among Auto, Light and Dark. Auto gives Play a dark faceplate and Edit a light one. Mac has the same eight choices under **Settings → Appearance** and retains its saved Light or Dark setting. See [Themes](Themes.md) for the full bank, code and test routes.

## Try the sample show

In the Mac app, choose **Setlist → Open Studio…** and **Try an acoustic set** in an empty library. Choose **Listen** and switch between **Chorus** and **Intro**. Click the headphones on a muted layer, then click them again. Check that the original mix returns with the layer still muted. Change its tone, try a Mac sound and undo the edit. Save stays on this Mac.

Choose **Stage** and check the cue, next cue, notes and source labels. Try **Play through**, interrupt it with a solo, and press Esc. A stage rehearsal needs no MIDI controller or microphone. Use [Play live](Studio.md#perform-on-mac) to check a physical rig. The separate rehearsal app below exercises the iPad player.

Use the speaker in the footer to change the rehearsal output. Playback should stop. Press **Listen** and check a layer and a patch comparison. Disconnecting a selected output should stop the check without sending the mix to another device. Live follows the devices selected under Mac Sound settings.

On a Mac with Xcode and an iPad simulator runtime, open [Rehearse.command](../iOS/Rehearse.command). The script creates or reuses an iPad named **Keyframe Rehearsal** and installs a separate Debug app. Choose **Play** to start. For a different show, run one of these from the repository root.

```bash
./iOS/Rehearse.command                # Sunday morning, 12 pads and four channels
./iOS/Rehearse.command switchboard    # Three songs, four parts each. Choose Play, then Edit.
./iOS/Rehearse.command empty          # Start with a blank player
./iOS/Rehearse.command band           # Scroll through 12 channels and 72 pads
./iOS/Rehearse.command stress         # Long titles and mixed scripts
./iOS/Rehearse.command offline        # Saved keyboard, pedal and interface are absent
./iOS/Rehearse.command missing        # Recover a failed effect
./iOS/Rehearse.command midi-unavailable
./iOS/Rehearse.command sync           # Open Mac setlists to inspect a delivery
./iOS/Rehearse.command mac-show       # Import the Mac package in Mac setlists
./iOS/Rehearse.command remote-six     # Choose Remote control
KEYFRAME_UI_THEME=tape ./iOS/Rehearse.command
```

Add `--no-window` to launch the iPad sample without opening the Simulator window. Relaunching resets the sample show. It uses temporary files, simulated devices and an offline audio engine. No sound comes from the speakers. Keep real account keys and show files out of this practice app. To remove it, delete **Keyframe Rehearsal** in Xcode’s Devices and Simulators window. The other simulator libraries are separate.

### Rehearse a guitar set on iPhone Duo

Install the iPhone Duo runtime in Xcode. Build Bloom for an iPhone **simulator**, including its AUv3 extension. The rehearsal uses its own simulator named **Keyframe Duo Rehearsal**. To install Bloom there and open the sample, run this from the repository root.

```bash
KEYFRAME_BLOOM_SIM_APP="/absolute/path/to/Bloom.app" ./iOS/Rehearse.command duo-guitar
```

After the first install, run `./iOS/Rehearse.command duo-guitar`. Choose **Play**. This is a disposable 12-cue set with an acoustic input, pad, bass, pulse synth and steel. Leave Bloom off at first, choose **Chorus**, arm it, lock the mixer and use the simulator’s pose controls. Test the outer display in both orientations, book and tabletop positions, and the flat inner display. Check that the same cue stays selected, the mixer lock survives, and the level of the input stays at 74%. Try hiding the faders at each fold. **Panic** should turn Bloom off.

The demo feeds a repeating G chord through the actual plug-in while the app is active. The meters respond, but the simulator neither opens the microphone nor plays through the speakers. Reopening the rehearsal app starts the guitar set over. Run the following checks with the KeyframeUITests scheme. The guitar tests require the installed Bloom AU. Use [the physical soundcheck](Guitar-and-sounds.md#soundcheck-with-iphone-duo) for timing, live monitoring and interface recovery.

| Check | What to verify |
| --- | --- |
| `testAcousticSetupExplainsMissingBloomBeforeCreate` | When Bloom is unavailable, the reason and Check again appear before the key controls. Cancel leaves audio running. |
| `testBuildAcousticRigWithoutMacAndReopenItDisarmed` | From a blank library, choose a key and tempo, cancel without changing audio, create the rig and relaunch. The cue and dry level return with accompaniment off. |
| `testSaveAcousticSessionWithoutChangingTheOpenShow` | Save a separate acoustic session while playing another show. Check that the cue, output level and running engine stay unchanged. Stop audio, load the copy and verify that Bloom starts disarmed. |
| `testBloomDisconnectClosesEditorAndKeepsTheLiveMix` | Simulate the Audio Unit invalidation notification with the editor open. Retry restores the insert, preserves the cue and waits for a deliberate arm. |
| `testGuitarFootswitchesAndPanicKeepDryAudioLive` | A failed Bloom load, Retry, cue changes and both Panic controls leave the acoustic level alone. |
| `testMonoJackOnlyChangesAtSoundcheckAndFeedsBothSides` | Selecting input 2 feeds both sides. Switching to a different interface with the same channel count silences the assigned channel. |
| `testBufferCanOnlyBeAdjustedAtSoundcheck` | The short buffer preference can only change with audio stopped. |

### Try the Mac mixer

Open [the Mac rehearsal](../KeyframeMac/Rehearse.command). It builds **Keyframe Rehearsal** with a separate identifier and a local sandbox. It leaves the normal Keyframe app and its recovery files alone. The sample loads four Apple samplers and a delay using manual rendering. The plugin list is fixed, and the app has no microphone or network entitlement. MIDI hardware and remote advertising stay off. The sample resets each time it launches. The File menu still works with files you select. Keep personal show files separate and use copies.

```bash
./KeyframeMac/Rehearse.command               # Build and open the Mac sample
./KeyframeMac/Rehearse.command --check       # Load, recall and verify silently
./KeyframeMac/Rehearse.command --build-only  # Print the built app path
```

Set `KEYFRAME_REHEARSAL_DERIVED_DATA` to an absolute directory to keep a check’s build files in a separate location. The script names only the Debug app so the audio libraries keep distinct filenames.

Select **Songs → Open Skies**. Compare Intro and Chorus. The first fader moves from 61.5% to 82% and the number of unmuted channels changes. Open **Setlist** with ⌘L. Check the notes by the first entry, move forward, and choose **Soundcheck** for an empty list. This example includes both Mac presets and song sections. The same titles are deliberate. The setlist references the presets, while the Songs editor changes the sections.

## A first rehearsal

1. Choose **Play**. The name on the button is the session that will open. In **Edit**, add an instrument, choose the sound, then open its **MIDI** tab and choose an input. New instruments start with MIDI input off. An offline source keeps its saved name.
2. Create a preset. Set the key and tempo, then use **Mix** to choose which channels it recalls. A channel with recall off keeps its live settings. Save a second preset with an obvious change.
3. Choose **Perform**. Switch pads. Check the title, sounding key, tempo, meter and mute state. Hold a pad in **Edit** or use the pencil to change it. If the live settings differ from the edited preset, tap the pad to apply it.
4. Try a fine adjustment, move two faders together and swipe across the mixer to reach another channel. Lock the mixer and change presets. **Panic** remains available. Hide the mixer with the grid button, then restore it. Drag the divider to change the split.
5. Save a copy in **Edit → Settings → Session**. On a second device, choose **Remote control** and select the host. Both players share master and channel controls. A Mac host sends its song sections as pads. Older hosts may only offer a master fader.
6. To prepare the iPad from a Mac, use the [KeyframeKit workflow](../README.md#prepare-an-ipad-setlist-on-a-mac). An incoming setlist appears in the footer. Review it under **Mac setlists** before opening it. Save any changes worth keeping first.

## Decisions and regression checks

| Before | After | Why it matters |
| --- | --- | --- |
| Live and setup controls competed for space. On a phone, names and tempo could run together. | Studio in Auto uses a dark background, an orange active pad, a stable header and a dedicated Edit action. Setup uses light panels. A channel opened directly from Perform stays dark through the plugin browser and nested pickers. | The current song, key and Panic action are easy to find from a stand. |
| A slow audio interface could leave the first Play action waiting on the main thread. | The first audio activation runs in the background. After 300 ms the player shows progress and a Back button. | Leaving the screen prevents a late response from opening the player. A second attempt can still succeed. |
| Tapping a switch label or the gap beside the switch could do nothing. | The full row is at least 44 points high. The switch keeps its native drag behavior. | The test taps both sides of the control, drags the switch and scrolls across the row without toggling it. |
| Renaming a new preset could bring up text selection while the keyboard was appearing. | Focusing the field preserves the suggestion and keeps Save enabled. The first keystroke replaces the suggestion. | A draft made of spaces cannot be saved. Existing names remain editable. |
| A short peak on the right channel could disappear from a meter. Mac CPU sampling leaked references to threads. | Both apps meter all channels and keep a peak until the next display update. Mac releases every thread reference. | Tests check a one-frame pulse followed by silence, the last interleaved sample, invalid samples and repeat CPU reads. |
| Editing a pad depended on a long press. | An explicit pencil and a separate Reorder action sit in Edit. Holding still works. | Opening a draft leaves the sounding preset alone. |
| Edited values could look live before the performer recalled them. | The header shows the sounding key and tempo. The pad marks pending sound changes. | A player can prepare a change without hearing it early. |
| Two effects could have the same manufacturer and name. | Both apps distinguish Audio effect from Music effect when the maker publishes both. Saved sessions still use the original component identity. | A simulator test loads both, bypasses one and deletes the other. A Mac test adds them in reverse order and checks both types after decoding the saved channel. |
| A one-section setlist could say “Theme” in large type on every pad. | A song with one pad gets the large title. For songs with several pads, the section gets the large title. | A 14-song import exposed the problem. A mixed set keeps Intro and Chorus prominent for the first song and shows the second song by title. The edit and reorder controls identify the song as well as the section. |
| The last partially visible channel put a live Mute button against the screen edge. | Wide mixers fit complete strips, with a position and total when there’s room. The scrolling area stays inside the phone’s landscape margins. | A 12-channel check measures the Mute frames before and after scrolling. A separate exercise reached the last of 58 mixer channels. |
| A swipe could block mixer scrolling. Slow adjustments could fail when the first drag distance was zero. | Vertical drags adjust the fader. A zero initial distance uses the gesture’s velocity to determine direction. Horizontal movement scrolls the mixer. | The walkthrough checks slow and regular drags on both axes. The 12-channel check crosses the controls and mutes the last channel without changing any levels. |
| Three presets could occupy a single row on an iPad mini and leave more than half the playing area empty. | Short sets sit in the middle of the bank. In a nearly square space, two or three pads stack when there’s room to play them all. | Opening the three-preset Mac delivery checks that every pad is reachable beside the mixer. Hiding the mixer on a landscape iPad gives the pads room to sit side by side. |
| A growing library squeezed targets and could hide the new or active pad. | Pads have minimum dimensions. The grid scrolls to the active pad on rotation. New channels and presets are revealed. | The single-preset, 72-preset and 1,000-preset cases use the same controls. |
| Longer song names could collapse into identical fragments above several pads. | The small title can use up to three lines. Compact remote strips use a shorter pan readout when needed. | The pad size, active marker, section, tempo, full spoken name and pan value stay available. |
| A disconnected keyboard could look like an ordinary saved route. A saved MIDI destination could read as None. | The player marks missing, disabled and unassigned inputs in the channel header. The channel and MIDI pickers keep the names of offline gear. Choosing None explicitly clears the output. | When the named keyboard disconnects during sustain, the sound releases. The fader stays in place and the same keyboard plays again on reconnect. |
| An instrument could show “MIDI off” while playing ChordPad notes. A keyboard assigned to ChordPad could appear to be an ordinary direct input. | ChordPad-only parts identify their source. The editor explains when to assign a target, configure the secondary zone or reconnect a controller. | With direct input set to None, the sampler plays a chord, holds its root on a second pad and goes quiet after the last pad is released. |
| A missing keyboard on Mac could make it seem that no controller could play that part. | The inspector, channel help and spoken value explain that a different MIDI device may play the part until the keyboard returns. | The Mac sampler test confirms it ignores the other device while the named keyboard is connected, then responds to it when the keyboard is missing. |
| Mapping a parameter could silently choose CC 74. Saving a chord-map edit could discard secondary buttons. | The selected CC travels with its parameter. The chord-map draft retains all untouched assignments. | A control change or octave adjustment only affects the intended assignment. |
| Changing the AI provider could reuse the previous provider’s saved key. | If a key is saved, changing providers requires a replacement. Saving replaces the previous key. | The previous provider’s stored key never appears in the field for the new provider. Cancel keeps the existing provider and key. |
| Free mode could crowd out Mute in landscape at the largest text setting. The Settings title could break mid-word. | Key controls use the spare space beside Free in short windows. A sheet header uses a smaller type size when its title and actions do not fit. | The largest type test checks the front channel and all seven live actions against each other and the status bar in both orientations. |
| A floating iPad window could place its system buttons over the song title, Home or the remote host. A failed plugin’s Retry label could cover the top of its fader at the largest text size. | A floating window reserves space at the leading edge. Edit moves a crowded title to a second line. The shortest channel bank reduces the gaps between controls. | The full-screen margins remain unchanged on rotation. With Free mode and a failed effect, the channel name, Retry, fader and Mute get separate touch targets. |
| A second instrument could load successfully and still be interrupted by the first choice reporting a missing channel. | Pending changes name the requested instrument. A late result from a superseded request stays quiet. A genuine failure names the sound that remains selected. | The player can keep working while an instrument loads and knows which sound is still live. |
| A failed write could dismiss Settings, report the wrong saved copy and show an early success notification. | Settings waits for disk writes before confirming. Save failures stay beside the action and mark the affected copies in the list. | The player can retry without leaving the open session. The test verifies that the recovered copy exists after relaunch. |
| A failed plugin, an unreadable sound and a waiting editor were hard to distinguish. | The channel shows what failed. Recovery can retry a slot, continue after a stalled restore or dismiss a pending editor. | The player can find the affected channel without rebuilding the entire session. |
| An unusually long received title could move the faders and push the confirmation out of the popover. | The notification fits a fixed area. The confirmation names both sessions and has short Open and Cancel actions. | A delivery cannot move a control under a finger or replace the active show silently. |
| The MIDI indicator could show zero inputs after a system service failure. Learn could wait indefinitely. | The stage shows an amber warning. The affected editors and Settings explain how to recover, and unavailable Learn and Scan buttons stay disabled. | A simulated service error checks that pad recall, mute and Panic still work. A separate Release test checks reconnection with real virtual MIDI ports. |
| Add Audio could hang while trying to open a microphone that iOS had already blocked. The live display could give the impression that all audio was working. | A live channel waits for permission. Denial leaves it editable, keeps the instruments playing and shows where to restore access. No microphone prompt is needed for instruments. | The Release check declines the system prompt and reopens the show. A manual render checks a keyboard, a blocked input, restored access at 75% and another denial. |
| A feedback warning changed the fader’s travel by 54.5 points on an 11-inch iPad. | A live status bar warning fits without changing the controls. The channel and Audio pages explain how to restore the input. | The same finger position still means the same level. Other instruments remain playable. |
| The pinned master hid part of the sixth channel on a Mac show. | In landscape, the remote reserves space for six full channel strips on each of the three iPads. Wider banks scroll beside the master. | The test checks all six Mute buttons and the master. On the 13-inch iPad it also checks the last of 24 pads. |
| On a phone the master covered the third strip and names such as Grand piano were cut short. | Narrow banks fit whole strips, names have two lines and a horizontal swipe stops at the next group of strips. | The portrait test checks three complete channels, scrolls to the fourth and confirms that the master stayed put and no channel level changed. |
| The remote dropped a Mac root note because the two hosts send it in different formats. | The remote reads both Mac note names and iOS pitch classes. A fresh bank with no active selection clears the highlight. | The pad reports the host’s key and no longer points to a previous show. |
| The Mac mixer could keep the previous song name and tempo after a setlist recall. A preset number could highlight an unrelated section on a remote. | The mixer follows the last recalled item. A Mac preset clears the section selection. Edits refresh the remote’s section list. | The regression test reorders the queue, recalls Home, returns to the earlier song and checks the tempo, key and active section index. |
| Mac audio settings could claim a device switch succeeded when it failed. Returning to System default left the old device stored. | Only an accepted output selection is saved. A missing or rejected output has a recovery message. | The preference survives a failed switch, then clears on a successful return to the system output. Refreshing the list cannot redirect a show to a reused device number. |
| More than one Mac editor could be listening for MIDI Learn. A queued command could move the master after opening another show. | The last Learn request is the only one listening. Canceling and reopening the same control starts a fresh request. Queued messages check the current show’s mappings. | A pedal sent for a deleted mapping can no longer take the new show from 63% to silence. Removing a different channel keeps the intended target listening. |
| The Mac could remember a MIDI destination after choosing None, or keep a port number after it disconnected. | A missing rack remains named and offline. None clears that name. Automatic Helix selection applies when no destination is saved. | A test reassigns the old port number to a Helix, then returns the saved rack on a new port. |
| A failed Mac audio, MIDI or network startup could look stopped, empty or permanently busy. | The status and Settings distinguish these failures. A scan or Learn control that requires an unavailable MIDI client stays disabled. | Retrying audio clears the warning on success. With MIDI unavailable, Mute changes the measured output and Panic reaches the engine. |
| A stalled Mac plugin could hold the loading screen open indefinitely. An instrument change could unload a working sound before its replacement was ready. | After five seconds, the player can continue with loaded plugins. The FX warning opens the saved slot. A replacement instrument takes over only after it loads. | Tests release a delayed instrument and effect after continuing. Neither changes the running mix, and both saved settings survive. |
| A Mac fader could respond to an accessibility action while reporting an unknown role. Identical plugins had identical spoken labels. | AppKit recognizes each fader as a slider, with its name, limits and percentage. Each instrument button names its channel. | An accessibility step moves a recalled 61.5% level to 62.5%. It leaves the adjacent channel and the master alone. Mouse and keyboard tests exercise the same controls. |
| The Mac had two View menus. Select Setlist didn’t indicate which list was active. | Show Setlist now lives in the native View menu. A checkmark follows the chosen setlist or None. Next and Previous name the presets they recall. | The command menu and the setlist window now agree about which list and entries can be played. |
| A Mac pedal could ask for an effect editor several times and release it before the first reply. A late response could open a window or post an error over the mixer. | The mixer and inspector share one pending request per plugin. Slow editors show a cancel control. Releasing the pedal or removing the plugin cancels its request. | Tests hold both editor replies, cancel one at a time and return the first reply after a retry. |
| The Mac had competing appearance settings. | One stored light/dark selection drives the views and native windows. | The selected setting agrees with the actual interface. |
| Some screens used their own fixed colors. | One shared palette drives the faceplate, text, active keys, meters and faders. The chooser previews the actual controls. | Players can use one appearance across tasks and confirm which theme is selected. |
| Mac song drafts and setlist reordering could change what a selection referred to. | Drafts use stable IDs. The active section, trigger assignments and setlist selection follow the intended item. | Cancel leaves the original intact and edits no longer target an unrelated row. |

## What can disrupt a show

High-impact issues can stop a performance, change a sound unexpectedly or lose an edit. Medium-impact issues can slow setup or make the state of the show ambiguous. These are regression cases to check after changes to the player.

| Impact | How to reproduce | Expected behavior and location |
| --- | --- | --- |
| High | Hold a plugin callback while opening a Mac session. Continue, then deliver the late response. | [The channel](../KeyframeMac/Engine/MacChannelStrip.swift) discards the late reply. [The mixer](../KeyframeMac/Views/MixerView.swift) marks the affected strip and opens the saved effect. |
| High | Unplug a Mac output and assign its identifier to another device. | [Audio](../KeyframeMac/Engine/MacAudioEngine.swift) and [MIDI](../KeyframeMac/Engine/MacMIDIEngine.swift) settings preserve the saved choice. Confirm an audio interface explicitly after refreshing. MIDI reconnects by name. |
| High | Start with the MIDI service unavailable, then try to learn a controller. | [The MIDI engine](../iOS/Keyframe/Engine/MIDIEngine.swift) keeps the system error. Check MIDI input in Settings, save and reopen Keyframe. Verify controller input before the show. |
| High | Decline microphone access after adding Audio, then relaunch. | [The engine](../iOS/Keyframe/Engine/AudioEngine.swift) stays in playback mode, leaves the input editable and reports why it is silent. |
| High | Start a fader move just as a set arrives or the output changes to the speaker. | [The footer](../iOS/Keyframe/Views/PerformanceView.swift) reports the event. The track keeps its bounds and the show stays selected. |
| High | Hold a note, switch keys, release the note and press Panic while locked. | [The player](../iOS/Keyframe/KeyframeApp.swift) still routes Panic. [The sampler recording test](../iOS/KeyframeTests/AudioRestoreTests.swift) checks the held and subsequent notes. |
| High | Save a named session when the destination is unwritable. Retry after restoring access. | [The session store](../iOS/Keyframe/Models/Session.swift) tracks each failed write. The player confirms the recovered save and keeps the active show. |
| High | Cancel a new Mac setlist. Move entries around a playing item, then change between Songs and Setlist. | [The setlist editor](../KeyframeMac/Views/SetlistEditorView.swift) dismisses safely and keeps the correct entry. [The session](../KeyframeMac/Models/MacSession.swift) updates the sounding title, key and tempo. |
| Medium | Play ChordPad with the direct input set to None. Disconnect the controller. | [The route indicator](../iOS/Keyframe/Views/PerformanceDesign.swift) distinguishes ChordPad only, setup needed, reserved input and offline. |
| Medium | Resize a floating iPad window while editing, then enter Perform or Remote. | [The header inset](../iOS/Keyframe/Views/PerformanceDesign.swift) avoids the system window controls and clears when the player returns to full screen. |

### Interrupting a gesture

On an 11-inch iPad simulator, a temporary build recorded touches at the window and counted button actions separately. Six bursts of two, three or five taps landed on Mute and three on a pad, first with four channels and then with twelve. The same 60 releases produced 42 actions with the default scroll delay and 60 with immediate touch tracking. The permanent tests include `testLiveButtonsCancelOnDragAndAcceptQuickTaps` and `testRemoteCommandsReachHost`.

| Where | Interrupted by | What happened | Fix |
| --- | --- | --- | --- |
| Live pads and Mute | A second tap immediately after release | The scroll view dropped the second tap in each burst. A double tap could leave a channel muted. | [LiveScrollTouches](../iOS/Keyframe/Views/PerformanceDesign.swift) lets the buttons track immediately in the live grids and channel banks. Native buttons still trigger on release. |
| Mac plugin editor | Two controller values above the threshold, then a release | The inspector and pedal asked for the same editor three times and an outdated reply raised an alert. | [PluginWindowManager](../KeyframeMac/Views/PluginWindowManager.swift) keeps one request per window and drops canceled replies, even after a retry. |
| Remote mixer | Five quick presses on the same control | The local mute state ended on the wrong value. | Apply the same timing to the remote. The test peer checks that it receives five recalls and five alternating mute values on the intended channel. |

Dragging away from Mute or a preset canceled the press. Swiping over a row of mute buttons and then back kept every level. The preset grid scrolled in both directions without recalling a sound. Rapid Lock, Free and mixer visibility changes left Panic in place. Releasing a short drag on an editor kept it open, and the next pad press worked after Done. The drag, release, scroll and editor checks passed with Reduce Motion on and off. During another test, five fast remote mute presses silenced both output channels. Five more brought them back to the previous level. Repeat the checks on a mounted iPad, especially with real fingers resting on two faders.

## Screen coverage

The simulator routes live in [WalkthroughTests.swift](../iOS/KeyframeUITests/WalkthroughTests.swift). The Mac tests use [MacWalkthroughTests.swift](../KeyframeMac/KeyframeMacTests/MacWalkthroughTests.swift). A recorded screen shows a rendered state. Event assertions, sample measurements and model tests are the evidence for behavior.

### iPad and iPhone

| Area | Walkthrough |
| --- | --- |
| Start | Current session, fresh library, Play, slow first activation and Back, Mac setlists, Remote control, return to start, background, cold relaunch and recovery from the previous readable copy. |
| Performance | Active preset, key, Free mode, transposition, tempo, filter, Panic, fader lock, fader visibility, resizable split, mute and engine restart. Portrait and landscape. |
| Edit | Add instrument or live input, open a channel, add or cancel a preset, move a preset, edit by pencil and long press, save, delete and return to Perform. |
| Channel → Sound | Rename, volume, mute, instrument choice, plugin search and clear, plugin window, audio input route, effects, bypass, removal and stalled plugin recovery. |
| Channel → MIDI and Mapping | Input off, all sources, selected channel, octave, scale, ChordPad targets, offline entries, fader learning, parameter mapping, saved effect controls and cancellation. |
| Preset → Song and ChordPad | Name, song title, key, scale, playing key, BPM, filter, chord style, strum, arpeggio and notes. |
| Preset → MIDI and Mix | Trigger source, channel and note learning, external messages, Helix shortcuts, per-channel opt-in, mute, volume and effect bypass. |
| Settings → Session and Mac setlists | Save as, retry a failed write, choose and delete a saved session, reset channels or presets, pair, copy, cancel, forget, received list, review an incoming set while playing, open or cancel. |
| Settings → Audio and MIDI | Master gain, engine status, MIDI input, Panic learn state, MIDI output, scan, remembered rack, reconnect, service startup failure, tempo, microphone permission, feedback warning, interruption, lost output, failure details, restart and presentation of the system Bluetooth panel. |
| Settings → Scale & ChordPad and Expression | Global filter, source, channel and zone choices, chord map, four built-in expression axes, additional axis, pitch bend and range. |
| Start and Settings → Appearance | Eight themes in one live session, Auto, Light and Dark, restored mix, mode and theme on relaunch, lower rows and maximum text size. Check the full Expression and Appearance labels in portrait with Terminal selected. |
| Settings → Plugins, Screen and About | Scan state, screen orientation and its saved preference, a refused geometry request and version information. |
| AI setup | Catalog scan, examples, prompt, provider, secure input, generated proposal, apply to the session and invalid response. The test uses placeholder credentials and local replies. |
| Remote control | Searching, found, connecting, error, retry, empty host, older master-only host, Mac sections, iOS presets, channel bank and disconnect. A test peer receives commands, drops the connection and sends a fresh show after reconnect. The real iOS controller and player also run together over local TCP, with stereo levels measured at the output. |

### Mac

| Area | Walkthrough |
| --- | --- |
| Menu bar | File commands, engine restart, Scale Filter, Panic, Show Setlist, setlist selection and navigation, and opening Settings. See the manual command checks below. |
| Mixer and inspector | Empty and populated sessions, stalled restore, delayed reply after continuing, failed engine start, retry, window sizes, light and dark, master, mute, solo, Panic, inspector, instruments, effects, canceling and retrying slow editors, bypass, offline sources and MIDI control binding. |
| Songs | Expanded song, section recall, trigger learning, edits, cancel, section removal, mix capture, restore draft and narrow sheets. |
| MIDI | Message editor, Helix presets and snapshots. A synthetic CoreMIDI packet exercises trigger learning. |
| Setlist | Empty list, playback order, missing references, previous and next, entry notes, pause, select a set, new draft, cancel, picker, multi-selection, reorder and current entry. |
| Settings | MIDI, Audio, Network, Mappings, Triggers and Appearance. Missing and reconnected ports, output rejection, failed startup, network wait and discovery failure. Both light and dark choices are exercised. |
| Standalone editors | Keyboard zones, velocity and note limits, backing track absent, loaded, playing, stopped and missing. These views can be hosted in the test window. The current app has no ordinary navigation to them. |

## Running the checks

Use a dedicated simulator with the iOS runtime installed. The example uses a UUID from the local Xcode device list. Use a different result path for each run.

```bash
xcrun simctl list devices available
export SIM_ID="<simulator UUID>"
xcodebuild -project iOS/Keyframe.xcodeproj -scheme Keyframe \
  -destination "platform=iOS Simulator,id=$SIM_ID" -parallel-testing-enabled NO test
xcodebuild -project iOS/Keyframe.xcodeproj -scheme KeyframeUITests \
  -destination "platform=iOS Simulator,id=$SIM_ID" -parallel-testing-enabled NO \
  -resultBundlePath /tmp/Keyframe-UI.xcresult test
xcrun xcresulttool export attachments --path /tmp/Keyframe-UI.xcresult \
  --output-path /tmp/Keyframe-UI-screens
xcodebuild -project KeyframeMac/KeyframeMac.xcodeproj -scheme KeyframeMac \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO -parallel-testing-enabled NO test
swift test --package-path KeyframeKit
```

The saved-session walkthrough uses the iPad keyboard’s Done key and the phone sheet’s Save action. Run keyboard-heavy iPad suites one at a time. The iPad test waits for the keyboard to settle before entering the first character. If XCTest logs an app animation timeout during text entry, check the captured field and keyboard, then repeat that case on its own after restarting the simulator. To record a longer run, add `-test-timeouts-enabled YES -default-test-execution-time-allowance 330` to the UI test command. Record any one-minute waits even when the test passes.

Use `-only-testing:KeyframeUITests/WalkthroughTests/testRenderedOutputFollowsLiveControls` to run the sample-based check by itself. The optional discovery test in KeyframeKit can be included with `KEYFRAME_TEST_DISCOVERY=1 swift test --package-path KeyframeKit` on a Mac with local network access.

### Memory and thread checks

Repeat the **Keyframe** and **KeyframeMac** test commands with `-enableAddressSanitizer YES` before `test`, then run each again with `-enableThreadSanitizer YES` in its place. Run the tools separately. Address Sanitizer checks memory access. Thread Sanitizer looks for data races during the exercised code paths. Use the normal Release build to evaluate timing on real equipment.

### An hour of offline audio

Each of these two checks renders 172,800,000 stereo frames at 48 kHz. The four-sampler check makes 3,600 preset changes. The guitar check requires Bloom on the simulator. It uses a sustained test chord, six instrument channels, 600 section changes and a simulated interface swap. Check the test report for skipped cases. The render can run faster than playback. A physical rehearsal is still necessary to check sustained CPU load, heat, real audio buffers and the interface.

```bash
xcodebuild -project iOS/Keyframe.xcodeproj -scheme Keyframe \
  -destination "platform=iOS Simulator,id=$SIM_ID" -parallel-testing-enabled NO \
  -only-testing:KeyframeTests/AudioRestoreTests/testHeldNotesAcrossAFullSetOfMixedRecalls \
  -only-testing:KeyframeTests/AcousticTests/testBloomOnlyListensToTheSelectedJackAndSurvivesCueChanges \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 2400 \
  'OTHER_SWIFT_FLAGS=$(inherited) -DKEYFRAME_LONG_REHEARSAL' test
```

### First launch with the Release build

The standard walkthroughs use Debug fixtures. The Release test uses the normal app container and the simulator’s audio output. It only runs on a simulator named **Keyframe Release Check** and it makes real changes in that simulator. Create a new one without user data, use English for the system prompts and leave the Mac’s volume at an appropriate listening level. Choose a working audio output for this simulator before tapping Play.

```bash
# Replace the two identifiers with installed entries from simctl list if needed.
release_id=$(xcrun simctl create "Keyframe Release Check" \
  com.apple.CoreSimulator.SimDeviceType.iPad-Pro-11-inch-M5-12GB \
  com.apple.CoreSimulator.SimRuntime.iOS-27-2)
xcrun simctl bootstatus "$release_id" -b
xcodebuild -project iOS/Keyframe.xcodeproj -scheme KeyframeUITests \
  -configuration Release -destination "platform=iOS Simulator,id=$release_id" \
  -parallel-testing-enabled NO \
  -only-testing:KeyframeUITests/WalkthroughTests/testReleaseFirstLaunchAndRecall test
```

The test checks that audio starts, adds AUSampler, selects All sources, recalls a mix near 50% and uses Panic with the faders locked. It backgrounds the player, terminates it and checks the engine, preset, level and MIDI assignment on relaunch. It captures the Audio settings, adds a live input, declines the system microphone prompt and restarts again. The test checks that the saved input reports the problem, that Panic still works and that deleting the input clears the warning. It selects Ice and Light in Appearance, quits and checks that the next launch retains the theme, display, preset and level. It does not send MIDI or record microphone input. Delete the disposable simulator when finished.

On this Mac, the simulator timed out opening the default USB output. A minimal app reproduced the Core Audio failure just by reading an output format. Selecting the built-in output **for the test simulator** allowed the same Release code to start. The Mac’s system output and volume stayed unchanged. The first activation now runs off the main thread. The repeated Release walkthrough no longer produced the earlier main-thread activation warning. Input category changes, recovery after an interruption and an explicit retry can still require synchronous calls. Driver behavior and startup timing on an iPad require a physical test.

Two of the first iPad runs reached the time limit while XCTest waited for keyboard animations. The same steps finished on the next attempt. A separate instrumented build used the focused fields’ UIKit text input API to enter **Opening** and **Northern Lights**. Both Return keys advanced or submitted the form and both names came back after relaunch. Test with the intended iPad keyboard too.

One attempt to create a preset also timed out on the 13-inch iPad simulator. The test passed in 20 seconds after a restart. With a longer time allowance, all eight repeats passed. The first two runs included four and one minute-long animation waits respectively. The last six ran in 21–27 seconds. A simple two-field SwiftUI form on that simulator passed eight times without a delay. In four separate 11-inch runs the only repeating animation observed in the app’s windows was the blinking system cursor. The cause of the intermittent waits remains open.

During the full run before the short-set layout adjustment, five iPad cases needed a second attempt. On the mini, entering an AI prompt, editing a preset name and saving a session all passed after restarting the simulator. On the revised 13-inch build, four one-minute waits occurred during preset entry and one during the next test’s landscape setup. Both checks passed with a 330-second limit. Check timing on the intended hardware.

### A plugin goes missing

Use a disposable session with test extensions. Keep your stage apps installed.

1. Pick an instrument and insert an effect from the plugin browser. Change both patches, bypass the effect and reopen the session. Check that the instrument and effect editors both show the new values.
2. Exit Keyframe and remove the test extensions. Reopen the show. Check the channel’s two Retry buttons, recovery advice and saved patch notices. At the largest text size, scroll to both buttons.
3. Restore the extensions and open their app. Return to the same channel, retry each slot, then check bypass, MIDI input and the values in the plugin editors.
4. If the host still can’t see a new installation, save the session and reopen Keyframe. Verify the same channel and patches again. Compare bypassed and active audio with a repeatable note.

The simulator’s plugin list could stay stale while the host was running. A second host that only queried and opened the test Audio Units also returned OSStatus −3000 until relaunch. Keyframe now explains the next step after an unsuccessful retry. A plugin’s own recovery instructions take priority. Check commercial Audio Units, licensing and sample downloads on the actual device.

### Upgrade a show from 1.1 (3)

A separate check used the save code at commit `57713c2` to write a practice session and a named alternate. The original Release build opened the session on an 11-inch iPad simulator. The revised build was then installed over it, keeping the same app data. Both builds used the same Apple samplers and delay.

| Check | Expected and observed |
| --- | --- |
| First Play after updating | Northbound → Ending. E minor, D minor on the keyboard, 98 BPM. Upright at 83%, Strings at 46%, Delay bypassed. |
| Change to Verse | Upright at 39%, Delay on, Strings muted with the level still at 46%. |
| Stop and reopen | Verse, the same mix and the same MIDI channel. Recalling Ending brings Strings back. |
| Load the alternate | Verse with the alternate’s 64% master. The saved copy stayed byte-for-byte identical. Both preset records, the MIDI messages, trigger, fader mapping, mute binding and plugin identifiers matched. |

This checks an in-place update using the simulator’s app container. Repeat on a backed-up device with real plugin states before relying on an update during a show.

For the Mac check, the earlier Mac file store wrote a separate `.keyframe` show with two test instruments, a test effect, two presets, a song with two sections and two setlists. The revised Mac controller opened it, rendered Verse and Ending, moved to Encore, saved a copy and opened it again. Both instruments, the effect state, the ordered entries, performance notes, pause point and four controller assignments survived. The original file stayed byte-for-byte identical.

### CoreMIDI pedal and rack

The [test helper](../iOS/KeyframeUITests/MIDIPeer/MIDIPeer.swift) is a separate iOS simulator app. Its only ports are a virtual source named Soundcheck pedal and a virtual destination named Soundcheck rack. The test tells the helper when to act. CoreMIDI carries the actual control changes, notes and replies. The helper shows each word it received, so a duplicate message will fail the check. It does not open a hardware MIDI destination or microphone.

Use a different **new** simulator for this check. The install script requires the exact simulator name below. Choose a working simulator output as in the Release test. No input device is required.

```bash
midi_id=$(xcrun simctl create "Keyframe MIDI Check" \
  com.apple.CoreSimulator.SimDeviceType.iPad-Pro-11-inch-M5-12GB \
  com.apple.CoreSimulator.SimRuntime.iOS-27-2)
xcrun simctl bootstatus "$midi_id" -b
bash iOS/KeyframeUITests/MIDIPeer/install.sh "$midi_id"
xcodebuild -project iOS/Keyframe.xcodeproj -scheme KeyframeUITests \
  -configuration Release -destination "platform=iOS Simulator,id=$midi_id" \
  -parallel-testing-enabled NO \
  -only-testing:KeyframeUITests/WalkthroughTests/testReleaseMIDIPedalAndRack test
```

Keep direct keyboard input off for the sampler. Learn CC 11 on channel 3 and check that values 40 and 75 move the fader to 31% and 59%. Learn note 36 to recall **Opening → Quiet**. The sixth Helix snapshot shortcut should send one CC 69 with value 5 to the rack on channel 4. Quit the helper, restart Keyframe, inspect the two offline routes, relaunch the helper and repeat without remapping. Delete the disposable simulator when finished.

A third client in the test runner observes the ports independently. It checks every controller value, note-on and note-off from the virtual source before checking Keyframe’s response. It also verifies that both ports disappear and return after Keyframe restarts. This also keeps the simulator's MIDI service alive while the apps are closed. With no clients left, the simulator sometimes shut down the service during the next launch. CoreMIDI returned −304 and could not start again in the same process. The test with the observer covers an accessory disconnect. The separate `midi-unavailable` test covers what the player sees after a service failure. Check a cold start with a physical controller separately.

One early iPhone run missed a preset recall after reconnecting. The cause remains open. Two more tests used a separate app as the pedal and rack. With Keyframe as the only pedal listener, each completed round included a 160-message controller sweep and eight pairs of notes on each of two channels. Twelve rounds on two simulators produced 108 expected rack commands. Incomplete runs without sender confirmation were excluded. Another keyboard on the same MIDI channel did not inherit the pedal mapping. These checks do not measure physical pedal latency.

### Inspect a difficult state

In the **Debug** scheme for an iOS simulator, opt in with the launch environment variable `KEYFRAME_UI_SCENARIO`. Remove it to return to ordinary launch. [Walkthrough.swift](../iOS/Keyframe/Debug/Walkthrough.swift) is compiled only for simulator debug builds. The app uses an isolated defaults suite, temporary sessions, an offline audio graph and a separate pasteboard for the code. No paired user devices or live AI provider are needed. Some cases need their named UI test to send the simulated event.

| Value | What to inspect |
| --- | --- |
| `stage`, `empty`, `one`, `large`, `thousand` | A full show, first launch, one pad, 72 pads or 1,000 pads with the last one active. |
| `stress`, `band` | Short and long strings, non-Latin text, missing titles, 219 BPM, or 12 channels with horizontal scrolling. |
| `settings`, `offline`, `locked` | Example MIDI endpoints, missing saved equipment or a persisted orientation lock. |
| `missing`, `slow`, `unreadable`, `insert`, `replace`, `stalled-editor` | Recovery from a failed or stalled effect, corrupt plugin state, a pending insertion, two overlapping instrument choices or a delayed editor. Empty replies after canceling or changing tabs stay dismissed. A fresh request shows the missing editor alert. |
| `switchboard` | A Mac set imported locally. Browse a song, compare saved values in Grid and confirm that Apply updates the live mix. See [Switchboard](Switchboard.md). |
| `mac-show` | The Mac command line's two-song package and an actual inventory scan of the simulator. Use the test below to provide the package. |
| `sync`, `paired`, `delivery` | A received package, disposable display records and an import during a performance. |
| `variants` | Two temporary effects from one maker share a name and subtype. Choose Add effect and search for Twin delays to compare the types. |
| `remote`, `remote-six`, `remote-master`, `remote-empty`, `remote-connecting`, `remote-failed`, `remote-search` | Connected, empty and transitional controller states. Use the remote command test for the TCP loopback. |
| `ai-error`, `ai-missing`, `ai-partial` | Invalid reply, missing instrument or a partially successful setup. Only local fixture data is used. |
| `probe`, `keys`, `controller` | Offline live input, Apple sampler with sustain or two MIDI sources for learning. The UI tests send messages to the actual coordinator. |
| `midi-unavailable` | An injected MIDI service startup error. The stage, channel, preset and settings pages distinguish this from unplugged equipment. |
| `slow-start` | Hold the first output activation. The walkthrough leaves via Back, confirms the home screen stayed open, then retries and signals that the output is ready. |
| `routes` | Simulated microphone access, feedback, interruption, output loss and startup error. These use manual audio and injected events. No audio interface is disconnected. |
| `save-failure` | A temporary file blocks creation of the directory for named copies. The UI test clears this file, retries, terminates the process and checks the new copy on disk. |
| `restore`, `recovery` | Use the relaunch test to read the first process’s temporary files. The recovery test starts with a damaged current document and a valid backup. |

The fixtures do not scan the user’s music library. The plugin browser and the catalog tests can see Audio Units installed in the simulator. Mac window tests inject a test catalog. Before sharing a result bundle, review its attachments and logs for machine-specific information.

### From first launch to a saved sound

`testFirstInstrumentFromBlankLibraryToRelaunch` uses the normal empty session. It adds an instrument, loads AUSampler and confirms silence while the MIDI input is off. Choosing Stage keys lets a note through. The test holds the note with the sustain pedal and removes the simulated source. It checks the silent output, disconnected label and fader bounds, reconnects the keyboard and checks the note again. Finally, it saves a second preset with a quieter mix, recalls it and measures the output before and after a cold launch.

The keyboard comes from `KEYFRAME_UI_PROBE=keyboard` in the simulator harness. The **Measure output** button in test captures requests a manual render. Release builds contain neither the button nor the fixture.

### From Mac preparation to sound

On Mac, `testWholeAcousticExampleReopensAndEveryCueAndSoloPlaysWithoutRendering` prepares the starter set with the real patches. It closes the first player, opens a second player with an empty memory cache, and checks the mix and every solo on each chart page. The `acoustic-chorus` attachment captures the opening four-part mix. The `acoustic-pad`, `acoustic-bass`, `acoustic-synth` and `acoustic-steel` attachments isolate the same parts through the deck. The test uses temporary storage and a silent manual output.

For a cross-platform sound check, run `StageComparison` in both native unit test targets. The Mac renders six layers and checks the mixed output of the rehearsal player. The iPad test pairs a nearby client and host over loopback, checks access before permission, then requests each layer through the Sounds service. Save each result bundle with Xcode’s `-resultBundlePath` option. After both suites pass, run the comparison from the repository root.

```sh
python3 KeyframeKit/PlatformChecks/compare.py Mac.xcresult iPad.xcresult --wav Listen
```

The [comparison](../KeyframeKit/PlatformChecks/compare.py) checks the six `render-` attachments sample by sample. It applies the cue levels, master and short startup ramp to the iPad tracks and checks that sum against the Mac mix within one 16-bit step. The optional `--wav` flag writes stereo listening copies at 44.1 kHz to a new directory. This checks the supplied voices on one chord. Repeat the listening check on hardware for installed Audio Units, inserts and the live input.

Run `testMacSoundChecksAreOptInForOneVisit` on the iPad UI scheme. Open **Mac setlists → Sounds**, leave and return. Confirm a fresh visit starts with **Allow Mac sound checks** off. Keep the page open with permission on while testing a paired Mac. Use **Hear Mac** and **Hear iPad** in Studio to compare the same part before applying a choice.

Run `testShowPreparedOnMacReachesTheStage` with the UI scheme. The [sample show](../iOS/KeyframeUITests/FridaySoundcheck.json) came from the Mac `save-song`, `save-setlist` and `sync-ipad` commands with an isolated library and a temporary exchange folder. The Mac used an inventory from a 13-inch iPad simulator. The example uses a generic Mac name. The test bundles this file only with the UI tests.

The iOS simulator loads the file through KeyframeKit’s CloudFolder reader in a temporary directory. It scans real simulator Audio Units, imports the show, writes an inventory and receipt, and waits for the player to choose **Open**. Its sync page reports the local folder as iCloud during this exercise. No Apple account or network transport is involved.

| Pad | Expected result |
| --- | --- |
| River · Intro | Reuse Grand piano by name. Play at 50% in C at 68 BPM. The other two channels are muted. |
| River · Chorus | Recall 90% on the same channel. The MIDI note produces a higher output peak. |
| Skylark · Refrain | Load an independent Apple Sampler by its reported component ID. Recall 75%, mute the other channels and apply the setlist overrides of D♭ and 112 BPM. The keyboard part is in C. |
| Return to Intro | The first mix and output return. Terminate the app and relaunch without the package. Both songs play at their original measured levels. |

A second rehearsal paired the Mac library with the iPad simulator through the normal four-character screen. A temporary test build kept the connection on the same Mac, using a loopback endpoint in place of discovery. During delivery, the current pad stayed selected, the fader and Panic stayed in place and the held sampler note kept sounding. Its measured peak went from 0.64743 to 0.64745 and fell below 0.0001 on release. The Mac received the simulator’s 19 plugins and confirmed both songs ready. Sending the same set after a cold relaunch left one received copy and kept Refrain selected. Forgetting the Mac left the show playable. Check discovery, local network permission and iCloud Drive separately on the real devices.

Saving notes, chords or fades in a Mac library does not add controls for them to the iPad player. The converter retains the source package separately. The iPad’s live controls reflect the fields it can apply.

A separate stress run used a private snapshot of 162 Audio Unit entries. Temporary components supplied the third-party names, manufacturers and codes on the simulator. Fourteen local practice songs referenced all 56 instrument IDs. The iPad imported those into a copy of a session with two existing channels. The Mac checked the returned receipt. Comparing the saved session to the source package confirmed 56 instrument and level matches and 756 muted channel states. This exercises the library, browser and conversion logic. It cannot show how much memory the real plugins need or what they sound like. The repository includes the synthetic two-song example and two identically named test effects. It excludes the device inventory.

### Hear the sampler check

Open the attachment from `AudioRestoreTests/testHeldKeyAcrossTransposeAndPanic` in the **Keyframe** unit-test results. The stereo WAV contains the actual 48 kHz manual render. It uses the initial tone in Apple’s sampler.

| Time | What to listen for |
| --- | --- |
| 0.13 s | D4 sounds. Changing the key at 0.73 s leaves the held note at D4. Releasing it must silence the original voice. |
| 2.01 s | The same physical key now plays G4. Sustain holds the sound when the key is released. |
| 2.60 s | Panic releases sustain. Check the quiet gap before the next note. |
| 3.37 s | The intro is back. D4 plays and releases normally. |

### What the tests measure

- **Audio.** The iOS signal test feeds a repeating 48 kHz waveform into a manual AVAudioEngine. It measures the final stereo block after the gain ramp. The displayed 50% channel level uses the existing gain curve `0.5^2.2`. The master control is linear. Mute is compared with the existing keep-alive floor. A locked fader must leave the measured output unchanged. A simulated built-in speaker route silences the input without changing its mute switch. Returning to headphones restores the signal. The sampler test measures sound before and after tapping Panic while sustain is held. Mac window tests click mute and solo and compare the offline output to the original sum.
- **Faders.** `testMixAndResize` drags slowly in both directions. `testScrollMixerAcrossFaders` crosses twelve strips and checks every level. A separate 11-inch simulator test used a transparent target to place two fingers over the middle tracks. The target passed touches through to the normal recognizers. At the original 82%, 55%, 36% and 72%, the middle levels moved to 37% and 63%, then to 26% and 74% on a slower drag. Lock held all four levels steady. Three repeats agreed.
- **Long shows.** `testThousandPresets` starts on the last pad, recalls pads 1 and 1,000 via MIDI while locked, hides and restores the mixer and repeats the jumps after rotation. The selected pad must clear the mixer. Moving a fader no longer rebuilds the preset grid. In two runs of 240 display updates with two faders moving, main-thread CPU time per update averaged 2.84 ms, down from 3.72 ms before separating the grid. With 40 additional preset changes, the 95th percentile display interval fell from 50.0 to 33.3 ms. The longest interval on the revised build still reached 50.0 ms. These were optimized builds on the same 11-inch simulator with a 60 Hz display link, measured in both orders. Check display responsiveness and audio latency on the iPad itself.
- **Meters and CPU.** [Shared tests](../Shared/Tests/SignalMeterTests.swift) feed a one-frame pulse of −0.5 to the right channel at sample 113, then a silent buffer. The next read should be −6.02 dB, followed by −60 dB. Both apps also check interleaved stereo. Mac taps skip a sample if the display is reading at the same instant. CPU values are process measurements. The iPad reading is capped at one core, while the Mac uses total CPU capacity. Neither measures audio deadline misses.
- **Microphone permission.** A blocked live input stays disconnected while the sampler plays. Granting access reconnects the simulated input using its saved level. A later denial leaves the mixer unmuted and the live signal silent. Another test deletes the input while permission is pending. A late approval must leave the channel deleted and a stopped player silent. The simulator-only UI test also checks that granting access on a speaker route leaves feedback protection in place.
- **Four-layer rehearsal.** Twelve presets switch between four Apple sampler channels with different keys and mutes. The short test makes 96 changes while notes are held, cycling through local, MIDI and remote selection. Every fourth switch holds the sustain pedal. The test alternates normal pedal releases with Panic, checks the selected preset and saved mix, and measures the attack and the gap after each release. The remote callback is local in this test.
- **Controller routing.** The direct keyboard test plays through a ChordPad-only channel and checks a second zone holding the root note. The iPad and Mac tests learn CC 11 on channel 3, save the session with an Apple Delay, then reopen it. The iPad test also changes the pedal’s endpoint. The Mac test stores the parameter path and address selected by the editor. Before the first one-second echo, both tests measure dry, half-mix and wet sound. Another device or channel cannot move the effect.
- **Remote control.** `testRemoteControlsChangeThePlayersStereoOutput` connects the real iOS client and host to one another over loopback. It measures preset recall, mute, channel and master levels, left and right panning and the mix after returning to Play. The test uses a local endpoint in place of Bonjour discovery. A separate peer verifies individual command IDs, disconnection and recovery.
- **MIDI.** Synthetic messages enter the same receive method as CoreMIDI. The walkthrough learns CC 11 and note 48 from a controller on channel 3. Values 40 and 75 produce 31% and 59%. Note 36 then recalls the second preset. A separate sampler test checks the pitch of a rendered D4 transposed to G4 and silence for an out-of-scale note. Another test bypasses and restores a fully wet delay before the first repeat. These checks do not measure hardware timing.
- **Stability.** The long-name test records the Panic frame and the fader track, changes presets five times and checks the bounds within one point. The delivery test checks identical frames, selection and level before and after an import. Rotation checks the whole active pad, including the last row.
- **Window sizes.** On an iPad with windowing enabled, open a second app or drag a lower corner. Check Perform, Edit and Remote at the narrowest width, shortest height and full screen. At the largest text size, try the `missing` scenario and enable Free. Verify the Retry label stays clear of the fader and the Mute button sits fully above the footer. Retry the effect before returning to Remote. The system resize gesture is a separate check from the standard full-screen suite.
- **Accessibility.** XCTest checks hit regions, descriptions and traits. The UIKit test increments an unlocked fader, tries to change it while locked and moves the divider to each limit. The AppKit test reads the channel and master slider roles, names, numeric ranges and percentages before changing the mix. Separate tests check normal text colors against their intended opaque surfaces at a minimum 4.5 to 1 ratio. Large type, clipped labels, overlays, material backgrounds and individual plugin views still need visual inspection. These checks do not certify VoiceOver behavior.
- **Reading the screen.** Separate diagnostic runs ask XCTest to flag clipping and contrast without suppressing the results. Compare each flag with the visible area of its sheet or scroll view. The first run exposed shortened channel names on the phone remote. Some further warnings identified offscreen pads behind the mixer and the difference between “E flat Major” and the visible E♭ symbol. On the 11-inch iPad, sampled E♭ text and background colors measured 6.81 to 1 on orange and 7.46 to 1 on gray. These measurements cover the sampled colors. Other sizes and surfaces still need inspection.
- **Mac MIDI Learn.** New tests send CoreMIDI packets while moving among mixer, preset, song and effect Learn. They cancel and retry the same request, reassign a pedal from volume to mute, reload the saved mapping, verify the selected source and MIDI channel, and remove channels. The show replacement test queues a master command and both kinds of triggers, switches shows before the main queue runs and checks that all three are ignored.
- **Mac backing tracks.** The original player restarted a repeating file from a main-thread completion. A test found silence at the boundary and another after seeking near the end. The player uses a repeating buffer for compatible clips up to 1 MiB. It queues the next pass for longer files and for sample-rate conversion. The tests examine both channels through a seam, seek while paused, replace the track, check the wrapped position and play a 48 kHz file in a 44.1 kHz graph.
- **Mac sampler.** CoreMIDI event packets exercise the production Apple sampler loader in a 44.1 kHz offline graph. The test measures input selection, sustain, mute and Panic. Mac MIDI falls back to an offline channel when no explicit route matches an incoming event on that channel. The iOS player keeps the named route.
- **Mac.** The tests host SwiftUI in local AppKit windows, dispatch events to those windows, read the resulting session and attach images. The fader test clicks a channel, uses the arrow keys, clicks and drags the master and verifies the output gain. The test host accepts activation clicks so the first pointer event reaches the control while the test window remains behind the user’s work. They use temporary documents and an offline engine. File dialogs, app menus and signed system permissions need a separate pass in the built app.

The Mac tests use simulated output selections for failure and reconnect checks. Xcode flagged thread priorities during the offline backing-track and plugin editor checks. Verify opening vendor editors while playing on the intended hardware. Check stopping and rescheduling tracks there too if the standalone track editor is brought into the app.

### Mac command checks

Use a disposable Mac session. Save As should create a file, Save should disable once the file is clean, and changing the setlist position should enable Save again. Cancel a New Session prompt with unsaved changes. Check that the session is still open. Save, start a new session, then reopen the file using both Open and Open Recent. Clear Menu should forget the entry and keep the file.

Open the Setlist window with ⌘L or **View → Show Setlist**. Change the list through **Setlist → Select Setlist** and check the mark beside the selected name. Test None and an empty list. With two presets at different tempos, ⌘→ and ⌘← should change both the selection and the tempo. The unavailable direction should be disabled. Check **MIDI → Scale Filter**, **Playback → Stop Engine**, **Start Engine**, both Panic commands and ⌘, for Settings.

## Before using a show on stage

Run through a copy of the show with the same iPad, interface, pedals, outputs and network you plan to use. Start at a low monitor level. Check each item only after you have seen or heard it work. Record anything you skipped, including equipment you do not use.

### Output and monitoring

- [ ] On the actual iPad, open the show from a cold launch. Confirm the audio engine starts and the correct first pad is selected.
- [ ] Confirm the interface and output pair. In Remote control, pan a channel left and right. Listen to each side and return it to center.
- [ ] Test the channel fader, mute and master independently. Check that live monitoring reaches the intended outputs.
- [ ] With headphones connected, check microphone access and the selected input. Lower the monitors before changing routes. Confirm built-in speakers silence the live input.

### Sounds and transitions

- [ ] Open every third-party instrument and effect editor used in the show. Check the intended patch and bypass state.
- [ ] Save a patch change in the test copy. Quit, relaunch and recall the preset. Verify the patch by listening.
- [ ] Open a copy that references an unavailable plugin. Locate the warning and verify that the other sounds still play.
- [ ] Hold a chord across a preset and key change, then release it. Listen for pops, cut tails and stuck notes.

### Pedals and controllers

- [ ] Check each USB and Bluetooth source, input channel, key split and ChordPad route individually.
- [ ] Move the expression pedal through its full range. Confirm that only the mapped level or parameter changes.
- [ ] Trigger a preset and check the receiving rack or Helix for a single intended CC or program change.
- [ ] Disconnect and reconnect the controller. Test the learned pedal and recall note, then repeat after relaunching Keyframe.

### Playing under pressure

- [ ] Adjust two faders at once. Swipe across the controls to reach the last channel. Neighboring levels should stay put.
- [ ] Lock the mixer and switch presets. Confirm that dragging a fader or touching Mute cannot change the locked mix.
- [ ] Hold sustain while playing, press Panic with the mixer locked, let go and play again. The old notes should stop and the new note should sound.
- [ ] Try the mounted orientation, split screen, VoiceOver, larger text, Increase Contrast and Reduce Motion. Confirm that Panic and the current preset stay reachable.

### A full set and recovery

- [ ] Play the whole set at the intended sample rate and buffer size. Check startup time, response to notes and latency at transitions.
- [ ] Watch CPU, temperature and battery. Record any dropout with the active preset and plugins.
- [ ] Background the app, return and test an audio interruption. Check the actual output before continuing.
- [ ] At a low monitor level, disconnect and reconnect the interface. Confirm the output pair and live input before raising the level.

### Delivery from a Mac

- [ ] Check that the Mac has a fresh iPad inventory. Prepare a disposable setlist with a recognizable first and last preset.
- [ ] Try a nearby delivery. Check the receipt, plugin assignments, song order and preset levels on the iPad.
- [ ] Try iCloud Drive separately. Test a rename, simultaneous edits and an interrupted transfer. Confirm which copy each device opens.
- [ ] Receive a delivery while playing. The sounding show should stay selected. Open the delivered copy deliberately, then relaunch offline.

### Remote control

- [ ] Find the host on a second device using Bonjour. Verify the session name before touching a control.
- [ ] Recall a section, mute a channel and move the master remotely. Check the meters and listen at the host.
- [ ] Change the section on the host. Check the selected pad, key, tempo and levels on the remote.
- [ ] Interrupt Wi-Fi and then stop the host. Reconnect and verify that the controller shows the current show and levels.

### Optional AI setup

- [ ] Use a test account. Confirm the selected provider and the available plugins before sending a non-sensitive prompt.
- [ ] Check that canceling a request leaves the show alone. Try a rejected request and verify that the prompt is still editable.
- [ ] Review a generated proposal before applying it. Check every assigned channel in the test copy.
- [ ] Try a proposal with a missing plugin or partial setup. Verify that the result identifies the sounds that loaded.

**Before public distribution**, resolve the outstanding review of short-code pairing. This interface pass keeps the existing pairing protocol.
