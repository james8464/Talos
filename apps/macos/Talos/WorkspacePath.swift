import Foundation
import Darwin

enum WorkspacePath {
    // Foundation shortens /private/var to /var. Use the physical path
    // so O_NOFOLLOW_ANY also works under macOS temporary directories.
    static func physicalPath(_ url: URL) -> String? {
        guard let path = realpath(url.path, nil) else { return nil }
        defer { free(path) }
        return String(cString: path)
    }

    static func isAvailable(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory)
            && directory.boolValue && FileManager.default.isReadableFile(atPath: url.path)
    }

    // Foundation does not consistently resolve symlinks when the final file
    // does not exist yet. Resolve the existing ancestor before restoring it.
    static func canonical(_ url: URL) -> URL {
        var ancestor = url.standardizedFileURL
        var missing: [String] = []
        while !FileManager.default.fileExists(atPath: ancestor.path), ancestor.path != "/" {
            missing.append(ancestor.lastPathComponent)
            ancestor.deleteLastPathComponent()
        }
        var resolved = ancestor.resolvingSymlinksInPath().standardizedFileURL
        for component in missing.reversed() { resolved.appendPathComponent(component) }
        return resolved.standardizedFileURL
    }

    static func contains(_ url: URL, in root: URL) -> Bool {
        let path = canonical(url).path
        let base = canonical(root).path
        // A filename may start with a combining mark. The preceding slash
        // still separates paths even if Swift groups them into one Character.
        let prefix = base.hasSuffix("/") ? base : base + "/"
        return path == base || path.utf8.starts(with: prefix.utf8)
    }
}
