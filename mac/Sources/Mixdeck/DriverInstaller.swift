import AppKit
import Foundation

/// Installs the virtual audio driver that ships inside Mixdeck.app (Contents/PlugIns) into
/// /Library/Audio/Plug-Ins/HAL, so a downloaded copy needs no Terminal steps. Copying there
/// needs an administrator, so macOS shows its usual password prompt.
enum DriverInstaller {
    static let installedURL = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL/MixdeckDriver.driver")
    static var bundledURL: URL? {
        guard let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent("MixdeckDriver.driver"),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    enum State: Equatable {
        case current
        case missing
        case outdated
        case notBundled   // a build without the driver inside (e.g. an install.sh build)
    }

    static func state() -> State {
        guard let bundled = bundledURL else { return .notBundled }
        guard FileManager.default.fileExists(atPath: installedURL.path) else { return .missing }
        return version(bundled) == version(installedURL) ? .current : .outdated
    }

    /// Reads Info.plist directly. Not `Bundle(url:)`: both copies share a bundle identifier, and
    /// Foundation returns a nil infoDictionary for the second one opened in a process, so the
    /// versions never matched and every launch offered the install again.
    private static func version(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return plist["CFBundleVersion"] as? String
    }

    enum Outcome { case installed, cancelled, failed(String) }

    /// Copies the bundled driver into place as root and restarts Core Audio. Calls back on the main queue.
    static func install(completion: @escaping (Outcome) -> Void) {
        guard let src = bundledURL else { completion(.failed("This copy of Mixdeck does not contain the driver.")); return }
        // Paths go in as arguments and through `quoted form of`, never spliced into the script text.
        let script = """
        on run argv
            set src to quoted form of item 1 of argv
            set dst to quoted form of item 2 of argv
            do shell script "rm -rf /Library/Audio/Plug-Ins/HAL/VirtualMixerTest.driver " & dst & " && /usr/bin/ditto " & src & " " & dst & " && /usr/sbin/chown -R root:wheel " & dst & " && (/usr/bin/killall coreaudiod || true)" with prompt "Mixdeck wants to install its audio driver, which adds the Mixdeck Mic 1–3 microphones." with administrator privileges
        end run
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script, src.path, installedURL.path]
        let errPipe = Pipe()
        p.standardError = errPipe
        p.standardOutput = FileHandle.nullDevice
        p.terminationHandler = { proc in
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let outcome: Outcome
            if proc.terminationStatus == 0 { outcome = .installed }
            else if err.contains("-128") { outcome = .cancelled }   // the user pressed Cancel
            else { outcome = .failed(err.isEmpty ? "osascript exited with \(proc.terminationStatus)" : err) }
            DispatchQueue.main.async { completion(outcome) }
        }
        do { try p.run() } catch { completion(.failed(error.localizedDescription)) }
    }

    /// Explains what is about to happen before macOS asks for a password. Returns true to go ahead.
    @MainActor static func confirm(_ state: State) -> Bool {
        let alert = NSAlert()
        alert.messageText = state == .outdated ? "Update the Mixdeck audio driver?" : "Install the Mixdeck audio driver?"
        alert.informativeText = """
        Mixdeck uses a small audio driver to create the Mixdeck Mic 1, 2 and 3 microphones that other apps can use.

        macOS will ask for an administrator password. Audio stops for a moment while macOS restarts its sound system.
        """
        alert.addButton(withTitle: state == .outdated ? "Update" : "Install")
        alert.addButton(withTitle: "Not Now")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }
}
