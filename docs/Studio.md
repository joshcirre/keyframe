# Keyframe Studio

In Keyframe for Mac, open **Studio** from the mixer or choose **Setlist → Open Studio…** (⇧⌘K). You can edit a set, hear the arrangement and perform it here, then send the same set to your iPad. **Songs** and **Setlist** still belong to the local Mac session.

To prepare a show without starting the mixer, quit Keyframe and hold **Option** while launching the Mac app. You can also run `open -a Keyframe --args --studio` with Keyframe closed. This opens Studio, iPad Sounds and appearance settings without starting the live audio engine, MIDI or remote control. Quit and launch normally to use the mixer. The separate **Keyframe Studio Preview** always starts in this mode.

## Try it without connecting anything

1. In an empty library choose **Try an acoustic set**. Studio opens three songs and twelve cues as an unsaved draft. It starts on a chorus with four parts. The short chord charts let you hear the bass move under the pad, a synth playing eighth notes and the steel coming in.
2. Choose **Listen**. Compare **Intro** and **Chorus**. In Board, click **S** beside a layer to solo it, even if it’s muted. Click the layer name to adjust **Tone**, **Attack** or **Release**. Click **S** again to return to the mix.
3. Choose **Change sound…** to replace a layer across the song. Its label, cue levels and Bloom assignment stay in place. Undo restores the previous sound.
4. **Save** (⌘S) writes the set to the selected Mac library. Studio asks before discarding edits. Closing the editor keeps the draft until you quit.

## Listen to the arrangement

Use the **speaker** in the Studio footer or the Stage header to choose where to hear rehearsals and patch comparisons. **Mac default** follows the output selected in Sound settings when playback starts. Choosing a specific device saves the choice on this Mac. Changing outputs stops playback. Press **Listen** to resume. If an interface is disconnected or stalls, choose a working output here. The live rig uses Mac Sound settings independently.

Click the chord line or **Add chords** under the parts and enter chords in the original song key. Separate symbols with spaces, commas or bar lines. Studio spaces them evenly over **Bars**, defaulting to one bar per chord. A key override transposes both the chart and what you hear. A blank chart uses a single test chord in the song key, or C if there is no key. A missing tempo carries the preceding tempo, starting at 120 BPM.

**Listen** loops a short performance of that cue. Keyframe uses the same sampler programs as iPad. Keyboard layers play simple chord voicings. For Bloom parts the Mac passes known chords and regular strokes to Bloom’s engine. Each part gets its own role, style and velocity. This lets you check timing, balance and instrument choices before playing guitar. Real strumming, chord recognition, extended chord voicings, room sound and the dry guitar can change the result.

**Stage** shows the current cue, notes, source for each sound and the next cue. Space starts and stops rehearsal. Use the arrow keys to move between cues. A long chart has multiple audition phrases, each up to 12 seconds. **Play through** advances through phrases and cues, then stops at the end of the set. Turn it off to loop. **Esc** immediately stops stage audio. If a sound failed, Studio identifies the missing part and flags a partial mix.

### Which instrument am I hearing?

| Source | What plays |
| --- | --- |
| Keyframe | The built-in voice, including your envelope and tone settings. |
| Mac AU | A local instrument with the same Audio Unit identifier and requested patch. Studio flags a different component version. Vendor libraries, licensing and defaults can still differ. |
| iPad | A render from your paired iPad, including the saved active inserts for a named instrument channel. A saved copy is marked **cached**. |
| Mac substitute | The local instrument you chose for this layer. The iPad still gets the original recipe. |
| Needs sound | Choose a sound on this Mac or refresh the iPad report. |

Use the desktop icon in the editor or click the instrument name in Stage to choose a local voice or Mac AU. **Find presets** reads the presets exposed by that Mac instrument. **Automatic** clears the substitute. Mac choices are local to the set and song. Replacing a layer’s original patch can require choosing its substitute again.

With a compatible iPad report, use **Hear Mac** and **Hear iPad** to compare the same phrase on each instrument. You can hear a saved iPad render while disconnected. To rehearse with the iPad sound and keep a different live instrument on Mac, select **Use the iPad sound when rehearsing**. **Apply** keeps this choice on the Mac. **Cancel** leaves the original routing intact.

### Choose a patch by ear

- For a Mac-only show, start with **Sounds → Mac instruments**. Open an instrument, choose a preset and move the controls the plug-in exposes. **Listen** plays the proposed patch with the selected cue’s chords, tempo and part before you add or replace anything. **Apply patch** saves those choices to the draft. A set sent to iPad will ask for the same instrument.
- For an iPad instrument, choose **Sounds → iPad plug-ins**. The small play buttons audition the clips saved during the scan. **Check on iPad** tries the current edits with the selected cue. For a built-in Keyframe voice, **Listen** runs locally.
- To keep an iPad patch intact and use a different instrument on Mac, choose a **Mac substitute** from the desktop icon instead. You can compare it with a paired iPad render, then switch back to the local choice for Live. Confirm which source is selected in **Stage**.

### Prepare for offline rehearsal

1. For an iPad-only sound, pair a 1.2 iPad and choose **Get iPad report**. Stop performance audio on the iPad. In **Mac setlists → Sounds**, turn on **Allow Mac sound checks** and leave the page open. Closing it or restarting audio ends access.
2. In **Stage → Prepare set…**, check the number of local and nearby renders. Choose **Prepare set** to save verified audio on this Mac. No microphone input, native plug-in state or setlist is transferred in a sound check. The iPad renders the requested phrase through a separate instance. Some third-party units cannot render offline.
3. You can now disconnect the iPad and reopen the set in Studio. Levels and pan are applied during playback. Changed musical settings or patches need new renders. Refresh the iPad report after editing a saved channel. Use **Render again** when a plug-in’s internal samples have changed, or **Remove audio…** to delete this set’s saved sound checks.

### Perform on Mac

Stop the original Mac mixer if it is running. Check the input and output in **System Settings → Sound**. Choose **Stage → Play live…**. Resolve missing Mac instruments for any song before starting. Saved audio is for rehearsal only. Live preloads the active instruments for the whole set and requires no iPad connection.

- For keyboard layers, choose a MIDI input or use the on-screen note check. The playing key controls transposition.
- For guitar, choose a mono or stereo input and the intended output in Mac Sound settings. Select **Use the Mac audio input with Bloom**, then **Start Live**. Grant audio input access when prompted. Bloom runs as an in-process Audio Unit. Dry monitoring starts off. Enable it only when you want Keyframe to send the guitar to your headphones or stage output.
- Advance manually with **Next cue** or the arrow keys. Use **Hold** to sustain Bloom’s chord. Tempo-synced instruments get the current tempo, meter and beat. The beat continues across cues and starts over with each song in the running order.
- **Panic** or Esc closes Live and releases the bank. Use ⌘. for Panic from the menu while working in another window. Rehearse with the actual interface, controller and plug-ins before a performance.

## Open an existing library

Use **Open library…** or the folder menu at the bottom left. For the default Keyframe CLI and MCP library, press ⇧⌘G in the folder picker and enter `~/Library/Application Support/Keyframe`. Choosing the parent folder gives Studio access to the existing nearby pairings. If you choose the inner **Library** directory directly, Studio keeps separate pairing information on this Mac.

The iCloud Drive **Keyframe** folder is the delivery location. Choose it from **iPad setup** or **Send to iPad**. It holds reports and outgoing packages, separate from the editable library.

Keep Planning Center in the existing MCP or CLI workflow. Have the tools save ordinary Keyframe songs and setlists. Neither app connects to Planning Center. The tools can publish on save if they have an iCloud folder. Set `KEYFRAME_ICLOUD=""` for that CLI process or MCP server if you want to review the set in Studio before delivery.

When you return to Studio it checks the library for changes. Use the refresh arrow to check again. **Reload library** reads the new version. If you edited the same song in both places, use **New arrangement…** to save an independent copy of your work. Studio checks the files again before saving and sending.

## Arrange a show

Studio opens in **Board** (⌘1). Choose **Run sheet** (⌘2) to check song transitions or **Grid** (⌘3) to compare every part of one song. Switching layouts keeps the same mix, selection, undo history and playback. Keyframe remembers your choice on this Mac. See [Switchboard](Switchboard.md) for the iPhone and iPad controls.

- **Set order** — Add a song or choose **Library** to reuse one. Drag rows to reorder them or use the arrows at the bottom. Removing a row keeps the song in the library.
- **Song details** — Enter the stage title, sounding key, tempo, meter, playing key and notes. Clear a key or tempo override to use the original value. A repeated song can have different settings each time.
- **Parts** — Select a numbered pad or use **Previous**, **Next** or **Jump** at the bottom. The menu beside **Parts** lets you edit, duplicate, move or remove the selected part. Duplicate keeps its mix and transition. Each part becomes a preset when the iPad opens the set.
- **Levels** — Choose **+ Layer** to browse sounds. Drag a sound onto a pad, or press **+** beside the sound. In Board, the checkbox enables or mutes a layer for the selected part. Click a value in Grid or Run sheet to make the same edit. Removing a layer in the inspector removes it from every part of that song.
- **Alternate rigs** — Use the two-sheets button or ⇧⌘S to make an independent arrangement. Editing the sound or cues of a song shared with other sets also gives the edited occurrence its own song record. The other arrangements keep their existing sound.

Older songs may rely on the iPad’s current faders. Choosing **Use part levels** starts the existing layers at 70% in every part. Check the mix before sending.

## Choose sounds and route guitar

1. On iPad, open **Mac setlists → Pair a Mac**. Enter the four characters in Studio’s iPad setup. With both apps on 1.2, **Get iPad report** requests the available plug-ins, channels, saved scans and receipts without sending a set. You can also choose the **Keyframe** folder in iCloud Drive.
2. On iPad, stop audio away from the performance. In **Mac setlists → Sounds**, choose a plug-in and scan it. **Make previews…** renders optional short clips. Get a fresh report after the scan.
3. On Mac, choose **+ Layer** to open **Sounds** and switch between **Keyframe voices**, **Mac instruments**, **iPad plug-ins** and **iPad channels**. Studio can retrieve a full catalog or a saved preview from iCloud Drive or a paired 1.2 iPad. Some plug-ins keep their preset browsers private.
4. For acoustic guitar, open **Guitar setup** or **Guitar + Bloom** and select the input reported by your iPad. Keyframe carries the dry guitar. Bloom runs on that input as an AUv3 effect and can play up to six assigned layers. **Set dry level on open** is optional. Check the input path and gain with the actual interface.

See [Guitar, patches and soundcheck](Guitar-and-sounds.md) for the iPad controls and CLI examples.

## Send and verify

**Send to iPad** opens a review. Select the iPad to check and resolve missing instruments, keys, tempos or versions. A song name in the report returns you to its editor.

| Action | Result |
| --- | --- |
| **Save** | Updates only the selected Mac library. |
| **Get iPad report** | Requests a read-only report from the selected nearby 1.2 iPad. |
| **Send nearby…** | Sends every saved set in the library to the selected paired iPad after confirmation. |
| **Send via iCloud…** | Writes the whole saved library for devices on the same iCloud account after confirmation. |
| **Refresh** | Rereads available reports and checks the saved version against the receipt. |

Keep Keyframe open for nearby delivery. The iPad saves incoming sessions alongside the active performance. Open **Mac setlists** to review them. If a service date is more than a day in the past, duplicate the set for rehearsal and leave the date blank. A new copy starts with its own ID.

**Current version received** means the iPad acknowledged that version. Check the reported issues and rehearse with the intended plug-ins, interface and controller before playing live.

An iPad running 1.1 (5) can still receive an ordinary Studio set. Use iCloud Drive or a normal nearby send to get its inventory. Nearby read-only requests and on-device preview storage require 1.2.
