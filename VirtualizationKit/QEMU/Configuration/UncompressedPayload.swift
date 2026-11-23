//
//  Copyright 2026 Giuseppe Rocco
//
//  Licensed under the Apache License, Version 2.0 (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//      http://www.apache.org/licenses/LICENSE-2.0
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

import Foundation

/// Plain copies of files the emulator attaches as drives.
///
/// The App Store and TestFlight install applications with transparent file system compression: the
/// contents of a compressed file live in an extended attribute and its data fork is empty. Ordinary
/// reads decompress on the fly, but the emulator's block layer does not see the contents of such a
/// file. A firmware image attached from a compressed bundle reads as zeros, and the guest faults on
/// its very first instruction, with no error anywhere. Development and Developer ID builds are not
/// compressed, which is why they work.
///
/// Every file of the payload that the emulator opens as a drive therefore goes through
/// `plainVersion(of:)`, which returns the file itself when it is not compressed and a plain copy in
/// the caches otherwise. Templates copied into a machine go through `writePlainCopy(of:to:)`, since
/// the system copy routines keep the compression of what they copy.
enum UncompressedPayload {

    /// The size of the blocks the copy is made of. Blocks of zeros are left as holes.
    private static let blockSize = 1 << 20

    /// The directory holding the plain copies of compressed payload files.
    ///
    /// It is in the caches of the application: if the system purges it, the copies are made again.
    static var cacheDirectory: URL {
        URL.cachesDirectory
            .appendingPathComponent(VirtualizationKit.bundleIdentifier, isDirectory: true)
            .appendingPathComponent("QEMU-Payload", isDirectory: true)
    }

    /// Tells whether a file is stored with file system compression.
    ///
    /// - Parameter url: The file.
    /// - Returns: `true` if the file carries the compressed flag; `false` otherwise, also when the
    ///   file cannot be examined.
    static func isCompressed(_ url: URL) -> Bool {

        var information = stat()

        guard unsafe stat(url.path(percentEncoded: false), &information) == 0 else { return false }

        return information.st_flags & UInt32(UF_COMPRESSED) != 0
    }

    /// Returns a version of a payload file the emulator can attach as a drive.
    ///
    /// A file that is not compressed is returned as is. For a compressed one, a plain copy is made in
    /// `cacheDirectory` the first time and reused afterwards. The copy is named after the size and
    /// modification date of the original, so an updated application gets a new copy; earlier copies
    /// of the same file are removed when that happens.
    ///
    /// - Parameter url: The file inside the helper bundle.
    /// - Returns: The file to attach.
    /// - Throws: `VZKitError.qemuStorageFailedSetup` if the copy cannot be made.
    static func plainVersion(of url: URL) throws -> URL {

        guard isCompressed(url) else { return url }

        let fileManager = FileManager.default
        let name = url.lastPathComponent

        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = values.fileSize ?? 0
            let stamp = Int64((values.contentModificationDate ?? .distantPast).timeIntervalSince1970)

            let prefix = "\(name)-"
            let copy = cacheDirectory.appendingPathComponent("\(prefix)\(size)-\(stamp)", isDirectory: false)

            if fileManager.fileExists(atPath: copy.path(percentEncoded: false)), !isCompressed(copy) {
                return copy
            }

            try fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)

            // Copies of earlier versions of the same file.
            for stale in try fileManager.contentsOfDirectory(atPath: cacheDirectory.path(percentEncoded: false))
            where stale.hasPrefix(prefix) && !stale.hasSuffix(".partial") {
                try? fileManager.removeItem(at: cacheDirectory.appendingPathComponent(stale, isDirectory: false))
            }

            try writePlainCopy(of: url, to: copy)
            return copy

        } catch let error as VZKitError {
            throw error

        } catch {
            throw VZKitError.qemuStorageFailedSetup(name)
        }
    }

    /// Writes the contents of a file into a new, plain file.
    ///
    /// The contents are read through ordinary reads, which decompress a compressed original, and
    /// written block by block into a file created here, which is never compressed. Blocks of zeros
    /// are skipped and left as holes, so a firmware image that is mostly padding takes little space.
    /// The copy is made under a temporary name and moved into place once complete.
    ///
    /// - Parameters:
    ///   - source: The file to copy.
    ///   - destination: Where the copy goes. An existing file there is replaced.
    /// - Throws: `VZKitError.qemuStorageFailedSetup` if the copy cannot be made.
    static func writePlainCopy(of source: URL, to destination: URL) throws {

        let fileManager = FileManager.default
        let partial = destination.appendingPathExtension("\(UUID().uuidString).partial")

        do {
            try? fileManager.removeItem(at: partial)

            guard fileManager.createFile(atPath: partial.path(percentEncoded: false), contents: nil, attributes: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }

            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }

            let output = try FileHandle(forWritingTo: partial)
            defer { try? output.close() }

            let zeros = Data(count: blockSize)
            var length: UInt64 = 0

            while let block = try input.read(upToCount: blockSize), !block.isEmpty {

                let isZero = block.count == blockSize ? block == zeros : block == Data(count: block.count)

                if !isZero {
                    try output.seek(toOffset: length)
                    try output.write(contentsOf: block)
                }

                length += UInt64(block.count)
            }

            // Trailing holes are not written: the size makes them part of the file.
            try output.truncate(atOffset: length)
            try output.synchronize()

            if fileManager.fileExists(atPath: destination.path(percentEncoded: false)) {
                try fileManager.removeItem(at: destination)
            }

            try fileManager.moveItem(at: partial, to: destination)

        } catch {
            try? fileManager.removeItem(at: partial)
            throw VZKitError.qemuStorageFailedSetup(destination.lastPathComponent)
        }
    }
}
