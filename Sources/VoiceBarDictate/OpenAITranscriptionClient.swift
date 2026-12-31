import Foundation

struct OpenAITranscriptionClient {
    private static let transcriptionsPath = "/v1/audio/transcriptions"
    private static let session = URLSession(configuration: .ephemeral)
    var upload: @Sendable (URLRequest, Data) async throws -> (Data, URLResponse) = {
        try await session.upload(for: $0, from: $1)
    }

    func transcribe(
        audio: Data,
        apiKey: String,
        baseURL: String,
        model: String,
        prompt: String?,
        language: String?
    ) async throws -> String {
        let normalizedBaseURL = Self.normalizeBaseURL(baseURL)
        guard let endpoint = URL(string: normalizedBaseURL + Self.transcriptionsPath) else {
            throw TranscriptionError.invalidBaseURL(baseURL)
        }

        try Task.checkCancellation()
        let boundary = "Boundary-\(UUID().uuidString)"
        let body = Self.multipartBody(
            boundary: boundary,
            fields: Self.formFields(model: model, prompt: prompt, language: language),
            audio: audio
        )

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var retryBaseURL: String?
        while true {
            try Task.checkCancellation()
            let (data, response) = try await upload(request, body)
            guard let response = response as? HTTPURLResponse else {
                throw TranscriptionError.invalidResponse
            }
            if (200..<300).contains(response.statusCode) {
                return try JSONDecoder().decode(TranscriptionResponse.self, from: data).text
            }

            guard let apiError = try? JSONDecoder().decode(OpenAIErrorEnvelope.self, from: data) else {
                throw TranscriptionError.httpError(response.statusCode)
            }
            let message = apiError.error.message
            guard retryBaseURL == nil,
                  let suggested = Self.suggestedRegionalBaseURL(from: message),
                  let retryEndpoint = URL(string: suggested + Self.transcriptionsPath),
                  retryEndpoint.host?.lowercased() != endpoint.host?.lowercased() else {
                throw TranscriptionError.apiError(
                    Self.appendRegionalHintIfNeeded(message, currentBaseURL: retryBaseURL ?? normalizedBaseURL)
                )
            }
            retryBaseURL = suggested
            request.url = retryEndpoint
        }
    }

    static func normalizeBaseURL(_ baseURL: String) -> String {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = trimmed.isEmpty ? SettingsStore.defaultAPIBaseURL : trimmed
        return raw.hasSuffix("/") ? String(raw.dropLast()) : raw
    }

    static func formFields(model: String, prompt: String?, language: String?) -> [(name: String, value: String)] {
        var fields: [(name: String, value: String)] = [
            ("model", model),
            ("response_format", "json")
        ]

        if let prompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
            fields.append(("prompt", prompt))
        }

        if let language = language?.trimmingCharacters(in: .whitespacesAndNewlines), !language.isEmpty {
            // OpenAI expects an ISO-639-1 code, so "en-GB" is sent as "en".
            let languageCode = Locale.Language(identifier: language).languageCode?.identifier ?? language
            fields.append(("language", languageCode))
        }

        return fields
    }

    static func multipartBody(boundary: String, fields: [(name: String, value: String)], audio: Data) -> Data {
        var header = ""
        for field in fields {
            header += "--\(boundary)\r\n"
            header += "Content-Disposition: form-data; name=\"\(field.name)\"\r\n\r\n"
            header += "\(field.value)\r\n"
        }
        header += "--\(boundary)\r\n"
        header += "Content-Disposition: form-data; name=\"file\"; filename=\"recording.m4a\"\r\n"
        header += "Content-Type: audio/m4a\r\n\r\n"
        let footer = "\r\n--\(boundary)--\r\n"

        var body = Data(capacity: header.utf8.count + audio.count + footer.utf8.count)
        body.append(contentsOf: header.utf8)
        body.append(audio)
        body.append(contentsOf: footer.utf8)
        return body
    }

    static func appendRegionalHintIfNeeded(_ message: String, currentBaseURL: String) -> String {
        guard let suggestedBaseURL = suggestedRegionalBaseURL(from: message) else {
            return message
        }

        let currentHost = URL(string: currentBaseURL)?.host?.lowercased()
        let suggestedHost = URL(string: suggestedBaseURL)?.host?.lowercased()
        guard currentHost != suggestedHost else {
            return message
        }

        return "\(message). Set API Base URL to \(suggestedBaseURL)."
    }

    static func suggestedRegionalBaseURL(from message: String) -> String? {
        let marker = "project geography "
        guard let range = message.range(of: marker, options: .caseInsensitive) else {
            return nil
        }

        let geographyFragment = message[range.upperBound...]
        guard let code = geographyFragment.split(whereSeparator: { !$0.isLetter }).first?.uppercased() else {
            return nil
        }

        let hostByCode: [String: String] = [
            "AU": "au.api.openai.com",
            "CA": "ca.api.openai.com",
            "EU": "eu.api.openai.com",
            "IN": "in.api.openai.com",
            "JP": "jp.api.openai.com",
            "KR": "kr.api.openai.com",
            "SG": "sg.api.openai.com",
            "US": "us.api.openai.com"
        ]

        guard let host = hostByCode[code] else {
            return nil
        }

        return "https://\(host)"
    }
}

private struct TranscriptionResponse: Decodable {
    let text: String
}

private struct OpenAIErrorEnvelope: Decodable {
    let error: OpenAIErrorPayload
}

private struct OpenAIErrorPayload: Decodable {
    let message: String
}

enum TranscriptionError: LocalizedError {
    case invalidBaseURL(String)
    case invalidResponse
    case httpError(Int)
    case apiError(String)

    var errorDescription: String? {
        switch self {
        case .invalidBaseURL(let baseURL):
            return "Invalid API base URL: \(baseURL)"
        case .invalidResponse:
            return "OpenAI API returned an invalid HTTP response."
        case .httpError(let statusCode):
            return "OpenAI API request failed with status code \(statusCode)."
        case .apiError(let message):
            return "OpenAI API error: \(message)"
        }
    }
}
