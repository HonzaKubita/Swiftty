import Foundation
@testable import Swiftty

/// Test helper: preferences that live in a dictionary, so a test leaves nothing behind.
final class MemorySettings: SettingsStorage {
    var values: [String: Any] = [:]

    func object(forKey key: String) -> Any? { values[key] }

    func set(_ value: Any?, forKey key: String) { values[key] = value }
}
