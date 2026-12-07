import DiskArbitration
import Foundation
import IOKit
import IOKit.storage

/// Tells which mounted volumes sit on the same physical disk.
///
/// Eject needs it to do what Finder does: when a volume is alone on its disk the whole disk is ejected,
/// when the disk holds several mounted volumes Finder asks whether to eject this one or all of them.
/// `DiskGrouping` is the real one; tests of the eject rules pass a stand-in.
public protocol DiskGroupProviding: Sendable {
    /// Of `candidates` (mount points), those on the same physical disk as the volume mounted at `volume`,
    /// in the order given. The volume itself always comes back, also when its disk cannot be told (a
    /// server's volume has none): it is then alone.
    func volumesSharingDisk(with volume: URL, among candidates: [URL]) async -> [URL]
}

/// Groups volumes by physical disk with DiskArbitration and the I/O Registry.
///
/// A volume's own disk object is not enough: `DADiskCopyWholeDisk` gives, for an APFS volume, the
/// container's synthesized disk (seen on macOS 27.0: the startup volume's whole disk is `disk3`, while the
/// drive it is stored on is `disk0`). Two volumes of one drive that live in different containers, or one in
/// a container and one on a plain partition, would then look like volumes of different disks. So the
/// volume's media object is followed up the I/O Registry (volume, container, synthesized disk, the
/// partition that stores the container, the partition map, the drive), and the last whole-disk media object
/// on that way is the physical disk.
public struct DiskGrouping: DiskGroupProviding {
    /// DiskArbitration and the I/O Registry are asked here. Concurrent, so a volume that does not answer
    /// holds up only the question about itself.
    private static let queue = DispatchQueue(label: "com.ferree.explorer.disk-grouping", qos: .userInitiated,
                                             attributes: .concurrent)

    /// A grouping that asks the system.
    public init() {}

    /// Of `candidates`, the volumes on the same physical disk as `volume`, asked from the system off the
    /// caller's thread.
    public func volumesSharingDisk(with volume: URL, among candidates: [URL]) async -> [URL] {
        await Self.queue.perform {
            Self.volumesSharingDisk(with: volume, among: candidates, diskOf: Self.physicalDisk(ofVolumeAt:))
        }
    }

    /// The grouping rule itself, with the disk lookup passed in.
    static func volumesSharingDisk(with volume: URL, among candidates: [URL], diskOf: (URL) -> String?) -> [URL] {
        let own = path(volume)
        guard let disk = diskOf(volume) else { return [volume] }
        var result = candidates.filter { path($0) == own || diskOf($0) == disk }
        if !result.contains(where: { path($0) == own }) {
            result.insert(volume, at: 0)
        }
        return result
    }

    /// The BSD name ("disk4") of the physical disk that holds the volume mounted at `url`, or nil when
    /// there is no volume mounted there or it is not on a disk (a server's volume).
    ///
    /// Asks DiskArbitration and reads the I/O Registry: call it off the main thread.
    public static func physicalDisk(ofVolumeAt url: URL) -> String? {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL) else { return nil }
        if let name = topmostWholeDisk(above: DADiskCopyIOMedia(disk)) {
            return name
        }
        // No media object to follow: what DiskArbitration itself calls the volume's whole disk.
        return DADiskCopyWholeDisk(disk).flatMap(bsdName)
    }

    /// The BSD name of the disk object DiskArbitration gives for the volume mounted at `url`: for an APFS
    /// volume the container's synthesized disk, which is not the physical one. Kept for comparison in tests
    /// and logs.
    static func arbitrationWholeDisk(ofVolumeAt url: URL) -> String? {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL) else { return nil }
        return DADiskCopyWholeDisk(disk).flatMap(bsdName)
    }

    private static func bsdName(_ disk: DADisk) -> String? {
        DADiskGetBSDName(disk).map { String(cString: $0) }
    }

    private static func path(_ url: URL) -> String {
        url.standardizedFileURL.path
    }

    /// Walks from a media object towards the root of the I/O Registry's service plane and returns the BSD
    /// name of the last media object met that is a whole disk. Releases `media`.
    private static func topmostWholeDisk(above media: io_service_t) -> String? {
        var entry = media
        var found: String?
        while entry != 0 {
            if IOObjectConformsTo(entry, kIOMediaClass) != 0,
               property(kIOMediaWholeKey, of: entry) as? Bool == true,
               let name = property(kIOBSDNameKey, of: entry) as? String {
                found = name
            }
            var parent: io_registry_entry_t = 0
            let status = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent)
            IOObjectRelease(entry)
            entry = status == KERN_SUCCESS ? parent : 0
        }
        return found
    }

    private static func property(_ key: String, of entry: io_registry_entry_t) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
