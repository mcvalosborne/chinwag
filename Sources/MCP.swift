import Foundation

/// `Chinwag --mcp` runs a Model Context Protocol server on stdin/stdout, so an AI app you choose
/// (Claude Desktop, Claude Code, Codex…) can read your call transcripts and dictation history.
/// It reads files in ~/Library/Application Support/Chinwag and opens no network port. It can do two
/// things besides reading: retranscribe_call asks the running app to transcribe a call again (the app
/// keeps the old transcript as the previous version and only replaces it with one that's as good or
/// better), and save_note / remove_note add to notes.jsonl, checking each quote against the
/// transcript (see Notes.swift). A call that's still being recorded is readable too: the app saves it as lines arrive.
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
                client = ((params["clientInfo"] as? [String: Any])?["name"] as? String).map(clientName) ?? "your AI app"
                reply(id, ["protocolVersion": (params["protocolVersion"] as? String) ?? "2025-06-18",
                           "capabilities": ["tools": [:], "prompts": [:]],
                           "serverInfo": serverInfo,
                           "instructions": "Chinwag's call transcripts and dictation history, read from this Mac. Use get_call with no id for the latest or live call. To remember decisions, commitments, actions and open questions from a call, use save_note with the exact words from the transcript as the quote; list_notes reads them back across calls."])
            case "prompts/list": reply(id, ["prompts": prompts])
            case "prompts/get":
                let name = params["name"] as? String ?? ""
                if let p = prompt(name, params["arguments"] as? [String: Any] ?? [:]) { reply(id, p) }
                else { send(["jsonrpc": "2.0", "id": id!, "error": ["code": -32602, "message": "Unknown prompt \(name)"]]) }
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

    /// Who is writing notes, from the AI app's name in the handshake.
    static var client = "your AI app"
    static func clientName(_ raw: String) -> String {
        let l = raw.lowercased()
        if l.contains("claude") { return "Claude" }
        if l.contains("codex") { return "Codex" }
        if l.contains("cursor") { return "Cursor" }
        return raw
    }

    static let prompts: [[String: Any]] = [
        ["name": "notes_from_call", "title": "Notes from a call",
         "description": "Read a call and save its decisions, commitments, actions and open questions to Chinwag, each with the exact words that back it up.",
         "arguments": [["name": "id", "description": "Call id (leave empty for the latest call)", "required": false]]],
        ["name": "name_calls_from_calendar", "title": "Name calls from my calendar",
         "description": "Match recent calls to events in your calendar connector (Google Calendar, Outlook): name each call after its event and tell Chinwag who was invited.",
         "arguments": [["name": "days", "description": "How many days back (default 14)", "required": false]]],
    ]

    static func prompt(_ name: String, _ a: [String: Any]) -> [String: Any]? {
        if name == "name_calls_from_calendar" {
            let days = int(a["days"]) ?? 14
            let text = """
            Use Chinwag's list_calls to find my calls from the last \(days) days. For each call that has no real title yet, or whose other side has no name, find its event in my calendar using a calendar connector (Google Calendar, Outlook or similar). If I have no calendar connector, tell me and stop.
            - The event is the one going on when the call started (each call's start time is given with its time zone), or starting within 15 minutes of it. Skip all-day events. If several fit, prefer the one whose video link matches the call's app (Meet, Zoom, Teams).
            - If the call has no real title, name it with rename_call after the event, under 60 characters. Keep a title I typed.
            - Pass the other people invited to set_invited: their names (or email addresses), not me, not meeting rooms or resources. Chinwag uses them to name the other side. If the event lists nobody else (a hold I put in my own calendar) but its title names the person, e.g. "HOLD - call with Sam", pass that name.
            - Leave words like HOLD, TBC or "Call" out of the title.
            - Don't guess: if no event clearly fits, leave that call alone.
            When done, show me a short table: call, event found, new title, people invited.
            """
            return ["description": "Name calls from my calendar", "messages": [["role": "user", "content": ["type": "text", "text": text]]]]
        }
        guard name == "notes_from_call" else { return nil }
        let which = (a["id"] as? String).flatMap { $0.isEmpty ? nil : "the call with id \($0)" } ?? "my latest call"
        let text = """
        Read \(which) with Chinwag's get_call, and list_notes for that call so you don't repeat what's saved.
        Then save the call's decisions, commitments (someone promised something), actions (a task with an owner), open questions and important facts with save_note, one note per item:
        - text: one plain sentence. Owner and due date only if someone said them; never guess.
        - quote: the exact words from the transcript that back it up, copied from one line (or two neighbouring lines of the same speaker). Chinwag refuses a note whose quote isn't in the transcript.
        - Moments marked FLAGGED were flagged by me during the call: check those first.
        - Words marked [check: …] may be misheard. Don't build a note on them alone; mention the doubt in the text if it matters.
        - If a note updates one saved from an earlier call (a date or scope changed), pass its id as replaces.
        Skip small talk. If the call has no real title yet, name it with rename_call (who it was with and what it was about).
        When done, show me the notes you saved in a short list.
        """
        return ["description": "Notes from a call", "messages": [["role": "user", "content": ["type": "text", "text": text]]]]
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
        ["name": "rename_call",
         "description": "Give a call a title. Use it when a call has only its app's name (\"Google Meet call\", \"Zoom call\"; list_calls and get_call say so): say who it was with and what it was about, under 60 characters, e.g. \"Sam (Acme): Q3 pricing\". Don't replace a title the user typed unless they ask.",
         "inputSchema": ["type": "object", "required": ["id", "title"], "properties": [
            "id": ["type": "string", "description": "Call id from list_calls."],
            "title": ["type": "string", "description": "The new title."]]]],
        ["name": "set_invited",
         "description": "Tell Chinwag who was on a call's calendar invite, when you can read the user's calendar (Google Calendar, Outlook connector) and Chinwag can't. Find the event going on at the call's start time (get_call and list_calls give it with the time zone). Pass the other people invited: names, or email addresses if that's all there is; not the user, not rooms. With one other person, Chinwag names the other side after them, marked as a guess for the user to confirm; with several, they're offered when the user names speakers. Replaces any list given before.",
         "inputSchema": ["type": "object", "required": ["id", "people"], "properties": [
            "id": ["type": "string", "description": "Call id from list_calls."],
            "people": ["type": "array", "items": ["type": "string"], "description": "The other people invited."]]]],
        ["name": "name_speaker",
         "description": "Name a speaker everywhere in a call, e.g. \"Them\" → \"Sam Lee\". Only when the user tells you who it is, or the transcript makes it plain (they're greeted by name and the invite agrees). For an invite alone, use set_invited instead: Chinwag then shows the name as a guess. Giving two speakers the same name merges them.",
         "inputSchema": ["type": "object", "required": ["id", "speaker", "name"], "properties": [
            "id": ["type": "string", "description": "Call id from list_calls."],
            "speaker": ["type": "string", "description": "The speaker as get_call shows them: \"Them\", \"Speaker 1\", or their current name."],
            "name": ["type": "string", "description": "The person's name."]]]],
        ["name": "save_note",
         "description": "Save a decision, commitment, action, open question or fact from a call to Chinwag's notes, on this Mac, tied to the words that back it up. The quote must be the transcript's own words (from get_call); Chinwag checks it and refuses the note if it can't find it. Use replaces to update an older note (e.g. a date moved): the old one is kept, marked as replaced.",
         "inputSchema": ["type": "object", "required": ["kind", "text", "quote"], "properties": [
            "id": ["type": "string", "description": "Call id from list_calls. Omit for the latest call."],
            "kind": ["type": "string", "enum": CallNote.kinds, "description": "decision, commitment, action, question or fact."],
            "text": ["type": "string", "description": "The note, one plain sentence."],
            "quote": ["type": "string", "description": "The exact words from the transcript that back it up (at least a few words)."],
            "owner": ["type": "string", "description": "Who is responsible, only if said."],
            "due": ["type": "string", "description": "When it's due, only if said."],
            "replaces": ["type": "string", "description": "Id of an older note this one updates."]]]],
        ["name": "list_notes",
         "description": "Notes saved from calls (decisions, commitments, actions, open questions, facts), newest call first, each with its quote, speaker and time. Notes replaced by a newer one are left out unless include_replaced is true.",
         "inputSchema": ["type": "object", "properties": [
            "id": ["type": "string", "description": "Only notes from this call."],
            "kind": ["type": "string", "enum": CallNote.kinds],
            "query": ["type": "string", "description": "Only notes containing these words (text, quote, owner or call title)."],
            "include_replaced": ["type": "boolean"],
            "limit": ["type": "integer", "description": "Most notes (default 50)."]]]],
        ["name": "remove_note",
         "description": "Remove a note saved by mistake (it stays in the file's history). Ask the user first.",
         "inputSchema": ["type": "object", "required": ["note_id"], "properties": [
            "note_id": ["type": "string", "description": "The note's id, from list_notes."]]]],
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
                "- \(m.title)\(CallNaming.source(m) == .app ? " (no real title yet)" : "") · \(date(m.start)) (\(iso(m.start))) · \(clock(m.duration))\(m.end == nil ? " · RECORDING NOW" : "")\n  id: \(m.id.uuidString)\n  speakers: \(m.speakerKeys.map { label(m, $0) }.joined(separator: ", ")) · \(m.words) words · text up to \(clock(m.lines.map(\.last).max() ?? 0))" + (m.gapSummary.map { "\n  WARNING: \($0); the transcript may be incomplete" } ?? "")
            }.joined(separator: "\n")
        case "get_call":
            let all = meetings()
            guard let m = (a["id"] as? String).flatMap({ id in all.first { $0.id.uuidString.caseInsensitiveCompare(id) == .orderedSame } }) ?? (a["id"] == nil ? all.first : nil)
            else { return all.isEmpty ? "No calls recorded yet." : "No call with that id. Use list_calls." }
            var lines = m.lines
            if let n = number(a["last_minutes"]), let end = lines.map(\.last).max() { lines = lines.filter { $0.last >= end - n * 60 } }
            var out = "# \(m.title)\n\(date(m.start)) · \(clock(m.duration))"
            out += " · started \(iso(m.start))" + (m.end.map { ", ended \(iso($0))" } ?? "")
            if let app = m.app { out += " · \(app)" }
            out += m.end == nil ? " · still recording, the latest lines may be rough drafts\n" : "\n"
            if let who = m.invited, !who.isEmpty { out += "Invited (from the calendar): \(who.joined(separator: ", "))\n" }
            if CallNaming.source(m) == .app { out += "This call has no real title yet. Once you know who it was with and what it was about, name it with rename_call.\n" }
            if m.end != nil, CallNaming.source(m) == .app || m.invited == nil {
                out += "If you can read the user's calendar (a Google Calendar or Outlook connector), find the event at the start time above: name the call with rename_call and pass the other people invited to set_invited.\n"
            }
            if m.speakerKeys.contains(where: m.guessed) { out += "Names ending in ? are guesses (from the voice, or from a one-to-one invite).\n" }
            if let g = m.gapSummary { out += "Warning: \(g). The transcript may be missing those parts; retranscribe_call can fill them from the saved audio (ask the user first).\n" }
            if let r = m.rerunSummary { out += r + "\n" }
            if lines.contains(where: { $0.doubts?.contains(where: \.important) == true }) {
                out += "Lines marked [check: …] have a name or number the speech engines weren't sure of; treat those words as uncertain.\n"
            }
            if m.marks?.isEmpty == false { out += "Lines starting FLAGGED are moments the user marked as important during the call.\n" }
            out += "\n"
            var flags = (m.marks ?? []).filter { f in lines.first.map { f.t >= $0.t - 60 } ?? true }.sorted { $0.t < $1.t }
            var rows: [String] = []
            for l in lines {
                while let f = flags.first, f.t <= l.t { rows.append("[\(clock(f.t))] FLAGGED by the user\(f.note.map { ": " + $0 } ?? "")"); flags.removeFirst() }
                let checks = (l.doubts ?? []).filter(\.important).map { d in
                    "[check: \"\(d.said)\"" + (d.alt.map { $0.isEmpty ? "" : (d.hint == true ? ", maybe the name \"\($0)\"" : ", or \"\($0)\"") } ?? "") + "]"
                }
                rows.append("[\(clock(l.t))] \(label(m, l.key)): \(l.text)" + (checks.isEmpty ? "" : " " + checks.joined(separator: " ")))
            }
            rows += flags.map { f in "[\(clock(f.t))] FLAGGED by the user\(f.note.map { ": " + $0 } ?? "")" }
            out += lines.isEmpty ? "(No lines yet.)" : rows.joined(separator: "\n")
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
        case "rename_call":
            guard let raw = a["id"] as? String, let m = meetings().first(where: { $0.id.uuidString.caseInsensitiveCompare(raw) == .orderedSame }) else { return "No call with that id. Use list_calls." }
            guard let title = (a["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return "Give a title." }
            var c = URLComponents(); c.scheme = "chinwag"; c.host = "rename"
            c.queryItems = [URLQueryItem(name: "id", value: m.id.uuidString), URLQueryItem(name: "title", value: title)]
            guard let url = c.url else { return nil }
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = ["-g", url.absoluteString]
            do { try p.run(); p.waitUntilExit() } catch { return "Couldn't reach the Chinwag app: \(error.localizedDescription)" }
            return "Renamed \"\(m.title)\" to \"\(title)\"" + (CallNaming.source(m) == .you ? ". Its old title was one the user typed." : ".")
        case "set_invited":
            guard let raw = a["id"] as? String, let m = meetings().first(where: { $0.id.uuidString.caseInsensitiveCompare(raw) == .orderedSame }) else { return "No call with that id. Use list_calls." }
            let people = ((a["people"] as? [Any]) ?? []).compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            var c = URLComponents(); c.scheme = "chinwag"; c.host = "invited"
            c.queryItems = [URLQueryItem(name: "id", value: m.id.uuidString)] + people.prefix(50).map { URLQueryItem(name: "p", value: $0) }
            guard let url = c.url, open(url) else { return "Couldn't reach the Chinwag app." }
            if people.isEmpty { return "Cleared the invite list for \"\(m.title)\"." }
            return "Saved \(people.count) \(people.count == 1 ? "person" : "people") invited to \"\(m.title)\"." + (people.count == 1 && m.names?["Them"] == nil ? " Chinwag now shows the other side as \(people[0])? for the user to confirm." : "")
        case "name_speaker":
            guard let raw = a["id"] as? String, let m = meetings().first(where: { $0.id.uuidString.caseInsensitiveCompare(raw) == .orderedSame }) else { return "No call with that id. Use list_calls." }
            guard let who = (a["speaker"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !who.isEmpty,
                  let name = (a["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return "Give speaker and name." }
            let bare = who.hasSuffix("?") ? String(who.dropLast()) : who
            guard let key = m.speakerKeys.first(where: { k in
                [k, m.name(k), label(m, k)].contains { $0.caseInsensitiveCompare(bare) == .orderedSame || $0.caseInsensitiveCompare(who) == .orderedSame }
                    || (k.hasPrefix("S") && "speaker \(k.dropFirst())" == bare.lowercased())
            }) else { return "No speaker \"\(who)\" in that call. Speakers: \(m.speakerKeys.map { label(m, $0) }.joined(separator: ", "))." }
            var c = URLComponents(); c.scheme = "chinwag"; c.host = "name-speaker"
            c.queryItems = [URLQueryItem(name: "id", value: m.id.uuidString), URLQueryItem(name: "key", value: key), URLQueryItem(name: "name", value: name)]
            guard let url = c.url, open(url) else { return "Couldn't reach the Chinwag app." }
            return "Named \(label(m, key)) as \(name) in \"\(m.title)\"."
        case "save_note":
            let all = meetings()
            guard let m = (a["id"] as? String).flatMap({ id in all.first { $0.id.uuidString.caseInsensitiveCompare(id) == .orderedSame } }) ?? (a["id"] == nil ? all.first : nil)
            else { return "No call with that id. Use list_calls." }
            guard let kind = (a["kind"] as? String)?.lowercased(), CallNote.kinds.contains(kind) else { return "kind must be one of: \(CallNote.kinds.joined(separator: ", "))." }
            guard let text = (a["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
                  let quote = (a["quote"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !quote.isEmpty else { return "Give text and quote." }
            let existing = Notes.all()
            if let r = a["replaces"] as? String, !existing.contains(where: { $0.id == r }) { return "No note \(r) to replace. Use list_notes for ids." }
            guard let found = Notes.find(quote, in: m) else {
                return "Not saved: that quote isn't in the transcript of \"\(m.title)\". Copy the exact words from get_call (a few words from one line is enough)."
            }
            if let dup = existing.first(where: { $0.call == m.id && $0.kind == kind && abs($0.t - found.line.t) < 1 && $0.text.caseInsensitiveCompare(text) == .orderedSame }) {
                return "Already saved as \(dup.id)."
            }
            func clean(_ v: Any?) -> String? { (v as? String).flatMap { let t = $0.trimmingCharacters(in: .whitespaces); return t.isEmpty ? nil : t } }
            let n = CallNote(id: Notes.newID(), call: m.id, kind: kind, text: text, quote: found.words, t: found.line.t, who: m.name(found.line.key),
                             owner: clean(a["owner"]), due: clean(a["due"]), replaces: clean(a["replaces"]), created: Date(), by: client)
            do { try Notes.append(n) } catch { return "Couldn't save the note: \(error.localizedDescription)" }
            return "Saved \(n.id): \(kind) at \(clock(n.t)) (\(n.who))" + (found.exact ? "." : ", matched to the closest words in the transcript: \"\(found.words)\".")
        case "list_notes":
            var notes = Notes.all()
            let replaced = Notes.replaced(notes)
            let calls = Dictionary(meetings().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            if let raw = a["id"] as? String, let id = UUID(uuidString: raw) { notes = notes.filter { $0.call == id } }
            if let k = (a["kind"] as? String)?.lowercased() { notes = notes.filter { $0.kind == k } }
            if (a["include_replaced"] as? Bool) != true { notes = notes.filter { replaced[$0.id] == nil } }
            let words = ((a["query"] as? String) ?? "").lowercased().split(separator: " ").map(String.init)
            if !words.isEmpty {
                notes = notes.filter { n in
                    let hay = [n.text, n.quote, n.owner ?? "", n.who, calls[n.call]?.title ?? ""].joined(separator: " ").lowercased()
                    return words.allSatisfy { hay.contains($0) }
                }
            }
            notes.sort { (calls[$0.call]?.start ?? .distantPast, -$0.t) > (calls[$1.call]?.start ?? .distantPast, -$1.t) }
            notes = Array(notes.prefix(int(a["limit"]) ?? 50))
            if notes.isEmpty { return "No notes found." }
            return notes.map { n in
                let call = calls[n.call].map { "\"\($0.title)\" \(date($0.start))" } ?? "a deleted call"
                var s = "- \(n.id) [\(n.kind)] \(n.text)"
                if let o = n.owner { s += " (owner: \(o))" }
                if let d = n.due { s += " (due: \(d))" }
                if let r = replaced[n.id] { s += " (REPLACED by \(r))" }
                if let old = n.replaces { s += " (updates \(old))" }
                return s + "\n  \"\(n.quote)\": \(n.who) at \(clock(n.t)) in \(call), call id \(n.call.uuidString)"
            }.joined(separator: "\n")
        case "remove_note":
            guard let raw = a["note_id"] as? String, let n = Notes.all().first(where: { $0.id == raw }) else { return "No note with that id. Use list_notes." }
            var gone = n; gone.removed = true; gone.created = Date()
            do { try Notes.append(gone) } catch { return "Couldn't remove it: \(error.localizedDescription)" }
            return "Removed \(n.id)."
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
    /// Exact time with the Mac's time zone, for finding the call's calendar event.
    static func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter(); f.timeZone = .current; f.formatOptions = [.withInternetDateTime]
        return f.string(from: d)
    }
    /// Hands a chinwag:// request to the app (the connector is a separate process).
    static func open(_ url: URL) -> Bool {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = ["-g", url.absoluteString]
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus == 0 } catch { return false }
    }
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
