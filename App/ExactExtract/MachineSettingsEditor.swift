import ExactExtractCore
import ExactExtractTransport
import Observation

/// Changes to the machine's own settings: the clean cycle and the boiler
/// setpoints.
///
/// It holds no copy of them. What the machine holds is `MachineState.settings`,
/// read from it and read again after every write, so a change that did not
/// take shows as not having taken.
@MainActor
@Observable
final class MachineSettingsEditor {
    private let session: LitaSession

    /// Why the last save did not fully land, in plain words; `nil` when it did.
    private(set) var problem: String?
    private(set) var isSaving = false

    init(session: LitaSession) {
        self.session = session
    }

    func refresh() async {
        await session.requestMachineSettings()
    }

    /// Give each setpoint in `registers` its per-action confirmation. Called
    /// from a hold, like every other confirmation.
    func confirm(_ registers: some Sequence<UInt16>) async {
        for register in registers { await session.confirmAction(address: register) }
    }

    /// Write each changed register in address order. Each is attempted on its
    /// own, so one refusal does not hold back the rest, and each refusal is
    /// named.
    func save(_ changes: [UInt16: UInt16]) async {
        guard !changes.isEmpty else { return }
        isSaving = true
        defer { isSaving = false }
        var failures: [String] = []
        for register in changes.keys.sorted() {
            guard let value = changes[register] else { continue }
            do {
                try await session.writeSetting(register, to: value)
            } catch let denial as SafetyDenial {
                failures.append("\(Self.name(register)): \(denial.operatorMessage)")
            } catch LitaSession.SettingWriteError.notRead {
                failures.append("\(Self.name(register)): the machine's settings are not read yet")
            } catch {
                failures.append("\(Self.name(register)): the machine did not confirm it")
            }
        }
        problem = failures.isEmpty ? nil : "Not saved. " + failures.joined(separator: "; ")
    }

    static func name(_ register: UInt16) -> String {
        switch register {
        case LitaRegister.cleanTime: "Cleaning time"
        case LitaRegister.cleanStandingTime: "Standing time"
        case LitaRegister.cleanCount: "Cycles"
        case LitaRegister.steamSetpoint: "Steam temperature"
        case LitaRegister.brewSetpoint: "Brew temperature"
        default: "Setting"
        }
    }
}
