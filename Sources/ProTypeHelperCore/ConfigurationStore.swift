import Darwin
import Foundation
import KeyboardCore

/// The helper's own copy of the configuration, so remapping survives the app
/// quitting, logout, and reboot.
public enum ConfigurationStore {
    public static let directory = URL(fileURLWithPath: "/Library/Application Support/ProTypeUltra")

    public static func url(in directory: URL = directory) -> URL {
        directory.appendingPathComponent("configuration.json")
    }

    private static func checkDirectory(at directory: URL, requiredOwner: uid_t, create: Bool) throws {
        if create, mkdir(directory.path, 0o700) != 0, errno != EEXIST {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var info = stat()
        guard lstat(directory.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR, info.st_uid == requiredOwner, info.st_mode & 0o022 == 0 else {
            throw RazerError.unavailable("Helper configuration requires an owner-private directory at \(directory.path)")
        }
        // Tighten the owner directory created by older installations.
        if info.st_mode & 0o777 != 0o700, chmod(directory.path, 0o700) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// A missing or invalid file means "disabled, automatic device".
    public static func load(from directory: URL = directory, requiredOwner: uid_t = 0) -> HelperConfiguration {
        let fallback = HelperConfiguration(enabled: false, deviceID: nil, settings: Settings())
        guard (try? checkDirectory(at: directory, requiredOwner: requiredOwner, create: false)) != nil else { return fallback }
        let fd = open(url(in: directory).path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return fallback }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == requiredOwner,
              info.st_mode & 0o022 == 0, info.st_size <= 4_000_000,
              let data = try? file.read(upToCount: 4_000_001), data.count <= 4_000_000,
              let configuration = try? JSONDecoder().decode(HelperConfiguration.self, from: data),
              (try? configuration.validate()) != nil else { return fallback }
        return configuration
    }

    public static func save(_ configuration: HelperConfiguration, to directory: URL = directory, requiredOwner: uid_t = 0) throws {
        try configuration.validate()
        try checkDirectory(at: directory, requiredOwner: requiredOwner, create: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try writePrivateFile(encoder.encode(configuration), to: url(in: directory))
    }
}
