import SwiftUI

/// Full-screen numeric entry (`docs/12` §4).
///
/// Not an inline text field. The rule comes straight out of the Decent skins,
/// and the reasoning transfers exactly: this gets used at 7am with wet hands,
/// standing at a machine, and a 44pt keyboard key next to a 17pt field is the
/// wrong target size for that. A big value box and a 3×4 grid of large buttons
/// is.
///
/// Three things it does that a `TextField` does not:
///
/// - **States its own bounds.** "Between 5 and 30 g" is rendered from the range
///   it was given, so an out-of-range value is refused with a reason rather
///   than accepted and clamped somewhere else later.
/// - **Recalls the last four values for this field.** "Same beans as
///   yesterday" is the overwhelmingly common case, and one tap is the
///   difference between the data getting entered and not. Keyed per field, so
///   dose recall never offers a grind setting.
/// - **Long-press backspace clears.** Tap deletes a digit, hold clears the lot
///   — the "more destructive sibling" gesture from the same source.
struct NumericKeypad: View {

    /// Which field this is entering, used to key the recall list. Distinct
    /// values must not collide — a dose offered as a grind setting is worse
    /// than no recall at all.
    let field: RecallField

    let title: String
    let unit: String
    let range: ClosedRange<Double>

    /// Decimal places accepted. Dose is one, grind may be one, an integer
    /// field passes 0 and the decimal key is disabled.
    let decimals: Int

    /// Called with the accepted value, or `nil` when the user clears the field
    /// and confirms — which is how a wrongly-entered dose gets removed rather
    /// than being stuck at some number forever.
    let onCommit: (Double?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var typed: String = ""

    /// The value box's digit size. Fixed-point literals don't grow with
    /// Dynamic Type; this does, relative to the same text style the row's
    /// unit label already uses one step down from.
    @ScaledMetric(relativeTo: .largeTitle) private var valueFontSize: CGFloat = 56

    // Haptic triggers. Each is a plain toggle bumped once per gesture — never
    // inside a `pressing:` callback or anything else that could fire on a
    // timer — so a hold produces exactly one tap, not a buzz.
    @State private var digitFeedback = false
    @State private var backspaceFeedback = false
    @State private var clearFeedback = false

    init(
        field: RecallField,
        title: String,
        unit: String,
        range: ClosedRange<Double>,
        decimals: Int = 1,
        initial: Double? = nil,
        onCommit: @escaping (Double?) -> Void
    ) {
        self.field = field
        self.title = title
        self.unit = unit
        self.range = range
        self.decimals = decimals
        self.onCommit = onCommit
        _typed = State(initialValue: initial.map { Self.format($0, decimals: decimals) } ?? "")
    }

    private var value: Double? { Double(typed) }

    /// `nil` when the box is empty (which is a legal commit — it clears the
    /// field). Otherwise the reason it cannot be accepted, or `nil` if it can.
    private var refusal: String? {
        guard !typed.isEmpty else { return nil }
        guard let value else { return "Not a number" }
        guard range.contains(value) else {
            return "Must be between \(Self.format(range.lowerBound, decimals: decimals)) "
                + "and \(Self.format(range.upperBound, decimals: decimals)) \(unit)"
        }
        return nil
    }

    private var canCommit: Bool { refusal == nil }

    /// `valueFontSize`, capped. It should still grow with Dynamic Type, but
    /// an uncapped `.largeTitle`-relative scale at accessibility-XL would
    /// outgrow the value box; `minimumScaleFactor` on the digits themselves
    /// is the second line of defense if a long entry still doesn't fit.
    private var displayFontSize: CGFloat { min(valueFontSize, 96) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                valueBox
                recallRow
                keypad
                Spacer(minLength: 0)
            }
            .padding()
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { commit() }.disabled(!canCommit)
                }
            }
            // The bounds line is the only feedback an out-of-range entry
            // gets; a sighted user sees it turn red, so a VoiceOver user
            // needs the equivalent announced, not left to discover it by
            // re-reading the line.
            .onChange(of: refusal) { _, newValue in
                AccessibilityNotification.Announcement(newValue ?? boundsHint).post()
            }
            .sensoryFeedback(.impact(weight: .light), trigger: digitFeedback)
            .sensoryFeedback(.impact(weight: .medium), trigger: backspaceFeedback)
            .sensoryFeedback(.impact(weight: .heavy), trigger: clearFeedback)
        }
    }

    private var valueBox: some View {
        VStack(spacing: Theme.Spacing.snug) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.snug) {
                Text(typed.isEmpty ? "—" : typed)
                    .font(.system(size: displayFontSize, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(typed.isEmpty ? .tertiary : .primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.4)
                Text(unit).font(.title3).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, Theme.Spacing.card)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: Theme.Radius.panel))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(typed.isEmpty ? "Empty" : "\(typed) \(unit)")

            // The bounds, always visible — not an error that appears after a
            // bad entry. A refusal replaces it and turns red, so the same line
            // answers both "what may I type" and "why was that rejected".
            Text(refusal ?? boundsHint)
                .font(.footnote)
                .foregroundStyle(refusal == nil ? .secondary : Color.red)
                .multilineTextAlignment(.center)
                .animation(.default, value: refusal)
        }
    }

    private var boundsHint: String {
        "Between \(Self.format(range.lowerBound, decimals: decimals)) and "
            + "\(Self.format(range.upperBound, decimals: decimals)) \(unit)"
    }

    @ViewBuilder
    private var recallRow: some View {
        let previous = RecallStore.shared.values(for: field)
        if !previous.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Recent").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    ForEach(previous, id: \.self) { value in
                        Button {
                            typed = Self.format(value, decimals: decimals)
                        } label: {
                            Text(Self.format(value, decimals: decimals))
                                .font(.callout.weight(.medium))
                                .monospacedDigit()
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
    }

    private var keypad: some View {
        let keys: [[Key]] = [
            [.digit("1"), .digit("2"), .digit("3")],
            [.digit("4"), .digit("5"), .digit("6")],
            [.digit("7"), .digit("8"), .digit("9")],
            [decimals > 0 ? .decimal : .blank, .digit("0"), .backspace],
        ]
        return VStack(spacing: 10) {
            ForEach(Array(keys.enumerated()), id: \.offset) { _, row in
                HStack(spacing: 10) {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, key in
                        keyButton(key)
                    }
                }
            }
        }
    }

    private enum Key: Equatable {
        case digit(String)
        case decimal
        case backspace
        case blank
    }

    @ViewBuilder
    private func keyButton(_ key: Key) -> some View {
        switch key {
        case .blank:
            Color.clear.frame(maxWidth: .infinity, minHeight: 62)
        case .digit(let digit):
            Button {
                append(digit)
                digitFeedback.toggle()
            } label: {
                Text(digit).font(.title.weight(.regular))
            }
            .buttonStyle(KeyButtonStyle())
            .accessibilityLabel(digit)

        case .decimal:
            Button {
                append(".")
                digitFeedback.toggle()
            } label: {
                Text(".").font(.title.weight(.regular))
            }
            .buttonStyle(KeyButtonStyle())
            .accessibilityLabel("Decimal point")

        case .backspace:
            Button {
                if !typed.isEmpty { typed.removeLast() }
                backspaceFeedback.toggle()
            } label: {
                Image(systemName: "delete.left").font(.title3)
            }
            .buttonStyle(KeyButtonStyle())
            // Tap deletes one, hold clears everything — the destructive
            // sibling on the same key rather than a second button that
            // would need somewhere to live. This is a real long-press, so
            // it stays a gesture layered on the button rather than folded
            // into its action.
            .onLongPressGesture {
                typed = ""
                clearFeedback.toggle()
            }
            .accessibilityLabel("Backspace")
            .accessibilityHint("Double tap to delete the last digit. Touch and hold to clear the entry.")
        }
    }

    private func append(_ character: String) {
        if character == "." {
            guard !typed.contains(".") else { return }
            typed += typed.isEmpty ? "0." : "."
            return
        }
        // Refuse a digit that would exceed the field's precision, rather than
        // accepting it and rounding invisibly on save.
        if let dot = typed.firstIndex(of: ".") {
            let places = typed.distance(from: typed.index(after: dot), to: typed.endIndex)
            guard places < decimals else { return }
        }
        guard typed.count < 8 else { return }
        typed += character
    }

    private func commit() {
        guard canCommit else { return }
        if let value {
            RecallStore.shared.record(value, for: field)
            onCommit(value)
        } else {
            // An empty box commits as "no value". This is the only way to undo
            // a dose typed against the wrong shot.
            onCommit(nil)
        }
        dismiss()
    }

    static func format(_ value: Double, decimals: Int) -> String {
        String(format: "%.\(decimals)f", value)
    }
}

/// The keypad's pressed appearance. A plain `.onTapGesture` view never had
/// one — no highlight, no VoiceOver button trait, no automatic disabled
/// dimming — which is the whole reason these are real `Button`s now.
private struct KeyButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(maxWidth: .infinity, minHeight: 62)
            .background(
                configuration.isPressed
                    ? AnyShapeStyle(HierarchicalShapeStyle.quaternary.opacity(0.9))
                    : AnyShapeStyle(HierarchicalShapeStyle.quaternary.opacity(0.5)),
                in: RoundedRectangle(cornerRadius: Theme.Radius.control)
            )
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.control))
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

/// Which field a recall list belongs to.
///
/// A closed enum rather than a free string: the whole value of recall is that
/// it offers plausible values, and a typo'd key that silently starts a fresh
/// list would look like the feature simply not working.
enum RecallField: String, CaseIterable {
    case dose
    case grind
    /// Stop-at-weight, once `ControlPanel` swaps its 2pt-per-step slider for
    /// this keypad. Recall wiring only — the call site is a separate change.
    case targetWeight
}

/// The last four values entered per field, across launches (`docs/12` §4).
///
/// `UserDefaults` because that is genuinely what this is: a small per-device
/// convenience with no meaning outside this install. It is deliberately *not*
/// in the shot store — a recall list is not a measurement, and putting it
/// there would mean exporting it with the archive.
final class RecallStore: @unchecked Sendable {

    /// `@unchecked Sendable` and safe: the only mutable state is
    /// `UserDefaults`, which is itself thread-safe, and this type holds nothing
    /// else. Every access goes straight through to it.
    static let shared = RecallStore()

    private let defaults: UserDefaults
    private let capacity = 4

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private func key(_ field: RecallField) -> String { "recall.\(field.rawValue)" }

    func values(for field: RecallField) -> [Double] {
        (defaults.array(forKey: key(field)) as? [Double]) ?? []
    }

    /// Most recent first, de-duplicated, capped at four.
    ///
    /// De-duplication matters more than it looks: pulling the same dose five
    /// mornings running would otherwise fill the whole row with one number and
    /// push out the alternatives that make the row worth having.
    func record(_ value: Double, for field: RecallField) {
        var current = values(for: field).filter { $0 != value }
        current.insert(value, at: 0)
        defaults.set(Array(current.prefix(capacity)), forKey: key(field))
    }
}
