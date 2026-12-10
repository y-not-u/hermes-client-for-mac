import Foundation

/// One live server→client `secret` request (`tui_gateway/agent_callbacks.py::secret_cb`).
/// The server blocks until the client responds with `{value: "<secret>"}` to save the value
/// or `{value: ""}` to skip. The entered secret value is kept strictly in ephemeral view state
/// and never stored on this model.
struct SecretRequest: Identifiable, Equatable {
    let id: String
    let envVar: String
    let prompt: String

    init(id: String, envVar: String = "", prompt: String = "") {
        self.id = id
        self.envVar = envVar
        self.prompt = prompt
    }

    init?(_ frame: JSON) {
        let id = frame["id"].string
        guard !id.isEmpty else { return nil }
        let params = frame["params"]
        self.id = id
        self.envVar = params["env_var"].string.trimmingCharacters(in: .whitespacesAndNewlines)
        self.prompt = params["prompt"].string.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
