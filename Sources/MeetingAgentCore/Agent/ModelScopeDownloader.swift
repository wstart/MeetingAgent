import Foundation
import MLXLMCommon

public enum ModelScopeDownloadError: Error, LocalizedError {
    case invalidModelIdentifier(String)
    case apiRequestFailed(Int, String)
    case emptyFileList(String)
    case fileDownloadFailed(String, Int)

    public var errorDescription: String? {
        switch self {
        case .invalidModelIdentifier(let raw):
            return "无法解析 ModelScope 模型标识或链接：\(raw)（示例：https://modelscope.cn/models/Qwen/Qwen3-8B-MLX-4bit 或 Qwen/Qwen3-8B-MLX-4bit）"
        case .apiRequestFailed(let code, let detail):
            return "访问 ModelScope API 失败（HTTP \(code)）：\(detail)"
        case .emptyFileList(let repo):
            return "在 ModelScope 仓库 \(repo) 中未找到匹配的模型权重或配置文件"
        case .fileDownloadFailed(let path, let code):
            return "下载模型文件 \(path) 失败（HTTP \(code)）"
        }
    }
}

public struct ModelScopeRepoReference: Sendable, Equatable {
    public let baseURL: String
    public let repoID: String
    public let revision: String

    public init(baseURL: String, repoID: String, revision: String = "master") {
        self.baseURL = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.repoID = repoID
        self.revision = revision
    }

    /// 解析完整 ModelScope 网页链接或 `org/model` 标识，例如：
    /// - `https://modelscope.cn/models/Qwen/Qwen3-8B-MLX-4bit`
    /// - `https://www.modelscope.cn/models/mlx-community/Qwen3-8B-4bit/files`
    /// - `Qwen/Qwen3-8B-MLX-4bit`
    public static func parse(
        _ raw: String,
        defaultBaseURL: String = "https://modelscope.cn",
        defaultRevision: String = "master"
    ) throws -> ModelScopeRepoReference {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ModelScopeDownloadError.invalidModelIdentifier(raw)
        }

        if let url = URL(string: trimmed),
           let scheme = url.scheme?.lowercased(),
           (scheme == "http" || scheme == "https"),
           let host = url.host {
            let base = "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
            let parts = url.pathComponents.filter { $0 != "/" }
            if let modelsIndex = parts.firstIndex(of: "models"),
               parts.count >= modelsIndex + 3 {
                let owner = parts[modelsIndex + 1]
                let repo = parts[modelsIndex + 2]
                return ModelScopeRepoReference(
                    baseURL: base,
                    repoID: "\(owner)/\(repo)",
                    revision: defaultRevision
                )
            }
            if parts.count >= 2 {
                return ModelScopeRepoReference(
                    baseURL: base,
                    repoID: "\(parts[0])/\(parts[1])",
                    revision: defaultRevision
                )
            }
            throw ModelScopeDownloadError.invalidModelIdentifier(raw)
        }

        // 显式拒绝本地文件系统路径，防止把 /Users/xxx/... 误解析为 ModelScope 仓库 Users/xxx
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") || trimmed.hasPrefix("./") || trimmed.hasPrefix("../") {
            throw ModelScopeDownloadError.invalidModelIdentifier(raw)
        }

        let clean = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let segments = clean.split(separator: "/").map(String.init)
        guard segments.count == 2, !segments[0].isEmpty, !segments[1].isEmpty else {
            throw ModelScopeDownloadError.invalidModelIdentifier(raw)
        }
        return ModelScopeRepoReference(
            baseURL: defaultBaseURL,
            repoID: "\(segments[0])/\(segments[1])",
            revision: defaultRevision
        )
    }

    public func fileListAPIURL() -> URL? {
        var components = URLComponents(string: "\(baseURL)/api/v1/models/\(repoID)/repo/files")
        components?.queryItems = [
            URLQueryItem(name: "Revision", value: revision),
            URLQueryItem(name: "Recursive", value: "True")
        ]
        return components?.url
    }

    public func fileDownloadURL(for relativePath: String) -> URL? {
        let encodedPath = relativePath
            .split(separator: "/")
            .map { segment in
                String(segment).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String(segment)
            }
            .joined(separator: "/")
        return URL(string: "\(baseURL)/models/\(repoID)/resolve/\(revision)/\(encodedPath)")
    }
}

/// 纯原生 ModelScope 模型下载器，直接遵循 `MLXLMCommon.Downloader` 协议，无需 Python 或 HuggingFace 代理。
public struct ModelScopeDownloader: Downloader, Sendable {
    public let baseURL: String
    public let cacheRootDirectory: URL
    public let revision: String

    public init(
        baseURL: String = "https://modelscope.cn",
        cacheRootDirectory: URL = ModelScopeDownloader.defaultCacheDirectory(),
        revision: String = "master"
    ) {
        self.baseURL = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.cacheRootDirectory = cacheRootDirectory
        self.revision = revision
    }

    public static func defaultCacheDirectory() -> URL {
        AppSettings.appSupportDirectory()
            .appendingPathComponent("Models", isDirectory: true)
            .appendingPathComponent("ModelScope", isDirectory: true)
    }

    public func localDirectory(for repoID: String) -> URL {
        let safeFolder = repoID.replacingOccurrences(of: "/", with: "--")
        return cacheRootDirectory.appendingPathComponent(safeFolder, isDirectory: true)
    }

    public func download(
        id: String,
        revision: String?,
        matching patterns: [String],
        useLatest: Bool,
        progressHandler: @Sendable @escaping (Progress) -> Void
    ) async throws -> URL {
        let effectiveRevision = (revision == nil || revision == "main") ? self.revision : revision!
        let ref = try ModelScopeRepoReference.parse(
            id,
            defaultBaseURL: baseURL,
            defaultRevision: effectiveRevision
        )

        let targetDir = localDirectory(for: ref.repoID)
        let fm = FileManager.default
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        // 若已完整缓存且不要求拉取最新版本，直接离线返回本地目录
        if !useLatest, Self.hasCompleteLocalModel(at: targetDir) {
            let done = Progress(totalUnitCount: 100)
            done.completedUnitCount = 100
            progressHandler(done)
            return targetDir
        }

        let (resolvedRef, remoteFiles) = try await fetchRemoteFilesWithFallback(for: ref)
        let matchedFiles = remoteFiles.filter { entry in
            entry.type == "blob" && Self.matches(path: entry.path, patterns: patterns)
        }
        guard !matchedFiles.isEmpty else {
            throw ModelScopeDownloadError.emptyFileList(resolvedRef.repoID)
        }

        let totalBytes = max(1, matchedFiles.reduce(Int64(0)) { $0 + max(1, $1.size) })
        let overallProgress = Progress(totalUnitCount: totalBytes)
        var completedBytes: Int64 = 0

        for file in matchedFiles {
            let localFileURL = targetDir.appendingPathComponent(file.path)
            let parentDir = localFileURL.deletingLastPathComponent()
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

            // 已有同尺寸完整文件则跳过（支持断点续下）
            if !useLatest,
               let attrs = try? fm.attributesOfItem(atPath: localFileURL.path),
               let existingSize = attrs[.size] as? Int64,
               file.size > 0,
               existingSize == file.size {
                completedBytes += max(1, file.size)
                overallProgress.completedUnitCount = min(totalBytes, completedBytes)
                progressHandler(overallProgress)
                continue
            }

            guard let downloadURL = resolvedRef.fileDownloadURL(for: file.path) else {
                throw ModelScopeDownloadError.invalidModelIdentifier(file.path)
            }

            try await downloadSingleFile(
                from: downloadURL,
                to: localFileURL,
                expectedPath: file.path,
                baseCompletedBytes: completedBytes,
                totalBytes: totalBytes,
                overallProgress: overallProgress,
                progressHandler: progressHandler
            )

            completedBytes += max(1, file.size)
            overallProgress.completedUnitCount = min(totalBytes, completedBytes)
            progressHandler(overallProgress)
        }

        return targetDir
    }

    // MARK: - Private Networking & Pattern Matching

    struct RemoteFileEntry: Sendable {
        let path: String
        let size: Int64
        let type: String
    }

    private func fetchRemoteFilesWithFallback(
        for ref: ModelScopeRepoReference
    ) async throws -> (ModelScopeRepoReference, [RemoteFileEntry]) {
        do {
            let files = try await fetchRemoteFiles(for: ref)
            return (ref, files)
        } catch let firstError {
            // 某些 ModelScope 仓库默认分支为 main 而非 master，自动回退尝试一次
            let alternateRevision = (ref.revision == "master") ? "main" : "master"
            let altRef = ModelScopeRepoReference(
                baseURL: ref.baseURL,
                repoID: ref.repoID,
                revision: alternateRevision
            )
            if let files = try? await fetchRemoteFiles(for: altRef), !files.isEmpty {
                return (altRef, files)
            }
            throw firstError
        }
    }

    private func fetchRemoteFiles(for ref: ModelScopeRepoReference) async throws -> [RemoteFileEntry] {
        guard let apiURL = ref.fileListAPIURL() else {
            throw ModelScopeDownloadError.invalidModelIdentifier(ref.repoID)
        }
        var request = URLRequest(url: apiURL)
        request.timeoutInterval = 30
        request.setValue("MeetingAgent/0.1 (macOS)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ModelScopeDownloadError.apiRequestFailed(-1, "无效 HTTP 响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data.prefix(300), encoding: .utf8) ?? ""
            throw ModelScopeDownloadError.apiRequestFailed(http.statusCode, body)
        }

        struct RawFile: Decodable {
            let path: String?
            let name: String?
            let size: Int64?
            let type: String?

            private enum CodingKeys: String, CodingKey {
                case path = "Path"
                case name = "Name"
                case size = "Size"
                case type = "Type"
            }
        }
        struct RawData: Decodable {
            let Files: [RawFile]?
        }
        struct RawResponse: Decodable {
            let Code: Int?
            let Message: String?
            let Data: RawData?
        }

        let decoded = try JSONDecoder().decode(RawResponse.self, from: data)
        if let code = decoded.Code, code != 200 {
            throw ModelScopeDownloadError.apiRequestFailed(code, decoded.Message ?? "ModelScope API 返回非 200 状态")
        }

        return (decoded.Data?.Files ?? []).compactMap { file in
            guard let path = file.path ?? file.name, !path.isEmpty else { return nil }
            return RemoteFileEntry(
                path: path,
                size: file.size ?? 0,
                type: file.type ?? "blob"
            )
        }
    }

    private func downloadSingleFile(
        from url: URL,
        to destination: URL,
        expectedPath: String,
        baseCompletedBytes: Int64,
        totalBytes: Int64,
        overallProgress: Progress,
        progressHandler: @Sendable @escaping (Progress) -> Void
    ) async throws {
        var request = URLRequest(url: url)
        request.timeoutInterval = 300
        request.setValue("MeetingAgent/0.1 (macOS)", forHTTPHeaderField: "User-Agent")

        let (asyncBytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw ModelScopeDownloadError.fileDownloadFailed(expectedPath, status)
        }

        let tempURL = destination.appendingPathExtension("part")
        let fm = FileManager.default
        if fm.fileExists(atPath: tempURL.path) {
            try? fm.removeItem(at: tempURL)
        }
        fm.createFile(atPath: tempURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tempURL)

        var chunkBuffer = Data()
        chunkBuffer.reserveCapacity(512 * 1024)
        var writtenForFile: Int64 = 0
        var lastReportedBytes: Int64 = 0

        do {
            for try await byte in asyncBytes {
                chunkBuffer.append(byte)
                if chunkBuffer.count >= 512 * 1024 {
                    try handle.write(contentsOf: chunkBuffer)
                    writtenForFile += Int64(chunkBuffer.count)
                    chunkBuffer.removeAll(keepingCapacity: true)
                    if writtenForFile - lastReportedBytes >= 2 * 1024 * 1024 {
                        lastReportedBytes = writtenForFile
                        overallProgress.completedUnitCount = min(totalBytes, baseCompletedBytes + writtenForFile)
                        progressHandler(overallProgress)
                    }
                }
            }
            if !chunkBuffer.isEmpty {
                try handle.write(contentsOf: chunkBuffer)
                writtenForFile += Int64(chunkBuffer.count)
            }
            try handle.close()
        } catch {
            try? handle.close()
            try? fm.removeItem(at: tempURL)
            throw error
        }

        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.moveItem(at: tempURL, to: destination)
    }

    public static func hasCompleteLocalModel(at directory: URL) -> Bool {
        let fm = FileManager.default
        let configURL = directory.appendingPathComponent("config.json")
        guard fm.fileExists(atPath: configURL.path),
              let files = try? fm.contentsOfDirectory(atPath: directory.path) else {
            return false
        }
        let hasWeights = files.contains { $0.hasSuffix(".safetensors") }
        let hasPartFiles = files.contains { $0.hasSuffix(".part") }
        return hasWeights && !hasPartFiles
    }

    public static func matches(path: String, patterns: [String]) -> Bool {
        guard !patterns.isEmpty else { return true }
        let fileName = (path as NSString).lastPathComponent
        for pattern in patterns {
            if globMatch(text: fileName, pattern: pattern) || globMatch(text: path, pattern: pattern) {
                return true
            }
        }
        return false
    }

    private static func globMatch(text: String, pattern: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: pattern)
            .replacingOccurrences(of: "\\*", with: ".*")
            .replacingOccurrences(of: "\\?", with: ".")
        let regexPattern = "^\(escaped)$"
        return text.range(of: regexPattern, options: .regularExpression) != nil
    }
}
