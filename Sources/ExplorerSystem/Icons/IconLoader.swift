import AppKit
import UniformTypeIdentifiers
import Foundation

/// Reads the icon a file has in Finder, as a bitmap.
///
/// `IconLoader` is the real one. The icon cache in the UI takes this protocol, so its rules can be tested
/// with a loader that counts.
public protocol FileIconLoading: Sendable {
    /// The icon of the file at `url`, `pixelSize` pixels wide and high, drawn for the dark or the light
    /// appearance. Nil when there is no file there, when the icon cannot be drawn, or when the task asking
    /// was cancelled before the icon was read.
    func icon(forFileAt url: URL, pixelSize: Int, dark: Bool) async -> CGImage?
}

/// The icon of a file from `NSWorkspace.shared.icon(forFile:)`, which Apple documents as safe to call from
/// any thread, read and drawn on a few threads of the loader's own, never on the caller's.
///
/// Seen on macOS 27.0 (an experiment): these icons carry the arrow of aliases and symbolic links and the
/// lock of locked files, and an application's icon differs between the light and the dark appearance, which
/// is why the appearance is part of the request. They do not carry Finder's folder tint for tags.
public final class IconLoader: FileIconLoading {
    private let pool: WorkPool

    /// A loader that reads at most `width` icons at a time.
    public init(width: Int = 4) {
        pool = WorkPool(label: "com.ferree.explorer.icons", width: width)
    }

    /// The file's icon as a bitmap of `pixelSize` by `pixelSize` pixels, read on one of the loader's
    /// threads. Nil when nothing is at `url` or the task was cancelled before the icon was read.
    public func icon(forFileAt url: URL, pixelSize: Int, dark: Bool) async -> CGImage? {
        let path = url.path
        return await pool.run { IconLoader.render(iconOfFileAt: path, pixelSize: pixelSize, dark: dark) } ?? nil
    }

    /// Reads the file's icon and draws it into a bitmap of exactly `pixelSize` by `pixelSize` pixels.
    ///
    /// Reads the disk: call it off the main thread.
    public static func render(iconOfFileAt path: String, pixelSize: Int, dark: Bool) -> CGImage? {
        guard pixelSize > 0, pixelSize <= 4096 else { return nil }
        // The workspace hands out a generic icon for a path where nothing is; that is not this file's icon.
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        if (info.st_mode & S_IFMT) == S_IFLNK, isLinkToFolderOfItsOwnType(path) {
            // Finder draws a link to a framework as a plain folder with the link's arrow (seen in its column
            // and icon views of /System/Library/Frameworks, 2026-11-26); the workspace's icon for it is the
            // framework's brick with the arrow.
            let folder = NSWorkspace.shared.icon(for: .folder)
            let badge = NSImage(contentsOfFile: aliasBadgePath)
            return draw([folder] + (badge.map { [$0] } ?? []), pixelSize: pixelSize, dark: dark)
        }
        let icon = NSWorkspace.shared.icon(forFile: path)
        return draw(icon, pixelSize: pixelSize, dark: dark)
    }

    /// The system's picture of a link's arrow, drawn over an icon.
    static let aliasBadgePath = "/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/AliasBadgeIcon.icns"

    /// True for a symbolic link to a folder that has a type of its own and is not a package (a framework).
    static func isLinkToFolderOfItsOwnType(_ path: String) -> Bool {
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard let values = try? target.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .contentTypeKey]),
              values.isDirectory == true, values.isPackage != true, let type = values.contentType else { return false }
        return !type.conforms(to: .folder)
    }

    /// Draws images one over the other into a square bitmap.
    static func draw(_ images: [NSImage], pixelSize: Int, dark: Bool) -> CGImage? {
        guard let first = images.first else { return nil }
        if images.count == 1 { return draw(first, pixelSize: pixelSize, dark: dark) }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: pixelSize, height: pixelSize, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let side = CGFloat(pixelSize)
        let paint = {
            let graphics = NSGraphicsContext(cgContext: context, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            graphics.imageInterpolation = .high
            for (index, image) in images.enumerated() {
                image.draw(in: NSRect(x: 0, y: 0, width: side, height: side), from: .zero,
                           operation: index == 0 ? .copy : .sourceOver, fraction: 1)
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        if let appearance = NSAppearance(named: dark ? .darkAqua : .aqua) {
            appearance.performAsCurrentDrawingAppearance(paint)
        } else {
            paint()
        }
        return context.makeImage()
    }

    /// Draws an image into a square bitmap, as it looks in the dark or the light appearance.
    ///
    /// `NSImage.cgImage(forProposedRect:…)` is not used: asked for 64 points it returned 128 pixels
    /// (macOS 27.0), so the size of its result is not ours to choose.
    static func draw(_ image: NSImage, pixelSize: Int, dark: Bool) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: pixelSize, height: pixelSize, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let side = CGFloat(pixelSize)
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let paint = {
            let graphics = NSGraphicsContext(cgContext: context, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            graphics.imageInterpolation = .high
            image.draw(in: NSRect(x: 0, y: 0, width: side, height: side), from: .zero, operation: .copy, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
        }
        if let appearance {
            appearance.performAsCurrentDrawingAppearance(paint)
        } else {
            paint()
        }
        return context.makeImage()
    }
}

/// A few threads for work that reads a disk and may wait on it.
///
/// Used instead of Swift's own task threads: a read that hangs on a dead volume then occupies one of these
/// threads, not one of the few that all tasks share. Work whose task is cancelled before it has begun is
/// not done at all, which matters when a file view asks for the icons of rows that scroll away at once.
final class WorkPool: Sendable {
    private let queue: OperationQueue

    init(label: String, width: Int, qualityOfService: QualityOfService = .userInitiated) {
        let queue = OperationQueue()
        queue.name = label
        queue.maxConcurrentOperationCount = max(1, width)
        queue.qualityOfService = qualityOfService
        self.queue = queue
    }

    /// How many pieces of work are running or waiting their turn; tests read it.
    var queuedCount: Int { queue.operationCount }

    /// Runs `work` on one of the pool's threads and returns its result, or nil when the calling task was
    /// cancelled before the work began. The caller returns as soon as it is cancelled; work that has
    /// already begun runs to its end and its result is dropped.
    func run<Result: Sendable>(_ work: @escaping @Sendable () -> Result) async -> Result? {
        let pending = PendingResult<Result>()
        let queue = self.queue
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Result?, Never>) in
                guard pending.begin(continuation) else { return }
                queue.addOperation {
                    guard !pending.isCancelled else { return }
                    pending.finish(work())
                }
            }
        } onCancel: {
            pending.cancel()
        }
    }
}
