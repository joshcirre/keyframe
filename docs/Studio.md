# Keyframe Studio

Prepare the iPad show in Keyframe for Mac 1.2. Open **Studio** from the mixer or choose **Setlist → Open Studio…** (⇧⌘K). **Songs** and **Setlist** still belong to the local Mac session.

To prepare a show without starting the mixer, quit Keyframe and hold **Option** while launching the Mac app. You can also run `open -a Keyframe --args --studio` with Keyframe closed. This opens Studio, iPad Sounds and appearance settings without starting the live audio engine, MIDI or remote control. Quit and launch normally to use the mixer. The separate **Keyframe Studio Preview** always starts in this mode.

## Try it without connecting anything

1. In an empty library choose **Try an acoustic set**. Studio opens three songs and twelve cues as an unsaved draft.
2. Compare **Intro** and **Chorus**. Select a layer, adjust **Tone**, **Attack** or **Release**, then choose **Preview**. The Mac plays a short test note using the edited Keyframe voice.
3. Choose **Change sound…** to replace a layer across the song. Its label, cue levels and Bloom assignment stay in place. Undo restores the previous sound.
4. **Save** (⌘S) writes the set to the selected Mac library. Studio asks before discarding edits. Closing the editor keeps the draft until you quit.

## Open an existing library

Use **Open library…** or the folder menu at the bottom left. For the default Keyframe CLI and MCP library, press ⇧⌘G in the folder picker and enter `~/Library/Application Support/Keyframe`. Choosing the parent folder gives Studio access to the existing nearby pairings. If you choose the inner **Library** directory directly, Studio keeps separate pairing information on this Mac.

The iCloud Drive **Keyframe** folder is the delivery location. Choose it from **iPad setup** or **Send to iPad**. It holds reports and outgoing packages, separate from the editable library.

Keep Planning Center in the existing MCP or CLI workflow. Have the tools save ordinary Keyframe songs and setlists. Neither app connects to Planning Center. The tools can publish on save if they have an iCloud folder. Set `KEYFRAME_ICLOUD=""` for that CLI process or MCP server if you want to review the set in Studio before delivery.

When you return to Studio it checks the library for changes. Use the refresh arrow to check again. **Reload library** reads the new version. If you edited the same song in both places, use **New arrangement…** to save an independent copy of your work. Studio checks the files again before saving and sending.

## Arrange a show

- **Running order** — Add a song or choose **Library** to reuse one. Drag rows to reorder them or use the arrows at the bottom. Removing a row keeps the song in the library.
- **Song details** — Enter the stage title, sounding key, tempo, meter, playing key and notes. Clear a key or tempo override to use the original value. A repeated song can have different settings each time.
- **Cues** — Select a tile or use the chevrons to move through the song. The menu beside the chevrons lets you edit, duplicate, move or remove the selected cue. Duplicate keeps the mix and transition. Cue changes are manual on the iPad.
- **Levels** — Drag a sound onto a cue, or press **+** beside the sound. The speaker button enables or mutes a layer for that cue. Removing a layer in the inspector removes it from every cue in that song.
- **Alternate rigs** — Use the two-sheets button or ⇧⌘S to make an independent arrangement. Editing the sound or cues of a song shared with other sets also gives the edited occurrence its own song record. The other arrangements keep their existing sound.

Older songs may rely on the iPad’s current faders. Switching to explicit cue levels starts the existing layers at 70% in every cue. Check the mix before sending.

## Choose sounds and route guitar

1. On iPad, open **Mac setlists → Pair a Mac**. Enter the four characters in Studio’s iPad setup. With both apps on 1.2, **Get iPad report** requests the available plug-ins, channels, saved scans and receipts without sending a set. You can also choose the **Keyframe** folder in iCloud Drive.
2. On iPad, stop audio away from the performance. In **Mac setlists → Sounds**, choose a plug-in and scan it. **Make previews…** renders optional short clips. Get a fresh report after the scan.
3. On Mac, choose **Sounds** and switch between **Keyframe voices**, **iPad plug-ins** and **iPad channels**. Studio can retrieve a full catalog or a saved preview from iCloud Drive or a paired 1.2 iPad. Third-party previews play the scanned sound. Audition your parameter changes on the iPad. Some plug-ins keep their preset browsers private.
4. For acoustic guitar, choose **Guitar** and select the input reported by your iPad. Keyframe carries the dry guitar. Bloom runs on that input as an AUv3 effect and can play up to six assigned layers. **Set dry level on open** is optional. Check the input path and gain with the actual interface.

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
