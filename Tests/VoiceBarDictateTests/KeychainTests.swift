import Foundation
import Security
import Testing
@testable import VoiceBarDictate

@Suite("VoiceBar upgrade and Keychain access")
struct KeychainTests {
    private final class Keychain: KeychainAccess {
        var items: [String: String] = [:]
        var reads: [String] = []
        var writes: [String] = []
        var denied = false

        func contains(account: String) -> Bool { items[account] != nil }

        func read(account: String) throws -> String? {
            reads.append(account)
            if denied { throw KeychainError.readFailed(errSecUserCanceled) }
            return items[account]
        }

        func save(_ value: String, account: String) throws {
            writes.append(account)
            if denied { throw KeychainError.saveFailed(errSecUserCanceled) }
            items[account] = value
        }

        func delete(account: String) throws {
            writes.append(account)
            items[account] = nil
        }
    }

    private let current = Keychain()
    private let openAI = "openai.api.key"
    private let gemini = "gemini.api.key"

    private func makeStore() -> SettingsStore {
        SettingsStore(
            defaults: UserDefaults(suiteName: "VoiceBarTests.\(UUID().uuidString)")!,
            keychain: current,
            loadsDotEnv: false
        )
    }

    @Test func retainsInstalledIdentity() {
        #expect(KeychainService.defaultService == "dev.arai.VoiceBarDictate")
        #expect(SettingsStore.preferences(bundleIdentifier: KeychainService.defaultService) === UserDefaults.standard)
    }

    @Test func startupMenuAndOnDeviceDoNotReadSecrets() throws {
        current.items[gemini] = "example"
        let store = makeStore()
        #expect(store.hasAPIKey(for: .gemini))
        #expect(!store.hasAPIKey(for: .gptTranscribe))
        #expect(store.hasAPIKey(for: .appleOnDevice))
        #expect(try store.apiKey(for: .appleOnDevice).isEmpty)
        #expect(current.reads.isEmpty)
    }

    @Test func readsOnlyRequestedKeysAndPreservesUnopenedFields() throws {
        current.items = [gemini: "example", openAI: "other"]
        let store = makeStore()
        #expect(try store.apiKey(for: .gemini) == "example")
        #expect(try store.apiKey(for: .gemini) == "example")
        try store.saveAPIKeys([.gemini: " example ", .gptTranscribe: ""])
        #expect(current.reads == [gemini])
        #expect(current.writes.isEmpty)
        #expect(current.items[openAI] == "other")
        try store.saveAPIKeys([.gemini: " updated "])
        #expect(try store.apiKey(for: .gemini) == "updated")
        #expect(current.items[gemini] == "updated")
        try store.saveAPIKeys([.gemini: ""])
        #expect(!store.hasAPIKey(for: .gemini))
        #expect(current.items[gemini] == nil)
    }

    @Test func cancellationDoesNotClearASavedKey() throws {
        let store = makeStore()
        current.items[openAI] = "existing"
        current.denied = true
        #expect(throws: KeychainError.self) { try store.apiKey(for: .gptTranscribe) }
        try store.saveAPIKeys([.gptTranscribe: ""])
        #expect(current.writes.isEmpty)
        current.denied = false
        #expect(try store.apiKey(for: .gptTranscribe) == "existing")
    }

    @Test func failedUpdateKeepsCachedKeyAndAllowsRetry() throws {
        let store = makeStore()
        current.items[gemini] = "existing"
        _ = try store.apiKey(for: .gemini)
        current.denied = true
        #expect(throws: KeychainError.self) { try store.saveAPIKeys([.gemini: "edited"]) }
        #expect(try store.apiKey(for: .gemini) == "existing")
        current.denied = false
        try store.saveAPIKeys([.gemini: "edited"])
        #expect(current.items[gemini] == "edited")
    }

    @Test func clearedOpenAIKeyStaysEmptyAfterRelaunch() throws {
        current.items[openAI] = "example"
        let store = makeStore()
        #expect(try store.apiKey(for: .gptTranscribe) == "example")
        try store.saveAPIKeys([.gptTranscribe: ""])
        #expect(!store.hasAPIKey(for: .gptTranscribe))
        #expect(current.items[openAI] == nil)

        let reopened = makeStore()
        #expect(!reopened.hasAPIKey(for: .gptTranscribe))
        #expect(try reopened.apiKey(for: .gptTranscribe).isEmpty)
        #expect(current.writes == [openAI])
    }
}
