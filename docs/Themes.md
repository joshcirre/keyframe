# Keyframe themes

On iPad or iPhone, tap the palette and theme name on Start. While playing, go to **Edit → Settings → Appearance**. On Mac, use **Settings → Appearance**. Each preview uses the theme’s selected and idle pads, live fader cap design and meter style. The small levels are illustrations. Selecting a theme takes effect immediately.

| Theme | Surface and key | Fader | Meter |
| --- | --- | --- | --- |
| Studio | Graphite and orange | Stripe | Segments |
| Tape | Sand and amber | Ridges | Blocks |
| Cobalt | Blue and cyan | Pointer | Continuous |
| Terminal | Carbon and green, monospaced type | Stripe | Blocks |
| Orchid | Plum and pink | Ridges | Continuous |
| Field | Olive and yellow | Pointer | Blocks |
| Ice | Cool gray and turquoise, monospaced type | Ridges | Segments |
| Mono | Silver and gray | Stripe | Continuous |

**Auto** on iPad and iPhone gives Play, Remote control and Start a dark faceplate. Edit and Settings use a light one. A channel follows the screen that opened it. Choose **Light** or **Dark** for the same appearance everywhere. Mac keeps its existing Light or Dark preference. The theme and display mode belong to that installation. Changing either leaves the show, controller mappings, MIDI routes and received setlists intact.

## Make a variant

1. Open [InstrumentTheme.swift](../Shared/InstrumentTheme.swift). Append an entry to `InstrumentTheme.factory`. Give it a stable, unique lowercase ID. Keep Studio first as the fallback for first launch and retired IDs.
2. Start with a panel, an accent and a short display name. The other properties have defaults. Change as few as needed. For a different surface family, add a case and tint to `Panel`.
3. Check the live preview and the running mixer. Run the tests below on both platforms. `testThemeGallery` reads the choices on Start and captures each one in Play. It uses the stable ID for the screenshot, so the display name can change independently. The test also checks that the original eight IDs are present.

```swift
Self(id: "ember", name: "Ember", panel: .sand,
     accent: .init(0.76, 0.17, 42),
     edges: .trim, type: .condensed, fader: .ridges, meter: .blocks,
     strongLines: true, selectedPad: .init(0.86, 0.13, 76),
     faderFill: .init(0.79, 0.15, 48), level: .init(0.81, 0.14, 154))
```

The example illustrates an additional preset. The shipping bank has eight. The picker and shared unit tests enumerate the bank automatically.

Swatches take OKLCH lightness from 0 to 1, chroma and hue in degrees. Use chroma around 0.01–0.04 for tinted surfaces and 0.10–0.20 for vivid controls. [ThemeColor.swift](../Shared/ThemeColor.swift) reduces chroma to fit sRGB. Use the labeled `red:green:blue:` initializer for existing sRGB values from 0 to 1. The library resolves both modes once. Reading a meter uses cached colors.

## What to change

| Area | Where to tune it |
| --- | --- |
| Faceplate, panels, fields, text, borders, shadows and selected rows | `Panel.tint` and `ThemeColors.init(theme:dark:)` in [InstrumentTheme.swift](../Shared/InstrumentTheme.swift). Graphite preserves the original Studio values. |
| Active pad and other selected controls | Set `accent` and optionally `selectedPad`. The resolver chooses dark or light lettering and adds an outline on similar surfaces. Use `accentInk` for symbols and text. |
| Mixer | Set `fader`, `faderCap`, `faderFill`, `meter`, `level` and `audioInput`. The rail remains dark in both modes. Use `railFill`, `inputFill`, `signalFill` and `lockedFill` on it. |
| Warnings and status | `signal`, `caution` and `alarm` control the related status colors. Keep mute, Panic and clipping easy to distinguish. Keep their words, symbols and accessibility values. |
| Keyboard zones | Supply `zones` to replace the Mac zone swatches. An empty list uses the six standard colors. `keyLight` and `keyDark` are the piano key inks. |
| Shapes, type and line weight | `edges`, `type` and `strongLines` drive the shared radius, label font and strokes. [ThemeParts.swift](../Shared/ThemeParts.swift) defines the key mark, type helpers, cap geometry and meter lights. Numerical readouts keep fixed-width digits. |
| Appearance controls | [ThemePicker.swift](../Shared/ThemePicker.swift) contains the shared bank and preview, plus the iOS mode selector. Mac chooses its mode in [SettingsView.swift](../KeyframeMac/Views/SettingsView.swift). |
| Storage | [ThemeLibrary.swift](../Shared/ThemeLibrary.swift) reads `keyframe.theme` and the iOS `keyframe.displayMode`. Mac [ThemeProvider](../KeyframeMac/Models/AppearanceManager.swift) retains `keyframe.isDarkMode`. |

When adding a component, use a semantic role from the screen’s palette. On iOS, `ThemeColors.stage` serves the performance surfaces, `.setup` the editors and `.editor` an editor presented from either. On Mac, use the window’s `colors`. Use `panelFont` for scalable labels, `TEFonts.mono` for measurements and `ThemeStyle.radius` for corners. Keep hit boxes, slider travel, meter thresholds, gesture directions and the audio graph independent of the theme.

The system owns permission prompts, keyboards, system menus, Bluetooth panels and file dialogs. Third-party Audio Units own their editor content. A theme can change the Keyframe controls around those views. Those other surfaces may retain their own colors.

## Check the result

Try a theme in the isolated, silent iPad rehearsal from the repository root.

```bash
KEYFRAME_UI_THEME=terminal ./iOS/Rehearse.command
KEYFRAME_UI_THEME=cobalt KEYFRAME_UI_APPEARANCE=Light ./iOS/Rehearse.command band
KEYFRAME_UI_THEME=ice KEYFRAME_UI_APPEARANCE=Dark ./iOS/Rehearse.command remote-six
```

The launch overrides apply only to Debug simulator fixtures. A fresh rehearsal resets its samples and preferences. The regular app remembers choices. The presets have no editable fields in the app.

- **Both apps** run [InstrumentThemeTests](../Shared/Tests/InstrumentThemeTests.swift). The tests resolve each SwiftUI color for both display modes. Each theme must meet a 4.5 to 1 ratio for text and 3 to 1 for control indicators. They also cover storage, missing IDs, gamut mapping and high-chroma colors.
- **iOS** uses [WalkthroughTests](../iOS/KeyframeUITests/WalkthroughTests.swift). Run `testThemeGallery`, `testAppearanceSurvivesRelaunchAndKeepsTheMix`, `testAppearanceAtLargestText` and `testAccessibleControls`. Check the lower row on a small sideways phone, the narrowest iPad window and the largest text size. Confirm that a muted strip, its exact percentage and the selected song survive a relaunch.
- **Mac** uses [MacWalkthroughTests](../KeyframeMac/KeyframeMacTests/MacWalkthroughTests.swift). Run `testSettingsAndAppearance` and `testThemesRepaintAnOpenMixerAndKeepItsMix`. The latter compares the open mixer with a separately rendered color swatch in each mode and checks the document identity, dirty flag, volume and mute.
- **On stage** use the hardware checklist in [the native walkthrough](UI-walkthrough.md#before-using-a-show-on-stage). Check the active pad, mute, Panic and meter colors under the room’s lights, including when the screen dims.

## App icon

The five keys on Start and the Mac toolbar echo the fixed Studio icon. The [opaque 1,024-pixel PNG](../iOS/Keyframe/Assets.xcassets/AppIcon.appiconset/AppIcon.png) is the master. From the project root, run `swift AppStore/MakeAppIcons.swift` after changing that asset. [The generator](../AppStore/MakeAppIcons.swift) writes the ten Mac slots with a Dock inset, the Mac store image and the 512-pixel website icon. Apple applies the iPad and iPhone mask. Selecting a theme leaves the launcher icon alone.
