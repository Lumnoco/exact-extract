import SwiftUI

/// A button that must be **held** to fire, and whose hold *is* the per-action
/// confirmation.
///
/// ### Why this exists
///
/// ``SafetyPolicy`` goes to real trouble to make a confirmation one-shot and
/// non-leaking: a tick is spent by the write it authorises, so the
/// same tick cannot start a second shot. All of that was dead code, because the
/// control panel called `confirmAction` and `sendControl` inside a single tap.
/// One gesture both granted and spent the confirmation, which means
/// `SafetyDenial.confirmationRequired` was unreachable from the UI and the gate
/// was, in practice, ungated.
///
/// The fix is not a dialog. A dialog that appears on every start is trained
/// away in a week — the hand learns "tap, tap" and the second tap stops being a
/// decision. A hold cannot be trained away, because the cost is not a tap you
/// can pre-plan but 600 ms of continuing to mean it. It also survives the
/// conditions this app is used in: a wet finger on a portafilter-occupied hand
/// cannot trigger it by brushing the screen, and there is no dismissable sheet
/// to fight with while something is brewing.
///
/// ### The ordering that makes it a real gate
///
/// * **Completion** of the hold calls `confirm` — the confirmation is granted
///   only once the fill is full.
/// * **Release** calls `send` — and only ever after `confirm` has actually
///   returned, because release awaits the confirming task rather than racing
///   it.
/// * **An aborted hold grants nothing.** Lifting, sliding off, or starting a
///   scroll before the press completes means the completion handler never runs,
///   so the confirming task is never created, `confirm` is never called, no tick
///   is added to `confirmedActions`, and `send` is not attempted. Nothing is
///   left on the books for a later press to spend.
///
/// So a single tap on one of these produces no confirmation and no command. It
/// does not reach the gate at all, because nothing is sent — the refusal a tap
/// earns is simply that the machine does not move.
///
/// What the split buys is that the gate's confirmation check is doing real work
/// again. These buttons are only on screen when control is unlocked, which is
/// exactly the state in which
/// `SafetyDenial.confirmationRequired` is the *first* thing `authorize` can
/// throw. Any `send` of a start that reaches it without a completed hold —
/// a future call site that forgets, or this one if `confirm` ever failed to
/// land — is now refused and says so in the panel, where before the UI handed
/// itself the tick on the way past and the check could never fire.
///
/// ### Not for STOP
///
/// STOP stays a single immediate tap, and must. It is deliberately ungated for
/// the shot coil while the machine is observably brewing;
/// putting 600 ms of friction in front of it would undo that. Friction belongs
/// on starting things, never on stopping them.
struct HoldToConfirmButton: View {

    let title: String
    let systemImage: String
    let tint: Color

    /// `.borderedProminent`-equivalent weight. Reserved for the one action that
    /// starts a pressurised extraction — the panel used to render "Start shot"
    /// and "Tare scale" at identical weight, which said they were comparable.
    var isProminent = false

    /// How long the fill takes. 600 ms is long enough that it cannot be
    /// produced by a brush of the screen, and short enough not to feel broken.
    var holdSeconds: Double = 0.6

    /// A floor on the height, so a row of controls can share one.
    var minHeight: CGFloat? = nil

    /// Granted on hold *completion*. This is `session.confirmAction`.
    let confirm: () async -> Void

    /// Sent on release, after `confirm` has returned. This is the gated write,
    /// which spends the tick `confirm` just granted.
    let send: () async -> Void

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 0…1, drives the fill bar. Animated over `holdSeconds` by SwiftUI rather
    /// than stepped frame by frame.
    ///
    /// Honest caveat: the bar and the gesture are timed by two different clocks
    /// — SwiftUI's animation and the long press's own `minimumDuration` — given
    /// the same duration. They can therefore disagree by a frame or two, so the
    /// bar is an indication of progress and not the authority on it. What
    /// actually grants the confirmation is the gesture completing, never the
    /// bar looking full.
    @State private var fill: Double = 0

    /// The confirmation, in flight.
    ///
    /// **This is the whole invariant, in one property.** It is created only by
    /// the long press *completing*, so it is `nil` for every hold that was
    /// aborted — and `endHold` sends only when it is non-`nil`, after awaiting
    /// it. An aborted hold therefore cannot grant a confirmation, because the
    /// only line that calls `confirm` is inside a task that was never made.
    @State private var confirmTask: Task<Void, Never>?

    /// Whether the fill has completed. Drives the label's "Release", and is
    /// only ever cosmetic — the send decision reads `confirmTask`.
    @State private var isArmed = false

    /// Drives the intermediate haptics only. Cancelled on release.
    @State private var tickTask: Task<Void, Never>?

    /// The **assistive-technology** path's two-step state.
    ///
    /// Entirely separate from ``isArmed``, which is the touch hold's fill
    /// reaching full. The two paths cannot both be in progress, and conflating
    /// them would let a hold abandoned mid-fill leave the VoiceOver path armed.
    ///
    /// A value type rather than a bare flag so the property that matters — one
    /// activation never fires — is provable in a test instead of asserted in a
    /// comment. A closure inside `.accessibilityAction` is not reachable from a
    /// test; ``TwoStepActivation`` is. Same reason ``LinkStatus`` is a type.
    @State private var accessibility = TwoStepActivation()

    /// Expires ``accessibilityArmed``.
    @State private var disarmTask: Task<Void, Never>?

    // Haptic triggers, in the shape `NumericKeypad` established: plain toggles
    // bumped once each. Three discrete steps, not a continuous buzz — the
    // keypad's comment is right that a hold must not produce a vibration, and
    // a rising light → medium → success is a shape the hand reads as "filling,
    // filling, granted" without ever becoming noise.
    @State private var quarterFeedback = false
    @State private var halfFeedback = false
    @State private var armedFeedback = false

    var body: some View {
        label
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.control))
            // A long press, not a `DragGesture(minimumDistance: 0)`. This panel
            // lives inside the dashboard's scroll view, and a zero-distance drag
            // on a scrolling child competes with the scroll for the same touch —
            // which would trade a stray-tap hazard for a panel that is awkward to
            // scroll past. A long press composes with scrolling the way the
            // system does it everywhere else: begin the press, and the moment the
            // finger travels it is cancelled, which arrives here as
            // `onPressingChanged(false)` and aborts the hold.
            //
            // `maximumDistance` is the slide-off escape hatch, handled by the
            // system rather than re-derived from gesture coordinates: move off
            // the button before it fills and nothing is granted and nothing is
            // sent.
            .onLongPressGesture(
                minimumDuration: holdSeconds,
                maximumDistance: 44,
                perform: {
                    // The fill completed. This is the confirmation, and it is
                    // the only place `confirm` is called.
                    guard isEnabled else { return }
                    isArmed = true
                    armedFeedback.toggle()
                    confirmTask = Task { @MainActor in await confirm() }
                },
                onPressingChanged: { pressing in
                    guard isEnabled else { return }
                    if pressing { beginHold() } else { endHold() }
                }
            )
            .opacity(isEnabled ? 1 : 0.5)
            .sensoryFeedback(.impact(weight: .light), trigger: quarterFeedback)
            .sensoryFeedback(.impact(weight: .medium), trigger: halfFeedback)
            .sensoryFeedback(.success, trigger: armedFeedback)
            // A timed hold is not a gesture VoiceOver or Switch Control can
            // perform, so this control needs a second way in — and until
            // that way was a single activation running confirm and send
            // together, which is precisely the shape this file exists to
            // prevent. The safety property read "a sighted touch user cannot
            // start a consequential action with one gesture; an assistive
            // technology user can", which is the wrong way round.
            //
            // It is **two activations** now. The first arms and says so; the
            // second acts. That preserves the property the hold provides — one
            // deliberate act cannot start a pressurised extraction — without a
            // dialog, which the confirmation no-op fix deliberately avoided, and without depending
            // on timing, which is the thing assistive technology cannot supply.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityAddTraits(.isButton)
            .accessibilityValue(accessibility.isArmed ? "Armed" : "")
            .accessibilityHint(
                accessibility.isArmed
                    ? "Activate again to \(title.lowercased())"
                    : "Activate twice to \(title.lowercased()). The first activation arms it.")
            .accessibilityAction {
                guard isEnabled else { return }
                switch accessibility.activate() {
                case .fired:
                    disarmTask?.cancel()
                    disarmTask = nil
                    // Grant and spend together, exactly as the hold's
                    // completion and release do. Deliberately *not* split
                    // across the two activations: `SafetyPolicy` has no way to
                    // revoke an action confirmation — `confirmedActions` is
                    // `private(set)` behind the session and only a write or a
                    // disconnect clears it — so arming that granted the tick
                    // would strand a live confirmation the moment somebody
                    // armed and walked away. A stranded tick authorises a later
                    // unconfirmed press, which is a worse hole than the one
                    // being closed. Arming is therefore local to this view and
                    // grants nothing.
                    Task {
                        await confirm()
                        await send()
                    }
                case .armed:
                    AccessibilityNotification.Announcement(
                        "Armed. Activate again to \(title.lowercased())."
                    ).post()
                    disarmTask?.cancel()
                    disarmTask = Task {
                        // Armed state must not outlive the intent behind it. A
                        // touch hold cannot be left half-completed; this can, so
                        // it expires. Ten seconds is enough to hear the
                        // announcement and act, and short enough that a later
                        // stray activation lands on a disarmed control. Nothing
                        // unsafe rides on the number — arming grants no
                        // permission — so it is a convenience, not a gate.
                        try? await Task.sleep(for: .seconds(10))
                        guard !Task.isCancelled else { return }
                        accessibility.disarm()
                        AccessibilityNotification.Announcement(
                            "\(title) disarmed."
                        ).post()
                    }
                }
            }
    }

    // MARK: Appearance

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
    }

    private var label: some View {
        HStack(spacing: Theme.Spacing.small) {
            Label(title, systemImage: systemImage)
            Spacer(minLength: Theme.Spacing.small)
            // Says what the control wants, in words, for anyone who has not met
            // a hold button before. It is not decoration: an affordance nobody
            // discovers is a control nobody can use, and the alternative is a
            // Start button that appears not to work.
            Text(isArmed ? "Release" : "Hold")
                .font(.caption2.weight(.semibold))
                .textCase(.uppercase)
                .opacity(0.75)
        }
        .font(.body.weight(isProminent ? .semibold : .regular))
        .foregroundStyle(foreground)
        .padding(.horizontal, Theme.Spacing.card)
        .padding(.vertical, isProminent ? 14 : 10)
        .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
        .background {
            ZStack(alignment: .leading) {
                base
                // The fill. Sized from the proposed width rather than by
                // scaling the shape, so the corners do not distort as it grows.
                GeometryReader { proxy in
                    fillColor.frame(width: proxy.size.width * fill)
                }
            }
        }
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(tint.opacity(isProminent ? 0 : 0.35), lineWidth: 1)
        }
    }

    private var foreground: Color {
        isProminent ? .white : tint
    }

    private var base: Color {
        isProminent ? tint : tint.opacity(0.12)
    }

    private var fillColor: Color {
        isProminent ? .white.opacity(0.28) : tint.opacity(0.35)
    }

    // MARK: The hold

    /// Touch down. Starts the fill and the rising haptics, and nothing else —
    /// in particular it does not touch the confirmation.
    private func beginHold() {
        isArmed = false
        withAnimation(reduceMotion ? nil : .linear(duration: holdSeconds)) {
            fill = 1
        }
        tickTask?.cancel()
        tickTask = Task { @MainActor in
            // Two discrete steps on the way up, then the gesture's own
            // completion supplies the third. A cancelled sleep throws and the
            // task simply stops, so an aborted hold goes quiet rather than
            // buzzing on after the finger has gone.
            let step = holdSeconds / 3
            do { try await Task.sleep(for: .seconds(step)) } catch { return }
            quarterFeedback.toggle()
            do { try await Task.sleep(for: .seconds(step)) } catch { return }
            halfFeedback.toggle()
        }
    }

    /// Lift — or a cancel, which arrives the same way. Sends if, and only if,
    /// the hold completed.
    private func endHold() {
        tickTask?.cancel()
        tickTask = nil
        isArmed = false
        withAnimation(.easeOut(duration: 0.18)) { fill = 0 }

        // `nil` means the press never reached `holdSeconds`: no confirmation was
        // requested, so there is nothing to spend and nothing to send. This is
        // the aborted-hold case, and it is a plain early return rather than a
        // cancellation, because nothing was ever started.
        guard let task = confirmTask else { return }
        confirmTask = nil
        Task { @MainActor in
            // Await the grant before sending. Without this the write could
            // reach the gate ahead of the tick that authorises it and be
            // refused for a reason the operator could not act on.
            await task.value
            await send()
        }
    }
}

/// The two activations an assistive-technology user makes instead of a hold
///.
///
/// ### Why this is a type
///
/// The property it carries is a safety property: **one activation must never
/// fire the action.** Before the hold-to-confirm accessibility fix the accessibility path ran confirm and
/// send from a single activation, so a sighted touch user could not start a
/// pressurised extraction with one gesture and a VoiceOver user could — the
/// wrong way round, and worse than a uniform rule.
///
/// A property like that should be provable rather than asserted in a comment,
/// and a closure inside `.accessibilityAction` cannot be reached from a test.
/// This can.
///
/// ### What it deliberately does not do
///
/// It grants no permission when armed. Splitting the confirmation across the
/// two activations — grant on the first, spend on the second — would read
/// better and be less safe: ``SafetyPolicy`` has no way to revoke an action
/// confirmation, so arming and then walking away would strand a live tick that
/// authorises a later unconfirmed press. Arming is local; the tick is granted
/// and spent together on the second activation, exactly as the hold's
/// completion and release do.
struct TwoStepActivation: Equatable {

    /// Whether the first activation has happened and the second would fire.
    private(set) var isArmed = false

    enum Outcome: Equatable {
        /// The control is now armed. Nothing has been confirmed or sent.
        case armed
        /// The second activation. The caller confirms and sends.
        case fired
    }

    /// Advance one activation.
    mutating func activate() -> Outcome {
        isArmed.toggle()
        return isArmed ? .armed : .fired
    }

    /// Expire the armed state without firing.
    mutating func disarm() { isArmed = false }
}
