import Foundation

nonisolated enum LocalGeminiQuotaProbe {
    private struct Reply: Decodable {
        let status: String
        let numTurns: Int
        let command: Command
    }

    private struct Command: Decodable {
        let name: String
        let data: Payload
    }

    private struct Payload: Decodable {
        let groups: [Group]
    }

    private struct Group: Decodable {
        let buckets: [Bucket]?
    }

    private enum BucketKey: String, CodingKey { case id }

    private struct Bucket: Decodable {
        let id: String?
        let details: BucketDetails?

        init(from decoder: Decoder) {
            id = try? decoder.container(keyedBy: BucketKey.self).decode(String.self, forKey: .id)
            details = (id == "gemini-weekly" || id == "gemini-5h") ? try? BucketDetails(from: decoder) : nil
        }
    }

    private struct BucketDetails: Decodable {
        let disabled: Bool?
        let window: String
        let remainingFraction: Double
        let resetTime: String
    }

    private static let invalidReply = UsageCenterError(message: "agy 未返回有效的 Gemini 周额度")
    private static let unconfirmedAccount = UsageCenterError(message: "无法确认此次 agy 查询使用的 Google 账号")
    private static let profileMismatch = UsageCenterError(message: "Gemini 目录与本机 agy 使用的目录不同")

    @concurrent
    static func fetch(source: UsageSource, account: String?) async throws -> UsageQuotaObservation {
        try Task.checkCancellation()
        guard source.id == "local", source.transport == .local, source.isEnabled, source.includesGemini else {
            throw UsageCenterError(message: "主动查询仅适用于启用 Gemini 的本机来源")
        }
        if let account, account.range(of: "^[0-9a-f]{64}$", options: .regularExpression) == nil {
            throw unconfirmedAccount
        }
        let manager = FileManager.default
        let home = manager.homeDirectoryForCurrentUser
        let nativeHome = home.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
        let environment = CodexCLIResolver.environment
        let configured = source.geminiHome.isEmpty ? environment["GEMINI_CLI_HOME"] ?? "" : source.geminiHome
        if !configured.isEmpty {
            let path = URL(fileURLWithPath: (configured as NSString).expandingTildeInPath)
            guard canonical(path) == canonical(nativeHome) else { throw profileMismatch }
        }
        // 菜单栏进程不继承完整 shell 环境, 优先使用 agy 官方安装路径
        let candidates = [home.appendingPathComponent(".local/bin/agy").path] + (environment["PATH"] ?? "")
            .split(separator: ":").filter { $0.hasPrefix("/") }.map { "\($0)/agy" }
        guard let executable = candidates.first(where: manager.isExecutableFile(atPath:)) else {
            throw UsageCenterError(message: "未找到本机 agy")
        }
        let directory = manager.temporaryDirectory.appendingPathComponent("codexbar-agy-" + UUID().uuidString, isDirectory: true)
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            throw UsageCenterError(message: "无法创建 agy 查询临时目录")
        }
        defer { try? manager.removeItem(at: directory) }
        let log = directory.appendingPathComponent("usage.log")
        let reply: Data
        do {
            reply = try await UsageCommandRunner.run(
                executable: executable,
                arguments: ["--log-file", log.path, "--output-format", "json", "--print-timeout", "12s", "-p", "/usage"],
                timeout: 20, outputLimit: 256 * 1024, workingDirectory: directory
            )
        } catch {
            try Task.checkCancellation()
            throw UsageCenterError(message: "本机 agy 查询失败或超时")
        }
        try Task.checkCancellation()
        guard let file = try? FileHandle(forReadingFrom: log) else { throw unconfirmedAccount }
        defer { try? file.close() }
        guard let bytes = try? file.read(upToCount: 256 * 1024 + 1), bytes.count <= 256 * 1024,
              let diagnostic = String(data: bytes, encoding: .utf8) else { throw unconfirmedAccount }
        let key = try authenticatedAccount(in: diagnostic, profile: nativeHome, expected: account)
        return try observation(from: reply, account: key, now: Date())
    }

    /// /usage 的 JSON 没有账号, 只接受同一进程写入私有日志的 OAuth 成功记录
    static func authenticatedAccount(in diagnostic: String, profile: URL, expected: String? = nil) throws -> String {
        var accounts = Set<String>()
        var authenticated = false
        var matchingHome = false
        for line in diagnostic.split(whereSeparator: \.isNewline) {
            guard let end = line.firstIndex(of: "]") else { continue }
            let header = line[..<end].split(separator: " ")
            guard header.count == 4, header[0].count == 5, header[0].first == "I", header[0].dropFirst().allSatisfy(\.isNumber),
                  Int(header[2]) != nil else { continue }
            let location = header[3].split(separator: ":")
            guard location.count == 2, Int(location[1]) != nil else { continue }
            let body = line[line.index(after: end)...].trimmingCharacters(in: .whitespaces)
            let homePrefix = "CLI app data directory: "
            if location[0] == "common.go", body.hasPrefix(homePrefix) {
                let home = String(body.dropFirst(homePrefix.count))
                guard home.hasPrefix("/"), canonical(URL(fileURLWithPath: home)) == canonical(profile) else { throw profileMismatch }
                matchingHome = true
            }
            guard location[0] == "server_oauth.go" else { continue }
            let success = "OAuth: authenticated successfully as "
            let result = "applyAuthResult: email="
            let email: String
            if body.hasPrefix(success) {
                email = String(body.dropFirst(success.count))
                authenticated = true
            } else if body.hasPrefix(result) {
                email = String(body.dropFirst(result.count).prefix { $0 != "," && !$0.isWhitespace })
            } else {
                continue
            }
            guard email.utf8.count <= 254, email.range(
                of: #"^[A-Za-z0-9.!#$%&'*+/=?^_{|}~-]+@[A-Za-z0-9.-]+\.[A-Za-z0-9-]+$"#,
                options: .regularExpression
            ) != nil else { throw unconfirmedAccount }
            accounts.insert(UsageAnalyticsIdentity.hash("gemini-account", email.lowercased()))
        }
        guard matchingHome, authenticated, accounts.count == 1, let key = accounts.first, expected == nil || expected == key else { throw unconfirmedAccount }
        return key
    }

    private static func canonical(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func observation(from data: Data, account: String, now: Date) throws -> UsageQuotaObservation {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let reply = try? decoder.decode(Reply.self, from: data),
              reply.status == "SUCCESS", reply.numTurns == 0, reply.command.name == "usage" else { throw invalidReply }
        let buckets = reply.command.data.groups.flatMap { $0.buckets ?? [] }
        var windows: [UsageQuotaObservation.Window] = []
        for (id, kind, name, duration) in [("gemini-5h", "5h", "5h", 5 * 3600), ("gemini-weekly", "weekly", "7d", 7 * 86400)] {
            let values = buckets.filter { $0.id == id }
            guard values.count == 1, let bucket = values.first?.details, bucket.disabled != true,
                  bucket.window == kind, bucket.remainingFraction.isFinite, (0 ... 1).contains(bucket.remainingFraction) else { continue }
            let reset = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(bucket.resetTime))
                ?? (try? Date.ISO8601FormatStyle().parse(bucket.resetTime))
            guard let reset, reset > now, reset.timeIntervalSince(now) <= Double(duration + 60) else { continue }
            windows.append(.init(name: name, usedPercent: ((1 - bucket.remainingFraction) * 10000).rounded() / 100, resetsAt: reset.timeIntervalSince1970))
        }
        guard windows.contains(where: { $0.name == "7d" }) else { throw invalidReply }
        return UsageQuotaObservation(provider: "gemini", observedAt: now.timeIntervalSince1970, windows: windows, accountKey: account)
    }
}
