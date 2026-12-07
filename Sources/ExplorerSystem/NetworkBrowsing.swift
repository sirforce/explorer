import Foundation
import Network
import SystemConfiguration

/// A computer on the local network that shares files, as it announces itself (Bonjour).
public struct NetworkComputer: Sendable, Hashable, Identifiable {
    /// The name it announces: "Office iMac".
    public var name: String
    /// The Bonjour domain it was found in ("local.").
    public var domain: String
    /// Its model as it announces it ("iMac21,1", "MacBookPro18,3"), when it does: what its picture is
    /// chosen by.
    public var model: String?
    /// Whether it also announces screen sharing ("_rfb._tcp"): Finder then offers "Share Screen…".
    public var sharesScreen: Bool

    public var id: String { name + "|" + domain }

    public init(name: String, domain: String = "local.", model: String? = nil, sharesScreen: Bool = false) {
        self.name = name
        self.domain = domain
        self.model = model
        self.sharesScreen = sharesScreen
    }

    /// The address Screen Sharing takes for it: "vnc://Name._rfb._tcp.local", written like `address`.
    public var screenAddress: URL? {
        var zone = domain
        while zone.hasSuffix(".") { zone.removeLast() }
        let host = name + "._rfb._tcp." + (zone.isEmpty ? "local" : zone)
        guard let written = host.addingPercentEncoding(withAllowedCharacters: Self.plainInAHost) else { return nil }
        return URL(string: "vnc://" + written)
    }

    /// The address Connect to Server takes for it, as Finder writes it: "smb://Name._smb._tcp.local". A name
    /// may hold spaces and letters an address may not: those are written as percent escapes, which the system
    /// reads back into the name it then looks up.
    public var address: URL? {
        var zone = domain
        while zone.hasSuffix(".") { zone.removeLast() }
        let host = name + "._smb._tcp." + (zone.isEmpty ? "local" : zone)
        guard let written = host.addingPercentEncoding(withAllowedCharacters: Self.plainInAHost) else { return nil }
        return URL(string: "smb://" + written)
    }

    /// The characters a host name is written with as they are: letters, digits and the marks that mean
    /// nothing else in an address. (Not ":", "[", "]", "@", "/", "?", "#" or "%", which do.)
    private static let plainInAHost = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~!$&'()*+,;=")
}

/// What looking at the network gave.
public enum NetworkUpdate: Sendable, Equatable {
    /// The computers sharing files now, by name.
    case computers([NetworkComputer])
    /// The network cannot be looked at: macOS has not let Explorer (System Settings > Privacy & Security >
    /// Local Network).
    case notAllowed
    /// It cannot be looked at for another reason, with the system's words for it.
    case failed(String)
}

public protocol NetworkBrowsing: Sendable {
    /// The computers sharing files on the local network: what is there now, and again whenever that
    /// changes, until whoever reads the stream stops.
    func updates() -> AsyncStream<NetworkUpdate>
}

/// Finds nothing: what tests and previews use, so that nothing they do looks at a network.
public struct NoNetwork: NetworkBrowsing {
    public init() {}

    public func updates() -> AsyncStream<NetworkUpdate> {
        AsyncStream { continuation in
            continuation.yield(.computers([]))
            continuation.finish()
        }
    }
}

/// The local network as Bonjour shows it: the computers announcing file sharing over SMB ("_smb._tcp", the
/// one kind of server macOS 27 can still connect to), each with the model it announces ("_device-info._tcp"),
/// as Finder's Network window lists them. The first use makes macOS ask whether Explorer may find devices on
/// the local network; the kinds looked for are named in the app's Info.plist (`NSBonjourServices`).
///
/// The browsers answer on a queue of their own; what they find is handed on as a stream.
public struct BonjourNetworkBrowser: NetworkBrowsing {
    public init() {}

    /// What Bonjour says when macOS has not allowed looking at the local network (`kDNSServiceErr_PolicyDenied`).
    static let policyDenied: Int32 = -65570

    /// The name this Mac announces itself by (its Computer Name in System Settings > General > Sharing): it
    /// is not listed among the computers on the network, as Finder leaves out the Mac it runs on.
    static func ownName() -> String? {
        SCDynamicStoreCopyComputerName(nil, nil) as String?
    }

    public func updates() -> AsyncStream<NetworkUpdate> {
        AsyncStream { continuation in
            let queue = DispatchQueue(label: "com.ferree.explorer.network")
            let found = Found()
            let own = Self.ownName()
            let servers = NWBrowser(for: .bonjour(type: "_smb._tcp", domain: nil), using: NWParameters())
            let models = NWBrowser(for: .bonjourWithTXTRecord(type: "_device-info._tcp", domain: nil), using: NWParameters())
            // Who shares a screen as well ("_rfb._tcp"): those get Finder's "Share Screen…".
            let screens = NWBrowser(for: .bonjour(type: "_rfb._tcp", domain: nil), using: NWParameters())
            screens.browseResultsChangedHandler = { results, _ in
                var names: Set<String> = []
                for result in results {
                    if case .service(let name, _, _, _) = result.endpoint { names.insert(name) }
                }
                found.screens = names
                continuation.yield(.computers(found.list()))
            }

            servers.browseResultsChangedHandler = { results, _ in
                var computers: [String: NetworkComputer] = [:]
                for result in results {
                    guard case .service(let name, _, let domain, _) = result.endpoint, name != own else { continue }
                    let computer = NetworkComputer(name: name, domain: domain)
                    computers[computer.id] = computer
                }
                found.computers = computers
                continuation.yield(.computers(found.list()))
            }
            models.browseResultsChangedHandler = { results, _ in
                var known: [String: String] = [:]
                for result in results {
                    guard case .service(let name, _, _, _) = result.endpoint,
                          case .bonjour(let record) = result.metadata, let model = record["model"], !model.isEmpty else { continue }
                    known[name] = model
                }
                found.models = known
                continuation.yield(.computers(found.list()))
            }
            servers.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    // Looking has begun: what is known so far is said, so that a network with nobody on it
                    // reads "none found" rather than nothing (results are only reported when they change).
                    continuation.yield(.computers(found.list()))
                case .failed(let error), .waiting(let error):
                    if case .dns(let code) = error, code == Self.policyDenied {
                        continuation.yield(.notAllowed)
                    } else {
                        continuation.yield(.failed(error.localizedDescription))
                    }
                default:
                    break
                }
            }
            continuation.onTermination = { _ in
                servers.cancel()
                models.cancel()
                screens.cancel()
            }
            servers.start(queue: queue)
            models.start(queue: queue)
            screens.start(queue: queue)
        }
    }

    /// What the two browsers have found so far. Both answer on the one queue, so nothing here is touched
    /// from two threads at once.
    private final class Found: @unchecked Sendable {
        var computers: [String: NetworkComputer] = [:]
        var models: [String: String] = [:]
        var screens: Set<String> = []

        /// The computers by name, as Finder orders names, each with its model when it is known.
        func list() -> [NetworkComputer] {
            computers.values
                .map { computer in
                    var computer = computer
                    computer.model = models[computer.name]
                    computer.sharesScreen = screens.contains(computer.name)
                    return computer
                }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }
}
