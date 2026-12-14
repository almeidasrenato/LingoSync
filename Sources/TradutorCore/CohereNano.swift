import Foundation

/// One resident MLX worker per transcriber. The live pipeline reuses it across
/// partial hypotheses and language changes. A file job owns its own worker.
public final class CohereNanoTranscriber: Transcriber, @unchecked Sendable {
    private static let home = ModelStorage.root.deletingLastPathComponent()
        .appendingPathComponent("cohere-nano", isDirectory: true)
    private static let python = home.appendingPathComponent("venv/bin/python")
    private static let script = home.appendingPathComponent("worker.py")
    public static var isInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: python.path)
            && FileManager.default.isReadableFile(atPath: script.path)
            && FileManager.default.isReadableFile(atPath: home.appendingPathComponent("weights/model.safetensors").path)
    }

    public let engineName = RecognitionEngine.cohereNano.displayName
    public var language: Language
    public var speakerBoundaries: [TimeInterval] = []
    public var pauseBoundaries: [TimeInterval] = []
    private let queue = DispatchQueue(label: "app.tradutor.cohere", qos: .userInitiated)
    private let lock = NSLock()
    private var worker: Worker?
    private var activeRequest: UUID?
    public var isPrepared: Bool { lock.withLock { worker?.process.isRunning == true } }

    public init(language: Language) { self.language = language }

    private struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { "Cohere Nano · \(detail)" }
    }

    private struct Reply: Decodable, Sendable {
        struct Segment: Decodable, Sendable {
            let text: String
            let start, end: Double
            let words: [QwenTranscriber.Segment]
        }
        let ready: Bool?
        let error: String?
        let text: String?
        let segments: [Segment]?
    }

    private final class Worker: @unchecked Sendable {
        let process = Process()
        let input = Pipe()
        let output = Pipe()

        init() throws {
            process.executableURL = python
            process.arguments = ["-I", "-u", script.path]
            var env = ProcessInfo.processInfo.environment
            env["HF_HUB_OFFLINE"] = "1"
            process.environment = env
            process.standardInput = input
            process.standardOutput = output
            try process.run()
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        }

        func stop() {
            if process.isRunning { process.terminate() }
        }
        deinit { stop() }

        // The serial queue sends only one request at a time. A reply may
        // exceed the pipe buffer on long videos.
        func read() throws -> Reply {
            var data = Data()
            while data.last != 10 {
                let chunk = output.fileHandleForReading.availableData
                guard !chunk.isEmpty else {
                    throw Failure(detail: L("processo encerrado", "worker stopped"))
                }
                data.append(chunk)
            }
            let reply = try JSONDecoder().decode(Reply.self, from: data)
            if let error = reply.error { throw Failure(detail: error) }
            return reply
        }
    }

    private struct Header: Encodable {
        let language: String
        let bytes: Int
        let timed: Bool
    }

    private func request(_ samples: [Float]?, timed: Bool = false) async throws -> Reply {
        let language = self.language
        guard RecognitionEngine.cohereNano.supportedLanguages?.contains(language) == true else {
            throw TranscriberError.unsupportedLanguage(engineName, language)
        }
        guard Self.isInstalled else {
            throw Failure(detail: L("Execute Scripts/cohere-setup.sh", "Run Scripts/cohere-setup.sh"))
        }
        try Task.checkCancellation()
        let id = UUID()
        let result: Reply = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    defer { lock.withLock { activeRequest = nil } }
                    do {
                        let current: Worker
                        if let cached = lock.withLock({ worker }), cached.process.isRunning {
                            current = cached
                            lock.withLock { activeRequest = id }
                        } else {
                            current = try Worker()
                            lock.withLock { worker = current; activeRequest = id }
                            guard try current.read().ready == true else {
                                throw Failure(detail: L("falha ao carregar", "failed to load"))
                            }
                        }
                        guard let samples else {
                            continuation.resume(returning: Reply(ready: true, error: nil, text: nil, segments: nil))
                            return
                        }
                        let sink = current.input.fileHandleForWriting
                        let header = Header(language: language.rawValue, bytes: samples.count * 4, timed: timed)
                        try sink.write(contentsOf: JSONEncoder().encode(header) + Data([10]))
                        try samples.withUnsafeBytes { bytes in
                            for i in stride(from: 0, to: bytes.count, by: 262144) {
                                try sink.write(contentsOf: Data(bytes[i..<min(i + 262144, bytes.count)]))
                            }
                        }
                        continuation.resume(returning: try current.read())
                    } catch {
                        lock.withLock { worker = nil }
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            self.lock.withLock { self.activeRequest == id ? self.worker : nil }?.stop()
        }
        try Task.checkCancellation()
        return result
    }

    public func prepare(progress: @escaping @Sendable (Double, String) -> Void) async throws {
        progress(0.1, L("Carregando \(engineName)", "Loading \(engineName)"))
        _ = try await request(nil)
        progress(1, engineName)
    }

    public func transcribe(_ samples: [Float]) async throws -> String {
        guard !samples.isEmpty else { return "" }
        return try await request(samples).text ?? ""
    }

    public func transcribeTimed(_ samples: [Float],
                                progress: @escaping @Sendable (Double) -> Void) async throws -> [TimedText] {
        guard !samples.isEmpty else { return [] }
        // Without the voice detector the windows are the fixed ones.
        let turns = (try? await SpeakerDiarizer.turns(in: samples, model: .sortformer)) ?? []
        try Task.checkCancellation()
        // One window at a time bounds Python memory and reports real progress.
        var runs: [TimedText] = []
        for range in Self.windows(samples, voice: WhisperTranscriber.voiceRegions(turns)) {
            try Task.checkCancellation()
            let (start, end) = (range.lowerBound, range.upperBound)
            let offset = Double(start) / 16000
            let window = Array(samples[start..<end])
            if window.contains(where: { $0 != 0 }) {
                let reply = try await request(window, timed: true)
                for segment in reply.segments ?? [] {
                    let words = segment.words.isEmpty
                        ? [TimedText(text: segment.text, start: segment.start, end: segment.end)]
                        : QwenTranscriber.punctuated(segment.words, text: segment.text)
                    for word in words {
                        runs.append(TimedText(text: word.text, start: offset + word.start, end: offset + word.end))
                    }
                }
            }
            progress(Double(end) / Double(samples.count))
        }
        return QwenTranscriber.phrases(runs, boundaries: (speakerBoundaries + pauseBoundaries).sorted())
    }

    /// Contiguous windows of up to 35 s, the MLX frontend's limit, cut at the
    /// quietest point of the last 5 s.
    ///
    /// A window that opens with music or silence makes Nano skip the first
    /// lines: 18 s of dialogue in the 9 min video, the speaker's introduction
    /// in the TED talk. So voice returning after 4 s starts a new window. No
    /// audio is dropped: speech the detector missed still reaches the model.
    public static func windows(_ samples: [Float], voice: [ClosedRange<Double>]) -> [Range<Int>] {
        var cuts: [Int] = []
        var lastVoice = 0.0
        for region in voice {
            if region.lowerBound - lastVoice >= 4 { cuts.append(Int((region.lowerBound - 0.3) * 16000)) }
            lastVoice = max(lastVoice, region.upperBound)
        }
        var windows: [Range<Int>] = []
        var start = 0
        while start < samples.count {
            let limit = min(samples.count, cuts.first { $0 > start } ?? samples.count)
            var end = min(limit, start + 35 * 16000)
            if end < limit {
                var lowest = Float.infinity
                for i in stride(from: end - 5 * 16000, to: end - 1600, by: 1600) {
                    let energy = samples[i..<(i + 1600)].reduce(Float(0)) { $0 + $1 * $1 }
                    if energy < lowest { lowest = energy; end = i }
                }
            }
            windows.append(start..<end)
            start = end
        }
        return windows
    }
}
