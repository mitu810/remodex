import Foundation

extension CodexService {
    func uploadComposerFile(_ url: URL, deviceID: String, progress: (Double) -> Void) async throws -> TurnComposerMentionedFile {
        // Providers (including iCloud Drive) may need to materialize the file. Coordinate
        // a local snapshot off the main actor before reading its byte count or streaming.
        let snapshot = try await Task.detached(priority: .userInitiated) {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            var coordinationError: NSError?
            var result: Result<Void, Error>?
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { source in
                result = Result {
                    guard try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                        throw CodexServiceError.invalidInput(String(localized: "Select a regular file."))
                    }
                    try FileManager.default.copyItem(at: source, to: copy)
                }
            }
            do {
                if let coordinationError { throw coordinationError }
                guard let result else { throw CocoaError(.fileReadUnknown) }
                try result.get()
                return copy
            } catch {
                try? FileManager.default.removeItem(at: copy)
                throw error
            }
        }.value
        defer { try? FileManager.default.removeItem(at: snapshot) }
        try Task.checkCancellation()
        let input = try FileHandle(forReadingFrom: snapshot)
        defer { try? input.close() }
        let size = try Int(exactly: input.seekToEnd())
        guard let size else { throw CocoaError(.fileReadTooLarge) }
        try input.seek(toOffset: 0)

        func request(_ operation: String, _ params: [String: JSONValue]) async throws -> [String: JSONValue] {
            let reply = try await sendRequest(method: "workspace/uploadFile" + operation, params: .object(params),
                                              timeoutNanoseconds: 45_000_000_000, expectedSecureDeviceID: deviceID)
            guard let body = reply.result?.objectValue else { throw CodexServiceError.invalidResponse("Invalid upload response") }
            return body
        }
        let name = url.lastPathComponent.components(separatedBy: CharacterSet.controlCharacters.union(
            CharacterSet(charactersIn: "/\\:\"<>|*?#%"))).joined(separator: "_")
        let start: [String: JSONValue]
        do {
            start = try await request("Start", ["name": .string(name), "size": .integer(size)])
        } catch CodexServiceError.rpcError(let error) where error.code == -32601 ||
                    error.data?.objectValue?["errorCode"]?.stringValue == "unknown_method" ||
                    error.data?.objectValue?["errorCode"]?.stringValue == "missing_working_directory" {
            throw CodexServiceError.invalidResponse(String(localized: "Update Bridge to upload files."))
        }
        guard let id = start["id"]?.stringValue, let chunkBytes = start["chunkBytes"]?.intValue,
              (1...1024 * 1024).contains(chunkBytes) else { throw CodexServiceError.invalidResponse("Invalid upload size") }
        do {
            var offset = 0
            while offset < size {
                try Task.checkCancellation()
                guard let bytes = try input.read(upToCount: chunkBytes), !bytes.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                let reply = try await request("Chunk", ["id": .string(id), "offset": .integer(offset),
                                                        "data": .string(bytes.base64EncodedString())])
                offset += bytes.count
                guard reply["offset"]?.intValue == offset else { throw CocoaError(.fileWriteUnknown) }
                progress(Double(offset) / Double(size))
            }
            try Task.checkCancellation()
            let reply = try await request("Finish", ["id": .string(id)])
            guard let path = reply["path"]?.stringValue else { throw CocoaError(.fileWriteUnknown) }
            return TurnComposerMentionedFile(fileName: name, path: path, uploadedDeviceID: deviceID)
        } catch {
            _ = try? await request("Abort", ["id": .string(id)])
            throw error
        }
    }
}
