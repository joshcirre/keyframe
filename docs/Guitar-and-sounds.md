# Guitar, patches and soundcheck

Keyframe is the host. Connect a pickup to your interface and route it to one audio input in Keyframe. Bloom runs as an AUv3 effect on that input. The guitar passes through to the output while Bloom sends MIDI to the instruments on their own mixer channels. The performance device needs its own copy of each plug-in. Once the set is saved there, the Mac can stay home.

## Start a guitar session without a Mac

Install the Bloom app for your device. For either setup, choose the key you hear, including major or minor, and the tempo. If a plug-in is missing, install it and choose **Check again**.

- **With a show open**, choose **Play → Edit → Settings → Session → New acoustic session**, then tap **Save**. Keyframe adds a separate copy called **Acoustic**, or **Acoustic (2)** if that name is taken. The open show keeps its sounds and routing. When you’re ready to switch, save any changes to the open show, stop audio in Edit and choose **Settings → Session → Load session**.
- **From an untouched session**, choose **Play → Edit → Set up acoustic guitar**, then tap **Create**. This stops audio and opens the new rig in Edit.

The new session has an Acoustic input with Bloom and four instruments using Apple’s sampler. The starting master level matches the session you had open.

1. Check the master level and output. Open **Acoustic**, [choose the input](#choose-one-input-for-an-acoustic-pickup) and start audio. Allow microphone access when prompted. Choose **Perform** and listen to the guitar alone. The starting guitar level is 74%.
2. Tap **Guitar only** and play a chord. **Intro** adds pad, **Verse** adds bass to the pad, **Chorus** uses pad, bass, pulse synth and steel, and **Ending** leaves pad and steel. Each cue has an editable mix. Moving between them leaves the guitar level alone.
3. Use **Edit → Settings → Session → Save** to update your saved session or **Save as…** to keep a named copy. Reopening the session leaves Bloom off until you arm it again.

## Prepare the iPhone or iPad

For iPhone Duo, install an **iPhone-compatible** build of Bloom and confirm that Keyframe lists it as an audio effect. An iPad-only build cannot supply the extension on the phone. Get a new report from the phone before preparing its set. A report from another device can include plug-ins and input names that are unavailable here. The Mac and command-line tools still use the original iPad names for some actions.

1. Install Bloom on the device you'll play through. In Keyframe, choose the intended input and check it with headphones or the interface at a low level. If monitoring through Keyframe, avoid a second dry path through the interface.
2. Open **Mac setlists** so the Mac can see the current input names, plugins and version. Keep the device online or pair it with your Mac.
3. Away from the stage, open **Sounds**. Stop audio first. This stops guitar monitoring too. Choose **Scan all**, or select a plug-in and choose **Scan plug-in**. The scan loads a separate copy of each AU in turn. It reports the presets and controls that copy exposes, including user preset names where available. A plug-in with its own private browser may report no presets.
4. To hear specific sounds on the Mac, select the plug-in and choose **Make previews…**. **Preview all…** can take longer and use more space. Keyframe renders a short test phrase offline. It sends notes to instruments, runs felt keys through effects and skips MIDI-only units. It never samples the live input. You can stop and resume. Check the scan for silent or unsupported sounds.
5. In Keyframe for Mac, open [Studio](Studio.md) with ⇧⌘K. Connect the Keyframe folder in iCloud Drive or pair with a device running Keyframe 1.2 and choose **Get iPad report**. Choose **Sounds → iPad plug-ins**, open an instrument and audition its scanned presets. **Add to cue** creates a layer. **Change sound…** keeps an existing layer’s cue levels and Bloom routing. Use the iPad to hear edits to third-party AU controls. Studio can preview edited Keyframe voices on the Mac.

Small reports travel with the device inventory. Studio can fetch larger catalogs and individual clips from iCloud Drive or a nearby paired device running 1.2. With iCloud off, new previews stay on the iPad and can be requested nearby. The separate **Setlist → iPad Sounds…** browser (⇧⌘I) can copy an element from iCloud Drive for a song. A connected MCP client can request reports and individual clips through the existing library tools. Scan only sounds you want to make available to those clients.

## Prepare a song with KeyframeKit

Use the updated `keyframe` executable. Restart existing MCP clients after upgrading. Commands use hyphens in the shell and underscores in MCP. Check `get-ipad` before using a reported channel or plug-in. For several devices, specify `--ipad` where supported.

```sh
keyframe get-ipad
keyframe list-plugins
keyframe list-patches --plugin aumu/samp/appl
keyframe list-patches --plugin aufx/blm1/Blom --query tempo
```

For a sound with a preview, pass its ID and the same plug-in ID to `keyframe get-preview --plugin PLUGIN --preview UUID`. The CLI gives a local M4A path. The MCP tool returns the audio too. No clip is attached by `list_patches`.

The following example runs in a temporary library. It leaves your setlists alone. For your real library, use the two save commands with the input name from your iPad. Saves can publish to iCloud automatically. To edit an existing item, include its `song` or `setlist` ID. Passing an array replaces the whole array.

```sh
(
  export KEYFRAME_LIBRARY="$(mktemp -d)"
  unset KEYFRAME_ICLOUD
  keyframe save-song - <<'SONG'
{
  "title": "Afterlight", "key": "D", "bpm": 84,
  "elements": [
    {
      "name": "Halo", "plugin": "aumu/samp/appl", "bloomPart": "pad",
      "patch": {"voice": "halo", "attack": 0.4, "release": 1.2, "tone": 0.42}
    },
    {
      "name": "Pulse", "plugin": "aumu/samp/appl",
      "bloomPart": "synth", "bloomStyle": "strums",
      "patch": {"voice": "pulse", "attack": 0.03, "release": 0.22, "tone": 0.46}
    }
  ],
  "sections": [
    {"name": "Verse", "elements": [{"element": "Halo", "level": 0.32}]},
    {
      "name": "Lift", "fadeSeconds": 0.4,
      "elements": [{"element": "Halo", "level": 0.4}, {"element": "Pulse", "level": 0.28}]
    }
  ]
}
SONG
  keyframe save-setlist - <<'SET'
{
  "name": "Soundcheck",
  "guitar": {"channel": "Pickup", "level": 0.72, "gate": -55, "dynamics": 56, "fade": 3, "capo": 0},
  "songs": [{"song": "Afterlight"}]
}
SET
)
```

- Each song can have up to six Bloom parts. Use `pad`, `strings`, `synth`, `steel` or `bass`. Keyframe assigns a slot automatically unless you specify a unique `bloomSlot` from 1 to 6. Leave off the Bloom fields to play an instrument from a keyboard.
- The sampler has eight built-in voices named `halo`, `strings`, `pulse`, `steel`, `bass`, `felt`, `chime` and `organ`. Set attack and release in seconds and tone from 0 to 1.
- For other instruments, use an exact preset name from `list_patches` and add its number for duplicate names. Optional `parameters` set writable paths in order after the preset loads. Use the reported native units and ranges. Apply patches to new plug-in instances. To reuse an existing sound untouched, reference its channel instead.
- A section changes the instrument levels. The guitar stays independent. Omit `guitar.level` to preserve the input's current level and mute state. Zero removes the dry return while leaving detection active.

## Take it onstage

Run `keyframe check-setlist --setlist "Soundcheck"` on the real library, then `keyframe sync-ipad`. Sync sends all sets. An older iPad can still receive ordinary sets. Install Keyframe 1.1 (5) or later to receive sets with patch recall or Bloom. Wait for the receipt and check any reported problems.

Save the current session before opening the incoming show under **Mac setlists**. Start audio, check the dry signal and choose a cue. Tap **Guitar only** to bring in the layers on your next chord. Tap **Bloom on** to return to guitar alone. **Panic** releases notes and disarms the accompaniment. Stopping audio also disarms Bloom.

If **Guitar only** is disabled, check the status bar and the Bloom controls. For **Mic access off**, allow microphone access for Keyframe. For **Feedback protection**, connect headphones or an interface and check the input and output routes. If the input disappears or changes while the output stays live, Bloom turns off. For **No audio input**, reconnect the interface and check the route before arming again.

If Bloom disconnects, its editor closes and the guitar runs through the remaining effects. Check the guitar level, then tap **Retry Bloom**. This also works with the mixer hidden. Instrument channels have their own **Retry** control. A retry restores the last saved sound where available. Changes made only in an open plug-in editor can be lost when that extension stops. Confirm the selected cue before arming Bloom.

The sliders beside the stage controls open **Bloom parts and footswitches**. Tap **Learn** for Previous, Next or Bloom, then press and release a momentary MIDI switch. Use a note or a CC that sends 127 on press and 0 on release. The first press assigns the switch. Press again to test it. Check cue transitions and the loudest chord with the real pickup and interface before the show.

## Choose one input for an acoustic pickup

For a guitar plugged into one jack of a stereo or multichannel interface, choose that jack before arming Bloom.

1. Connect the interface and open the guitar set. Tap **Edit**, then stop audio with the power button. Monitoring through Keyframe will stop.
2. Tap the guitar channel. Under **Audio input**, confirm the active interface. In **Input jack**, choose the number printed next to the pickup cable, such as **Input 2 · Mono**. Keyframe sends only that jack to both sides before the effects. A single-input route needs no selection.
3. Close the editor, restart audio and listen with Bloom off. Check each side, then check the input meter in Bloom. If you use Keyframe for monitoring, turn off any duplicate dry path on your interface.

The selection belongs to that channel in the session. **Full input** preserves the existing stereo or interface mix. All audio channels share the interface, but each can use a different jack. When the selected interface or jack is missing, the affected channel stays silent and the stage shows **Input jack offline**. Reconnect the interface or stop audio and choose another jack. Check the route and rearm Bloom when ready.

## Soundcheck with iPhone Duo

1. Start a saved guitar set with the Mac disconnected. Confirm the intended interface and output in **Edit → Settings → Audio**. The sample rate and I/O buffer come from the active route. One buffer is only part of the delay from pickup to monitor.
2. Check **Guitar only** at low volume. Listen for doubling. Set the dry fader and play the loudest section with all intended parts. Lock the faders and verify that changing cues leaves the guitar level alone.
3. If you need a faster response, stop audio with the power button in **Edit**. Under **Settings → Audio → Input monitoring**, enable **Short buffer**. Restart audio, check the reported buffer again and rearm Bloom. This requests 5 ms for live inputs. The default request is 10 ms. The interface can negotiate another value. Revert if the sound breaks up. This preference stays on the device.
4. Assign a separate momentary switch under **Edit → Settings → MIDI input → Stuck notes** using **Learn MIDI CC**. Press **Panic** and test the pedal separately. Both should release the parts and leave your dry input audible. Bloom must remain off until you arm it again.
5. Play a sustained chord as you open, partly fold, rotate and close the phone. Check the active cue, guitar level, lock, Bloom state and Panic button in each position. With a partial fold, the hinge separates the cues from the mixer. Hide the mixer to use both halves for cues. If the effect fails to load, use **Retry Bloom** in the guitar bar. Check the dry input again before arming.
6. With the PA muted, check interface loss, reconnection and an interruption. Confirm the route before resuming. Rehearse the entire set with the hub, charging arrangement, monitors and pedals you plan to use. Listen for clicks, stuck notes, missed triggers and changes after the phone warms up.

See [Apple’s audio session guidance](https://developer.apple.com/library/archive/qa/qa1631/_index.html) for the distinction between requested and actual hardware settings.
