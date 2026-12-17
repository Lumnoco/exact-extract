import ExactExtractStore
import SwiftUI

/// The rating controls.
///
/// ### The trap this control exists to avoid
///
/// The axes are **deviations from ideal on −2…+2, where 0 means "this was
/// right"** — not amounts of a thing. A control that reads as "how much
/// acidity?" collects the wrong quantity, and it does so *silently*: the
/// numbers look fine, the column fills up, and every model built on the archive
/// later is fitted against a variable nobody measured. There is no way to
/// detect that after the fact, so the control has to make the intended reading
/// unavoidable at entry time.
///
/// Three things do that work here:
///
/// 1. **Both endpoints are named failure modes.** "Flat" and "Sour", not "Low"
///    and "High". You cannot read a scale running flat → sour as an amount of
///    anything; it obviously has a good middle.
/// 2. **The centre is marked as the target**, with a check glyph and the accent
///    colour, and it is captioned "just right". The optimum is on screen rather
///    than something the user has to infer from the numbers being signed.
/// 3. **Unrated is visibly not zero.** Nothing is filled, and the caption says
///    "Not rated". `nil` and `0` are different facts — one is "I did not say",
///    the other is "it was correct" — and a control that renders them alike
///    would manufacture a whole archive of confident zeros.
struct DeviationAxisControl: View {

    let title: String

    /// What the extremes taste like. Ordered negative-first, matching the
    /// underlying −2…+2.
    let negativeLabel: String
    let positiveLabel: String

    @Binding var value: Int?

    private let range = ShotRating.axisRange

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.subheadline.weight(.medium))
                Spacer()
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(value == nil ? .tertiary : .secondary)
            }

            HStack(spacing: 6) {
                ForEach(Array(range), id: \.self) { step in
                    button(for: step)
                }
            }

            HStack {
                Text(negativeLabel)
                Spacer()
                // The centre is the good outcome, and saying so under the
                // control is cheaper than hoping the sign convention lands.
                Text("just right").foregroundStyle(.secondary)
                Spacer()
                Text(positiveLabel)
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
    }

    private var caption: String {
        guard let value else { return "Not rated" }
        if value == 0 { return "Just right" }
        let side = value < 0 ? negativeLabel : positiveLabel
        return abs(value) == 2 ? "Very \(side.lowercased())" : "A little \(side.lowercased())"
    }

    private func button(for step: Int) -> some View {
        let isSelected = value == step
        let isTarget = step == 0
        return Button {
            // Tapping the selected step clears it. Without this there is no way
            // back to "not rated" after a mis-tap, and the alternative — a
            // separate Clear button per axis — is four more controls on a
            // screen used one-handed.
            value = isSelected ? nil : step
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(fill(selected: isSelected, target: isTarget))
                if isTarget && isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Color.white)
                } else if isTarget {
                    // Unrated centre: hollow and dashed, not a faded
                    // copy of the selected look. Previously this rendered the
                    // same checkmark and accent border as a chosen "just
                    // right" regardless of `isSelected`, so every unrated axis
                    // — which is every axis, on an unrated shot — looked like
                    // it had already been marked correct.
                    Image(systemName: "circle.dashed")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                } else {
                    Text(step > 0 ? "+\(step)" : "\(step)")
                        .font(.callout.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? Color.white : Color.secondary)
                }
            }
            .frame(height: 44)
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(
                        borderColor(selected: isSelected, target: isTarget),
                        style: StrokeStyle(
                            lineWidth: 1.5,
                            dash: isTarget && !isSelected ? [3, 3] : []))
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel(for: step))
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
    }

    private func fill(selected: Bool, target: Bool) -> Color {
        if selected { return target ? .accentColor : .secondary }
        return Color.secondary.opacity(0.15)
    }

    /// The centre's border only reads as "chosen" when it actually has been —
    /// an unrated centre gets a faint dashed outline instead of the same solid
    /// accent ring a selection gets, so the two are distinguishable without
    /// reading the fill colour.
    private func borderColor(selected: Bool, target: Bool) -> Color {
        if target && selected { return Color.accentColor }
        if target { return Color.secondary.opacity(0.4) }
        return .clear
    }

    private func accessibilityLabel(for step: Int) -> String {
        switch step {
        case 0: return "Just right"
        case -1: return "A little \(negativeLabel.lowercased())"
        case -2: return "Very \(negativeLabel.lowercased())"
        case 1: return "A little \(positiveLabel.lowercased())"
        default: return "Very \(positiveLabel.lowercased())"
        }
    }
}

/// Overall score, 1–5.
///
/// A plain amount, unlike the axes — more is better and there is no "correct"
/// middle — so it gets the conventional control the axes must not have.
/// Unrated is still distinct from any score.
struct OverallScoreControl: View {

    @Binding var value: Int?

    private let range = ShotRating.overallRange

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Overall").font(.subheadline.weight(.medium))
                Spacer()
                Text(value.map { "\($0) of 5" } ?? "Not rated")
                    .font(.caption)
                    .foregroundStyle(value == nil ? .tertiary : .secondary)
            }
            HStack(spacing: 8) {
                ForEach(Array(range), id: \.self) { score in
                    Button {
                        value = (value == score) ? nil : score
                    } label: {
                        Image(systemName: (value ?? 0) >= score ? "star.fill" : "star")
                            .font(.title2)
                            .foregroundStyle((value ?? 0) >= score ? Color.yellow : Color.secondary)
                            .frame(maxWidth: .infinity, minHeight: 40)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(score) of 5")
                    .accessibilityAddTraits((value ?? 0) >= score ? [.isSelected] : [])
                }
            }
        }
    }
}
