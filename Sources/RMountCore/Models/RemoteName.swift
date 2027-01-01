import Foundation

/// Why a remote name was refused.
public enum RemoteNameError: Error, Equatable, LocalizedError {
    case empty
    case reserved
    case invalidCharacter
    /// Another remote already has this name (compared without case or surrounding spaces).
    case duplicate(existing: String)
    /// Another remote is the same connection (backend, host, port, user and path).
    case duplicateConfiguration(existing: String)
    /// Another remote would mount at the same folder.
    case duplicateMountpoint(existing: String)

    public var errorDescription: String? {
        switch self {
        case .empty: return "The name cannot be empty."
        case .reserved: return "\".\" and \"..\" cannot be used as a name."
        case .invalidCharacter: return "The name cannot contain \"/\" or control characters."
        case .duplicate(let e): return "A remote named \"\(e)\" already exists. Choose a different name."
        case .duplicateConfiguration(let e): return "\"\(e)\" already connects to the same server, user and path. Edit that remote instead of adding another."
        case .duplicateMountpoint(let e): return "This name would mount in the same folder as \"\(e)\". Choose a different name."
        }
    }
}

/// Remote names end up in a mountpoint path (`~/rmount/<name>`) and a volume name, so they are
/// checked on add, edit and import, and sanitized again where the path is built.
public enum RemoteName {
    /// Throws when `name` could not be used safely as a folder name. Existing remotes that were
    /// saved with a "/" keep working: the mountpoint code sanitizes instead of failing.
    public static func validate(_ name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { throw RemoteNameError.empty }
        if trimmed == "." || trimmed == ".." { throw RemoteNameError.reserved }
        if trimmed.contains("/") || trimmed.unicodeScalars.contains(where: { isControl($0) }) {
            throw RemoteNameError.invalidCharacter
        }
    }

    /// Trimmed and case-folded: how names are compared (macOS volumes are case-insensitive).
    static func comparisonKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// `/SHARE`, `SHARE`, `SHARE/` and `//SHARE//` are the same path.
    static func normalizedPath(_ path: String) -> String {
        path.split(separator: "/", omittingEmptySubsequences: true).joined(separator: "/")
    }

    /// What a remote connects to, ignoring its name and mount settings. Two remotes with the same
    /// key would serve the same data through different caches and processes.
    static func configurationKey(_ remote: Remote) -> String {
        switch remote.backend {
        case .sftp(let c):
            return "sftp|\(c.host.lowercased())|\(c.port)|\(c.user)|\(normalizedPath(c.remotePath))"
        case .ftp(let c):
            return "ftp|\(c.host.lowercased())|\(c.port)|\(c.user)|\(normalizedPath(c.remotePath))"
        case .s3(let c):
            return "s3|\((c.endpoint ?? "").lowercased())|\(c.provider.rawValue)|\(c.region)|\(c.bucket)|\(normalizedPath(c.prefix))"
        case .rclone(let c):
            let opts = c.options.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
            return "rclone|\(c.type)|\(opts)|\(normalizedPath(c.remotePath))"
        }
    }

    /// Throws when `remote` duplicates another in `existing`: the same name, the same connection, or
    /// the same mount folder. `previous` is the saved version when editing; a check is skipped when
    /// that part did not change, so a saved file that already holds duplicates keeps loading and each
    /// of its remotes stays editable (the mount code gives them distinct folders).
    public static func validateUnique(_ remote: Remote, among existing: [Remote], previous: Remote? = nil) throws {
        let others = existing.filter { $0.id != remote.id }
        let nameChanged = previous.map { comparisonKey($0.name) != comparisonKey(remote.name) } ?? true
        if nameChanged {
            let key = comparisonKey(remote.name)
            if let o = others.first(where: { comparisonKey($0.name) == key }) {
                throw RemoteNameError.duplicate(existing: o.name)
            }
            let folder = pathComponent(from: remote.name).lowercased()
            if let o = others.first(where: { pathComponent(from: $0.name).lowercased() == folder }) {
                throw RemoteNameError.duplicateMountpoint(existing: o.name)
            }
        }
        let configChanged = previous.map { configurationKey($0) != configurationKey(remote) } ?? true
        if configChanged {
            let key = configurationKey(remote)
            if let o = others.first(where: { configurationKey($0) == key }) {
                throw RemoteNameError.duplicateConfiguration(existing: o.name)
            }
        }
    }

    /// Menu title of a remote: its name, plus where it points when another remote has the same
    /// name (old files can hold such duplicates) so the rows can be told apart.
    public static func menuTitle(_ remote: Remote, among all: [Remote]) -> String {
        let key = comparisonKey(remote.name)
        guard all.contains(where: { $0.id != remote.id && comparisonKey($0.name) == key }) else { return remote.name }
        let place: String
        switch remote.backend {
        case .sftp(let c): place = c.remotePath
        case .ftp(let c): place = c.remotePath
        case .s3(let c): place = c.prefix.isEmpty ? c.bucket : c.bucket + "/" + c.prefix
        case .rclone(let c): place = c.remotePath
        }
        let shown = place.isEmpty ? String(remote.id.uuidString.prefix(4)) : place
        return "\(remote.name) (\(shown))"
    }

    /// A single safe path component for `name`: no separators or control characters, and no
    /// leading dots or dashes (so it can be neither `.`/`..`, hidden, nor read as an option).
    public static func pathComponent(from name: String) -> String {
        var s = String(String.UnicodeScalarView(name.unicodeScalars.filter { !isControl($0) }))
        s = s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        s = s.trimmingCharacters(in: .whitespaces)
        while let first = s.first, first == "." || first == "-" { s.removeFirst() }
        return s.isEmpty ? "rmount-mount" : s
    }

    static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < 0x20 || scalar.value == 0x7F
    }
}
