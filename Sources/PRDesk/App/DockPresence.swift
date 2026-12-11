import AppKit
import Observation

/// Shows PRDesk in the Dock and Cmd-Tab, with its main menu, while any of its windows is open.
@MainActor
@Observable
final class DockPresence {
    typealias PolicySetter = @MainActor (NSApplication.ActivationPolicy) -> Void

    @ObservationIgnored private var openWindows: Set<String> = []
    @ObservationIgnored private let setPolicy: PolicySetter

    init(setPolicy: @escaping PolicySetter = DockPresence.applyToApp) {
        self.setPolicy = setPolicy
    }

    var isRegular: Bool { !openWindows.isEmpty }

    func windowOpened(_ id: String) {
        guard openWindows.insert(id).inserted, openWindows.count == 1 else { return }
        setPolicy(.regular)
    }

    func windowClosed(_ id: String) {
        guard openWindows.remove(id) != nil, openWindows.isEmpty else { return }
        setPolicy(.accessory)
    }

    static func applyToApp(_ policy: NSApplication.ActivationPolicy) {
        guard NSApp.activationPolicy() != policy else { return }
        NSApp.setActivationPolicy(policy)
        // An accessory app that turns regular only shows its menu bar once activated again.
        if policy == .regular { DispatchQueue.main.async { NSApp.activate() } }
    }
}
