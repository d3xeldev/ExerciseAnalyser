import Foundation

enum StudyStoreError: LocalizedError {
    case unsupportedSchema
    case invalidResponse
    case expiredPrompt

    var errorDescription: String? {
        switch self {
        case .unsupportedSchema: "The saved study data uses an unsupported version. It has not been overwritten."
        case .invalidResponse: "This invitation is no longer available."
        case .expiredPrompt: "This invitation has expired. Check for a fresh opportunity."
        }
    }
}

// All callers serialize mutations on the main actor in the watch app.
// Write-before-publish ensures a failed save cannot silently lose a response.
nonisolated final class StudyStore {
    private(set) var state: StudyState
    let url: URL
    var sessionID: UUID?
    private var mutationVersion = 0
    private var memoryOnly = false

    private init(state: StudyState, url: URL) {
        self.state = state
        self.url = url
        memoryOnly = true
    }

    @concurrent
    static func loadState(from url: URL) async throws -> StudyState {
        try StudyStore(url: url).state
    }

    static func loaded(_ state: StudyState, url: URL) -> StudyStore {
        let store = StudyStore(state: state, url: url)
        store.memoryOnly = false
        return store
    }
    #if DEBUG
    /// Synthetic history for fresh development installs; never invent Health observations.
    func seedDevelopmentHistory(now: Date = Date(), calendar: Calendar = .current) throws {
        guard state.prompts.isEmpty,
              !state.events.contains(where: { $0.kind == "development_history_seeded" }) else { return }
        let marker = "development_history_seeded"
        let efforts = Effort.allCases
        var days: [[Effort]] = [[], [], efforts, efforts,
                               Array(efforts.shuffled().prefix(2)),
                               Array(efforts.shuffled().prefix(2)), [efforts.randomElement()!]]
        days.shuffle()
        let misses = [0, 0, 1, 2, 3, 4, Int.random(in: 1...3)].shuffled()
        try transaction { state in
            for index in 0..<7 {
                let day = calendar.date(byAdding: .day, value: index - 7, to: calendar.startOfDay(for: now))!
                var outcomes = days[index].map { Optional($0) }
                outcomes += Array<Effort?>(repeating: nil, count: misses[index])
                outcomes.shuffle()
                for (slot, effort) in outcomes.enumerated() {
                    let date = calendar.date(byAdding: .minute, value: 8 * 60 + slot * 90 + Int.random(in: 0...40), to: day)!
                    let options = efforts.map { level in
                        let candidates = Exercise.catalog.filter { $0.effort == level }
                        return ExerciseOption(exercise: candidates.randomElement()!, method: .coldStartRandom,
                            candidateIDs: candidates.map(\.id), preferenceScores: [:], selectionProbability: 1 / Double(candidates.count))
                    }
                    var prompt = ExercisePrompt(id: UUID(), createdAt: date, expiresAt: date.addingTimeInterval(900),
                        context: ContextSnapshot(date: date, localHour: calendar.component(.hour, from: date)),
                        decision: .init(shouldNotify: true, score: 0, reasons: ["Synthetic development history"], availableMinutes: 15),
                        settings: state.settings, policyVersion: marker, method: .coldStartRandom, methodProbability: 1,
                        options: options, status: .expired, scheduledAt: date)
                    if let effort, let option = options.first(where: { $0.exercise.effort == effort }) {
                        prompt.status = .selected
                        prompt.selectedExerciseID = option.id
                        prompt.openedAt = date.addingTimeInterval(30)
                        prompt.respondedAt = date.addingTimeInterval(45)
                        prompt.completedAt = date.addingTimeInterval(45 + Double(option.exercise.minutes * 60))
                    }
                    state.prompts.append(prompt)
                    state.events.append(.init(date: prompt.completedAt ?? prompt.expiresAt,
                        kind: effort == nil ? "expired_no_response" : "completed", promptID: prompt.id,
                        source: "development_seed", detail: "Synthetic test record; no Health or movement evidence."))
                }
            }
            state.events.sort { $0.date < $1.date }
            state.events.append(.init(date: now, kind: marker, source: "development_seed",
                detail: "Seeded seven previous calendar days once for this development install."))
        }
    }
    #endif

    private var settingsJournalURL: URL { url.appendingPathExtension("settings") }

    private struct SettingsCommit: Codable, Sendable {
        let settings: Settings
        let cancelledIDs: [UUID]
        let events: [StudyEvent]
    }

    private func replay(_ commit: SettingsCommit) throws {
        guard let first = commit.events.first, let last = commit.events.last,
              let firstSequence = first.sequence, let lastSequence = last.sequence,
              commit.events.enumerated().allSatisfy({ index, event in
                  event.participantID == state.participantID && event.sequence == firstSequence + index
              }) else { throw StudyStoreError.unsupportedSchema }
        if lastSequence <= state.events.count { return }
        guard firstSequence == state.events.count + 1,
              commit.cancelledIDs.allSatisfy({ id in state.prompts.contains { $0.id == id } }) else {
            throw StudyStoreError.unsupportedSchema
        }
        state.settings = commit.settings
        let cancelled = Set(commit.cancelledIDs)
        for index in state.prompts.indices where cancelled.contains(state.prompts[index].id) {
            state.prompts[index].status = .cancelled
            state.prompts[index].cancelledAt = first.date
        }
        state.events.append(contentsOf: commit.events)
    }

    private var journalURL: URL { url.appendingPathExtension("events.jsonl") }

    init(url: URL) throws {
        self.url = url
        if FileManager.default.fileExists(atPath: url.path) {
            state = try Self.decoder.decode(StudyState.self, from: Data(contentsOf: url, options: .mappedIfSafe))
            guard state.schemaVersion == 1 else { throw StudyStoreError.unsupportedSchema }
        } else {
            state = StudyState()
        }
        // Settings commits are immutable, atomically installed records. Merge them with
        // event journal records by sequence; a completed snapshot makes old records redundant.
        let settingsFiles = FileManager.default.fileExists(atPath: settingsJournalURL.path)
            ? try FileManager.default.contentsOfDirectory(at: settingsJournalURL, includingPropertiesForKeys: nil) : []
        let commits = try settingsFiles.filter { $0.pathExtension == "json" }.map {
            try Self.decoder.decode(SettingsCommit.self, from: Data(contentsOf: $0))
        }.sorted { ($0.events.first?.sequence ?? 0) < ($1.events.first?.sequence ?? 0) }
        var commitIndex = 0
        if FileManager.default.fileExists(atPath: journalURL.path) {
            let reader = try FileHandle(forReadingFrom: journalURL)
            defer { try? reader.close() }
            let length = try reader.seekToEnd()
            try reader.seek(toOffset: 0)
            var validLength = 0
            let decoder = Self.decoder
            // Only a final partial line can be an interrupted append. Complete malformed records fail closed.
            try Self.readLines(reader) { line in
                let event = try decoder.decode(StudyEvent.self, from: line)
                guard let sequence = event.sequence, sequence > 0, event.participantID == state.participantID else { throw StudyStoreError.unsupportedSchema }
                while commitIndex < commits.count, (commits[commitIndex].events.first?.sequence ?? 0) < sequence {
                    try replay(commits[commitIndex])
                    commitIndex += 1
                }
                if sequence > state.events.count {
                    guard sequence == state.events.count + 1 else {
                        throw StudyStoreError.unsupportedSchema
                    }
                    if let session = event.exerciseSession {
                        guard let index = state.prompts.firstIndex(where: { $0.id == event.promptID }) else {
                            throw StudyStoreError.unsupportedSchema
                        }
                        state.prompts[index].exerciseSession = session
                    }
                    state.events.append(event)
        mutationVersion += 1
                }
                validLength += line.count + 1
            }
            if validLength < length {
                let handle = try FileHandle(forWritingTo: journalURL)
                defer { try? handle.close() }
                try handle.truncate(atOffset: UInt64(validLength))
            }
        }
        for commit in commits.dropFirst(commitIndex) { try replay(commit) }
    }

    private static func readLines(_ handle: FileHandle, consume: (Data) throws -> Void) throws {
        var pending = Data()
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            pending.append(chunk)
            while let newline = pending.firstIndex(of: 10) {
                try autoreleasepool { try consume(Data(pending[..<newline])) }
                pending.removeSubrange(...newline)
            }
        }
        // An unterminated tail is an interrupted append, never a committed record.
    }

    func appendEvent(_ original: StudyEvent) throws {
        let promptIndex = state.prompts.firstIndex(where: { $0.id == original.promptID })
        if original.exerciseSession != nil, promptIndex == nil { throw StudyStoreError.invalidResponse }
        // Establish the installation identity before the first journal entry.
        if !FileManager.default.fileExists(atPath: url.path) { try transaction { _ in } }
        var event = original
        event.sequence = state.events.count + 1
        event.participantID = state.participantID
        if event.sessionID == nil { event.sessionID = sessionID }
        if event.settings == nil { event.settings = state.settings }
        var data = try Self.encoder.encode(event)
        data.append(10)
        if !FileManager.default.fileExists(atPath: journalURL.path) {
            #if os(watchOS) || os(iOS)
            try Data().write(to: journalURL, options: .completeFileProtectionUntilFirstUserAuthentication)
            #else
            try Data().write(to: journalURL)
            #endif
        }
        let handle = try FileHandle(forWritingTo: journalURL)
        defer { try? handle.close() }
        let offset = try handle.seekToEnd()
        do { try handle.write(contentsOf: data) }
        catch { try? handle.truncate(atOffset: offset); throw error }
        state.events.append(event)
        mutationVersion += 1
        if let session = event.exerciseSession, let promptIndex {
            state.prompts[promptIndex].exerciseSession = session
        }
    }

    func saveSession(_ session: ExerciseSession, promptID: UUID, kind: String, at date: Date = Date()) throws {
        guard let prompt = state.prompts.first(where: { $0.id == promptID }) else { throw StudyStoreError.invalidResponse }
        // Timer transitions append one durable record instead of encoding the entire study history.
        // Replay restores the session and event together; failed writes publish neither.
        try appendEvent(.init(date: date, kind: kind, promptID: promptID,
                              exerciseID: prompt.selectedExerciseID, source: "timer", exerciseSession: session))
    }

    nonisolated static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        let format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(format.format(date))
        }
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let wholeSeconds = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            if let date = try? fractional.parse(value) { return date }
            guard let date = try? wholeSeconds.parse(value) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO 8601 timestamp")
            }
            return date
        }
        return decoder
    }

    func transaction(_ change: (inout StudyState) throws -> Void) throws {
        var next = state
        try change(&next)
        for index in state.events.count..<next.events.count {
            next.events[index].sequence = index + 1
            next.events[index].participantID = next.participantID
            if next.events[index].sessionID == nil { next.events[index].sessionID = sessionID }
            if next.events[index].settings == nil { next.events[index].settings = next.settings }
        }
        if !memoryOnly {
            let temporary = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".pending")
            defer { try? FileManager.default.removeItem(at: temporary) }
            try Self.writeSnapshot(next, to: temporary)
            try commit(temporary)
        }
        state = next
        mutationVersion += 1
        // The snapshot is committed first. Replay skips its sequence numbers if cleanup is interrupted.
        // Remove atomically instead of truncating a file that could contain a partially written line.
        if !memoryOnly {
            try? FileManager.default.removeItem(at: journalURL)
            try? FileManager.default.removeItem(at: settingsJournalURL)
        }
    }

    private func commit(_ temporary: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
    }

    // Operations may be retried after an incoming journal event. Keep them free of external side effects.
    @MainActor
    func perform<T>(_ operation: (StudyStore) throws -> T) async throws -> T {
        while true {
            try Task.checkCancellation()
            let version = mutationVersion
            let draft = StudyStore(state: state, url: url)
            draft.sessionID = sessionID
            let result = try operation(draft)
            guard draft.mutationVersion > 0 else { return result }
            let temporary = try await Self.prepareSnapshot(draft.state, beside: url)
            defer { try? FileManager.default.removeItem(at: temporary) }
            try Task.checkCancellation()
            guard version == mutationVersion else { continue }
            try commit(temporary)
            state = draft.state
            mutationVersion += 1
            try? FileManager.default.removeItem(at: journalURL)
            try? FileManager.default.removeItem(at: settingsJournalURL)
            return result
        }
    }

    @MainActor
    func saveSettings(_ settings: Settings, at date: Date = Date()) async throws {
        // A new installation must establish its identity before replayable records exist.
        if !FileManager.default.fileExists(atPath: url.path) {
            try await perform { try $0.transaction { _ in } }
        }
        while true {
            try Task.checkCancellation()
            let version = mutationVersion
            let cancelledIDs = state.prompts.filter { [.prepared, .scheduled].contains($0.status) }.map(\.id)
            let prepared = try await Self.prepareSettings(settings, cancelledIDs: cancelledIDs,
                firstSequence: state.events.count + 1, participantID: state.participantID,
                sessionID: sessionID, date: date, beside: url)
            defer { try? FileManager.default.removeItem(at: prepared.url) }
            try Task.checkCancellation()
            guard version == mutationVersion else { continue }
            // Only the small atomic installation and state publication run on the UI actor.
            try FileManager.default.moveItem(at: prepared.url,
                to: settingsJournalURL.appendingPathComponent(UUID().uuidString + ".json"))
            try replay(prepared.commit)
            mutationVersion += 1
            return
        }
    }

    @concurrent
    private static func prepareSettings(_ settings: Settings, cancelledIDs: [UUID], firstSequence: Int,
                                        participantID: UUID, sessionID: UUID?, date: Date, beside url: URL) async throws -> (url: URL, commit: SettingsCommit) {
        let encoder = Self.encoder
        var events = [StudyEvent(date: date, kind: "settings_changed", source: "app",
            detail: String(decoding: try encoder.encode(settings), as: UTF8.self))]
        events += cancelledIDs.map { .init(date: date, kind: "cancelled_settings_changed", promptID: $0, source: "app") }
        for index in events.indices {
            events[index].sequence = firstSequence + index
            events[index].participantID = participantID
            events[index].sessionID = sessionID
            events[index].settings = settings
        }
        let commit = SettingsCommit(settings: settings, cancelledIDs: cancelledIDs, events: events)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".pending")
        do {
            try FileManager.default.createDirectory(at: url.appendingPathExtension("settings"), withIntermediateDirectories: true)
            let data = try encoder.encode(commit)
            #if os(watchOS) || os(iOS)
            try data.write(to: temporary, options: .completeFileProtectionUntilFirstUserAuthentication)
            #else
            try data.write(to: temporary)
            #endif
            return (temporary, commit)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    @MainActor
    func appendManualPrompt(_ prompt: ExercisePrompt) async throws {
        try await perform { draft in
            try draft.transaction {
                $0.prompts.append(prompt)
                $0.events.append(.init(date: prompt.createdAt, kind: "manual_intervention", promptID: prompt.id, source: "app"))
            }
        }
    }

    // Encode one record at a time, bounding encoder scratch memory independently of history size.
    nonisolated private static func writeSnapshot(_ state: StudyState, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(watchOS) || os(iOS)
        try Data().write(to: url, options: .completeFileProtectionUntilFirstUserAuthentication)
        #else
        try Data().write(to: url)
        #endif
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        let encoder = Self.encoder
        func write(_ text: String) throws { try handle.write(contentsOf: Data(text.utf8)) }
        try write("{\"schemaVersion\":\(state.schemaVersion),\"participantID\":")
        try handle.write(contentsOf: encoder.encode(state.participantID))
        try write(",\"settings\":")
        try handle.write(contentsOf: encoder.encode(state.settings))
        try write(",\"prompts\":[")
        for (index, prompt) in state.prompts.enumerated() {
            if index > 0 { try write(",") }
            try autoreleasepool { try handle.write(contentsOf: encoder.encode(prompt)) }
        }
        try write("],\"events\":[")
        for (index, event) in state.events.enumerated() {
            if index > 0 { try write(",") }
            try autoreleasepool { try handle.write(contentsOf: encoder.encode(event)) }
        }
        try write("]}")
    }

    @concurrent
    nonisolated private static func prepareSnapshot(_ state: StudyState, beside url: URL) async throws -> URL {
        let temporaryURL = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".pending")
        do {
            try writeSnapshot(state, to: temporaryURL)
            return temporaryURL
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
    }

    @discardableResult
    func respond(promptID: UUID, exerciseID: String?, source: String, at now: Date) throws -> Bool {
        guard let index = state.prompts.firstIndex(where: { $0.id == promptID }) else { throw StudyStoreError.invalidResponse }
        let prompt = state.prompts[index]
        guard [.scheduled, .prepared].contains(prompt.status) else {
            try transaction { state in
                state.events.append(.init(date: now, kind: "response_ignored", promptID: promptID, exerciseID: exerciseID,
                                          source: source, detail: "Invitation already has status \(prompt.status.rawValue)."))
            }
            return false
        }
        guard prompt.expiresAt > now else { throw StudyStoreError.expiredPrompt }
        guard (prompt.snoozedUntil ?? prompt.plannedFor ?? prompt.createdAt) <= now else { throw StudyStoreError.invalidResponse }
        if let exerciseID, !prompt.options.contains(where: { $0.id == exerciseID }) { throw StudyStoreError.invalidResponse }
        try transaction { state in
            if source == "notification", state.prompts[index].scheduledAt == nil {
                state.prompts[index].scheduledAt = prompt.createdAt
                state.events.append(.init(date: now, kind: "schedule_evidence_from_response", promptID: promptID, source: source,
                                          detail: "Response proves the request existed. Original scheduling timestamp was not saved; createdAt is used as a proxy."))
            }
            state.prompts[index].status = exerciseID == nil ? .dismissed : .selected
            state.prompts[index].selectedExerciseID = exerciseID
            state.prompts[index].respondedAt = now
            state.events.append(.init(date: now, kind: exerciseID == nil ? "dismissed" : "selected", promptID: promptID,
                                      exerciseID: exerciseID, source: source))
        }
        return true
    }

    func reselect(promptID: UUID, exerciseID: String, at now: Date) throws {
        guard let index = state.prompts.firstIndex(where: { $0.id == promptID }),
              state.prompts[index].isActive(at: now),
              state.prompts[index].options.contains(where: { $0.id == exerciseID }) else { throw StudyStoreError.invalidResponse }
        try transaction { state in
            let previous = state.prompts[index].selectedExerciseID
            state.prompts[index].selectedExerciseID = exerciseID
            state.prompts[index].exerciseSession = nil
            state.prompts[index].respondedAt = now
            // An explicit new selection starts a new window; simply reopening does not.
            state.events.append(.init(date: now, kind: "exercise_reselected", promptID: promptID, exerciseID: exerciseID,
                                      source: "app", attributes: ["previousExerciseID": previous ?? ""]))
        }
    }

    func expire(at now: Date) throws {
        guard state.prompts.contains(where: { ([.scheduled, .prepared].contains($0.status) && $0.expiresAt <= now) || $0.shouldIgnore(at: now) }) else { return }
        try transaction { state in
            for index in state.prompts.indices where state.prompts[index].shouldIgnore(at: now) {
                state.prompts[index].status = state.prompts[index].isManual ? .cancelled : .ignored
                guard !state.prompts[index].isManual else { continue }
                state.events.append(.init(date: now, kind: "ignored_break", promptID: state.prompts[index].id,
                                          source: "reconciliation", detail: "Ten-minute feedback window elapsed without completion or abandonment.",
                                          attributes: ["ignoredAt": String(state.prompts[index].activeUntil.timeIntervalSince1970)]))
            }
            for index in state.prompts.indices where [.scheduled, .prepared].contains(state.prompts[index].status) && state.prompts[index].expiresAt <= now {
                let prompt = state.prompts[index]
                state.prompts[index].status = prompt.isManual ? .cancelled : (prompt.openedAt == nil ? .expired : .ignored)
                guard !prompt.isManual else { continue }
                state.events.append(.init(date: now, kind: prompt.openedAt == nil ? "expired_no_response" : "ignored_break", promptID: prompt.id, source: "reconciliation",
                                          detail: prompt.openedAt == nil ? "No response recorded before expiry; delivery is unknown." : "Opened invitation expired without a response."))
            }
        }
    }

    func leaveInvitation(promptID: UUID, at now: Date) throws {
        guard let index = state.prompts.firstIndex(where: { $0.id == promptID }),
              [.prepared, .scheduled, .selected].contains(state.prompts[index].status),
              state.prompts[index].completedAt == nil, state.prompts[index].abandonedAt == nil else { return }
        try transaction { state in
            let manual = state.prompts[index].isManual
            state.prompts[index].status = manual ? .cancelled : .ignored
            state.prompts[index].exerciseSession?.pause(at: now)
            if !manual {
                state.events.append(.init(date: now, kind: "ignored_break", promptID: promptID, source: "app",
                                          detail: "User confirmed leaving effort selection."))
            }
        }
    }

    func finish(promptID: UUID, completed: Bool, at now: Date, session: ExerciseSession? = nil) throws {
        guard let index = state.prompts.firstIndex(where: { $0.id == promptID }), state.prompts[index].status == .selected,
              state.prompts[index].completedAt == nil, state.prompts[index].abandonedAt == nil else { return }
        try transaction { state in
            if let session { state.prompts[index].exerciseSession = session }
            if completed { state.prompts[index].completedAt = now } else { state.prompts[index].abandonedAt = now }
            state.events.append(.init(date: now, kind: completed ? "completed_self_report" : "abandoned", promptID: promptID,
                                      exerciseID: state.prompts[index].selectedExerciseID, source: "app"))
        }
    }

    @concurrent
    static func exportState(_ state: StudyState, to directory: URL) async throws -> [URL] {
        try StudyStore(state: state, url: directory.appendingPathComponent("unused")).export(to: directory)
    }

    func export(to directory: URL) throws -> [URL] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let json = directory.appendingPathComponent("exercise-study.json")
        let csv = directory.appendingPathComponent("exercise-choices.csv")
        try Self.writeSnapshot(state, to: json)
        let header = "participant_id,prompt_id,created_at,policy,method,method_probability,slate_assignment_probability,randomization_seed,effort,exercise_id,option_probability,selected,status,responded_at,completed_at,abandoned_at,opportunity_score,response_latency_seconds,planned_for,delivery_reason,notification_requested_at,cancelled_at"
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var rows = [header]
        for prompt in state.prompts {
            for option in prompt.options {
                let values = [state.participantID.uuidString, prompt.id.uuidString, formatter.string(from: prompt.createdAt),
                              prompt.policyVersion, option.method.rawValue, String(prompt.methodProbability), String(prompt.slateAssignmentProbability),
                              prompt.randomizationSeed ?? "", option.exercise.effort.rawValue,
                              option.id, String(option.selectionProbability), String(prompt.selectedExerciseID == option.id), prompt.status.rawValue,
                              prompt.respondedAt.map(formatter.string) ?? "", prompt.completedAt.map(formatter.string) ?? "",
                              prompt.abandonedAt.map(formatter.string) ?? "", String(prompt.decision.score),
                              prompt.respondedAt.map { String($0.timeIntervalSince(prompt.notificationDate ?? prompt.createdAt)) } ?? "",
                              prompt.plannedFor.map(formatter.string) ?? "", prompt.deliveryReason ?? "immediate_opportunity",
                              prompt.scheduledAt.map(formatter.string) ?? "", prompt.cancelledAt.map(formatter.string) ?? ""]
                rows.append(values.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: ","))
            }
        }
        try (rows.joined(separator: "\n") + "\n").write(to: csv, atomically: true, encoding: .utf8)
        let eventsURL = directory.appendingPathComponent("exercise-events.jsonl")
        try Data().write(to: eventsURL)
        let eventHandle = try FileHandle(forWritingTo: eventsURL)
        defer { try? eventHandle.close() }
        let encoder = Self.encoder
        for event in state.events {
            try autoreleasepool {
                var data = try encoder.encode(event)
                data.append(10)
                try eventHandle.write(contentsOf: data)
            }
        }
        return [json, csv, eventsURL]
    }
}
