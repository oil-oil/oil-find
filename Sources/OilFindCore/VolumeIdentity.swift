import DiskArbitration
import Foundation

/// The stable identifier of a mounted volume.
///
/// Third-party file systems such as Tuxera NTFS don't report a volume UUID, neither to Foundation nor to Disk
/// Arbitration. The UUID of the partition they are on (GPT) identifies the drive just as well.
public enum VolumeIdentity {
    /// `path` is the volume's mount point.
    public static func uuid(forMountPoint path: String) -> String? {
        let url = URL(fileURLWithPath: path)
        if let uuid = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString { return uuid.uppercased() }
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL),
              let description = DADiskCopyDescription(disk) as? [String: Any] else { return nil }
        return uuid(in: description)
    }
    /// The volume's UUID in a Disk Arbitration description, else its partition's.
    public static func uuid(in description: [String: Any]) -> String? {
        for key in [kDADiskDescriptionVolumeUUIDKey, kDADiskDescriptionMediaUUIDKey] {
            guard let raw = description[key as String], CFGetTypeID(raw as CFTypeRef) == CFUUIDGetTypeID() else { continue }
            return (CFUUIDCreateString(kCFAllocatorDefault, (raw as! CFUUID)) as String).uppercased()
        }
        return nil
    }
}
