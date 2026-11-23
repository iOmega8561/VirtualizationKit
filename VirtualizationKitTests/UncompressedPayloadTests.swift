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
import Testing
@testable import VirtualizationKit

@Suite("Uncompressed payload")
struct UncompressedPayloadTests {

    /// Contents with data, a run of zeros longer than a copy block, and data again at the end.
    private static let contents: Data = {
        var data = Data(repeating: 0xA5, count: 4096)
        data.append(Data(count: 3 << 20))
        data.append(Data(repeating: 0x5A, count: 100))
        return data
    }()

    /// Compresses a file the way the App Store installer does. Returns `false` if the file system
    /// would not compress it.
    private func compress(_ url: URL) throws -> Bool {
        let compressed = url.appendingPathExtension("compressed")
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["--hfsCompression", url.path, compressed.path]
        try ditto.run()
        ditto.waitUntilExit()

        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: compressed, to: url)
        return UncompressedPayload.isCompressed(url)
    }

    @Test("A plain copy has the same contents, holes included, and is not compressed")
    func plainCopy() throws {
        let directory = try TemporaryDirectory()
        let source = directory.url.appendingPathComponent("source.fd")
        let copy = directory.url.appendingPathComponent("copy.fd")
        try Self.contents.write(to: source)

        try UncompressedPayload.writePlainCopy(of: source, to: copy)

        #expect(try Data(contentsOf: copy) == Self.contents)
        #expect(!UncompressedPayload.isCompressed(copy))
    }

    @Test("A file that is not compressed is used as it is")
    func uncompressedIsUsedDirectly() throws {
        let directory = try TemporaryDirectory()
        let source = directory.url.appendingPathComponent("edk2-test-code.fd")
        try Self.contents.write(to: source)

        #expect(try UncompressedPayload.plainVersion(of: source) == source)
    }

    @Test("A compressed file is replaced by a plain copy, which is reused")
    func compressedIsCopied() throws {
        let directory = try TemporaryDirectory()
        let source = directory.url.appendingPathComponent("edk2-test-\(UUID().uuidString)-code.fd")
        try Self.contents.write(to: source)

        guard try compress(source) else { return }

        let plain = try UncompressedPayload.plainVersion(of: source)
        defer { try? FileManager.default.removeItem(at: plain) }

        #expect(plain != source)
        #expect(!UncompressedPayload.isCompressed(plain))
        #expect(try Data(contentsOf: plain) == Self.contents)
        #expect(try UncompressedPayload.plainVersion(of: source) == plain)
    }

    @Test("A compressed variable store is rewritten as a plain file with the same contents")
    func compressedStoreIsRepaired() throws {
        let directory = try TemporaryDirectory()
        let helper = try FakeHelperBundle(in: directory)
        let storage = QEMUMachineStorage(directory: directory.url.appendingPathComponent("machine"))
        try storage.prepareDirectory()

        let store = storage.variableStore(for: .x86_64, secureBoot: false)
        try Self.contents.write(to: store)

        guard try compress(store) else { return }

        _ = try storage.prepareVariableStore(for: .x86_64, secureBoot: false, in: helper.bundle)

        #expect(!UncompressedPayload.isCompressed(store))
        #expect(try Data(contentsOf: store) == Self.contents)
    }
}
