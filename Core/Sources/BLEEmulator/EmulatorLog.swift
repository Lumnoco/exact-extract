import Foundation

/// Writes to a file and to stdout.
///
/// The file is the important half: `tools/ble-emulator.sh` launches this through
/// LaunchServices (`open`), which gives the process no usable stdout, so the
/// wrapper reads the log back instead. Same arrangement as `ble-probe`.
public final class EmulatorLog: @unchecked Sendable {
    private let handle: FileHandle?
    private let lock = NSLock()

    public init(path: String?) {
        guard let path else {
            handle = nil
            return
        }
        FileManager.default.createFile(atPath: path, contents: nil)
        handle = FileHandle(forWritingAtPath: path)
    }

    public func write(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        print(line)
        guard let handle, let data = (line + "\n").data(using: .utf8) else { return }
        try? handle.write(contentsOf: data)
    }
}
