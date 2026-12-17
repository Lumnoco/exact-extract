import ExactExtractCore
import ExactExtractTransport
import SwiftUI

/// Control surface, gated by ``SafetyPolicy``.
///
/// Four deliberate choices here:
///
/// * **No unlock step.** The seven-item pre-flight checklist and then the
///   control switch itself were removed at the owner's call (2026-09-27,
///   ): re-done on every reconnect, they trained a tap-through, and the
///   hold below is the deliberate act that matters.
/// * **Starting something is a hold; stopping it is a tap.** Every action that
///   moves water is a ``HoldToConfirmButton``, and the hold *is* the per-action
///   confirmation the gate asks for — granted when the fill completes, spent by
///   the release. Before this the panel confirmed and sent inside one tap,
///   which meant the confirmation was never a decision and
///   `SafetyDenial.confirmationRequired` could not be reached from the UI
///  . STOP is exempt, and so is the scale tare — see below.
/// * **STOP is always visible, and stopping a running shot is never gated.**
///   The action coils are edge-triggered, so there is no "off" to write: the
///   same press starts a shot and stops one. The policy therefore
///   cannot judge the command on its own — it grants the ungated path on
///   *observed motion*, letting a press through for `LitaCoil.make` while the
///   shot clock is advancing, ahead of the control switch. A STOP
///   that can refuse is not a STOP.
///
///   Two honest limits, rather than the blanket promise this comment used to
///   make. The bypass covers the shot coil only: no per-actuator running signal
///   exists, so a press at any other coil is indistinguishable from a START and
///   is refused by default. And the hot-water zero that STOP also
///   sends is an ordinary gated register write. So this button can come back
///   with something it could not do — which it now says, via `lastDenial`,
///   instead of failing silently.
/// * **What we cannot do safely is shown, not hidden.** Steam and wake/sleep
///   are listed as unavailable with the reason. Hiding them would
///   read as "not built yet"; showing them says "we will not guess at this".
struct ControlPanel: View {

    @Bindable var model: DashboardModel

    /// The curve Start shot runs, owned by the dashboard so an edit outlives
    /// the editor sheet. Not persisted; the profile-arming work is the profile library.
    let shotCurve: CurveEditorModel

    /// The saved profiles, and the one Start runs.
    let library: ProfileLibrary
    var showProfiles: () -> Void = {}
    var editArmedProfile: () -> Void = {}

    /// Whether this screen already pins STOP somewhere that cannot scroll away.
    ///
    /// ⚠️ **Read the invariant above carefully before setting this.** "STOP is
    /// always visible" is a promise about the *screen*, not about this view —
    /// and it is the screen the operator is standing in front of. So this may
    /// only be true where something else is holding a ``StopControl`` outside a
    /// scroll view: the landscape two-column layout pins one under the readings
    ///. Setting it anywhere else removes the button and keeps the
    /// promise in the comment, which is the worst of both.
    var stopIsPinnedElsewhere: Bool = false

    var body: some View {
        VStack(spacing: 14) {
            if !stopIsPinnedElsewhere { StopControl(model: model) }
            ProfileCard(
                library: library, shotCurve: shotCurve,
                showLibrary: showProfiles, edit: editArmedProfile,
                milo: model.state.milo,
                setMilo: { microns, rpm in
                    // The one Milo write, owner-approved.
                    await model.send(.ff55(FF55.miloLinkedGrind(microns: microns, rpm: rpm)))
                })
            actions
            StopAtWeightControl(model: model)
        }
        .card(padding: Theme.Spacing.page, radius: Theme.Radius.panel)
    }

    // MARK: Actions

    private var actions: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Control")
                .font(.subheadline.weight(.semibold))
            // Every one of these is a `high`-confidence command from
            // a research note that is not in the public release with a verified frame
            // or an unambiguous call site. Nothing here is inferred.
            StartShotButton(model: model, shotCurve: shotCurve, library: library)
            // ⚠️ The machine-side tare button was HERE, and it did nothing.
            //
            // It sent coil `0x9C`, which the scale-tare work established has **no effect on
            // the STM32**: `coil_command_dispatcher` computes the tared weight
            // on every pass from `register 448 - register 4172`, and nothing in
            // the image writes 4172. Pulsing the coil changes the reading not at
            // all — measured on the firmware, where a pulse moved nothing and an
            // FC06 of 4172 moved everything.
            //
            // So this was a button that reported success and did nothing, which
            // is the worst of the three options available. It is listed as
            // unavailable below instead, with the reason, the way the other
            // three unbuildable features are.
            //
            // ⚠️ It is unavailable rather than *reimplemented* deliberately. The
            // real tare is "write register 4172 with whatever 448 reads", and
            // 4172 is not on `SafetyPolicy`'s allowlist. The scale-tare work's own finding
            // says widening it is an owner decision, and a register write that
            // actuates nothing is still a register write to an address the
            // policy has never cleared.
            //
            // Taring our own directly connected Bookoo is unaffected — that is
            // the button on the scale panel, a different device and a different
            // command.
            CleaningActions(model: model)
            // Its own group: the Clean rows above end in a button of their own,
            // and a picker straight after it read as one more Clean setting.
            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                Text("Free run")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                FreeRunButton(model: model, library: library, prominent: true)
            }
            .padding(.top, Theme.Spacing.small)
        }
    }
}

/// Start shot: uploads the curve and runs it. Its own view so the
/// dashboard's step panels can offer it as "Start shot 2".
struct StartShotButton: View {
    @Bindable var model: DashboardModel
    let shotCurve: CurveEditorModel
    let library: ProfileLibrary
    var title = "Start shot"
    /// Shared with STOP, Resume and Reset in the landscape action card.
    var height: CGFloat? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HoldToConfirmButton(
                title: title,
                systemImage: "play.fill",
                tint: .green,
                isProminent: true,
                minHeight: height,
                confirm: { await model.confirmAction(address: LitaCoil.make) },
                // Uploads the curve to slot 1 first, and files the
                // shot under the armed profile's coffee, dose and grind
                //. The profile itself only if its curve is what ran.
                // The Select tiles' edits ride on the saved curve only:
                // a curve changed in the editor carries its own target.
                send: {
                    let armed = library.armed
                    let unchanged = armed?.recipe == shotCurve.recipe
                    let next = library.armedForNextShot
                    let recipe = unchanged ? (next?.recipe ?? shotCurve.recipe) : shotCurve.recipe
                    let annotation = next.map {
                        ShotAnnotation(profile: $0, curveIsTheSaved: unchanged)
                    }
                    // A replayed free run is backed up on volume too.
                    let started = await model.startShot(
                        with: recipe, annotation: annotation, guardsVolume: armed?.freeRun != nil)
                    if started, unchanged, let id = armed?.id { await library.markUsed(id) }
                })
                // Not offered while a shot is running. The coil is
                // edge-triggered, so this button sends the *same frame* as
                // STOP: holding "Start shot" mid-shot stops the shot. That is
                // the machine behaving correctly and the label lying, which is
                // the worse half — a control that does the opposite of what it
                // says is how someone reaches for the wrong thing under
                // pressure. While a shot runs, STOP is the control.
                .disabled(model.state.shot.isRunning)
            // What the hold will run is the card above; only a curve
            // Start will refuse still needs saying here, next to the button.
            if !shotCurve.runsOnStart {
                Text(shotCurve.startShotNote)
                    .font(.caption)
                    .foregroundStyle(Color.orange)
            }
        }
    }
}

/// Hot water and Clean: the clean-up end of the morning. Clean
/// replaced Backflush, which was a manual run by another name.
struct CleaningActions: View {
    @Bindable var model: DashboardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HotWaterButton(model: model)
            CleanControls(model: model)
        }
    }
}

/// Hot water: held to start, like Start, and tapped to stop while it runs
/// (owner). STOP turns it off too. Stopping is never held: a stop
/// should be the easiest thing on the screen.
struct HotWaterButton: View {
    @Bindable var model: DashboardModel
    var minHeight: CGFloat? = nil

    var body: some View {
        if model.isHotWaterRunning {
            Button {
                Task { await model.stopHotWater() }
            } label: {
                Text("Stop hot water")
                    .frame(maxWidth: .infinity, minHeight: minHeight)
            }
            .buttonStyle(.borderedProminent)
            .tint(.teal)
        } else {
            HoldToConfirmButton(
                title: "Hot water",
                systemImage: "drop.fill",
                tint: .teal,
                minHeight: minHeight,
                confirm: { await model.confirmAction(address: LitaRegister.hotWaterToggle) },
                send: { await model.startHotWater() })
        }
    }
}

// MARK: Free run

/// Opens ``FreeRunScreen``, where a free run is started, steered and stopped.
/// The whole screen, because a slider small enough for a popover was too
/// coarse to steer a shot with (owner, 2026-10-03).
///
/// Fills in while a run is on, including one started elsewhere, so the way
/// back to its STOP and slider is plain. A shot that is not a free run blocks
/// it, as it blocks Hot water.
struct FreeRunButton: View {
    @Bindable var model: DashboardModel
    /// Where a run is saved as a profile.
    let library: ProfileLibrary
    /// Full width in the portrait panel; small in the landscape header.
    var prominent = false
    @State private var showing = false
    /// The header's size, so the header decides.
    @Environment(\.controlSize) private var headerSize

    var body: some View {
        let running = model.freeRun.isRunning
        Button {
            showing = true
        } label: {
            Label("Free run", systemImage: "slider.vertical.3")
                .frame(maxWidth: prominent ? .infinity : nil)
        }
        .buttonStyle(.borderedProminent)
        .tint(running ? .indigo : Color(.tertiarySystemFill))
        .foregroundStyle(running ? Color.white : Color.accentColor)
        .controlSize(prominent ? .large : headerSize)
        .disabled(model.state.shot.isRunning && !running)
        .fullScreenCover(isPresented: $showing) { FreeRunScreen(model: model, library: library) }
    }
}

// MARK: Stop at weight

/// Shipped **visibly uncalibrated**.
///
/// The prediction leans on `systemLag`, an unmeasured 0.5 s placeholder
/// that can only be calibrated against the machine. Wiring a real
/// scale to it does not make that number true, so the panel says so every
/// time rather than in a release note nobody reads. The measured-target
/// safety net underneath does not depend on the lag, and the projection is
/// shown live so the operator can watch it be right or wrong before they
/// trust it.
struct StopAtWeightControl: View {
    @Bindable var model: DashboardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Stop at weight")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Toggle(
                    "Armed",
                    isOn: Binding(
                        get: { model.stopAtWeightArmed },
                        set: { model.setStopAtWeightArmed($0) })
                )
                .labelsHidden()
                .disabled(model.stopAtWeightBlocker != nil && !model.stopAtWeightArmed)
            }

            HStack {
                Text("Target")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Slider(value: $model.stopAtWeightTarget, in: 10...80, step: 0.5)
                Text(String(format: "%.1f g", model.stopAtWeightTarget))
                    .font(.caption.monospacedDigit())
            }

            if !model.stopAtWeightIsCalibrated {
                Label(
                    "Uncalibrated — it may stop early or late.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption2)
                .foregroundStyle(.orange)
            }
            if let blocker = model.stopAtWeightBlocker {
                Text("Cannot arm: \(blocker).")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let projection = model.stopAtWeightProjection {
                Text(String(format: "Projecting %.1f g at the end of the lag window", projection))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if let outcome = model.stopAtWeightOutcome {
                Text(outcome)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ActionButton: View {
    let title: String
    let systemImage: String
    let tint: Color
    let action: () async -> Void

    var body: some View {
        Button {
            Task { await action() }
        } label: {
            Label(title, systemImage: systemImage)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.bordered)
        .tint(tint)
    }
}

/// STOP, and the refusal it can come back with.
///
/// Extracted from ``ControlPanel`` so the landscape layout can **pin** it
/// outside a scroll view without a second copy of it existing. A
/// duplicate would drift, and the thing that would drift is the button the
/// whole safety argument rests on.
///
/// The denial travels with it rather than staying behind in the panel. It used
/// to sit at the bottom of the panel — below the whole
/// unavailable-actions list — so a refused STOP reported itself somewhere the
/// eye never goes, often off-screen entirely. The model was setting it
/// correctly the whole time; nobody could see it, which for this particular
/// message is the same as the inert-STOP fix. It belongs directly under the button that
/// produces it, wherever that button now is.
struct StopControl: View {

    @Bindable var model: DashboardModel
    /// One height for STOP, Resume and Reset, shared with Start in the
    /// landscape action card (owner). Nil keeps the system style.
    var buttonHeight: CGFloat? = nil
    /// Resume and Reset always on screen, greyed out until they apply, so the
    /// landscape action card keeps one shape (owner).
    var alwaysShowShotActions = false
    var spacing: CGFloat = 14
    /// A taller STOP than the buttons beside it: while a shot runs it takes
    /// Start's place as well as its own (owner).
    var stopHeight: CGFloat? = nil

    var body: some View {
        VStack(spacing: spacing) {
            stopButton
            // Deliberately not disabled when control is off. If the machine is
            // running for any reason, the stop path should be available.
            .accessibilityLabel("Emergency stop")

            if let denial = model.lastDenial {
                Label(denial, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Theme.Role.danger)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isStaticText)
            }

            ShotActions(model: model, buttonHeight: buttonHeight, alwaysShown: alwaysShowShotActions)
        }
    }

    @ViewBuilder private var stopButton: some View {
        let button = Button {
            Task { await model.emergencyStop() }
        } label: {
            Text("STOP")
                .font((stopHeight == nil ? Font.title3 : .largeTitle).weight(.heavy))
                .frame(maxWidth: .infinity)
                .padding(.vertical, buttonHeight == nil ? 14 : 0)
        }
        if let buttonHeight {
            button.buttonStyle(SolidButtonStyle(fill: .red, foreground: .white, height: stopHeight ?? buttonHeight))
        } else {
            button.buttonStyle(.borderedProminent).tint(.red)
        }
    }
}

/// A filled button of a fixed height, so Start, STOP, Resume and Reset line up
/// in the landscape action card (owner). The system's bordered styles
/// add their own padding, which is why they never matched the hold button.
struct SolidButtonStyle: ButtonStyle {
    let fill: Color
    let foreground: Color
    let height: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        Filled(configuration: configuration, style: self)
    }

    private struct Filled: View {
        let configuration: Configuration
        let style: SolidButtonStyle
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .frame(maxWidth: .infinity, minHeight: style.height)
                .foregroundStyle(style.foreground)
                .background(
                    style.fill.opacity(configuration.isPressed ? 0.75 : 1),
                    in: RoundedRectangle(cornerRadius: Theme.Radius.tile, style: .continuous))
                .opacity(isEnabled ? 1 : 0.5)
                .contentShape(Rectangle())
        }
    }
}

/// What to do with a stopped shot: Resume it, or Reset (file it and clear).
///
/// Full-size buttons of their own, under STOP. They were small links stacked
/// under the timer, which the owner found hard to hit at the machine
/// (2026-09-26). Living inside ``StopControl`` puts them wherever STOP is, in
/// either layout, without a second copy. Resume only arms: the next run the
/// machine reports continues this shot instead of starting a new one.
struct ShotActions: View {

    @Bindable var model: DashboardModel
    var buttonHeight: CGFloat? = nil
    /// Both buttons always shown, each disabled until it applies, instead of
    /// appearing and disappearing.
    var alwaysShown = false

    var body: some View {
        if alwaysShown || model.isExtractionPaused || model.canClearShotView {
            HStack(spacing: 14) {
                if alwaysShown || model.isExtractionPaused {
                    Button {
                        model.armResume()
                    } label: {
                        Text(model.resumeArmed ? "Next run resumes" : "Resume")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, buttonHeight == nil ? 14 : 0)
                    }
                    .modifier(ShotActionStyle(height: buttonHeight))
                    .disabled(model.resumeArmed || !model.isExtractionPaused)
                    .accessibilityHint(
                        "Makes the next run continue this shot instead of starting a new one.")
                }
                if alwaysShown || model.canClearShotView {
                    Button {
                        Task { await model.clearShotView() }
                    } label: {
                        Text("Reset")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, buttonHeight == nil ? 14 : 0)
                    }
                    .modifier(ShotActionStyle(height: buttonHeight))
                    .disabled(!model.canClearShotView)
                    .accessibilityHint(
                        "Ends this extraction, saves it to history, and clears the dashboard.")
                }
            }
        }
    }
}

/// Resume and Reset: the system's bordered look, or a fixed height to match
/// STOP and Start in the landscape action card.
private struct ShotActionStyle: ViewModifier {
    let height: CGFloat?

    func body(content: Content) -> some View {
        if let height {
            content.buttonStyle(
                SolidButtonStyle(fill: Color(.tertiarySystemFill), foreground: .accentColor, height: height))
        } else {
            content.buttonStyle(.bordered)
        }
    }
}
