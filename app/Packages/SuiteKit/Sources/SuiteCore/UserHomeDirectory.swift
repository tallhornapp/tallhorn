import Darwin

/// The user's real home folder, from the password database.
///
/// Inside the App Sandbox, `NSHomeDirectory()` and `FileManager.homeDirectoryForCurrentUser` name the app's container
/// instead, so anything the user keeps in their own home (say, `~/.ssh`) is found through this. Looked up once, with
/// the thread-safe `getpwuid_r`.
public enum UserHomeDirectory {
    /// The current user's home folder, or nil if the password database has no entry for them.
    public static let path: String? = lookUp(uid: getuid())

    /// The home folder of the user `uid`, or nil without an entry (or with an empty one).
    public static func lookUp(uid: uid_t) -> String? {
        lookUp(uid: uid, bufferSize: max(sysconf(_SC_GETPW_R_SIZE_MAX), 1_024))
    }

    /// `lookUp(uid:)` with a buffer of `bufferSize` bytes for the entry's strings, doubled (up to a megabyte) while an
    /// entry with long fields doesn't fit.
    static func lookUp(uid: uid_t, bufferSize: Int) -> String? {
        var buffer = [CChar](repeating: 0, count: bufferSize)
        // The entry's strings point into the buffer: they're read while it's still there.
        let (status, path) = buffer.withUnsafeMutableBufferPointer { storage -> (Int32, String?) in
            var entry = passwd()
            var result: UnsafeMutablePointer<passwd>?
            let status = getpwuid_r(uid, &entry, storage.baseAddress, storage.count, &result)
            guard status == 0, result != nil, let directory = entry.pw_dir else { return (status, nil) }
            return (status, String(cString: directory))
        }
        if status == ERANGE, bufferSize < 1 << 20 { return lookUp(uid: uid, bufferSize: bufferSize * 2) }
        return path.flatMap { $0.isEmpty ? nil : $0 }
    }
}
