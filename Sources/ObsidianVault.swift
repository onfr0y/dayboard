import AppKit

enum ObsidianVault: String, CaseIterable, Identifiable {
    case vowwed = "Vowwed page"
    case knowledge = "Knowledge"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .vowwed: "Vowwed"
        case .knowledge: "Knowledge"
        }
    }

    var menuTitle: String {
        "Open \(displayName) Vault"
    }

    var helpText: String {
        "Open \(rawValue) in Obsidian"
    }

    var url: URL? {
        var components = URLComponents()
        components.scheme = "obsidian"
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "vault", value: rawValue)]
        return components.url
    }

    func open() {
        guard let url else { return }
        NSWorkspace.shared.open(url)
    }
}
