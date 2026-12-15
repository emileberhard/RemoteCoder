import Foundation

enum RemoteCoderQuickAction: String, Codable, Sendable {
    case newChat
    case voiceChat
}

/// One request shape for every entry point. App Intents and `remotecoder://`
/// URLs both produce this and nothing else.
struct RemoteCoderQuickActionRequest: Codable, Equatable, Sendable {
    let action: RemoteCoderQuickAction
    /// Voice Mode only: clear the conversation and apply shortcut settings before
    /// the call. Entry points that promise a new conversation set this; the
    /// composer's voice button must not.
    let startsFreshVoiceChat: Bool
    let voiceConfiguration: RemoteCoderVoiceConfiguration?

    init(
        action: RemoteCoderQuickAction,
        startsFreshVoiceChat: Bool = false,
        voiceConfiguration: RemoteCoderVoiceConfiguration? = nil
    ) {
        self.action = action
        self.startsFreshVoiceChat = startsFreshVoiceChat
        self.voiceConfiguration = voiceConfiguration
    }
}

struct RemoteCoderVoiceConfiguration: Codable, Equatable, Sendable {
    let modelID: String?
    let reasoningSelectionID: String?
    let fastModeEnabled: Bool
    var speed: String? = nil
}

struct RemoteCoderConversationLink: Equatable, Sendable {
    enum Destination: Equatable, Sendable {
        case thread(String, itemKey: String? = nil)
        case newChat(workingDirectory: String)
    }

    let hostID: UUID
    let destination: Destination
    var draft: String? = nil
}

/// The `remotecoder://` vocabulary the app accepts.
enum RemoteCoderDeepLinks {
    private static let conversationPath = "/conversation"

    static let openApp: URL = {
        guard let url = URL(string: "remotecoder://chat") else {
            preconditionFailure("Invalid RemoteCoder app URL")
        }
        return url
    }()

    static func url(for link: RemoteCoderConversationLink) -> URL {
        var components = URLComponents()
        components.scheme = "remotecoder"
        components.host = "chat"
        components.path = conversationPath
        components.queryItems = [URLQueryItem(name: "host", value: link.hostID.uuidString)]
        switch link.destination {
        case .thread(let id, let itemKey):
            components.queryItems?.append(URLQueryItem(name: "thread", value: id))
            if let itemKey { components.queryItems?.append(URLQueryItem(name: "item", value: itemKey)) }
        case .newChat(let directory):
            components.queryItems?.append(URLQueryItem(name: "cwd", value: directory))
        }
        if let draft = link.draft { components.queryItems?.append(URLQueryItem(name: "draft", value: draft)) }
        guard let url = components.url else {
            preconditionFailure("Invalid RemoteCoder conversation URL")
        }
        return url
    }

    static func url(forSharedItems id: UUID) -> URL { url(path: "/share", id: id) }

    static func sharedItems(from url: URL) -> UUID? { id(in: url, path: "/share") }

    static func url(forVoiceCall id: UUID) -> URL { url(path: "/call", id: id) }

    static func voiceCall(from url: URL) -> UUID? { id(in: url, path: "/call") }

    private static func url(path: String, id: UUID) -> URL {
        var components = URLComponents()
        components.scheme = "remotecoder"
        components.host = "chat"
        components.path = path
        components.queryItems = [URLQueryItem(name: "id", value: id.uuidString)]
        guard let url = components.url else {
            preconditionFailure("Invalid RemoteCoder \(path) URL")
        }
        return url
    }

    private static func id(in url: URL, path: String) -> UUID? {
        guard url.scheme == "remotecoder", url.host == "chat", url.path == path else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "id" }?.value.flatMap(UUID.init(uuidString:))
    }

    static func conversation(from url: URL) -> RemoteCoderConversationLink? {
        guard url.scheme == "remotecoder", url.host == "chat", url.path == conversationPath,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let hostID = items.first(where: { $0.name == "host" })?.value.flatMap(UUID.init(uuidString:)),
              items.count(where: { $0.name == "host" }) == 1,
              items.count(where: { $0.name == "thread" || $0.name == "cwd" }) == 1,
              items.count(where: { $0.name == "item" }) <= 1,
              items.count(where: { $0.name == "draft" }) <= 1 else { return nil }
        let item = items.first { $0.name == "item" }
        let draft = items.first { $0.name == "draft" }?.value
        let destination: RemoteCoderConversationLink.Destination
        if let path = items.first(where: { $0.name == "cwd" })?.value {
            guard item == nil, path.hasPrefix("/"), !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
            destination = .newChat(workingDirectory: path)
        } else {
            guard let id = items.first(where: { $0.name == "thread" })?.value, !id.isEmpty,
                  item?.value?.isEmpty != true else { return nil }
            destination = .thread(id, itemKey: item?.value)
        }
        return RemoteCoderConversationLink(hostID: hostID, destination: destination, draft: draft)
    }

    static func request(from url: URL) -> RemoteCoderQuickActionRequest? {
        guard url.scheme == "remotecoder", url.host == "chat" else { return nil }

        switch url.path {
        case "/new":
            return RemoteCoderQuickActionRequest(action: .newChat)
        case "/voice":
            return RemoteCoderQuickActionRequest(
                action: .voiceChat,
                startsFreshVoiceChat: isFresh(url)
            )
        default:
            return nil
        }
    }

    private static func isFresh(_ url: URL) -> Bool {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .contains { $0.name == "fresh" && $0.value == "1" } ?? false
    }
}
