import Foundation
import NetFS

/// Connect to Server: a server's address mounted through NetFS, the framework Finder's own Connect to
/// Server goes through, with macOS's own sign-in window (name, password, keychain) when the server asks
/// for one. Explorer never sees or keeps a password.
///
/// NetFS answers on a queue of its own: the result is handed back as an `async` value, so nothing above this
/// layer passes a closure to it.
public enum ServerAddress {
    /// The kinds of address Connect to Server takes on every macOS. An AFP address is taken as well: it is
    /// connected to where the system still can (`systemConnectsToAFP`), and refused with a reason elsewhere.
    public static let schemes: Set<String> = ["smb", "cifs", "nfs", "webdav", "http", "https", "ftp"]

    /// Whether this macOS can connect to an AFP server. macOS 26 still has its AFP client, and Finder's
    /// Connect to Server takes "afp://" there; macOS 27 has none.
    public static var systemConnectsToAFP: Bool {
        if #available(macOS 27.0, *) { return false }
        return true
    }

    /// The address typed, as a URL: "smb://server/share", "server.local" (taken as SMB, as Finder takes an
    /// address without a kind), "afp://…" (recognised everywhere, so that where the system cannot connect to
    /// it the user is told so). Nil for anything that is not an address.
    public static func url(_ typed: String) -> URL? {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" ") || text.contains("://") else { return nil }
        if let range = text.range(of: "://") {
            let scheme = text[..<range.lowerBound].lowercased()
            guard schemes.contains(scheme) || scheme == "afp", text.count > range.upperBound.utf16Offset(in: text),
                  let url = URL(string: text), url.host() != nil else { return nil }
            return url
        }
        // A bare host name or address: "nas.local", "192.168.1.20", "nas.local/Share".
        guard !text.hasPrefix("/"), !text.hasPrefix("~"), !text.hasPrefix("."), text.first?.isLetter == true || text.first?.isNumber == true,
              let url = URL(string: "smb://" + text), url.host() != nil else { return nil }
        return url
    }

    /// True for an address typed in the address bar that is meant as a server, not a path: one with a
    /// server's kind written out ("smb://nas.local").
    public static func isServerAddress(_ typed: String) -> Bool {
        guard let range = typed.range(of: "://") else { return false }
        let scheme = typed[..<range.lowerBound].lowercased()
        return schemes.contains(scheme) || scheme == "afp"
    }
}

/// Why a server could not be mounted.
public enum ServerMountError: Error, Equatable, Sendable {
    /// The user cancelled the sign-in.
    case cancelled
    /// An AFP address on a macOS that has no AFP client (macOS 27 and later).
    case notSupported
    /// The server could not be reached, or refused; with the system's description.
    case failed(String)
}

public protocol ServerMounting: Sendable {
    /// Mounts the server, asking for a name and password in macOS's own window when it needs them.
    /// Returns where its shares are now (folders under /Volumes).
    func mount(_ url: URL) async -> Result<[URL], ServerMountError>
}

public struct NetFSServerMounter: ServerMounting {
    /// Whether an AFP address is handed to the system like any other, or refused without reaching anything.
    let connectsToAFP: Bool

    /// `connectsToAFP` is what this macOS can do unless said otherwise.
    public init(connectsToAFP: Bool = ServerAddress.systemConnectsToAFP) {
        self.connectsToAFP = connectsToAFP
    }

    public func mount(_ url: URL) async -> Result<[URL], ServerMountError> {
        if url.scheme?.lowercased() == "afp", !connectsToAFP { return .failure(.notSupported) }
        let queue = DispatchQueue(label: "com.ferree.explorer.netfs")
        return await withCheckedContinuation { continuation in
            // macOS's own sign-in window may be shown; the share is mounted under /Volumes as Finder mounts it.
            // (kNAUIOptionKey and kNAUIOptionAllowUI are CFSTR macros in NetFS.h, which Swift does not import.)
            let openOptions = NSMutableDictionary()
            openOptions["UIOption"] = "AllowUI"
            let mountOptions = NSMutableDictionary()
            var request: AsyncRequestID?
            let started = NetFSMountURLAsync(url as CFURL, nil, nil, nil, openOptions, mountOptions, &request, queue) { status, _, mountpoints in
                if status == 0 {
                    let points = (mountpoints as? [String] ?? []).map { URL(fileURLWithPath: $0, isDirectory: true) }
                    continuation.resume(returning: .success(points))
                } else if status == ECANCELED || status == -128 {
                    // (-128 is userCanceledErr: the sign-in window was cancelled, NetFS.h says.)
                    continuation.resume(returning: .failure(.cancelled))
                } else {
                    continuation.resume(returning: .failure(.failed(Self.describe(status))))
                }
            }
            if started != 0 {
                continuation.resume(returning: .failure(.failed(Self.describe(started))))
            }
        }
    }

    static func describe(_ status: Int32) -> String {
        switch status {
        case -5045: return "The password needs to be changed."
        case -5999: return "The account is restricted."
        case -5998: return "There are no shares you can use on this server."
        case -5997, -5996: return "The server does not support a way to sign in that this Mac knows."
        default:
            if status > 0 { return String(cString: strerror(status)) }
            return "The server could not be reached (error \(status))."
        }
    }
}
