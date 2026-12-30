import Darwin
import Foundation

// MARK: - worktrees.json のスキーマ

struct MemoryState: Codable, Sendable, Equatable {
  var pressureLevel: String
  var swapUsedMb: Int?
  var diskFreeGb: Double?

  /// 取得できなかった値も，キーを省かずに null で書き出す．
  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(pressureLevel, forKey: .pressureLevel)
    try container.encode(swapUsedMb, forKey: .swapUsedMb)
    try container.encode(diskFreeGb, forKey: .diskFreeGb)
  }
}

struct HealthWarning: Codable, Sendable, Equatable {
  enum Kind: String, Codable, Sendable {
    case staleIndexLock = "stale_index_lock"
    case orphanSourceKitLsp = "orphan_sourcekit_lsp"
    case idleSourceKitLsp = "idle_sourcekit_lsp"
    case highSwap = "high_swap"
    case lowDisk = "low_disk"
    case staleRegistration = "stale_worktree_registration"
  }

  let kind: Kind
  var path: String?
  var ageSeconds: Int?
  var pid: Int32?
  var count: Int?
}

struct WorktreeRecord: Codable, Sendable, Equatable {
  let path: String
  let repo: String
  let branch: String
  let dirty: Bool
  let unpushedCount: Int?
  let prNumber: Int?
  let prState: String?
  let activeAgentPids: [Int32]
  let cacheBytes: Int64
  let idleDays: Int
  let assignedPort: Int
  let candidateAction: String
  /// 完全削除の対象にしない理由の符号．空の場合だけ candidateAction が prune になる．
  let protectionReasons: [String]

  init(inspection: Inspection) {
    path = inspection.checkout.path
    repo = inspection.checkout.repositoryName
    branch = inspection.branch
    dirty = inspection.isDirty
    unpushedCount = inspection.upstream.unpushedCount
    prNumber = inspection.pullRequest.pullRequest?.number
    prState = inspection.pullRequest.pullRequest?.state
    activeAgentPids = inspection.usage.agentPids
    cacheBytes = inspection.cacheBytes
    idleDays = inspection.idleDays
    assignedPort = EnvAllocator.allocate(canonicalPath: inspection.checkout.path).port
    candidateAction = SafetyPolicy.candidateAction(for: inspection).rawValue
    protectionReasons = SafetyPolicy.pruneProtections(for: inspection).map(\.code)
  }

  /// 値がない項目も，読み手が判別できるように null で書き出す．
  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(path, forKey: .path)
    try container.encode(repo, forKey: .repo)
    try container.encode(branch, forKey: .branch)
    try container.encode(dirty, forKey: .dirty)
    try container.encode(unpushedCount, forKey: .unpushedCount)
    try container.encode(prNumber, forKey: .prNumber)
    try container.encode(prState, forKey: .prState)
    try container.encode(activeAgentPids, forKey: .activeAgentPids)
    try container.encode(cacheBytes, forKey: .cacheBytes)
    try container.encode(idleDays, forKey: .idleDays)
    try container.encode(assignedPort, forKey: .assignedPort)
    try container.encode(candidateAction, forKey: .candidateAction)
    try container.encode(protectionReasons, forKey: .protectionReasons)
  }
}

struct WorktreesDocument: Codable, Sendable, Equatable {
  static let currentSchemaVersion = 1

  var schemaVersion = currentSchemaVersion
  let updatedAt: Int
  let memory: MemoryState
  let warnings: [HealthWarning]
  let worktrees: [WorktreeRecord]
}

/// 削除した worktree を復元するための記録．
struct RemovalRecord: Codable, Sendable, Equatable {
  let removedAt: Int
  let path: String
  let commonDirectory: String
  let branch: String
  let headCommit: String
  let restoreCommand: String

  init(inspection: Inspection, removedAt: Date) {
    self.removedAt = Int(removedAt.timeIntervalSince1970)
    path = inspection.checkout.path
    commonDirectory = inspection.checkout.commonDirectory
    branch = inspection.branch
    headCommit = inspection.headCommit
    let quoted = [commonDirectory, path, branch].map(EnvAllocation.shellQuote)
    restoreCommand = "git -C \(quoted[0]) worktree add \(quoted[1]) \(quoted[2])"
  }
}

enum JsonOutput {
  /// 1 行に 1 件を記録する形式で書き出す．
  static func encodeLine(_ value: some Encodable) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value) + Data("\n".utf8)
  }

  static func encode(_ value: some Encodable) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
  }
}

// MARK: - 状態ファイル

/// devflow の状態ディレクトリにある worktrees.json を書き込む．
struct StateStore: Sendable {
  static let directoryVariableName = "DEVFLOW_STATE_DIR"
  private static let defaultDirectory = "~/.local/state/devflow"
  private static let fileMode: mode_t = 0o600
  private static let directoryMode = 0o700

  let directory: String

  var worktreesPath: String { directory + "/worktrees.json" }
  var sessionsDirectory: String { directory + "/sessions" }
  var historyPath: String { directory + "/wt-gc-history.jsonl" }

  /// 環境変数があれば，その場所を出力先にする．
  static func fromEnvironment(
    _ environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> StateStore {
    let configured = environment[directoryVariableName].flatMap { $0.isEmpty ? nil : $0 }
    return StateStore(
      directory: PathTool.expandTilde(configured ?? defaultDirectory, environment: environment))
  }

  func save(_ document: WorktreesDocument) throws {
    try createDirectory()
    try replaceAtomically(JsonOutput.encode(document))
  }

  /// 走査した範囲だけを新しい結果に置き換え，範囲外の worktree の情報は残す．
  func saveMerging(_ document: WorktreesDocument, scannedRoot: String) throws {
    try withExclusiveLock {
      let previous = loadDocument()
      let isKept = { (path: String) in
        !PathTool.isSameOrInside(path, of: scannedRoot) && PathTool.exists(path)
      }
      let keptWorktrees = previous?.worktrees.filter { isKept($0.path) } ?? []
      let currentWarningPaths = Set(document.warnings.compactMap(\.path))
      let keptWarnings = previous?.warnings.filter { warning in
        guard warning.kind == .staleIndexLock, let path = warning.path else { return false }
        return isKept(path) && !currentWarningPaths.contains(path)
      }
      try save(
        WorktreesDocument(
          updatedAt: document.updatedAt, memory: document.memory,
          warnings: document.warnings + (keptWarnings ?? []),
          worktrees: (document.worktrees + keptWorktrees).sorted { $0.path < $1.path }))
    }
  }

  /// 削除した worktree を一覧から外す．状態ファイルがまだない場合は何もしない．
  func removeWorktrees(at paths: Set<String>) throws {
    guard !paths.isEmpty, PathTool.exists(worktreesPath) else { return }
    try withExclusiveLock {
      guard let previous = loadDocument() else { return }
      try save(
        WorktreesDocument(
          updatedAt: previous.updatedAt, memory: previous.memory, warnings: previous.warnings,
          worktrees: previous.worktrees.filter { !paths.contains($0.path) }))
    }
  }

  /// 復元に必要な情報を，削除の前に追記する．
  func appendHistory(_ record: RemovalRecord) throws {
    try createDirectory()
    try writeSynchronously(
      JsonOutput.encodeLine(record), to: historyPath, flags: O_APPEND | O_CREAT | O_NOFOLLOW)
  }

  /// 読めない，または版が異なる内容は引き継がず，新しい結果で作り直す．
  private func loadDocument() -> WorktreesDocument? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: worktreesPath)),
      let document = try? JSONDecoder().decode(WorktreesDocument.self, from: data),
      document.schemaVersion == WorktreesDocument.currentSchemaVersion
    else { return nil }
    return document
  }

  private func createDirectory() throws {
    try FileManager.default.createDirectory(
      atPath: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: Self.directoryMode])
  }

  /// 読み取りから書き込みまでの間に，別の wt-gc の結果を消さないようにする．
  private func withExclusiveLock(_ body: () throws -> Void) throws {
    try createDirectory()
    let descriptor = open(directory, O_RDONLY | O_CLOEXEC)
    guard descriptor >= 0 else { throw Self.systemError("ロック", path: directory) }
    // 閉じるとロックも外れる．
    defer { close(descriptor) }
    while flock(descriptor, LOCK_EX) != 0 {
      guard errno == EINTR else { throw Self.systemError("ロック", path: directory) }
    }
    try body()
  }

  /// 同じディレクトリの一時ファイルに書き，fsync してから rename(2) で置き換える．
  private func replaceAtomically(_ data: Data) throws {
    let temporaryPath = "\(directory)/.worktrees.json.\(UUID().uuidString).tmp"
    do {
      try writeSynchronously(data, to: temporaryPath, flags: O_CREAT | O_EXCL)
      guard rename(temporaryPath, worktreesPath) == 0 else {
        throw Self.systemError("置換", path: worktreesPath)
      }
    } catch {
      unlink(temporaryPath)
      throw error
    }
    try synchronizeDirectory()
  }

  private func writeSynchronously(_ data: Data, to path: String, flags: Int32) throws {
    let descriptor = open(path, O_WRONLY | O_CLOEXEC | flags, Self.fileMode)
    guard descriptor >= 0 else { throw Self.systemError("作成", path: path) }
    defer { close(descriptor) }
    guard fchmod(descriptor, Self.fileMode) == 0 else {
      throw Self.systemError("権限の設定", path: path)
    }
    try data.withUnsafeBytes { buffer in
      var offset = 0
      while offset < buffer.count {
        let written = write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
        if written < 0 {
          if errno == EINTR { continue }
          throw Self.systemError("書き込み", path: path)
        }
        offset += written
      }
    }
    guard fsync(descriptor) == 0 else { throw Self.systemError("同期", path: path) }
  }

  /// rename の結果も電源断で失われないよう，ディレクトリを同期する．
  private func synchronizeDirectory() throws {
    let descriptor = open(directory, O_RDONLY | O_CLOEXEC)
    guard descriptor >= 0 else { throw Self.systemError("同期", path: directory) }
    defer { close(descriptor) }
    guard fsync(descriptor) == 0 else { throw Self.systemError("同期", path: directory) }
  }

  private static func systemError(_ operation: String, path: String) -> WtGcError {
    .fileOperation(operation: operation, path: path, reason: String(cString: strerror(errno)))
  }
}

// MARK: - sessions の読み取り

/// sessions/*.json から，稼働中の AI CLI の PID と作業場所を読み取る．
struct SessionReader: Sendable {
  private struct SessionFile: Decodable {
    let pid: Int32
    let cwd: String
  }

  let directory: String

  func readActiveAgents() -> ActiveAgentSnapshot {
    // ディレクトリがまだないのは，セッションを記録する道具が未導入の状態であり正常とする．
    guard PathTool.exists(directory) else { return ActiveAgentSnapshot() }
    let names: [String]
    do {
      names = try FileManager.default.contentsOfDirectory(atPath: directory)
    } catch {
      return ActiveAgentSnapshot(failureReasons: ["セッション一覧を読めません：\(directory)"])
    }
    var snapshot = ActiveAgentSnapshot()
    for name in names.sorted() where name.hasSuffix(".json") && !name.hasPrefix(".") {
      let path = directory + "/" + name
      do {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let session = try JSONDecoder().decode(SessionFile.self, from: data)
        guard Self.isAlive(session.pid) else { continue }
        snapshot.agents.append(
          ActiveAgent(
            pid: session.pid, workingDirectory: PathTool.canonical(session.cwd) ?? session.cwd))
      } catch {
        // 読み取りの途中で終了したセッションのファイルは，消えているので対象外とする．
        if PathTool.exists(path) {
          snapshot.failureReasons.append("セッションファイルを解釈できません：\(path)")
        }
      }
    }
    return snapshot
  }

  /// 権限がなくて信号を送れないプロセスも，生存しているとみなす．
  private static func isAlive(_ pid: Int32) -> Bool {
    guard pid > 0 else { return false }
    return kill(pid, 0) == 0 || errno == EPERM
  }
}
