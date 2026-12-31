import Foundation
import Testing
@testable import VoiceBarDictate

@Suite("OpenAI uploads")
struct OpenAIUploadTests {
    private static let wrongRegion = #"{"error":{"message":"Wrong project geography EU"}}"#

    private actor Uploads {
        var bodies: [Data] = []

        func record(_ body: Data) -> Int {
            bodies.append(body)
            return bodies.count
        }
    }

    private func transcribe(
        baseURL: String = "https://api.openai.com",
        responses: [(Int, String)],
        cancelAfterFirst: Bool = false
    ) async throws -> String {
        let audio = Data([0, 1, 2, 3, 255])
        let uploads = Uploads()
        let client = OpenAITranscriptionClient { request, payload in
            let count = await uploads.record(payload)
            try #require(count <= responses.count)
            let (status, body) = responses[count - 1]
            let url = try #require(request.url)
            #expect(url.path == "/v1/audio/transcriptions")
            #expect(url.host == (count == 1 ? URL(string: baseURL)?.host : "eu.api.openai.com"))
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer example")
            let type = try #require(request.value(forHTTPHeaderField: "Content-Type"))
            let prefix = "multipart/form-data; boundary="
            try #require(type.hasPrefix(prefix))
            let boundary = type.dropFirst(prefix.count)
            #expect(payload.starts(with: "--\(boundary)\r\n".utf8))
            #expect(payload.range(of: audio) != nil)
            if cancelAfterFirst && count == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }

        let task = Task {
            try await client.transcribe(
                audio: audio, apiKey: "example", baseURL: baseURL, model: "example", prompt: nil, language: nil
            )
        }
        let result = await task.result
        let bodies = await uploads.bodies
        #expect(bodies.count == responses.count)
        #expect(Set(bodies).count == 1)
        return try result.get()
    }

    @Test func regionalRetryReusesMultipartBodyAndDecodesSuccess() async throws {
        let text = try await transcribe(responses: [(400, Self.wrongRegion), (200, #"{"text":"Done"}"#)])
        #expect(text == "Done")
    }

    @Test func noFurtherRetryOnDifferentRegion() async throws {
        do {
            _ = try await transcribe(responses: [(400, Self.wrongRegion), (400, #"{"error":{"message":"project geography US"}}"#)])
            Issue.record("Expected a regional error")
        } catch TranscriptionError.apiError(let message) {
            #expect(message == "project geography US. Set API Base URL to https://us.api.openai.com.")
        }
    }

    @Test func currentRegionDoesNotRetry() async throws {
        do {
            _ = try await transcribe(baseURL: "https://eu.api.openai.com", responses: [(400, Self.wrongRegion)])
            Issue.record("Expected a regional error")
        } catch TranscriptionError.apiError(let message) {
            #expect(message == "Wrong project geography EU")
        }
    }

    @Test func plainHTTPErrorOnRetry() async throws {
        do {
            _ = try await transcribe(responses: [(400, Self.wrongRegion), (503, "Unavailable")])
            Issue.record("Expected HTTP 503")
        } catch TranscriptionError.httpError(503) {}
    }

    @Test func cancellationPreventsRetry() async {
        await #expect(throws: CancellationError.self) {
            try await transcribe(responses: [(400, Self.wrongRegion)], cancelAfterFirst: true)
        }
    }
}
