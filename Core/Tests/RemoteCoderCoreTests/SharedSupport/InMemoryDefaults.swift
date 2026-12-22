import Foundation

final class InMemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    private var registered: [String: Any] = [:]

    convenience init() {
        self.init(suiteName: nil)!
    }

    override func object(forKey key: String) -> Any? { lock.withLock { values[key] ?? registered[key] } }
    override func set(_ value: Any?, forKey key: String) {
        lock.withLock { values[key] = value }
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }
    override func removeObject(forKey key: String) { set(nil as Any?, forKey: key) }
    override func register(defaults: [String: Any]) { lock.withLock { registered.merge(defaults) { $1 } } }
    override func persistentDomain(forName _: String) -> [String: Any]? { lock.withLock { values } }
    override func dictionaryRepresentation() -> [String: Any] { lock.withLock { registered.merging(values) { $1 } } }
}
