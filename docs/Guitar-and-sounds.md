# Guitar, patches and soundcheck

Keyframe is the host. Connect a pickup to your interface and route it to one audio input in Keyframe. Bloom runs as an AUv3 effect on that input. The guitar passes through to the output while Bloom sends MIDI to the instruments on their own mixer channels. Only the iPad needs the performance plug-ins.

## Prepare the iPad

1. Install Bloom on the iPad. In Keyframe, choose the intended input and check it with headphones or the interface at a low level. If monitoring through Keyframe, avoid a second dry path through the interface.
2. Open **Mac setlists** so the Mac can see the current input names, plugins and version. Keep the iPad online or pair it with your Mac.
3. Away from the stage, open **Sounds**. Stop audio first. This stops guitar monitoring too. Choose **Scan all**, or select a plug-in and choose **Scan plug-in**. The scan loads a separate copy of each AU in turn. It reports the presets and controls that copy exposes, including user preset names where available. A plug-in with its own private browser may report no presets.
4. To hear specific sounds on the Mac, select the plug-in and choose **Make previews…**. **Preview all…** can take longer and use more space. Keyframe renders a short test phrase offline. It sends notes to instruments, runs felt keys through effects and skips MIDI-only units. It never samples the live input. You can stop and resume. Check the scan for silent or unsupported sounds.
5. In Keyframe for Mac, open [Studio](Studio.md) with ⇧⌘K. Connect the Keyframe folder in iCloud Drive or pair with a 1.2 iPad and choose **Get iPad report**. Choose **Sounds → iPad plug-ins**, open an instrument and audition its scanned presets. **Add to cue** creates a layer. **Change sound…** keeps an existing layer’s cue levels and Bloom routing. Use the iPad to hear edits to third-party AU controls. Studio can preview edited Keyframe voices on the Mac.

Small reports travel with the device inventory. Studio can fetch larger catalogs and individual clips from iCloud Drive or a nearby paired iPad running 1.2. With iCloud off, new previews stay on the iPad and can be requested nearby. The separate **Setlist → iPad Sounds…** browser (⇧⌘I) can copy an element from iCloud Drive for a song. A connected MCP client can request reports and individual clips through the existing library tools. Scan only sounds you want to make available to those clients.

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

If **Guitar only** is disabled, read the message next to it. For **Mic access off**, allow microphone access for Keyframe. For **Feedback protection**, connect headphones or an interface and check the input and output routes.

The sliders beside the stage controls open **Bloom parts and footswitches**. Tap **Learn** for Previous, Next or Bloom, then press and release a momentary MIDI switch. Use a note or a CC that sends 127 on press and 0 on release. The first press assigns the switch. Press again to test it. Check cue transitions and the loudest chord with the real pickup and interface before the show.
