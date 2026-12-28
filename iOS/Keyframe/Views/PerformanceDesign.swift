import SwiftUI
import AVFAudio

/// A channel can open on stage or during setup. UIKit controls and nested
/// pickers follow the presenting screen, even under an explicit appearance.
struct EditorPalette {
    let canvas, surface, field, ink, secondary, line, disabledFill: Color
    let accent, danger, destructiveFill, positive, toggle: Color

    init(light: ThemeColors, dark: ThemeColors) {
        func adaptive(_ path: KeyPath<ThemeColors, Color>) -> Color {
            let day = UIColor(light[keyPath: path])
            let night = UIColor(dark[keyPath: path])
            return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? night : day })
        }
        canvas = adaptive(\.windowBackground)
        surface = adaptive(\.sectionBackground)
        field = adaptive(\.field)
        ink = adaptive(\.primaryText)
        secondary = adaptive(\.secondaryText)
        line = adaptive(\.border)
        disabledFill = adaptive(\.disabledFill)
        accent = adaptive(\.accentInk)
        danger = adaptive(\.error)
        destructiveFill = adaptive(\.destructiveFill)
        positive = adaptive(\.success)
        toggle = adaptive(\.toggle)
    }
}

extension ThemeColors {
    static var editor: EditorPalette { ThemeLibrary.shared.current.editor }
}

struct KeyframeWordmark: View {
    var body: some View {
        HStack(spacing: 12) {
            KeyframeMark()
            Text("KEYFRAME")
                .font(TEFonts.display(25, weight: .black))
                .tracking(1.5)
                .foregroundStyle(ThemeColors.stage.primaryText)
        }
        .accessibilityLabel("Keyframe")
    }
}

/// UIKit can swallow the second of two fast button taps while deciding
/// whether a finger will scroll. Let these buttons track immediately.
/// A drag can still cancel the press and the action stays on release.
struct LiveScrollTouches: UIViewRepresentable {
    final class Marker: UIView {
        private weak var changedScroll: UIScrollView?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            changedScroll?.delaysContentTouches = true
            changedScroll = nil
            guard window != nil else { return }

            var ancestor = superview
            while let view = ancestor {
                if let scroll = view as? UIScrollView {
                    if scroll.delaysContentTouches {
                        scroll.delaysContentTouches = false
                        changedScroll = scroll
                    }
                    return
                }
                ancestor = view.superview
            }
        }
    }

    func makeUIView(context: Context) -> Marker {
        let marker = Marker()
        marker.isUserInteractionEnabled = false
        return marker
    }

    func updateUIView(_ marker: Marker, context: Context) {}
}

/// Use the button's own press state so that scrolling, cancellation and VoiceOver work together.
/// No tween on performance controls. The state change itself is the feedback.
struct PressFeedback: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .opacity(!isEnabled ? 0.58 : (configuration.isPressed ? 0.72 : 1))
    }
}

struct PanelButtonStyle: ButtonStyle {
    enum Kind {
        case primary, secondary, quiet, destructive, live, lit, panic

        var ink: Color {
            switch self {
            case .primary: ThemeColors.editor.surface
            case .secondary, .quiet: ThemeColors.editor.ink
            case .lit: ThemeColors.stage.accentText
            case .destructive: ThemeColors.editor.danger
            case .live: ThemeColors.stage.primaryText
            case .panic: ThemeColors.stage.alarmText
            }
        }

        var fill: Color {
            switch self {
            case .primary: ThemeColors.editor.ink
            case .secondary: ThemeColors.editor.field
            case .quiet: .clear
            case .destructive: ThemeColors.editor.destructiveFill
            case .live: ThemeColors.stage.controlBackground
            case .lit: ThemeColors.stage.accent
            case .panic: ThemeColors.stage.alarm
            }
        }
    }

    var kind: Kind
    @Environment(\.isEnabled) private var enabled

    init(_ kind: Kind = .secondary) {
        self.kind = kind
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .panelFont(.subheadline.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .foregroundStyle(enabled ? kind.ink : ThemeColors.editor.secondary)
            .padding(.horizontal, 12)
            .frame(minWidth: 44, minHeight: 44)
            .background(enabled ? kind.fill : ThemeColors.editor.disabledFill, in: .rect(cornerRadius: ThemeStyle.radius(9)))
            .overlay {
                if kind == .live || kind == .secondary {
                    RoundedRectangle(cornerRadius: ThemeStyle.radius(9))
                        .strokeBorder(kind == .live ? ThemeColors.stage.border : ThemeColors.editor.line,
                                      lineWidth: ThemeColors.setup.borderWidth)
                }
            }
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.73 : 1)
    }
}

/// A persistent title bar keeps Done and Cancel reachable even in a long form.
struct EditorHeader: View {
    let title: String
    var back: (() -> Void)?
    var cancel: (() -> Void)?
    var confirmTitle = "Done"
    var canConfirm = true
    let confirm: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            bar
            // Keep a usable title and both actions on narrow sheets. Only
            // the title bar adapts. Form fields follow the user's type size.
            bar.dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
    }

    private var bar: some View {
        HStack(spacing: 8) {
            if let back {
                Button(action: back) {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(PanelButtonStyle(.quiet))
                .accessibilityLabel("All settings")
                .accessibilityIdentifier("editor.back")
            } else if let cancel {
                Button("Cancel", action: cancel)
                    .buttonStyle(PanelButtonStyle(.quiet))
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("editor.cancel")
            }
            Text(title)
                .panelFont(.title3.weight(.bold))
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: cancel == nil ? .leading : .center)
            Button(confirmTitle, action: confirm)
                .buttonStyle(PanelButtonStyle(.primary))
                .disabled(!canConfirm)
                .accessibilityIdentifier("editor.done")
        }
        .foregroundStyle(ThemeColors.editor.ink)
        .padding(.leading, cancel == nil && back == nil ? 20 : 6)
        .padding(.trailing, 14)
        .padding(.vertical, 10)
        .background(ThemeColors.editor.surface)
        .overlay(alignment: .bottom) { Divider() }
    }
}

struct PanelTitle: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .panelFont(.headline)
            .foregroundStyle(ThemeColors.editor.ink)
            .accessibilityAddTraits(.isHeader)
    }
}

/// On a floating iPad window the system places the close, minimize and
/// zoom controls over the leading edge of a custom header. The window's
/// safe area alone can be just 10 points at the top.
private struct WindowControlSpacing: ViewModifier {
    @Environment(\.scenePhase) private var phase
    @State private var floating = false

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), UIDevice.current.userInterfaceIdiom == .pad {
            content
                .padding(.leading, floating ? 64 : 0)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { _ in
                    updateSpacing()
                }
                .onChange(of: phase) { _, phase in
                    if phase == .active { updateSpacing() }
                }
        } else {
            content
        }
    }

    @available(iOS 26.0, *)
    private func updateSpacing() {
        // The player supports one window. Compare its scene with its own
        // display even if the two orientations change in different frames.
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return }
        #if compiler(>=6.2)
        let size = scene.effectiveGeometry.coordinateSpace.bounds.size
        #else
        let size = scene.coordinateSpace.bounds.size
        #endif
        let screen = scene.screen.bounds.size
        floating = min(size.width, size.height) < min(screen.width, screen.height) - 1
            || max(size.width, size.height) < max(screen.width, screen.height) - 1
    }
}

extension View {
    func avoidingWindowControls() -> some View {
        modifier(WindowControlSpacing())
    }

    func editorPanel(padding: CGFloat = 16) -> some View {
        self.padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ThemeColors.editor.surface, in: .rect(cornerRadius: ThemeStyle.radius(14)))
            .overlay { RoundedRectangle(cornerRadius: ThemeStyle.radius(14)).strokeBorder(ThemeColors.editor.line, lineWidth: ThemeColors.setup.borderWidth) }
    }

    func editorField(focused: Bool) -> some View {
        self.panelFont(.body)
            .textFieldStyle(.plain)
            .padding(.horizontal, 12)
            .frame(minHeight: 46)
            .background(ThemeColors.editor.field, in: .rect(cornerRadius: ThemeStyle.radius(9)))
            .overlay {
                RoundedRectangle(cornerRadius: ThemeStyle.radius(9))
                    .strokeBorder(focused ? ThemeColors.editor.accent : ThemeColors.editor.line, lineWidth: focused ? 2 : ThemeColors.setup.borderWidth)
                    .allowsHitTesting(false)
            }
    }

    func stagePanel(_ color: Color = ThemeColors.stage.sectionBackground, radius: CGFloat = 12) -> some View {
        self.background(color, in: .rect(cornerRadius: ThemeStyle.radius(radius)))
            .overlay { RoundedRectangle(cornerRadius: ThemeStyle.radius(radius)).strokeBorder(ThemeColors.stage.border, lineWidth: ThemeColors.stage.borderWidth).allowsHitTesting(false) }
    }
}

/// These affect live inputs only. Keep the player, channel and settings in agreement.
enum LiveInputWarning {
    case permission, pending, feedback, jack, unavailable

    var stageLabel: String {
        switch self {
        case .permission: "Mic access off · Check Settings"
        case .pending: "Waiting for mic access"
        case .feedback: "Input muted · Use headphones"
        case .jack: "Input jack offline"
        case .unavailable: "No audio input"
        }
    }

    var detail: String {
        switch self {
        case .permission: "Microphone access is off. In Settings, open Privacy & Security → Microphone and turn on Keyframe."
        case .pending: "Allow microphone access to play live inputs. Instruments can still play."
        case .feedback: "Audio input muted to prevent feedback. Connect headphones or an audio interface."
        case .jack: "A saved input jack is unavailable. Its channel is silent. Reconnect the interface or stop audio in Edit and choose another jack."
        case .unavailable: "No audio input is connected. Check the interface and the input route before playing."
        }
    }

    var identifier: String {
        switch self {
        case .permission: "audio.permission"
        case .pending: "audio.request"
        case .feedback: "audio.feedback"
        case .jack: "audio.jack"
        case .unavailable: "audio.noInput"
        }
    }
}

extension AudioEngine {
    var liveInputWarning: LiveInputWarning? {
        guard channelStrips.contains(where: { $0.kind == .audioInput }) else { return nil }
        if inputPermission == .denied { return .permission }
        if inputPermission != .granted { return .pending }
        if isInputSilenced { return .feedback }
        if channelStrips.contains(where: { $0.kind == .audioInput && $0.jackUnavailable }) { return .jack }
        return isRunning && !hasLiveInput ? .unavailable : nil
    }
}

/// Keep the reason for a silent engine consistent on stage and in Settings.
extension EngineStatus {
    var displayName: String {
        switch self {
        case .running: "Running"
        case .restarting: "Restarting"
        case .stopped: "Off"
        case .interrupted: "Interrupted"
        case .outputLost: "Output disconnected"
        case .failed: "Couldn’t start"
        }
    }

    var noticeTitle: String? {
        switch self {
        case .running, .restarting: nil
        case .stopped: "Audio is off"
        case .interrupted: "Audio interrupted"
        case .outputLost(let name): "\(name) disconnected"
        case .failed: "Audio couldn’t start"
        }
    }

    var actionTitle: String {
        switch self {
        case .stopped: "Start"
        case .failed: "Retry"
        default: "Resume"
        }
    }

    func recoveryHint(output: String) -> String? {
        switch self {
        case .running, .restarting: nil
        case .stopped: "No sound is playing."
        case .interrupted: "Resume if the sound doesn’t return after the interruption."
        case .outputLost: "Reconnect it or resume on \(output)."
        case .failed: "Check your output and retry. See Audio in Settings for details."
        }
    }
}

extension NoteName {
    /// Keep flat signs distinct from a capital B, even beside uppercase labels.
    var musicalName: String { displayName.replacingOccurrences(of: "b", with: "♭") }
    var spokenName: String { displayName.replacingOccurrences(of: "b", with: " flat") }
}

extension RemotePreset {
    var spokenKey: String? {
        guard let rootNote, let root = NoteName(rawValue: rootNote)?.spokenName else { return nil }
        guard let scale, !scale.isEmpty else { return root }
        return "\(root) \(scale)"
    }

    /// Mac song sections can have modes beyond major and minor.
    var musicalKey: String? {
        guard let rootNote, let root = NoteName(rawValue: rootNote)?.musicalName else { return nil }
        guard let scale, !scale.isEmpty else { return root }
        switch scale.lowercased() {
        case "major": return root
        case "minor": return root + "m"
        default: return "\(root) \(scale)"
        }
    }
}

extension PerformanceSong {
    var musicalKey: String { compactKey(rootNote) }
    var playedKey: String { compactKey(playedRootNote) }

    var spokenKey: String {
        let root = NoteName(rawValue: rootNote)?.spokenName ?? "Unknown"
        let sound = "\(root) \(scaleType.rawValue)"
        guard playedRootNote != rootNote, let played = NoteName(rawValue: playedRootNote) else { return sound }
        return "\(sound), play in \(played.spokenName) \(scaleType.rawValue)"
    }

    private func compactKey(_ note: Int) -> String {
        (NoteName(rawValue: note)?.musicalName ?? "?") + (scaleType == .minor ? "m" : "")
    }
}

/// A title or pedal assignment can change without making the stage sound different.
extension PerformanceSong {
    func needsRecall(after live: PerformanceSong?) -> Bool {
        guard let live else { return false }
        return id != live.id || rootNote != live.rootNote || scaleType != live.scaleType
            || filterMode != live.filterMode || transposeEnabled != live.transposeEnabled
            || playedRootNote != live.playedRootNote || bpm != live.bpm
            || chordPadPerformanceMode != live.chordPadPerformanceMode || chordPadNoteCount != live.chordPadNoteCount
            || chordPadStrumIntervalMs != live.chordPadStrumIntervalMs || chordPadArpPattern != live.chordPadArpPattern
            || chordPadArpRate != live.chordPadArpRate || channelStates != live.channelStates
    }
}

/// Make a one-pad song recognizable across the room. When a song has
/// several pads the section is the useful distinction. Count once per bank.
struct PresetTitles {
    struct Heading: Equatable {
        let primary: String
        let secondary: String?
    }

    private var counts: [String: Int] = [:]

    init(_ songs: some Sequence<String?>) {
        for case let song? in songs where !song.isEmpty {
            counts[song, default: 0] += 1
        }
    }

    func heading(_ name: String, in song: String?) -> Heading {
        guard let song, !song.isEmpty, song != name else { return Heading(primary: name, secondary: nil) }
        if counts[song] == 1 { return Heading(primary: song, secondary: name) }
        return Heading(primary: name, secondary: song)
    }
}

/// A system division is in the local view's coordinates. Its frame already
/// includes the touch margins. Ignore stale geometry during a rotation.
struct StageDivision: Equatable {
    let stacked: Bool
    let start: CGFloat
    let gap: CGFloat
    let end: CGFloat

    init?(size: CGSize, frame: CGRect) {
        let horizontal = frame.width > frame.height
        let span = horizontal ? size.height : size.width
        let first = horizontal ? frame.minY : frame.minX
        let last = horizontal ? frame.maxY : frame.maxX
        let crosses = horizontal
            ? frame.minX <= 1 && frame.maxX >= size.width - 1
            : frame.minY <= 1 && frame.maxY >= size.height - 1
        guard crosses, first >= 44, last - first > 0, span - last >= 44 else { return nil }
        stacked = horizontal
        start = first
        gap = last - first
        end = span - last
    }

    init?(_ geometry: GeometryProxy) {
        #if compiler(>=6.4.1)
        if #available(iOS 27.1, *), let region = geometry.reservedRegions(kind: .division).first {
            self.init(size: geometry.size, frame: region.frame)
            return
        }
        #endif
        return nil
    }
}

/// Both mixers have eight points between strips and at each edge.
/// Use the available width for whole controls at both ends of a wide bank.
struct MixerStripLayout {
    let visible: Int
    let width: CGFloat

    /// A guitar and up to six parts. Use narrower strips only when that
    /// makes the entire band reachable. Larger banks keep scrolling by strip.
    static func stageMinimum(width: CGFloat, count: Int, compact: Bool, guitar: Bool) -> CGFloat {
        if guitar, (2...7).contains(count), width >= 8 + CGFloat(count) * (64 + 8) { return 64 }
        return compact && count <= 4 ? 82 : 98
    }

    init(available: CGFloat, count: Int, minimum: CGFloat, maximum: CGFloat) {
        let capacity = max(1, Int((available - 8) / (minimum + 8)))
        visible = min(max(1, count), capacity)
        width = min(maximum, max(minimum, (available - 8) / CGFloat(visible) - 8))
    }
}

/// Pads may grow to use spare space, but never squeeze a long set into unreadable buttons.
/// Both the local and remote grids scroll vertically once the minimum height is reached.
struct PresetGridMetrics {
    let columns: Int
    let cellHeight: CGFloat
    let gap: CGFloat
    let inset: CGFloat

    init(count: Int, size: CGSize, guitar: Bool = false) {
        let small = size.width < 400 || size.height < 300
        let gap: CGFloat = small ? 6 : 10
        let inset: CGFloat = small ? (guitar ? 7 : 8) : 14
        let width = max(1, size.width - 2 * inset)
        let height = max(1, size.height - 2 * inset)
        let minWidth: CGFloat = small || (guitar && count > 6) ? 134 : 155
        let minHeight: CGFloat = small ? 96 : 108
        let items = max(1, count)
        let maxColumns = min(items, max(1, Int((width + gap) / (minWidth + gap))))
        let targetAspect: CGFloat = 1.48
        let ideal = (width * CGFloat(items) / (height * targetAspect)).squareRoot()
        var columns = min(maxColumns, max(1, Int(ideal.rounded())))
        // In a nearly square bank, two or three stacked cues give their
        // titles room. Keep the wider layout if stacking would need a scroll.
        let stackedHeight = (height + gap) / CGFloat(items) - gap
        if items <= 3, width <= height * targetAspect, stackedHeight >= minHeight {
            columns = 1
        } else if columns < maxColumns, items % columns != 0, items % (columns + 1) == 0 {
            columns += 1
        }
        let rows = (items - 1) / columns + 1
        self.columns = columns
        // Recover the final row when a few points per pad avoid scrolling.
        let fitted = (height + gap) / CGFloat(rows) - gap
        let floor = fitted >= 100 ? min(minHeight, 100) : minHeight
        // Fit whole rows next to the live guitar controls. Only short banks
        // use the condensed, single-line version of the pad.
        if guitar, rows >= 2 {
            let minimum: CGFloat = size.height < 300 ? 66 : 96
            let visible = min(rows, max(1, Int((height + gap) / (minimum + gap))))
            self.cellHeight = max(minimum, min(230, (height + gap) / CGFloat(visible) - gap))
        } else {
            self.cellHeight = max(floor, min(230, fitted))
        }
        self.gap = gap
        self.inset = inset
    }
}

// MARK: - Editing controls

struct EditorHelp: View {
    let text: String
    var color: Color

    init(_ text: String, color: Color = ThemeColors.editor.secondary) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text)
            .panelFont(.subheadline)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MIDIStartupWarning: View {
    let failure: MIDIEngine.StartupFailure

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PanelTitle("MIDI unavailable")
            EditorHelp(failure.message, color: ThemeColors.editor.danger)
            EditorHelp("You can still use the pads and mixer. Save your session, then quit and reopen Keyframe before using a controller.")
        }
        .editorPanel()
    }
}

/// Tabs remain visible while scrolling. A horizontal scroller only appears when even the
/// shortest labels no longer fit (for example with accessibility sizes).
struct EditorTabs<Page: Hashable>: View {
    @Binding var selection: Page
    let pages: [Page]
    let label: (Page) -> String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            tabs(expand: true)
            tabs(expand: true).dynamicTypeSize(...DynamicTypeSize.xxLarge)
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    tabs(expand: false)
                }
                .onChange(of: selection, initial: true) { _, page in reader.scrollTo(page) }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(ThemeColors.editor.surface)
        .overlay(alignment: .bottom) { Divider() }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func tabs(expand: Bool) -> some View {
        HStack(spacing: 4) {
            ForEach(pages, id: \.self) { page in
                let selected = selection == page
                Button { selection = page } label: {
                    Text(label(page))
                        .panelFont(.subheadline.weight(.semibold))
                        .foregroundStyle(selected ? ThemeColors.editor.ink : ThemeColors.editor.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 8)
                        .frame(minWidth: 44, minHeight: 44)
                        .frame(maxWidth: expand ? .infinity : nil)
                        .background(selected ? ThemeColors.editor.field : Color.clear, in: .rect(cornerRadius: ThemeStyle.radius(9)))
                        .overlay(alignment: .bottom) {
                            if selected { Capsule().fill(ThemeColors.editor.accent).frame(width: 24, height: 3) }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressFeedback())
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("tab.\(label(page))")
                .id(page)
            }
        }
    }
}

struct EditorSearchBar: View {
    let placeholder: String
    @Binding var query: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(ThemeColors.editor.secondary)
                .accessibilityHidden(true)
            TextField(placeholder, text: $query)
                .panelFont(.body)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($focused)
                .onSubmit { focused = false }
                .accessibilityLabel(placeholder)
                .accessibilityIdentifier("search.query")
            if !query.isEmpty {
                Button {
                    query.removeAll()
                    focused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(ThemeColors.editor.secondary)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(PressFeedback())
                .accessibilityLabel("Clear search")
                .accessibilityIdentifier("search.clear")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 4)
        .frame(minHeight: 48)
        .foregroundStyle(ThemeColors.editor.ink)
        .background(ThemeColors.editor.surface, in: .rect(cornerRadius: ThemeStyle.radius(10)))
        .overlay {
            RoundedRectangle(cornerRadius: ThemeStyle.radius(10))
                .strokeBorder(focused ? ThemeColors.editor.accent : ThemeColors.editor.line, lineWidth: focused ? 2 : ThemeColors.setup.borderWidth)
                .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
    }
}

struct TEToggle: View {
    let label: String
    @Binding var isOn: Bool

    var body: some View {
        // Putting the height on the label also expands the accessibility
        // frame. The native switch still handles its own tap and drag.
        Toggle(isOn: $isOn) {
            Text(label).frame(minHeight: 44, alignment: .leading)
        }
        .panelFont(.body)
        .foregroundStyle(ThemeColors.editor.ink)
        .tint(ThemeColors.editor.toggle)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .onTapGesture { isOn.toggle() }
    }
}

struct TESlider: View {
    @Binding var value: Float
    var range: ClosedRange<Float> = 0...1
    var label = "Volume"

    var body: some View {
        Slider(value: $value, in: range)
            .frame(minHeight: 44)
            .tint(ThemeColors.editor.accent)
            .accessibilityLabel(label)
    }
}

/// The entire row opens a sheet. All channel and session selectors use the same option order,
/// checkmark, spoken selection, and automatic scroll to the current value.
struct TEPicker<T: Hashable>: View {
    let label: String
    @Binding var selection: T
    let options: [(key: T, value: String)]
    var displayValue: String?
    var valueColor = ThemeColors.editor.ink
    @State private var showingPicker = false

    init(label: String, selection: Binding<T>, options: [T: String]) {
        self.init(label: label, selection: selection, orderedOptions: options.map { (key: $0.key, value: $0.value) }
            .sorted { lhs, rhs in
                if let a = lhs.key as? Int, let b = rhs.key as? Int { return a < b }
                return lhs.value.localizedStandardCompare(rhs.value) == .orderedAscending
            })
    }

    init(label: String, selection: Binding<T>, orderedOptions: [(key: T, value: String)]) {
        self.label = label
        _selection = selection
        var seen = Set<T>()
        options = orderedOptions.filter { seen.insert($0.key).inserted }
    }

    init(label: String, selection: Binding<T>, options: [(key: T, value: String)], displayValue: String, valueColor: Color = ThemeColors.editor.ink) {
        self.init(label: label, selection: selection, orderedOptions: options)
        self.displayValue = displayValue
        self.valueColor = valueColor
    }

    private var value: String { displayValue ?? options.first { $0.key == selection }?.value ?? "Unavailable" }

    var body: some View {
        Button { showingPicker = true } label: {
            HStack(spacing: 12) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        Text(label)
                        Spacer(minLength: 0)
                        selectedValue
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(label)
                        selectedValue
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .panelFont(.footnote.weight(.semibold))
                    .foregroundStyle(ThemeColors.editor.secondary)
            }
            .panelFont(.body)
            .foregroundStyle(ThemeColors.editor.ink)
            .multilineTextAlignment(.leading)
            .padding(.vertical, 5)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressFeedback())
        .accessibilityLabel(label)
        .accessibilityValue(value)
        .accessibilityIdentifier("picker.\(label)")
        .sheet(isPresented: $showingPicker) {
            VStack(spacing: 0) {
                EditorHeader(title: label) { showingPicker = false }
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(options, id: \.key) { option in
                                let chosen = selection == option.key
                                Button {
                                    selection = option.key
                                    showingPicker = false
                                } label: {
                                    HStack {
                                        Text(option.value)
                                            .panelFont(.body.weight(chosen ? .semibold : .regular))
                                            .multilineTextAlignment(.leading)
                                        Spacer(minLength: 8)
                                        if chosen { Image(systemName: "checkmark").foregroundStyle(ThemeColors.editor.accent) }
                                    }
                                    .foregroundStyle(ThemeColors.editor.ink)
                                    .padding(.horizontal, 20)
                                    .padding(.vertical, 12)
                                    .frame(minHeight: 52)
                                    .background(chosen ? ThemeColors.editor.field : ThemeColors.editor.surface)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(PressFeedback())
                                .accessibilityAddTraits(chosen ? .isSelected : [])
                                .accessibilityIdentifier("option.\(option.value)")
                                .id(option.key)
                                Divider().padding(.leading, 20)
                            }
                        }
                    }
                    .onAppear { reader.scrollTo(selection, anchor: .center) }
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
            .background(ThemeColors.editor.surface)
            .presentationDetents([.medium, .large])
        }
    }

    private var selectedValue: some View {
        Text(value)
            .panelFont(.subheadline.weight(.semibold))
            .foregroundStyle(valueColor)
            .fixedSize(horizontal: false, vertical: true)
    }
}

extension ChannelConfiguration {
    /// An input can disappear while its picker is open. Do not clear the saved name
    /// or select a fallback on the player's behalf when a stale option is tapped.
    func selectingAudioInput(_ id: String?, from ports: [AudioRoutePort]) -> Self? {
        guard kind == .audioInput else { return nil }
        let port = ports.first { $0.id == id }
        guard id == nil || port != nil else { return nil }
        var selection = self
        selection.audioInputPortUID = port?.id
        selection.audioInputDisplayName = port?.name
        return selection
    }

    enum InputNotice: String {
        case missingInstrument = "Choose instrument"
        case midiOff = "MIDI input off"
        case midiOffline = "MIDI input offline"
        case audioOffline = "Audio input offline"
        case micDenied = "Mic access off"
        case padsOnly = "ChordPad only"
        case guitar = "Bloom guitar follow"
        case padReserved = "Reserved for ChordPad"
        case padSetup = "Set up ChordPad"
        case padOffline = "ChordPad offline"

        var isWarning: Bool { self != .padsOnly && self != .guitar }

        var shortLabel: String {
            switch self {
            case .missingInstrument: "No sound"
            case .midiOff: "MIDI off"
            case .micDenied: "Mic off"
            case .midiOffline, .audioOffline, .padOffline: "Offline"
            case .padsOnly: "ChordPad"
            case .guitar: "Bloom"
            case .padReserved: "Reserved"
            case .padSetup: "Set up"
            }
        }
    }

    /// The MIDI engine consumes the ChordPad source before normal keyboard
    /// routing. A pad can play a target even when its keyboard input is None.
    enum PadRoute {
        case ready, sourceNeeded, targetNeeded, mappingNeeded, offline

        var notice: InputNotice {
            switch self {
            case .ready: .padsOnly
            case .sourceNeeded, .mappingNeeded: .padSetup
            case .targetNeeded: .padReserved
            case .offline: .padOffline
            }
        }
    }

    func padRoute(source: String?, online: Bool, mapping: ChordMapping) -> PadRoute? {
        guard kind == .instrument else { return nil }
        let target = isChordPadTarget || isSingleNoteTarget
        guard let source else { return target ? .sourceNeeded : nil }
        guard target || midiSourceName == source else { return nil }
        guard online else { return .offline }
        guard target else { return .targetNeeded }
        let chords = isChordPadTarget && !mapping.buttonMap.isEmpty
        let notes = isSingleNoteTarget && mapping.secondaryZoneEnabled
            && (!mapping.secondaryButtonMap.isEmpty || mapping.secondaryStartNote != nil)
        return chords || notes ? .ready : .mappingNeeded
    }

    @MainActor
    func padRoute(midi: MIDIEngine) -> PadRoute? {
        let source = midi.chordPadSourceName
        let online = midi.connectedSources.contains { $0.isConnected && $0.name == source }
        return padRoute(source: source, online: online, mapping: midi.chordMapping)
    }

    /// When a separate keyboard is enabled it has its own status. Describe
    /// ChordPad by itself only if it is the sole possible route.
    @MainActor
    func exclusivePadRoute(midi: MIDIEngine) -> PadRoute? {
        guard midiSourceName == "__none__" || (midiSourceName != nil && midiSourceName == midi.chordPadSourceName)
        else { return nil }
        return padRoute(midi: midi)
    }

    /// Use the same reason on the stage and in Edit. An unassigned instrument
    /// has no sound to play yet, even if the MIDI input is also off.
    @MainActor
    func inputNotice(audio: AudioEngine, midi: MIDIEngine) -> InputNotice? {
        if kind == .audioInput {
            if audio.inputPermission == .denied { return .micDenied }
            if audio.channel(id: id)?.jackUnavailable == true { return .audioOffline }
            return inputIsOffline(audio: audio, midi: midi) ? .audioOffline : nil
        }
        guard instrument != nil else { return .missingInstrument }
        if bloomSlot != nil && midiSourceName == "__none__" { return .guitar }
        if let route = exclusivePadRoute(midi: midi) { return route.notice }
        if inputIsOffline(audio: audio, midi: midi) { return .midiOffline }
        return midiSourceName == "__none__" ? .midiOff : nil
    }

    /// Route names are saved so a show can be prepared away from its hardware.
    /// Keep those names intact while making a missing input visible to the player.
    @MainActor
    func inputIsOffline(audio: AudioEngine, midi: MIDIEngine) -> Bool {
        if kind == .audioInput {
            guard let port = audioInputPortUID else { return false }
            return !audio.availableAudioInputs.contains { $0.id == port }
        }
        guard let source = midiSourceName, source != "__none__" else { return false }
        return !midi.connectedSources.contains { $0.name == source && $0.isConnected }
    }
}

extension Session {
    var contentsSummary: String {
        let channelText = channels.count == 1 ? "1 channel" : "\(channels.count) channels"
        let presetText = songs.count == 1 ? "1 preset" : "\(songs.count) presets"
        return "\(channelText) · \(presetText)"
    }
}

// MARK: - Music controls

/// Equal hit areas and a spoken selection for short, mutually exclusive choices.
struct ChoiceGrid<Choice: Hashable>: View {
    @Binding var selection: Choice
    let choices: [Choice]
    let columns: Int
    let identifier: String
    var accent = false
    var spokenTitle: ((Choice) -> String)? = nil
    let title: (Choice) -> String

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // There are at most twelve choices. Keep the whole group in the
        // accessibility tree when a switch reveals it just below the fold.
        let count = typeSize.isAccessibilitySize ? min(columns, columns > 3 ? 3 : 2) : columns
        Grid(horizontalSpacing: 6, verticalSpacing: 6) {
            ForEach(Array(stride(from: 0, to: choices.count, by: count)), id: \.self) { first in
                GridRow {
                    ForEach(choices[first..<min(first + count, choices.count)], id: \.self) { option in
                        choice(option)
                    }
                }
            }
        }
    }

    private func choice(_ option: Choice) -> some View {
        let selected = selection == option
        return Button { selection = option } label: {
            Text(title(option))
                .panelFont(.subheadline.monospacedDigit().weight(.semibold))
                .foregroundStyle(selected ? (accent ? ThemeColors.stage.accentText : ThemeColors.editor.surface) : ThemeColors.editor.ink)
                .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 3)
                .frame(minWidth: 44, maxWidth: .infinity, minHeight: 46)
                .background(selected ? (accent ? ThemeColors.stage.accent : ThemeColors.editor.ink) : ThemeColors.editor.field,
                            in: .rect(cornerRadius: ThemeStyle.radius(9)))
                .contentShape(Rectangle())
        }
        .buttonStyle(PressFeedback())
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityLabel(spokenTitle?(option) ?? title(option))
        .accessibilityIdentifier("\(identifier).\(title(option))")
    }
}

/// Step one unit at a time or hold to repeat. Crucial for exact tempo and MIDI values.
struct NumberControl: View {
    let label: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    let identifier: String

    var body: some View {
        HStack(spacing: 8) {
            Text(label).panelFont(.body.weight(.medium))
            Spacer(minLength: 0)
            step(-1)
            Text("\(value)")
                .panelFont(.title3.monospacedDigit().bold())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(minWidth: 46)
                .accessibilityLabel("\(label) \(value)")
                .accessibilityIdentifier("\(identifier).value")
            step(1)
        }
    }

    private func step(_ delta: Int) -> some View {
        Button {
            value = min(max(value + delta, range.lowerBound), range.upperBound)
        } label: { Image(systemName: delta > 0 ? "plus" : "minus") }
        .buttonStyle(PanelButtonStyle())
        .buttonRepeatBehavior(.enabled)
        .disabled(delta > 0 ? value >= range.upperBound : value <= range.lowerBound)
        .accessibilityLabel((delta > 0 ? "Increase " : "Decrease ") + label)
        .accessibilityIdentifier(identifier + (delta > 0 ? ".up" : ".down"))
    }
}
