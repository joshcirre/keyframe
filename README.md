# Keyframe

Prepare a show, play Audio Units and live inputs, or control a second Keyframe device from across the stage. The iPad and iPhone can perform offline. The Mac app has its own mixer, song editor and session files.

## Choose a workflow

| Goal | Where to start |
| --- | --- |
| Perform on this iPad or iPhone | Choose **Play**. Tap a preset to recall it. **Edit** opens the channel and preset editors. |
| Use this device as a controller | Choose **Remote control**, then select a Keyframe host on the same network. Both apps can share channel levels, pan, mute and master volume. Mac hosts show song sections on the pads. Older hosts may only show the master fader. |
| Prepare the iPad library on a Mac | Open **Setlist → Open Studio…** (⇧⌘K). The KeyframeKit CLI and MCP server can work in the same library. On iPad, open **Mac setlists** to pair or review deliveries. |
| Rehearse the set on Mac | In Studio, choose **Listen** for a cue or the headphones beside a layer. **Stage → Prepare set…** saves the sounds for offline rehearsal. |
| Perform the Studio set on Mac | Choose **Stage → Play live…**. Assign local instruments, then play with a MIDI keyboard or a guitar through Bloom. The Mac can run the set on its own. |
| Change the appearance | Tap the theme name on Start or use **Edit → Settings → Appearance** on iPad and iPhone. On Mac, open **Settings → Appearance**. |
| Build a Mac session | Open **Mixer** to set up local sounds, then **Songs** to create songs with sections. The Mac **Setlist** window orders presets saved in that Mac session. |

The Mac session, its preset list and the KeyframeKit library have different roles. Saving a section in **Songs** does not create a Mac preset or send it to the iPad. Check the iPad’s last reported inventory before planning around a particular plugin.

## Play on iPad or iPhone

- Add an instrument or an audio input under **Edit**. For a new instrument, choose a MIDI source as well as a plugin. The input starts off. The live mixer marks a disabled input or a disconnected device above the fader.
- For live audio, allow microphone access when iOS asks. If access is off, enable Keyframe under **Settings → Privacy & Security → Microphone**. Instruments can still play. Connect headphones or an audio interface before monitoring a microphone.
- Tap a channel name to change its sound, effects and routing. Its editor follows the display mode of the screen that opened it. Use **Mapping** on a loaded instrument to bind a controller to an Audio Unit parameter.
- Tap the pencil or hold a pad in **Edit** to change its key, tempo, ChordPad behavior, MIDI messages or saved mix. Editing the active preset leaves the current sound in place until you tap the pad again.
- A controller selected as the **ChordPad source** uses its own note map and MIDI channels. In the instrument’s **MIDI** tab, choose **ChordPad target** for chords or **Single note target** for the secondary zone. A part can play this way even with the direct keyboard input set to None.
- Drag vertically to adjust a level. Swipe horizontally across the mixer for more channels. Lock the mixer to keep faders and mutes fixed while changing presets. **Panic** releases held notes.
- Use **Edit → Settings** for saved sessions, audio, MIDI, expression, ChordPad mapping, plugins, screen orientation and sync. Master volume and audio errors appear under **Audio**. A disconnected MIDI output keeps its saved name until you choose a different destination or **None**.

The iOS player offers major and natural minor. The Mac offers 13 scales. Snap moves an out-of-scale note to a scale tone. Block drops it.

## Prepare an iPad setlist on a Mac

In Keyframe 1.2, open [Studio](docs/Studio.md) and choose **Try an acoustic set** for an unsaved example or **Open library…** to use an existing folder. For the default CLI and MCP library, press ⇧⌘G in the folder picker and enter `~/Library/Application Support/Keyframe`. Choose a song and cue, drag in sounds, then save locally. **Send to iPad** opens a review before you send all saved sets. Receiving a new version leaves the open performance alone.

### CLI and MCP

From the repository root, run `swift run --package-path KeyframeKit keyframe help` to see available commands. Run `keyframe mcp` with the built executable to serve the same library over standard input and output.

1. For nearby sync, open **Mac setlists → Pair a Mac** on the iPad. Keep the code visible while pairing from the Mac. Use `keyframe help pair-ipad` for the options.
2. Check the last inventory with `get-ipad` and `list-plugins`. Use `save-song` and `save-setlist` to prepare the running order. Check it against the reported setup with `check-setlist`.
3. Run `sync-ipad` when ready to send **all** setlists. It uses available iCloud Drive and nearby connections. For nearby sync, keep Keyframe open on the iPad.
4. On the iPad, check the delivery under **Mac setlists**. Save any live changes before choosing **Open**. Receiving a setlist leaves the current performance alone. A receipt confirms delivery, but the sound still needs a rehearsal with the intended devices.

## Acoustic guitar and mobile sounds

Keyframe can host Bloom as an AUv3 on your guitar input and use its MIDI output to play up to six parts per song. If your pickup uses one jack on a stereo interface, [choose that jack](docs/Guitar-and-sounds.md#choose-one-input-for-an-acoustic-pickup) to center the guitar before effects. You can also recall a patch from a keyboard without using Bloom. On your iPhone or iPad, open **Mac setlists → Sounds** to inspect plug-ins or make short previews while audio is stopped. On the Mac, use Studio’s **Sounds** pane to hear previews and apply a patch directly to the selected cue. The separate **Setlist → iPad Sounds…** browser still supports copying an element for the CLI.

To [start without a Mac](docs/Guitar-and-sounds.md#start-a-guitar-session-without-a-mac), choose **Play → Edit → Settings → Session → New acoustic session**. This saves a separate set without changing the one you’re playing. A fresh install also offers **Set up acoustic guitar** in Edit. For iPhone Duo, use an iPhone-compatible Bloom build and follow the [Duo soundcheck](docs/Guitar-and-sounds.md#soundcheck-with-iphone-duo). The [offline rehearsal](docs/UI-walkthrough.md#rehearse-a-guitar-set-on-iphone-duo) uses a disposable set.

## Mac sessions

The Mac hosts Audio Units. Choose channels in **Mixer**, adjust volume and pan, mute or solo, and use the inspector for plugins and MIDI controls. **Songs** groups sections with their saved mix and MIDI settings. **Setlist** lets you order existing Mac presets, add notes and move between entries. The picker needs a session that contains presets. **Settings → Appearance** applies one light or dark preference to the Mac windows.

If a plugin stalls during restore, you can wait or choose **Continue with loaded plugins**. A warning on the FX button identifies channels with a skipped or unreadable effect. The saved settings remain in the session. Reopen the session to load those plugins again.

In **Settings → Audio**, choosing **System default** switches Keyframe back to the Mac’s current output. It leaves the system preference alone. In **MIDI**, the destination picker keeps a disconnected output by name. Select **None** to forget it. With automatic Helix connection enabled, refreshing an empty selection can connect a detected Helix.

If a named MIDI input is offline on the Mac, an otherwise unmatched controller on the same MIDI channel may play that instrument until its saved input returns. Check **Input offline** before playing. The iPad and iPhone keep the named route.

## Building and testing

Use Xcode with the iOS 18 and macOS 14 deployment targets or later. Open either project from the repository root.

```bash
open KeyframeMac/KeyframeMac.xcodeproj
open iOS/Keyframe.xcodeproj
```

Both [the iPad rehearsal](iOS/Rehearse.command) and [the Mac rehearsal](KeyframeMac/Rehearse.command) build separate, silent Debug apps. Run either script on the Mac. The iPad version uses a dedicated simulator. Choose **Play** to try the pads and mixer. The Mac version opens the mixer with four channels. Choose **Songs** or press ⌘L for **Setlist**. Each launch resets the sample show. Use copies if you open or save files in the Mac rehearsal.

The **Keyframe** scheme runs the iOS unit tests. **KeyframeUITests** runs a separate simulator walkthrough with a temporary library. **KeyframeMac** includes Mac engine, document, MIDI and view tests. See [the native walkthrough](docs/UI-walkthrough.md) for commands, coverage and the hardware rehearsal checklist.

### Website
```bash
cd website
npm install
npm run dev
```

The marketing site is a separate Next.js package designed for a standard Node host. See [`website/README.md`](website/README.md) for release-link configuration and Laravel Cloud commands.

## Project Structure

```
keyframe/
├── KeyframeMac/                 # Mac app
│   ├── Engine/                  # Audio, MIDI, Plugin engines
│   ├── Models/                  # Session, Song, Preset models
│   ├── Network/                 # Bonjour discovery, TCP server
│   └── Views/                   # SwiftUI views
│
├── iOS/Keyframe/                # iOS app
│   ├── Engine/                  # Audio, MIDI and Audio Unit hosting
│   ├── Models/                  # Session, PerformanceSong models
│   ├── Network/                 # Bonjour browser, TCP client
│   └── Views/                   # SwiftUI views
│
├── KeyframeKit/                # iPad library, sync, CLI and MCP server
├── iOS/KeyframeUITests/        # Simulator walkthrough
├── docs/                       # Native review and device checks
│
├── website/                     # Next.js marketing and release site
│   ├── app/                     # Pages, metadata, privacy, support
│   └── lib/                     # Site and release configuration
│
├── AppStore/                    # Release metadata and checklists
│
└── README.md
```

## Design

Choose from eight built-in themes. **Studio** pairs graphite and orange on stage with warm paper in the editor. **Auto** switches between the two on iPad and iPhone. Choose **Light** or **Dark** to keep one appearance. The Mac uses its saved Light or Dark choice. Your theme stays on this device, even when you open another show.

See [Themes](docs/Themes.md) for the preset list, a Swift example, icon generation and contrast tests. Both apps use [the same theme definitions](Shared/InstrumentTheme.swift). Readouts keep fixed-width digits so pitch, level and tempo changes stay in place.

## License

Copyright © 2026. All rights reserved.

## Author

Built by Josh with Claude.
