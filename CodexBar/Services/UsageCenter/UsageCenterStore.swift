import Foundation
import SQLite3

nonisolated struct UsageCenterError: LocalizedError {
    let message: String
    var errorDescription: String? {
        message
    }
}

private nonisolated enum UsageSQLValue {
    case null
    case text(String)
    case integer(Int64)
    case real(Double)
}

actor UsageCenterStore {
    private let directory: URL
    private var database: OpaquePointer?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var dashboards: [UsageFilter: UsageDashboard] = [:]
    private var dashboardOrder: [UsageFilter] = []
    private var cachedDailyValues: (filter: UsageFilter, days: [UsageValueDay])?
    private lazy var dailyPrices = UsageDailyPrices(bundle: Bundle(for: UsageCenterStore.self))
    private var cacheDay = ""
    private(set) var cacheGeneration: UInt = 0
    private var cachedMenu: (localOnly: Bool, results: [UsageMenuScope: UsageDashboard])?
    // 命中缓存和同步写入不必排在长查询之后, 两类查询各自串行
    private lazy var detailReader = UsageCenterStore(directory: directory)
    private lazy var valuationReader = UsageCenterStore(directory: directory)
    private lazy var summaryReader = UsageCenterStore(directory: directory)
    private var externalVersion: Int32 = -1

    init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CodexBar-yatotm/UsageCenter", isDirectory: true)
    }

    /// 只读连接在同一个 WAL 快照中检查去重条件和聚合, 所有临时表随连接销毁
    private func withSnapshot<T>(_ body: () throws -> T) throws -> T {
        try Task.checkCancellation()
        let path = directory.appendingPathComponent("center-v1.sqlite").path
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            throw UsageCenterError(message: "无法读取用量数据库")
        }
        database = db
        defer {
            database = nil
            sqlite3_close(db)
        }
        sqlite3_busy_timeout(db, 2000)
        sqlite3_progress_handler(db, 10000, { _ in Task<Never, Never>.isCancelled ? 1 : 0 }, nil)
        try execute("PRAGMA temp_store=MEMORY")
        try execute("BEGIN")
        return try body()
    }

    private func connect() throws -> OpaquePointer {
        if let database {
            return database
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let path = directory.appendingPathComponent("center-v1.sqlite").path
        var connection: OpaquePointer?
        guard sqlite3_open(path, &connection) == SQLITE_OK, let connection else {
            if let connection {
                sqlite3_close(connection)
            }
            throw UsageCenterError(message: "无法打开用量数据库")
        }
        var versionQuery: OpaquePointer?
        let prepared = sqlite3_prepare_v2(connection, "PRAGMA user_version", -1, &versionQuery, nil)
        let version: Int32? = if prepared == SQLITE_OK, let versionQuery, sqlite3_step(versionQuery) == SQLITE_ROW {
            sqlite3_column_int(versionQuery, 0)
        } else {
            nil
        }
        sqlite3_finalize(versionQuery)
        guard let version, (0 ... 1).contains(version) else {
            sqlite3_close(connection)
            throw UsageCenterError(message: "用量数据库版本不受支持, 已保留原文件")
        }
        database = connection
        var ready = false
        defer {
            if !ready {
                sqlite3_close(connection)
                database = nil
            }
        }
        sqlite3_busy_timeout(connection, 2000)
        try migrateSourcesTableIfNeeded(connection: connection, dbPath: path)
        try migrateRecordsTableIfNeeded(connection: connection)
        let schema = """
        PRAGMA journal_mode=WAL;
        PRAGMA temp_store=MEMORY;
        PRAGMA user_version=1;
        CREATE TABLE IF NOT EXISTS sources (
            id TEXT PRIMARY KEY, payload TEXT NOT NULL, name TEXT NOT NULL, auth TEXT NOT NULL,
            enabled INTEGER NOT NULL, codex INTEGER NOT NULL, claude INTEGER NOT NULL,
            gemini INTEGER NOT NULL DEFAULT 0, gemini_plan TEXT NOT NULL DEFAULT '', additional_dirs TEXT,
            epoch TEXT NOT NULL DEFAULT '', cursor INTEGER NOT NULL DEFAULT 0,
            collected REAL NOT NULL DEFAULT 0, warnings TEXT NOT NULL DEFAULT '[]', quotas TEXT NOT NULL DEFAULT '[]');
        CREATE TABLE IF NOT EXISTS hub_state (key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS records (
            source TEXT NOT NULL, id TEXT NOT NULL, provider TEXT NOT NULL, auth TEXT NOT NULL,
            day TEXT NOT NULL, session TEXT NOT NULL, model TEXT NOT NULL, project TEXT NOT NULL,
            kind TEXT NOT NULL, state TEXT NOT NULL, observed REAL NOT NULL,
            input INTEGER NOT NULL, output INTEGER NOT NULL, cacheRead INTEGER NOT NULL,
            cacheWrite INTEGER NOT NULL, reasoning INTEGER NOT NULL, turns INTEGER NOT NULL,
            tools INTEGER NOT NULL, permissions INTEGER NOT NULL, compactions INTEGER NOT NULL,
            subagents INTEGER NOT NULL, durationMs INTEGER NOT NULL,
            cacheWrite1h INTEGER NOT NULL DEFAULT 0, cacheWrite1hKnown INTEGER NOT NULL DEFAULT 0,
            requestInputTokens INTEGER, subscriptionEligible INTEGER NOT NULL DEFAULT 1, speed TEXT, PRIMARY KEY(source, id));
        CREATE INDEX IF NOT EXISTS usage_day ON records(day);
        CREATE INDEX IF NOT EXISTS usage_identity ON records(id);
        """
        guard sqlite3_exec(connection, schema, nil, nil, nil) == SQLITE_OK else {
            throw UsageCenterError(message: "用量数据库结构不可用, 已保留原文件")
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        ready = true
        return connection
    }

    private func migrateSourcesTableIfNeeded(connection: OpaquePointer, dbPath: String) throws {
        var columns = Set<String>()
        do {
            let info = try statement("PRAGMA table_info(sources)")
            defer { sqlite3_finalize(info) }
            while try nextRow(info) {
                columns.insert(string(info, 1))
            }
        }
        guard !columns.isEmpty else { return }
        if !columns.contains("gemini") {
            let backupPath = directory.appendingPathComponent("center-v1.backup.sqlite").path
            if FileManager.default.fileExists(atPath: dbPath), !FileManager.default.fileExists(atPath: backupPath) {
                try? FileManager.default.copyItem(atPath: dbPath, toPath: backupPath)
            }
            _ = sqlite3_exec(connection, "ALTER TABLE sources ADD COLUMN gemini INTEGER NOT NULL DEFAULT 0;", nil, nil, nil)
        }
        if !columns.contains("additional_dirs"), sqlite3_exec(connection, "ALTER TABLE sources ADD COLUMN additional_dirs TEXT", nil, nil, nil) != SQLITE_OK {
            // 另一个进程可在读取表结构之后先完成升级
            let verify = try statement("SELECT additional_dirs FROM sources LIMIT 0")
            sqlite3_finalize(verify)
        }
        if !columns.contains("gemini_plan") {
            _ = sqlite3_exec(connection, "ALTER TABLE sources ADD COLUMN gemini_plan TEXT NOT NULL DEFAULT '';", nil, nil, nil)
        }
    }

    private func migrateRecordsTableIfNeeded(connection: OpaquePointer) throws {
        var tableCheck: OpaquePointer?
        defer { sqlite3_finalize(tableCheck) }
        guard sqlite3_prepare_v2(
            connection,
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='records'",
            -1,
            &tableCheck,
            nil
        ) == SQLITE_OK, sqlite3_step(tableCheck) == SQLITE_ROW else {
            return
        }
        var infoQuery: OpaquePointer?
        defer { sqlite3_finalize(infoQuery) }
        guard sqlite3_prepare_v2(connection, "PRAGMA table_info(records)", -1, &infoQuery, nil) == SQLITE_OK else {
            return
        }
        var columns = Set<String>()
        while sqlite3_step(infoQuery) == SQLITE_ROW {
            if let raw = sqlite3_column_text(infoQuery, 1) {
                columns.insert(String(cString: raw))
            }
        }
        if !columns.contains("subscriptionEligible"),
           sqlite3_exec(connection, "ALTER TABLE records ADD COLUMN subscriptionEligible INTEGER NOT NULL DEFAULT 1", nil, nil, nil) != SQLITE_OK {
            let verify = try statement("SELECT subscriptionEligible FROM records LIMIT 0")
            sqlite3_finalize(verify)
        }
        if !columns.contains("cacheWrite1h") {
            _ = sqlite3_exec(connection, "ALTER TABLE records ADD COLUMN cacheWrite1h INTEGER NOT NULL DEFAULT 0;", nil, nil, nil)
        }
        if !columns.contains("cacheWrite1hKnown"),
           sqlite3_exec(connection, "ALTER TABLE records ADD COLUMN cacheWrite1hKnown INTEGER NOT NULL DEFAULT 0", nil, nil, nil) != SQLITE_OK {
            let verify = try statement("SELECT cacheWrite1hKnown FROM records LIMIT 0")
            sqlite3_finalize(verify)
        }
        if !columns.contains("requestInputTokens"),
           sqlite3_exec(connection, "ALTER TABLE records ADD COLUMN requestInputTokens INTEGER", nil, nil, nil) != SQLITE_OK {
            let verify = try statement("SELECT requestInputTokens FROM records LIMIT 0")
            sqlite3_finalize(verify)
        }
        if !columns.contains("speed"), sqlite3_exec(connection, "ALTER TABLE records ADD COLUMN speed TEXT", nil, nil, nil) != SQLITE_OK {
            let verify = try statement("SELECT speed FROM records LIMIT 0")
            sqlite3_finalize(verify)
        }
    }

    private func statement(_ sql: String, values: [UsageSQLValue] = []) throws -> OpaquePointer {
        let connection = try connect()
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw UsageCenterError(message: "用量数据库查询失败")
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            let result: Int32 = switch value {
            case .null: sqlite3_bind_null(statement, position)
            case let .text(string): sqlite3_bind_text(statement, position, string, -1, transient)
            case let .integer(integer): sqlite3_bind_int64(statement, position, integer)
            case let .real(real): sqlite3_bind_double(statement, position, real)
            }
            guard result == SQLITE_OK else {
                sqlite3_finalize(statement)
                throw UsageCenterError(message: "用量数据库参数无效")
            }
        }
        return statement
    }

    private func execute(_ sql: String, _ values: [UsageSQLValue] = []) throws {
        let query = try statement(sql, values: values)
        defer { sqlite3_finalize(query) }
        guard sqlite3_step(query) == SQLITE_DONE else { throw UsageCenterError(message: "用量数据库写入失败") }
    }

    private func string(_ query: OpaquePointer, _ column: Int32) -> String {
        guard let value = sqlite3_column_text(query, column) else { return "" }
        return String(cString: value)
    }

    private func nextRow(_ query: OpaquePointer) throws -> Bool {
        switch sqlite3_step(query) {
        case SQLITE_ROW: true
        case SQLITE_DONE: false
        default: throw UsageCenterError(message: "统计查询未完成, 已保留上次显示")
        }
    }

    func sources() throws -> [UsageSource] {
        let query = try statement("""
        SELECT s.payload, CASE WHEN s.auth='api' AND s.codex=1 THEN EXISTS(
          SELECT 1 FROM records r WHERE r.source=s.id AND r.provider='codex' AND r.kind='usage' AND r.auth='oauth' AND r.subscriptionEligible=1
        ) ELSE 0 END, s.additional_dirs FROM sources s ORDER BY CASE WHEN s.id='local' THEN 0 ELSE 1 END, s.name
        """)
        defer { sqlite3_finalize(query) }
        var result: [UsageSource] = []
        while try nextRow(query) {
            var source = try decoder.decode(UsageSource.self, from: Data(string(query, 0).utf8))
            source.hasRecordedCodexOAuth = sqlite3_column_int(query, 1) != 0
            if sqlite3_column_type(query, 2) != SQLITE_NULL {
                source.additionalDirectories = try decoder.decode([UsageDataDirectory].self, from: Data(string(query, 2).utf8))
            }
            result.append(source)
        }
        return result
    }

    private func changesStatistics(_ source: UsageSource) throws -> Bool {
        let query = try statement("""
        SELECT 1 FROM sources WHERE id=? AND name=? AND enabled=? AND codex=? AND claude=? AND gemini=?
          AND json_extract(payload,'$.transport')=? AND (auth=? OR json_extract(payload,'$.transport')='probe')
        """, values: [
            .text(source.id), .text(source.name), .integer(source.isEnabled ? 1 : 0),
            .integer(source.includesCodex ? 1 : 0), .integer(source.includesClaude ? 1 : 0), .integer(source.includesGemini ? 1 : 0),
            .text(source.transport.rawValue), .text(source.codexAuthentication.rawValue)
        ])
        defer { sqlite3_finalize(query) }
        return try !nextRow(query)
    }

    func save(_ source: UsageSource, updateDirectories: Bool = true) throws {
        if try changesStatistics(source) {
            clearDashboardCache()
        }
        if let error = source.validationError {
            throw UsageCenterError(message: error)
        }
        let payload = try jsonString(source)
        let directories = updateDirectories ? source.additionalDirectories : nil
        try execute("""
        INSERT INTO sources(id,payload,name,auth,enabled,codex,claude,gemini,additional_dirs) VALUES(?,?,?,?,?,?,?,?,?)
        ON CONFLICT(id) DO UPDATE SET payload=excluded.payload,name=excluded.name,auth=excluded.auth,
        enabled=excluded.enabled,codex=excluded.codex,claude=excluded.claude,gemini=excluded.gemini,
        additional_dirs=COALESCE(excluded.additional_dirs,sources.additional_dirs)
        """, [
            .text(source.id),
            .text(payload),
            .text(source.name),
            .text(source.codexAuthentication.rawValue),
            .integer(source.isEnabled ? 1 : 0),
            .integer(source.includesCodex ? 1 : 0),
            .integer(source.includesClaude ? 1 : 0),
            .integer(source.includesGemini ? 1 : 0),
            directories.map { try .text(UsageDataDirectory.validatedJSON(for: $0, windows: source.isWindowsProbe)) } ?? .null
        ])
    }

    func setProbeDirectories(_ directories: [UsageDataDirectory]?, nodeID: String, windows: Bool = false) throws {
        try execute(
            "UPDATE sources SET additional_dirs=? WHERE id=? AND json_extract(payload,'$.transport')='probe'",
            [directories.map { try .text(UsageDataDirectory.validatedJSON(for: $0, windows: windows)) } ?? .null, .text(nodeID)]
        )
        guard try sqlite3_changes(connect()) == 1 else { throw UsageCenterError(message: "探针节点已移除") }
    }

    func remove(_ source: UsageSource) throws {
        clearDashboardCache()
        try execute("BEGIN IMMEDIATE")
        do {
            try execute("DELETE FROM records WHERE source=?", [.text(source.id)])
            try execute("DELETE FROM sources WHERE id=?", [.text(source.id)])
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func cursor(for source: UsageSource) throws -> UsageCursor {
        let query = try statement("SELECT epoch,cursor FROM sources WHERE id=?", values: [.text(source.id)])
        defer { sqlite3_finalize(query) }
        guard try nextRow(query) else { return UsageCursor() }
        return UsageCursor(epoch: string(query, 0), revision: sqlite3_column_int64(query, 1))
    }

    private func save(_ record: UsageRecord, sourceID: String) throws {
        let cw1hParam: UsageSQLValue = record.cacheWrite1h.map { .integer($0) } ?? .null
        let reqInParam: UsageSQLValue = record.requestInputTokens.map { .integer($0) } ?? .null
        try execute("""
        INSERT OR REPLACE INTO records(
            source,id,provider,auth,day,session,model,project,kind,state,observed,
            input,output,cacheRead,cacheWrite,reasoning,turns,tools,permissions,compactions,subagents,durationMs,
            cacheWrite1h,cacheWrite1hKnown,requestInputTokens,subscriptionEligible,speed
        ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,
            COALESCE(?,(SELECT cacheWrite1h FROM records WHERE source=? AND id=?),0),
            CASE WHEN ? IS NOT NULL THEN 1 ELSE COALESCE((SELECT cacheWrite1hKnown FROM records WHERE source=? AND id=?),0) END,
            COALESCE(?,(SELECT CASE WHEN input=? THEN requestInputTokens END FROM records WHERE source=? AND id=?)),
            COALESCE(?,(SELECT subscriptionEligible FROM records WHERE source=? AND id=?),1),
            COALESCE(?,(SELECT speed FROM records WHERE source=? AND id=?)))
        """, [
            .text(sourceID), .text(record.id), .text(record.provider), .text(record.auth), .text(record.day),
            .text(record.session), .text(record.model), .text(record.project), .text(record.kind), .text(record.state),
            .real(record.observedAt), .integer(record.input), .integer(record.output), .integer(record.cacheRead),
            .integer(record.cacheWrite), .integer(record.reasoning), .integer(record.turns), .integer(record.tools),
            .integer(record.permissions), .integer(record.compactions), .integer(record.subagents), .integer(record.durationMs),
            cw1hParam, .text(sourceID), .text(record.id),
            cw1hParam, .text(sourceID), .text(record.id),
            reqInParam, .integer(record.input), .text(sourceID), .text(record.id),
            record.subscriptionEligible.map { .integer($0 ? 1 : 0) } ?? .null, .text(sourceID), .text(record.id),
            record.speed.map(UsageSQLValue.text) ?? .null, .text(sourceID), .text(record.id)
        ])
    }

    func apply(_ envelope: UsageEnvelope, source: UsageSource) throws {
        guard envelope.isValid else { throw UsageCenterError(message: "统计端协议或数据无效, 未覆盖缓存") }
        if envelope.reset || !envelope.records.isEmpty {
            clearDashboardCache()
        }
        let current = try cursor(for: source)
        guard envelope.reset || (current.epoch == envelope.epoch && envelope.cursor >= current.revision) else {
            throw UsageCenterError(message: "统计端游标不连续, 未覆盖缓存")
        }
        try execute("BEGIN IMMEDIATE")
        do {
            if envelope.reset {
                try execute("DELETE FROM records WHERE source=?", [.text(source.id)])
            }
            for record in envelope.records {
                try save(record, sourceID: source.id)
            }
            let planValue = envelope.geminiPlan ?? ""
            try execute("""
            UPDATE sources SET epoch=?,cursor=?,collected=?,warnings=?,quotas=?,
            gemini_plan=CASE WHEN ?!='' THEN ? ELSE gemini_plan END WHERE id=?
            """, [
                .text(envelope.epoch), .integer(envelope.cursor), .real(envelope.generatedAt),
                .text(jsonString(envelope.warnings)),
                .text(jsonString(envelope.quotas)),
                .text(planValue), .text(planValue), .text(source.id)
            ])
            try execute("DELETE FROM records WHERE day < date('now','-210 days')")
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func status(for source: UsageSource) throws -> UsageSourceStatus {
        let query = try statement("SELECT collected,warnings,quotas,gemini_plan FROM sources WHERE id=?", values: [.text(source.id)])
        defer { sqlite3_finalize(query) }
        guard try nextRow(query) else { return UsageSourceStatus() }
        let collected = sqlite3_column_double(query, 0)
        let plan = string(query, 3)
        return try UsageSourceStatus(
            lastSuccess: collected > 0 ? Date(timeIntervalSince1970: collected) : nil,
            warnings: decoder.decode([String].self, from: Data(string(query, 1).utf8)),
            quotas: decoder.decode([UsageQuotaObservation].self, from: Data(string(query, 2).utf8)),
            geminiPlan: plan.isEmpty ? nil : plan
        )
    }

    func hubCursor() throws -> UsageCursor {
        let epochQuery = try statement("SELECT value FROM hub_state WHERE key='epoch'")
        defer { sqlite3_finalize(epochQuery) }
        let epoch = try nextRow(epochQuery) ? string(epochQuery, 0) : ""
        let cursorQuery = try statement("SELECT value FROM hub_state WHERE key='cursor'")
        defer { sqlite3_finalize(cursorQuery) }
        let rev = try nextRow(cursorQuery) ? (Int64(string(cursorQuery, 0)) ?? 0) : 0
        return UsageCursor(epoch: epoch, revision: rev)
    }

    func saveHubValue(_ value: String, forKey key: String) throws {
        try execute("INSERT OR REPLACE INTO hub_state(key, value) VALUES(?, ?)", [.text(key), .text(value)])
    }

    func restoreValuation(_ key: String) -> GeminiValuationEvidence {
        guard let raw = try? hubValue(forKey: key) else { return .empty }
        return (try? decoder.decode(GeminiValuationEvidence.self, from: Data(raw.utf8))) ?? .empty
    }

    func saveValuation(_ evidence: GeminiValuationEvidence, forKey key: String) throws {
        let value = try jsonString(evidence)
        try Task.checkCancellation()
        try saveHubValue(value, forKey: key)
    }

    func hubValue(forKey key: String) throws -> String? {
        let query = try statement("SELECT value FROM hub_state WHERE key=?", values: [.text(key)])
        defer { sqlite3_finalize(query) }
        return try nextRow(query) ? string(query, 0) : nil
    }

    func claudeValuationPeriods(
        evidences: [GeminiValuationEvidence], weekly: UsageQuotaObservation?, localOnly: Bool, prices: GeminiPriceBook, now: Date = Date()
    ) async throws -> [GeminiValuationPeriod] {
        _ = try connect()
        return try await valuationReader.readClaudePeriods(evidences, weekly: weekly, localOnly: localOnly, prices: prices, now: now)
    }

    private func readClaudePeriods(
        _ evidences: [GeminiValuationEvidence], weekly: UsageQuotaObservation?, localOnly: Bool, prices: GeminiPriceBook, now: Date
    ) throws -> [GeminiValuationPeriod] {
        try withSnapshot {
            try GeminiValuationCalculator.computePeriods(
                provider: "claude", evidences: evidences, liveWeeklyObservation: weekly, priceBook: prices, now: now
            ) { start, visit in
                try forEachClaudeUsageRecord(since: start, localOnly: localOnly, visit: visit)
            }
        }
    }

    func forEachClaudeUsageRecord(since start: Double, localOnly: Bool, visit: (GeminiStepUsageRecord) -> Void) throws {
        // +id 保持原先的累计顺序, 不让 SQLite 为排序改走全库的 ID 索引
        let rank = """
        ROW_NUMBER() OVER(PARTITION BY r.id ORDER BY (r.input+r.output+r.cacheRead+r.cacheWrite) DESC,r.cacheWrite1h DESC,(r.speed IS NOT NULL) DESC,r.observed DESC,r.source)
        """
        let duplicate = try needsRanking(UsageFilter(localOnly: localOnly))
        let sql = """
        WITH ranked AS (
            SELECT r.id,r.observed,r.model,r.input,r.cacheRead,r.cacheWrite,r.output,r.cacheWrite1h,r.speed,\(duplicate ? rank : "1") AS pos
            FROM records r JOIN sources s ON s.id=r.source
            WHERE s.enabled=1 AND s.claude=1 AND (?=0 OR s.id='local') AND r.provider='claude'
            AND r.kind='usage' AND r.auth!='api' AND r.subscriptionEligible=1 AND r.observed>=?
        )
        SELECT id,observed,model,input,cacheRead,cacheWrite,output,cacheWrite1h,speed FROM ranked WHERE pos=1 ORDER BY +id
        """
        let query = try statement(sql, values: [.integer(localOnly ? 1 : 0), .real(start)])
        defer { sqlite3_finalize(query) }
        while try nextRow(query) {
            let cw1h = sqlite3_column_int64(query, 7)
            visit(GeminiStepUsageRecord(
                id: string(query, 0), at: sqlite3_column_double(query, 1), model: string(query, 2),
                tokens: GeminiStepTokens(
                    input: sqlite3_column_int64(query, 3), cached: sqlite3_column_int64(query, 4),
                    cacheWrite: sqlite3_column_int64(query, 5), cacheWrite1h: cw1h > 0 ? cw1h : nil,
                    output: sqlite3_column_int64(query, 6)
                ),
                speed: sqlite3_column_type(query, 8) == SQLITE_NULL ? nil : string(query, 8)
            ))
        }
    }

    func applyHubBatch(
        epoch: String,
        cursor: Int64,
        reset: Bool,
        generatedAt: Double,
        nodes: [UsageSource],
        nodeStatuses: [String: UsageSourceStatus],
        records: [UsageRecord]
    ) throws {
        if try reset || !records.isEmpty || nodes.contains(where: changesStatistics) {
            clearDashboardCache()
        }
        try execute("BEGIN IMMEDIATE")
        do {
            if reset {
                try execute("DELETE FROM records WHERE source IN (SELECT id FROM sources WHERE json_extract(payload,'$.transport')='probe')")
            }
            for node in nodes {
                let payload = try jsonString(node)
                let st = nodeStatuses[node.id] ?? UsageSourceStatus()
                let collected = node.lastSeenAt ?? st.lastSuccess?.timeIntervalSince1970 ?? generatedAt
                let plan = st.geminiPlan ?? ""
                try execute("""
                INSERT INTO sources(id,payload,name,auth,enabled,codex,claude,gemini,gemini_plan,collected,warnings,quotas)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET
                    payload=excluded.payload,name=excluded.name,enabled=excluded.enabled,
                    codex=excluded.codex,claude=excluded.claude,gemini=excluded.gemini,
                    gemini_plan=excluded.gemini_plan,
                    collected=CASE WHEN excluded.collected>0 THEN excluded.collected ELSE sources.collected END,
                    warnings=excluded.warnings,quotas=excluded.quotas
                """, [
                    .text(node.id), .text(payload), .text(node.name), .text(node.codexAuthentication.rawValue),
                    .integer(node.isEnabled ? 1 : 0), .integer(node.includesCodex ? 1 : 0),
                    .integer(node.includesClaude ? 1 : 0), .integer(node.includesGemini ? 1 : 0),
                    .text(plan), .real(collected),
                    .text(jsonString(st.warnings)), .text(jsonString(st.quotas))
                ])
            }
            for record in records where record.isValid {
                guard let nodeId = record.nodeId, !nodeId.isEmpty else { continue }
                try save(record, sourceID: nodeId)
            }
            try execute("INSERT OR REPLACE INTO hub_state VALUES('epoch', ?)", [.text(epoch)])
            try execute("INSERT OR REPLACE INTO hub_state VALUES('cursor', ?)", [.text(String(cursor))])
            try execute("DELETE FROM records WHERE day < date('now','-210 days')")
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func jsonString(_ value: some Encodable) throws -> String {
        guard let result = try String(data: encoder.encode(value), encoding: .utf8) else {
            throw UsageCenterError(message: "统计数据无法编码")
        }
        return result
    }

    private static let tokenCountSQL = "input+output+CASE WHEN provider IN ('claude','gemini') THEN cacheRead+cacheWrite ELSE 0 END"
    private static let metricsSQL = """
    COALESCE(SUM(\(tokenCountSQL)),0),
    COALESCE(SUM(input),0),COALESCE(SUM(output),0),COALESCE(SUM(cacheRead),0),COALESCE(SUM(cacheWrite),0),
    COUNT(DISTINCT CASE WHEN activityID IS NULL THEN session END),COALESCE(SUM(turns),0),COALESCE(SUM(tools),0),
    COALESCE(SUM(permissions),0),COALESCE(SUM(compactions),0),COALESCE(SUM(subagents),0),COALESCE(SUM(durationMs),0),
    NULLIF(SUM(interruptions),0)
    """

    private func metrics(_ query: OpaquePointer, start: Int32 = 0) -> UsageMetrics {
        UsageMetrics(
            tokens: sqlite3_column_int64(query, start), input: sqlite3_column_int64(query, start + 1),
            output: sqlite3_column_int64(query, start + 2), cacheRead: sqlite3_column_int64(query, start + 3),
            cacheWrite: sqlite3_column_int64(query, start + 4), sessions: sqlite3_column_int64(query, start + 5),
            turns: sqlite3_column_int64(query, start + 6), tools: sqlite3_column_int64(query, start + 7),
            permissions: sqlite3_column_int64(query, start + 8), compactions: sqlite3_column_int64(query, start + 9),
            subagents: sqlite3_column_int64(query, start + 10), durationMs: sqlite3_column_int64(query, start + 11),
            interruptions: sqlite3_column_type(query, start + 12) == SQLITE_NULL ? nil : sqlite3_column_int64(query, start + 12)
        )
    }

    private func clearDashboardCache() {
        cacheGeneration &+= 1
        cachedMenu = nil
        dashboards.removeAll()
        dashboardOrder.removeAll()
        cachedDailyValues = nil
    }

    private func touchDashboard(_ key: UsageFilter) {
        dashboardOrder.removeAll { $0 == key }
        dashboardOrder.append(key)
        while dashboardOrder.count > 80 {
            dashboards[dashboardOrder.removeFirst()] = nil
        }
    }

    private func validateDashboardCache() throws {
        let query = try statement("PRAGMA data_version")
        defer { sqlite3_finalize(query) }
        _ = try nextRow(query)
        let version = sqlite3_column_int(query, 0)
        let day = String(ISO8601DateFormatter().string(from: Date()).prefix(10))
        if day != cacheDay || version != externalVersion {
            clearDashboardCache()
            cacheDay = day
            externalVersion = version
        }
    }

    func dashboard(filter: UsageFilter) async throws -> UsageDashboard {
        try Task.checkCancellation()
        try validateDashboardCache()
        if let cached = dashboards[filter] {
            touchDashboard(filter)
            return cached
        }
        let generation = cacheGeneration
        let results = try await detailReader.readDashboard(filter)
        try Task.checkCancellation()
        try validateDashboardCache()
        guard generation == cacheGeneration else { return try await dashboard(filter: filter) }
        for (group, result) in results {
            var key = filter
            key.grouping = group
            dashboards[key] = result
            touchDashboard(key)
        }
        return results[filter.grouping] ?? UsageDashboard()
    }

    func menuDashboards(localOnly: Bool) async throws -> [UsageMenuScope: UsageDashboard] {
        try Task.checkCancellation()
        try validateDashboardCache()
        if let cachedMenu, cachedMenu.localOnly == localOnly {
            return cachedMenu.results
        }
        let generation = cacheGeneration
        let results = try await summaryReader.readMenu(localOnly: localOnly)
        try Task.checkCancellation()
        try validateDashboardCache()
        guard generation == cacheGeneration else { return try await menuDashboards(localOnly: localOnly) }
        cachedMenu = (localOnly, results)
        return results
    }

    private func readDashboard(_ filter: UsageFilter) throws -> [UsageGrouping: UsageDashboard] {
        try withSnapshot {
            let deduplicate = try needsRanking(filter)
            try prepareSelection(filter, deduplicate: deduplicate)
            return try aggregateSelection(groupings: UsageGrouping.allCases)
        }
    }

    private func readMenu(localOnly: Bool) throws -> [UsageMenuScope: UsageDashboard] {
        try withSnapshot {
            var filter = UsageFilter(days: 210, grouping: .machine, localOnly: localOnly)
            let deduplicate = try needsRanking(filter)
            var results: [UsageMenuScope: UsageDashboard] = [:]
            for scope in UsageMenuScope.allCases {
                try Task.checkCancellation()
                // 重复 ID 可能属于不同渠道, 此时仍先按渠道筛选再去重
                if deduplicate || scope == .all {
                    filter.provider = scope.rawValue
                    try prepareSelection(filter, deduplicate: deduplicate)
                }
                let provider = deduplicate ? "" : scope.rawValue
                results[scope] = try aggregateSelection(groupings: [.machine], provider: provider)[.machine]
                if deduplicate {
                    try execute("DROP TABLE temp.usage_selection")
                }
            }
            return results
        }
    }

    private func needsRanking(_ filter: UsageFilter) throws -> Bool {
        guard !filter.localOnly, filter.sourceID.isEmpty else { return false }
        let query = try statement("SELECT 1 FROM records GROUP BY id HAVING COUNT(*)>1 LIMIT 1")
        defer { sqlite3_finalize(query) }
        return try nextRow(query)
    }

    private func prepareSelection(_ filter: UsageFilter, deduplicate: Bool) throws {
        // 只有确认请求唯一时才分段, 否则日期边界两侧的副本仍须一起排名
        let days = max(1, min(210, filter.days))
        let upper = deduplicate ? days : 7
        let today = Int64(Date().timeIntervalSince1970)
        for offset in stride(from: 0, to: days, by: upper) {
            try Task.checkCancellation()
            var segment = filter
            segment.days = min(offset + upper, days)
            let selection = recordSelection(filter: segment, onlyUsage: false, deduplicate: deduplicate, today: today, offset: offset)
            let operation = offset == 0 ? "CREATE TEMP TABLE usage_selection AS " : "INSERT INTO usage_selection "
            try execute(operation + selection.sql + Self.summarySQL, selection.values)
        }
    }

    /// 同一会话按日归并, 活动保留逐条身份
    private static let summarySQL = """
    SELECT machine,provider,authGroup,model,project,day,session,
        CASE WHEN kind='activity' THEN id END AS activityID,state,observed,
        SUM(input) AS input,SUM(output) AS output,SUM(cacheRead) AS cacheRead,SUM(cacheWrite) AS cacheWrite,
        SUM(reasoning) AS reasoning,SUM(turns) AS turns,SUM(tools) AS tools,SUM(permissions) AS permissions,
        SUM(compactions) AS compactions,SUM(subagents) AS subagents,SUM(durationMs) AS durationMs,
        SUM(kind='sharedInterrupt') AS interruptions,
        MAX(CASE WHEN kind='duration' AND durationMs>0 THEN durationMs END) AS longest,
        SUM(CASE WHEN kind='usage' THEN \(tokenCountSQL) END) AS modelTokens,
        MAX(provider='codex' AND kind='usage' AND subscriptionEligible=1 AND authGroup='oauth') AS hasOAuth
    FROM chosen GROUP BY day,session,provider,authGroup,machine,project,model,activityID
    """

    private func recordSelection(filter: UsageFilter, onlyUsage: Bool, deduplicate: Bool, today: Int64 = Int64(Date().timeIntervalSince1970), offset: Int = 0) -> (sql: String, values: [UsageSQLValue]) {
        // 最完整的计数和已确认的身份可能来自不同副本. 专用目录的手动标签只补缺失身份
        let available = """
        WITH available AS (
        SELECT r.*,s.name AS machine,
        CASE WHEN r.provider='codex' AND r.subscriptionEligible=1 AND s.auth!='unknown' AND json_extract(s.payload,'$.transport')!='probe' THEN s.auth END AS sourceAuth
        FROM records r JOIN sources s ON s.id=r.source WHERE s.enabled=1 AND (?=0 OR s.id='local')
        AND ((r.provider='codex' AND s.codex=1) OR (r.provider='claude' AND s.claude=1) OR (r.provider='gemini' AND s.gemini=1))
        AND r.day>=date(?,'unixepoch',?) \(offset > 0 ? "AND r.day < date(?,'unixepoch',?)" : "")
        AND (?='' OR r.source=?) AND (?='' OR r.provider=?) \(onlyUsage ? "AND r.kind='usage'" : "")),
        """
        let ranking = """
        ranked AS (
        SELECT *,ROW_NUMBER() OVER byRequest AS position,
        MAX(CASE WHEN auth='oauth' THEN 2 WHEN sourceAuth='oauth' THEN 1 ELSE 0 END) OVER evidence AS oauthEvidence,
        MAX(CASE WHEN auth='api' THEN 2 WHEN sourceAuth='api' THEN 1 ELSE 0 END) OVER evidence AS apiEvidence
        FROM available
        WINDOW byRequest AS (PARTITION BY id ORDER BY (\(Self.tokenCountSQL)) DESC,(cacheRead+cacheWrite) DESC,cacheWrite1hKnown DESC,cacheWrite1h DESC,
            (requestInputTokens IS NOT NULL) DESC,(speed IS NOT NULL) DESC,observed DESC,(auth!='unknown') DESC,source),
        evidence AS (byRequest ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING)),
        attributed AS (SELECT *,CASE WHEN oauthEvidence>apiEvidence THEN 'oauth' WHEN apiEvidence>oauthEvidence THEN 'api' ELSE 'unknown' END AS authGroup
        FROM ranked WHERE position=1),
        """
        let unique = """
        attributed AS (SELECT *, CASE WHEN auth IN ('oauth','api') THEN auth ELSE COALESCE(sourceAuth,'unknown') END AS authGroup FROM available),
        """
        let sql = available + (deduplicate ? ranking : unique) + """
        chosen AS (SELECT * FROM attributed WHERE (?='' OR authGroup=?))
        """
        var bindings: [UsageSQLValue] = [
            .integer(filter.localOnly ? 1 : 0), .integer(today), .text("-\(max(1, min(210, filter.days)) - 1) days")
        ]
        if offset > 0 {
            bindings += [.integer(today), .text("-\(offset - 1) days")]
        }
        for value in [filter.sourceID, filter.provider, filter.authentication] {
            bindings += [.text(value), .text(value)]
        }
        return (sql, bindings)
    }

    func dailyValues(filter requested: UsageFilter) async throws -> [UsageValueDay] {
        let filter = requested.dailyValueFilter
        try Task.checkCancellation()
        try validateDashboardCache()
        if let cachedDailyValues, cachedDailyValues.filter == filter {
            return cachedDailyValues.days
        }
        let generation = cacheGeneration
        let days = try await detailReader.readDailyValues(filter)
        try Task.checkCancellation()
        try validateDashboardCache()
        guard generation == cacheGeneration else { return try await dailyValues(filter: filter) }
        cachedDailyValues = (filter, days)
        return days
    }

    private func readDailyValues(_ filter: UsageFilter) throws -> [UsageValueDay] {
        try withSnapshot { try collectDailyValues(filter) }
    }

    private func collectDailyValues(_ filter: UsageFilter) throws -> [UsageValueDay] {
        // 按原有 ID 顺序累加金额, 只对日期范围内的记录排序
        let selection = try recordSelection(filter: filter, onlyUsage: true, deduplicate: needsRanking(filter))
        let sql = selection.sql + """
         SELECT day,provider,model,authGroup,observed,input,cacheRead,cacheWrite,cacheWrite1h,output,cacheWrite1hKnown,requestInputTokens,speed FROM chosen ORDER BY +id
        """
        let query = try statement(sql, values: selection.values)
        defer { sqlite3_finalize(query) }
        var valuation = UsageDailyValuation(prices: dailyPrices)
        while try nextRow(query) {
            let cacheWrite1h = sqlite3_column_int64(query, 8)
            let cacheWrite1hKnown = sqlite3_column_int(query, 10) != 0 || cacheWrite1h > 0
            let requestInputTokens: Int64? = sqlite3_column_type(query, 11) == SQLITE_NULL ? nil : sqlite3_column_int64(query, 11)
            let tokens = GeminiStepTokens(
                input: sqlite3_column_int64(query, 5), cached: sqlite3_column_int64(query, 6),
                cacheWrite: sqlite3_column_int64(query, 7), cacheWrite1h: cacheWrite1hKnown ? cacheWrite1h : nil,
                output: sqlite3_column_int64(query, 9)
            )
            valuation.add(
                day: string(query, 0), provider: string(query, 1), model: string(query, 2), auth: string(query, 3),
                at: sqlite3_column_double(query, 4), tokens: tokens, requestInputTokens: requestInputTokens,
                speed: sqlite3_column_type(query, 12) == SQLITE_NULL ? nil : string(query, 12)
            )
        }
        try Task.checkCancellation()
        return valuation.days
    }

    private func groups(in grouping: UsageGrouping, selection: String, bindings: [UsageSQLValue]) throws -> [UsageGroup] {
        let column = switch grouping {
        case .machine: "machine"
        case .provider: "provider"
        case .authentication: "authGroup"
        case .model: "model"
        case .project: "project"
        }
        let query = try statement(
            selection + "SELECT \(column)," + Self.metricsSQL
                + " FROM chosen GROUP BY \(column) ORDER BY 2 DESC LIMIT 200",
            values: bindings
        )
        defer { sqlite3_finalize(query) }
        var rows: [UsageGroup] = []
        while try nextRow(query) {
            rows.append(UsageGroup(name: string(query, 0), metrics: metrics(query, start: 1)))
        }
        return rows
    }

    private func aggregateSelection(groupings: [UsageGrouping], provider: String = "") throws -> [UsageGrouping: UsageDashboard] {
        let bindings: [UsageSQLValue] = [.text(provider)]
        let cachedSelection = "WITH chosen AS (SELECT * FROM usage_selection WHERE ?1='' OR provider=?1) "
        var result = UsageDashboard()
        let total = try statement(
            cachedSelection + " SELECT " + Self.metricsSQL
                + ", MAX(hasOAuth) FROM chosen",
            values: bindings
        )
        defer { sqlite3_finalize(total) }
        if try nextRow(total) {
            result.totals = metrics(total)
            result.hasCodexOAuthUsage = sqlite3_column_int(total, 13) != 0
        }
        var grouped: [UsageGrouping: [UsageGroup]] = [:]
        for grouping in groupings {
            grouped[grouping] = try groups(in: grouping, selection: cachedSelection, bindings: bindings)
        }
        let daily = try statement(
            cachedSelection + " SELECT day," + Self.metricsSQL
                + ",MAX(longest) FROM chosen GROUP BY day ORDER BY day",
            values: bindings
        )
        defer { sqlite3_finalize(daily) }
        while try nextRow(daily) {
            result.days.append(UsageDay(
                day: string(daily, 0), tokens: sqlite3_column_int64(daily, 1), metrics: metrics(daily, start: 1),
                longestTurnMs: sqlite3_column_type(daily, 14) == SQLITE_NULL ? nil : sqlite3_column_int64(daily, 14)
            ))
        }
        let models = try statement(cachedSelection + """
         SELECT day,model,SUM(modelTokens)
         FROM chosen WHERE modelTokens IS NOT NULL AND model NOT IN ('','未知') GROUP BY day,model ORDER BY 1,3 DESC,2
        """, values: bindings)
        defer { sqlite3_finalize(models) }
        var topModels: [String: String] = [:]
        var modelTokens: [String: [String: Int64]] = [:]
        while try nextRow(models) {
            let day = string(models, 0)
            let model = string(models, 1)
            modelTokens[day, default: [:]][model] = sqlite3_column_int64(models, 2)
            if topModels[day] == nil {
                topModels[day] = model
            }
        }
        for index in result.days.indices {
            result.days[index].topModel = topModels[result.days[index].day]
            result.days[index].modelTokens = modelTokens[result.days[index].day] ?? [:]
        }
        let activity = try statement(cachedSelection + """
         SELECT activityID,machine,provider,project,model,state,observed FROM chosen
         WHERE activityID IS NOT NULL AND observed>unixepoch()-86400 ORDER BY observed DESC LIMIT 100
        """, values: bindings)
        defer { sqlite3_finalize(activity) }
        while try nextRow(activity) {
            result.activities.append(UsageActivity(
                id: string(activity, 0), machine: string(activity, 1), provider: string(activity, 2),
                project: string(activity, 3), model: string(activity, 4), state: string(activity, 5),
                observedAt: sqlite3_column_double(activity, 6)
            ))
        }
        return grouped.mapValues { groups in
            var dashboard = result
            dashboard.groups = groups
            return dashboard
        }
    }
}
