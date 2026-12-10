import Foundation

/// One live server→client `sudo` request (`tui_gateway/agent_callbacks.py`).
/// The server blocks until the client responds with `{value: "<password>"}` or
/// `{value: ""}` to cancel/refuse. The entered password lives strictly in ephemeral
/// view state and is never stored on this model.
struct SudoRequest: Identifiable, Equatable {
    let id: String
    let command: String
    let description: String

    init(id: String, command: String = "", description: String = "") {
        self.id = id
        self.command = command
        self.description = description
    }

    init?(_ frame: JSON) {
        let id = frame["id"].string
        guard !id.isEmpty else { return nil }
        let params = frame["params"]
        self.id = id
        self.command = params["command"].string.trimmingCharacters(in: .whitespacesAndNewlines)
        self.description = params["description"].string.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
