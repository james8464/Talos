@testable import Talos
import SwiftUI

extension WindowProbe {
    func searchSettings() async throws {
        let field = try await expect("Search Settings", role: "AXTextField")
        _ = AXUIElementSetAttributeValue(field.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        for (term, expected) in [(" kEyChAiN ", SettingsSection.providers), ("trackpad", .appearance),
                                 ("marketplace", .plugins), ("MDM", .policy), ("missing-section", .policy),
                                 ("", .policy)] {
            guard AXUIElementSetAttributeValue(field.element, kAXValueAttribute as CFString, term as CFString) == .success
            else { throw Failure("Settings search is not editable") }
            try await settle()
            try await wait("settings search for \(term)") { model.settingsSection == expected }
        }
        _ = try await expect("Search paths", role: "AXHeading")
        print("PASS Settings search by keyword, case, whitespace and empty results")
    }

    func phoneControl() async throws {
        let remote = model.remote
        defer { remote.setEnabled(false) }
        try await press("Enable phone control", role: "AXCheckBox")
        try await wait("loopback control page") { remote.running && remote.url != nil }
        let token = remote.token
        let field = try await expect("Phone control port", role: "AXTextField")
        guard !field.enabled, remote.url?.hasPrefix("http://127.0.0.1:") == true else {
            throw Failure("Unexpected phone control binding or port state")
        }
        try await press("New Token")
        try await wait("new control token") {
            remote.running && remote.token != token && remote.url?.hasSuffix("#token=" + remote.token) == true
        }
        try await press("Enable phone control", role: "AXCheckBox")
        _ = try await expect("Phone control port", role: "AXTextField", enabled: true)
        guard !remote.enabled, !remote.running, remote.url == nil else { throw Failure("Phone control remained enabled") }
        print("PASS loopback phone control, token replacement and shutdown")
    }

    func marketplace() async throws {
        let store = model.plugins
        let source = model.projectURL.deletingLastPathComponent().appendingPathComponent("local-plugin")
        let file = store.catalogDirectory.appendingPathComponent("fixture.json")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let manifest = source.appendingPathComponent("plugin.json")
        let valid = #"{"name":"Local fixture","skills":[]}"#
        try valid.write(to: manifest, atomically: true, encoding: .utf8)
        func load(_ version: String) async throws {
            let plugin = CatalogPlugin(id: "local-item", name: "Local fixture", version: version,
                                       description: "Installed from a disposable folder", author: "Test author", source: source.path)
            let catalog = PluginCatalog(id: "offline", name: "Offline catalog", plugins: [plugin])
            try JSONEncoder().encode(catalog).write(to: file, options: .atomic)
            try await press("Reload Catalogs")
            try await wait("local catalog") { store.catalogPlugin(id: plugin.id)?.version == version }
        }
        try await load("1.0")
        guard let catalog = controls().first(where: {
            $0.role == "AXDisclosureTriangle" && $0.text.contains(where: { $0.hasPrefix("Offline catalog") })
        }) else { throw Failure("Missing local catalog") }
        _ = AXUIElementSetAttributeValue(catalog.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard AXUIElementPerformAction(catalog.element, "AXPress" as CFString) == .success else {
            throw Failure("Local plugin catalog is inaccessible")
        }
        _ = try await expect("Test author")
        try await press("Install")
        _ = try await expect("Installed Local fixture 1.0.")
        _ = try await expect("Up to date")
        try await load("2.0")
        try "{".write(to: manifest, atomically: true, encoding: .utf8)
        try await press("Update to 2.0")
        _ = try await expect("The plugin must have a valid plugin.json file.")
        guard store.installedPlugin(id: "local-item")?.version == "1.0" else {
            throw Failure("Invalid update replaced the installed plugin")
        }
        try valid.write(to: manifest, atomically: true, encoding: .utf8)
        try await press("Update to 2.0")
        _ = try await expect("Updated Local fixture to 2.0.")
        _ = try await expect("Installed 2.0")
        try await press("Remove")
        _ = try await expect("Removed Local fixture.")
        guard store.installedPlugin(id: "local-item") == nil else { throw Failure("Stale installation after removal") }
        print("PASS offline plugin install, failed update, retry and removal")
    }
}
