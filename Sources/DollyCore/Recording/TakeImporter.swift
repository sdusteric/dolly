import AVFoundation
import CoreGraphics
import Darwin
import Foundation

/// Imports an existing local video file (`.mov`, `.mp4`, `.m4v`) into the take store as an editable
/// take so it can be cut, trimmed, sped up, zoomed, blurred, captioned and exported in Dolly.
public enum TakeImporter {
    public static let supportedExtensions: Set<String> = ["mov", "mp4", "m4v"]
    public static let supportedFormatsText = ".mov, .mp4 or .m4v"
    public static let stagingPrefix = ".importing-"

    public enum ImportError: Error, LocalizedError, Equatable, Sendable {
        case unsupportedFile(String)
        case notRegularFile(String)
        case notEnoughDiskSpace
        case unreadableVideo(String)
        case tooShort

        public var errorDescription: String? {
            switch self {
            case .unsupportedFile(let name):
                "Dolly can import \(TakeImporter.supportedFormatsText) video files (\(name) is not supported)."
            case .notRegularFile(let name):
                "Couldn't import \(name) because it is not a regular local file."
            case .notEnoughDiskSpace:
                "Not enough free disk space to copy that video into your Dolly takes folder."
            case .unreadableVideo(let name):
                "Couldn't read a playable, unprotected video track from \(name)."
            case .tooShort:
                "That video is shorter than 0.5 seconds and can't be edited."
            }
        }
    }

    /// True when `url` is a local regular file (never a directory or symlink) with a supported
    /// video extension.
    public static func isSupported(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        guard supportedExtensions.contains(url.pathExtension.lowercased()) else { return false }
        let fd = openRegularNoFollow(url)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    /// Removes hidden `.importing-*` staging folders left behind by a crash or force-quit.
    public static func sweepStaging(in takesFolder: URL) {
        let manager = FileManager.default
        guard let items = try? manager.contentsOfDirectory(at: takesFolder, includingPropertiesForKeys: nil) else { return }
        for item in items where item.lastPathComponent.hasPrefix(stagingPrefix) {
            try? manager.removeItem(at: item)
        }
    }

    /// Opens `sourceURL` once without following symlinks, copies its bytes into a hidden staging
    /// folder, probes the owned copy, writes `take.json`, and moves the folder into place atomically.
    public static func importVideo(
        from sourceURL: URL,
        into store: TakeStore,
        defaultLook: Look = Look(),
        usedNames: Set<String> = []
    ) async throws -> Take {
        let fileName = sourceURL.lastPathComponent
        guard sourceURL.isFileURL, supportedExtensions.contains(sourceURL.pathExtension.lowercased()) else {
            throw ImportError.unsupportedFile(fileName)
        }

        let fd = openRegularNoFollow(sourceURL)
        guard fd >= 0 else { throw ImportError.notRegularFile(fileName) }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw ImportError.notRegularFile(fileName)
        }

        let manager = FileManager.default
        try manager.createDirectory(at: store.paths.takesFolder, withIntermediateDirectories: true)
        if let free = availableBytes(at: store.paths.takesFolder),
           st.st_size > 0,
           Int64(st.st_size) + DiskLimits.stopBytes > free {
            throw ImportError.notEnoughDiskSpace
        }

        let id = UUID()
        let stagedFolder = store.paths.takesFolder.appending(path: "\(stagingPrefix)\(id.uuidString)", directoryHint: .isDirectory)
        let finalFolder = store.folder(for: id)
        try manager.createDirectory(at: stagedFolder, withIntermediateDirectories: true)
        do {
            let stagedMovie = stagedFolder.appending(path: TakeStore.movieName)
            try copyDescriptor(fd, to: stagedMovie)
            try Task.checkCancellation()

            // Probe the owned copy inside the staging folder to eliminate TOCTOU mismatches.
            let probe = await VideoProbe.probe(stagedMovie, countFrames: false)
            guard probe.playable, let size = probe.pixelSize, size.width > 0, size.height > 0,
                  await isEditableUnprotectedAsset(stagedMovie) else {
                throw ImportError.unreadableVideo(fileName)
            }
            guard probe.durationSeconds >= EditorModel.clipMinimum else {
                throw ImportError.tooShort
            }

            let rawStem = sourceURL.deletingPathExtension().lastPathComponent
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let baseName = rawStem.isEmpty ? "Imported video" : TakeName.shortened(rawStem)
            let name = TakeName.unique(baseName, used: usedNames)
            let fps = Int(min(max((probe.nominalFrameRate ?? 30).rounded(), 15), 120))
            let look: Look
            if defaultLook != Look() {
                look = (try? store.applyDefaultLook(defaultLook, to: stagedFolder)) ?? defaultLook.resolved(in: stagedFolder)
            } else {
                look = Look()
            }

            var take = Take(
                id: id,
                name: name,
                created: Date(),
                target: .imported,
                size: CGSize(width: size.width, height: size.height),
                pixelScale: 1,
                fps: fps,
                duration: probe.durationSeconds,
                trim: 0...probe.durationSeconds,
                look: look
            )
            // Imported videos keep their own aspect ratio until the user chooses another shape.
            take.shape = .original
            try store.save(take, in: stagedFolder)
            try manager.moveItem(at: stagedFolder, to: finalFolder)
            return take
        } catch {
            try? manager.removeItem(at: stagedFolder)
            throw error
        }
    }

    private static func openRegularNoFollow(_ url: URL) -> Int32 {
        let path = url.path(percentEncoded: false)
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return -1 }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            return -1
        }
        return fd
    }

    private static func copyDescriptor(_ sourceFD: Int32, to destination: URL) throws {
        let destFD = Darwin.open(destination.path(percentEncoded: false), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard destFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(destFD) }

        let chunkSize = 1_048_576
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while true {
            try Task.checkCancellation()
            let bytesRead = buffer.withUnsafeMutableBytes { ptr in
                Darwin.read(sourceFD, ptr.baseAddress, chunkSize)
            }
            if bytesRead == 0 { break }
            if bytesRead < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            var offset = 0
            while offset < bytesRead {
                let written = buffer.withUnsafeBytes { ptr in
                    Darwin.write(destFD, ptr.baseAddress?.advanced(by: offset), bytesRead - offset)
                }
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                offset += written
            }
        }
    }

    private static func availableBytes(at folder: URL) -> Int64? {
        guard let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let bytes = values.volumeAvailableCapacityForImportantUsage else { return nil }
        return bytes
    }

    private static func isEditableUnprotectedAsset(_ url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        do {
            let (protected, composable, readable) = try await asset.load(.hasProtectedContent, .isComposable, .isReadable)
            return !protected && composable && readable
        } catch {
            return false
        }
    }
}
