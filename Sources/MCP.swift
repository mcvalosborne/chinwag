import Foundation

/// `Chinwag --mcp` runs a Model Context Protocol server on stdin/stdout, so an AI app you choose
/// (Claude Desktop, Claude Code, Codex…) can read your call transcripts and dictation history.
/// It reads files in ~/Library/Application Support/Chinwag and opens no network port. Its one action,
/// retranscribe_call, asks the running app to transcribe a call again; the app keeps the old
/// transcript as the previous version and only replaces it with one that's as good or better. A call that's still being recorded is readable too: the app saves it as lines arrive.
enum MCPServer {
    static let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Chinwag")

    static func run() -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        while let line = readLine() {
            guard let data = line.data(using: .utf8),
                  let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = msg["method"] as? String else { continue }
            let id = msg["id"]
            let params = msg["params"] as? [String: Any] ?? [:]
            guard id != nil, !(id is NSNull) else { continue }   // a notification: no reply
            switch method {
            case "initialize":
                reply(id, ["protocolVersion": (params["protocolVersion"] as? String) ?? "2025-06-18",
                           "capabilities": ["tools": [:]],
                           "serverInfo": serverInfo,
                           "instructions": "Chinwag's call transcripts and dictation history, read from this Mac. Use get_call with no id for the latest or live call."])
            case "ping": reply(id, [:])
            case "tools/list": reply(id, ["tools": tools])
            case "tools/call":
                let name = params["name"] as? String ?? ""
                let args = params["arguments"] as? [String: Any] ?? [:]
                if let text = call(name, args) {
                    reply(id, ["content": [["type": "text", "text": text]]])
                } else {
                    reply(id, ["content": [["type": "text", "text": "Unknown tool \(name)."]], "isError": true])
                }
            default:
                send(["jsonrpc": "2.0", "id": id!, "error": ["code": -32601, "message": "Method not found"]])
            }
        }
        exit(0)
    }

    /// Name, version and the app icon (as a data: URL, so the AI app needn't fetch anything).
    static var serverInfo: [String: Any] {
        var info: [String: Any] = ["name": "chinwag", "title": "Chinwag",
                                   "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev",
                                   "websiteUrl": "https://chinwag.uk"]
        if let url = Bundle.main.url(forResource: "mcp-icon", withExtension: "png"), let png = try? Data(contentsOf: url) {
            info["icons"] = [["src": "data:image/png;base64," + png.base64EncodedString(), "mimeType": "image/png", "sizes": ["128x128"]]]
        }
        return info
    }

    static let tools: [[String: Any]] = [
        ["name": "list_calls",
         "description": "List recorded calls, newest first: id, title, date, length, speakers, how far the text reaches, any long stretches with no text, and whether it's still recording.",
         "inputSchema": ["type": "object", "properties": [
            "limit": ["type": "integer", "description": "How many calls (default 20)."],
            "query": ["type": "string", "description": "Only calls whose title, app or speaker names contain this."]]]],
        ["name": "get_call",
         "description": "The transcript of one call, line by line with speaker names and times. Leave out id for the latest call (the live one while a call is being recorded).",
         "inputSchema": ["type": "object", "properties": [
            "id": ["type": "string", "description": "Call id from list_calls. Omit for the latest call."],
            "last_minutes": ["type": "number", "description": "Only the last N minutes of the call, e.g. 5 to catch up on a live call."]]]],
        ["name": "search",
         "description": "Find words across every call transcript and dictation. Returns matching lines with the call, time and speaker.",
         "inputSchema": ["type": "object", "required": ["query"], "properties": [
            "query": ["type": "string", "description": "Words to find (case-insensitive; every word must appear in the line)."],
            "limit": ["type": "integer", "description": "Most results (default 30)."]]]],
        ["name": "retranscribe_call",
         "description": "Ask Chinwag to transcribe a finished call again from its saved audio, using its own speech engine on this Mac (no audio is sent to you). Use it when get_call or list_calls warns about a gap, or the user asks. Guardrails: the current transcript is saved as the previous version first, and the new one only replaces it if it covers at least as much of the call and keeps at least 90% of the words; otherwise the old one stays. It runs in the background, about a minute for every 6 minutes of call: check the result with get_call afterwards. Ask the user before using it.",
         "inputSchema": ["type": "object", "required": ["id"], "properties": [
            "id": ["type": "string", "description": "Call id from list_calls."]]]],
        ["name": "recent_dictations",
         "description": "Recent dictation snippets (what was spoken and pasted), newest first.",
         "inputSchema": ["type": "object", "properties": [
            "limit": ["type": "integer", "description": "How many (default 20)."],
            "query": ["type": "string", "description": "Only snippets containing these words."]]]],
    ]

    // MARK: Tools

    static func call(_ name: String, _ a: [String: Any]) -> String? {
        switch name {
        case "list_calls":
            let q = (a["query"] as? String)?.lowercased() ?? ""
            let found = meetings().filter { m in
                q.isEmpty || ([m.title, m.app ?? ""] + m.speakerKeys.map { m.name($0) }).joined(separator: " ").lowercased().contains(q)
            }.prefix(int(a["limit"]) ?? 20)
            if found.isEmpty { return "No calls found." }
            return found.map { m in
                "- \(m.title) · \(date(m.start)) · \(clock(m.duration))\(m.end == nil ? " · RECORDING NOW" : "")\n  id: \(m.id.uuidString)\n  speakers: \(m.speakerKeys.map { label(m, $0) }.joined(separator: ", ")) · \(m.words) words · text up to \(clock(m.lines.map(\.last).max() ?? 0))" + (m.gapSummary.map { "\n  WARNING: \($0); the transcript may be incomplete" } ?? "")
            }.joined(separator: "\n")
        case "get_call":
            let all = meetings()
            guard let m = (a["id"] as? String).flatMap({ id in all.first { $0.id.uuidString.caseInsensitiveCompare(id) == .orderedSame } }) ?? (a["id"] == nil ? all.first : nil)
            else { return all.isEmpty ? "No calls recorded yet." : "No call with that id. Use list_calls." }
            var lines = m.lines
            if let n = number(a["last_minutes"]), let end = lines.map(\.last).max() { lines = lines.filter { $0.last >= end - n * 60 } }
            var out = "# \(m.title)\n\(date(m.start)) · \(clock(m.duration))"
            if let app = m.app { out += " · \(app)" }
            out += m.end == nil ? " · still recording, the latest lines may be rough drafts\n" : "\n"
            if let who = m.invited, !who.isEmpty { out += "Invited (from the calendar): \(who.joined(separator: ", "))\n" }
            if m.speakerKeys.contains(where: m.guessed) { out += "Names ending in ? are guesses (from the voice, or from a one-to-one invite).\n" }
            if let g = m.gapSummary { out += "Warning: \(g). The transcript may be missing those parts; retranscribe_call can fill them from the saved audio (ask the user first).\n" }
            if let r = m.rerunSummary { out += r + "\n" }
            out += "\n"
            out += lines.isEmpty ? "(No lines yet.)" : lines.map { "[\(clock($0.t))] \(label(m, $0.key)): \($0.text)" }.joined(separator: "\n")
            return out
        case "search":
            let words = ((a["query"] as? String) ?? "").lowercased().split(separator: " ").map(String.init)
            guard !words.isEmpty else { return "Give a query." }
            let limit = int(a["limit"]) ?? 30
            let hit = { (s: String) in let l = s.lowercased(); return words.allSatisfy { l.contains($0) } }
            var out: [String] = []
            for m in meetings() {
                for l in m.lines where hit(l.text) {
                    out.append("Call \"\(m.title)\" \(date(m.start)) [\(clock(l.t))] \(label(m, l.key)): \(l.text)\n  call id: \(m.id.uuidString)")
                    if out.count >= limit { return out.joined(separator: "\n") }
                }
            }
            for s in snippets() where hit(s.text) {
                out.append("Dictation \(date(s.date))\(s.app.map { " in \($0)" } ?? ""): \(s.text)")
                if out.count >= limit { break }
            }
            return out.isEmpty ? "Nothing found for \"\(words.joined(separator: " "))\"." : out.joined(separator: "\n")
        case "retranscribe_call":
            guard let raw = a["id"] as? String, let m = meetings().first(where: { $0.id.uuidString.caseInsensitiveCompare(raw) == .orderedSame }) else { return "No call with that id. Use list_calls." }
            if m.end == nil { return "That call is still being recorded. Ask again after it ends." }
            if m.rerun?.state == "running" { return "Chinwag is already transcribing that call again. Check with get_call in a few minutes." }
            if CallAudio.files(m.id).isEmpty { return "Chinwag no longer has the audio for that call (it keeps call audio for the number of days set in Settings), so it can't be transcribed again." }
            guard let url = URL(string: "chinwag://retranscribe?id=\(m.id.uuidString)") else { return nil }
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = ["-g", url.absoluteString]
            do { try p.run(); p.waitUntilExit() } catch { return "Couldn't reach the Chinwag app: \(error.localizedDescription)" }
            let mins = max(1, Int((m.duration / 360).rounded(.up)))
            return "Asked Chinwag to transcribe \"\(m.title)\" again. It takes about \(mins) minute\(mins == 1 ? "" : "s"). The current transcript stays unless the new one is as good or better, and if it's replaced it's kept as the previous version. Check the result with get_call."
        case "recent_dictations":
            let words = ((a["query"] as? String) ?? "").lowercased().split(separator: " ").map(String.init)
            let found = snippets().filter { s in words.allSatisfy { s.text.lowercased().contains($0) } }.prefix(int(a["limit"]) ?? 20)
            if found.isEmpty { return "No dictations found." }
            return found.map { "- \(date($0.date))\($0.app.map { " in \($0)" } ?? ""): \($0.text)" }.joined(separator: "\n")
        default: return nil
        }
    }

    // MARK: Reading

    static func meetings() -> [Meeting] {
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let files = (try? FileManager.default.contentsOfDirectory(at: dir.appendingPathComponent("meetings"), includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? dec.decode(Meeting.self, from: Data(contentsOf: $0)) }
            .sorted { $0.start > $1.start }
    }

    static func snippets() -> [Snippet] {
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("history.json")) else { return [] }
        return ((try? dec.decode([Snippet].self, from: data)) ?? []).sorted { $0.date > $1.date }
    }

    // MARK: Helpers

    static func label(_ m: Meeting, _ key: String) -> String { m.name(key) + (m.guessed(key) ? "?" : "") }
    static func date(_ d: Date) -> String { d.formatted(date: .abbreviated, time: .shortened) }
    static func int(_ v: Any?) -> Int? { (v as? Int) ?? (v as? Double).map { Int($0) } ?? (v as? String).flatMap { Int($0) } }
    static func number(_ v: Any?) -> Double? { (v as? Double) ?? (v as? Int).map(Double.init) ?? (v as? String).flatMap { Double($0) } }

    static func reply(_ id: Any?, _ result: [String: Any]) { send(["jsonrpc": "2.0", "id": id!, "result": result]) }
    static func send(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj), let s = String(data: data, encoding: .utf8) else { return }
        print(s)
    }
}

/// Copy-paste setup for Settings → Connect an AI. Uses wherever this copy of Chinwag lives.
enum MCPSetup {
    static var path: String { Bundle.main.executablePath ?? "/Applications/Chinwag.app/Contents/MacOS/Chinwag" }
    /// The Claude Desktop extension bundled in the app; opening it shows Claude's install dialog.
    static var desktopExtension: URL? { Bundle.main.url(forResource: "Chinwag", withExtension: "mcpb") }
    static var claudeCode: String { "claude mcp add --scope user chinwag -- \"\(path)\" --mcp" }
    static var codex: String { "codex mcp add chinwag -- \"\(path)\" --mcp" }
    /// For AI apps that can't run a local connector but can read files on this Mac (Grok Bot and similar).
    static var filesPrompt: String {
        let dir = MCPServer.dir.path
        return """
        Chinwag, my dictation and call-notes app, keeps my call transcripts on this Mac. When I ask about my calls or dictation, use your access to my Mac's files to read them. Only read these files; never change, move or delete anything.

        - Calls: one Markdown file per call in "\(dir)/meetings/". The most recently modified .md file is the latest call. A call that's still going is saved as it happens, so read the file again for the newest lines.
        - Each call file starts with the title, then the date, length and app. Each line after that is "**Speaker** (mm:ss): what they said". "You" is me.
        - Dictation history: "\(dir)/history.json", a JSON list, newest first. Each item has date, text (what I said, tidied) and app (where it was pasted).
        """
    }
    static var json: String {
        "{\n  \"mcpServers\": {\n    \"chinwag\": {\n      \"command\": \"\(path)\",\n      \"args\": [\"--mcp\"]\n    }\n  }\n}"
    }
}
