import SwiftUI
import AppKit

enum Brand {
    /// Resolve this bundle's compiled icon. Launch Services can return the icon
    /// of an older installation with the same bundle ID during development.
    static let bundledIcon: NSImage? = {
        Bundle.main.url(forResource: "Talos", withExtension: "icns")
            .flatMap { NSImage(contentsOf: $0) }
    }()

    static var icon: NSImage? { bundledIcon ?? NSApp.applicationIconImage }
}
