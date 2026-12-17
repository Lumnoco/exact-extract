import ExactExtractCore
import ExactExtractTransport
import SwiftUI

/// One machine setting as a stepper, in the unit a person reads, over the
/// gate's own range (`SafetyPolicy.mainBlockSettingRanges`).
///
/// Shows what the machine holds until it is changed, and a change in the
/// accent colour until it is saved.
struct SettingStepper: View {
    let title: String
    let register: UInt16
    let held: UInt16
    @Binding var draft: [UInt16: UInt16]
    /// Register units per unit shown: 10 for a time stored in 0.1 s.
    var scale: UInt16 = 1
    var unit: String = ""

    private var range: ClosedRange<Int> {
        let raw = SafetyPolicy.mainBlockSettingRanges[register] ?? held...held
        return Int(raw.lowerBound / scale)...Int(raw.upperBound / scale)
    }

    var body: some View {
        let shown = Int((draft[register] ?? held) / scale)
        Stepper(
            value: Binding(
                get: { shown },
                set: { new in
                    let raw = UInt16(new) * scale
                    draft[register] = raw == held ? nil : raw
                }),
            in: range
        ) {
            HStack {
                Text(title)
                Spacer()
                Text("\(shown)\(unit)")
                    .monospacedDigit()
                    .foregroundStyle(draft[register] == nil ? Color.primary : Color.orange)
            }
        }
    }
}

/// The clean cycle: its settings as the machine holds them, and the clean
/// itself, held to start and tapped to stop. It replaces Backflush:
/// one Clean (owner).
struct CleanControls: View {
    @Bindable var model: DashboardModel
    @State private var draft: [UInt16: UInt16] = [:]

    private var editor: MachineSettingsEditor { model.machineSettings }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            if model.isCleanRunning {
                Button {
                    Task { await model.stopClean() }
                } label: {
                    Label("Stop clean", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            } else if let settings = model.state.settings {
                settingsRows(settings)
                if !draft.isEmpty {
                    Button("Save") {
                        Task {
                            await editor.save(draft)
                            draft = [:]
                        }
                    }
                    .disabled(editor.isSaving)
                }
                HoldToConfirmButton(
                    title: "Clean",
                    systemImage: "sparkles",
                    tint: .orange,
                    confirm: { await model.confirmAction(address: LitaCoil.cleanB) },
                    // A press pair: the one shape seen both to start a clean and
                    // to stop one, and the only one the gate lets out.
                    send: { await model.startClean() })
                    // Unsaved changes would not be the clean that runs.
                    .disabled(model.state.shot.isRunning || !draft.isEmpty)
            } else {
                Label("Reading the machine's clean settings…", systemImage: "hourglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let problem = editor.problem {
                Text(problem).font(.caption).foregroundStyle(Color.orange)
            }
        }
        .task(id: model.state.isConnected) {
            if model.state.isConnected, model.state.settings == nil { await editor.refresh() }
        }
    }

    @ViewBuilder
    private func settingsRows(_ settings: MachineSettings) -> some View {
        SettingStepper(
            title: "Cleaning time", register: LitaRegister.cleanTime,
            held: settings.registers[Int(LitaRegister.cleanTime)], draft: $draft,
            scale: 10, unit: " s")
        SettingStepper(
            title: "Standing time", register: LitaRegister.cleanStandingTime,
            held: settings.registers[Int(LitaRegister.cleanStandingTime)], draft: $draft,
            scale: 10, unit: " s")
        SettingStepper(
            title: "Cycles", register: LitaRegister.cleanCount,
            held: settings.registers[Int(LitaRegister.cleanCount)], draft: $draft)
    }
}

/// Brew and steam setpoints. Changing one heats or cools a boiler,
/// so a save is held, like every other action that drives a heater.
struct TemperatureSettings: View {
    @Bindable var model: DashboardModel
    @State private var draft: [UInt16: UInt16] = [:]

    private var editor: MachineSettingsEditor { model.machineSettings }

    var body: some View {
        Group {
            if let settings = model.state.settings {
                SettingStepper(
                    title: "Brew", register: LitaRegister.brewSetpoint,
                    held: settings.registers[Int(LitaRegister.brewSetpoint)], draft: $draft,
                    unit: " °C")
                SettingStepper(
                    title: "Steam", register: LitaRegister.steamSetpoint,
                    held: settings.registers[Int(LitaRegister.steamSetpoint)], draft: $draft,
                    unit: " °C")
                if !draft.isEmpty {
                    HoldToConfirmButton(
                        title: "Set temperatures",
                        systemImage: "thermometer.medium",
                        tint: .orange,
                        confirm: { await editor.confirm(draft.keys) },
                        send: {
                            await editor.save(draft)
                            draft = [:]
                        })
                }
            } else {
                Label(
                    model.state.isConnected
                        ? "Reading the machine's temperatures…" : "Connect to the machine to change these",
                    systemImage: "thermometer.medium"
                )
                .foregroundStyle(.secondary)
            }
            if let problem = editor.problem {
                Text(problem).font(.caption).foregroundStyle(Color.orange)
            }
        }
        .task(id: model.state.isConnected) {
            if model.state.isConnected, model.state.settings == nil { await editor.refresh() }
        }
    }
}
