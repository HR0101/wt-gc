import Darwin
import Foundation

// MARK: - 定数

/// 走査に関する上限値と名前の一覧．
enum ScanLimits {
  /// 探索を始めるディレクトリを 0 とした最大探索深度．
  static let maxScanDepth = 4
  /// worktree の中でキャッシュと入れ子のリポジトリを探す深さ．
  static let maxSurveyDepth = 4
  /// 同時に起動する git サブプロセスの上限．
  static let maxConcurrentGitTasks = 8
  /// 同時に起動する gh サブプロセスの上限．
  static let maxConcurrentGhTasks = 8
  /// gh で 1 リポジトリあたりに取得する PR の件数．
  static let pullRequestLimit = 200
  /// 通常のサブプロセスを打ち切るまでの秒数．
  static let commandTimeoutSeconds = 60.0
  /// 変更用の git を打ち切るまでの秒数．大きな worktree の削除を途中で止めないよう長くする．
  static let writeTimeoutSeconds = 3_600.0
  /// ネットワークを使う gh を打ち切るまでの秒数．
  static let ghTimeoutSeconds = 20.0
  /// 探索時に潜らないディレクトリ名．
  static let excludedDirectoryNames: Set<String> = [
    ".build", "DerivedData", "node_modules", ".git", ".venv", "venv", "Pods", "target", ".swiftpm",
  ]
  /// 減量の対象になるキャッシュディレクトリ名．
  static let cacheDirectoryNames: Set<String> = [".build", "DerivedData", "node_modules"]
  /// PR の有無を調べなくてよい既定ブランチ名．
  static let defaultBranchNames: Set<String> = ["main", "master"]
}

/// git が無視しているファイルのうち，消えても作り直せるものの一覧．
enum RegenerableFiles {
  private static let names: Set<String> = [
    ".build", "DerivedData", "node_modules", ".swiftpm", ".venv", "venv", "Pods", "target",
    "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache", ".next", "next-env.d.ts",
    "test-results", ".DS_Store",
  ]
  private static let suffixes = [".pyc", ".tsbuildinfo"]

  /// 一覧にないものは，設定やデータの可能性があるので false を返す．
  static func contains(_ path: String) -> Bool {
    path.split(separator: "/").contains { component in
      names.contains(String(component)) || suffixes.contains { component.hasSuffix($0) }
    }
  }
}

enum TimeUnit {
  static let secondsPerMinute = 60
  static let secondsPerHour = 3_600
  static let secondsPerDay = 86_400
}

// MARK: - エラー

enum WtGcError: Error, Equatable, CustomStringConvertible {
  case usage(String)
  case executableNotFound(String)
  case commandFailed(command: String, detail: String)
  case commandTimedOut(String)
  case invalidPath(String)
  case scanRootNotFound(String)
  case unreadableDirectory(String)
  case notCheckoutRoot(String)
  case fileOperation(operation: String, path: String, reason: String)
  case agentDetectionFailed([String])

  var description: String {
    switch self {
    case .usage(let message):
      return message
    case .executableNotFound(let name):
      return "実行ファイルが見つかりません：\(name)"
    case .commandFailed(let command, let detail):
      return "コマンドが失敗しました：\(command)（\(detail)）"
    case .commandTimedOut(let command):
      return "コマンドが時間内に終わりませんでした：\(command)"
    case .invalidPath(let path):
      return "パスを解決できません：\(path)"
    case .scanRootNotFound(let path):
      return "走査先のディレクトリがありません：\(path)．"
        + "リポジトリを置いている場所を，--root PATH か環境変数 \(ScanRoot.variableName) で指定してください．"
    case .unreadableDirectory(let path):
      return "ディレクトリを読み取れません：\(path)"
    case .notCheckoutRoot(let path):
      return "git の作業ツリーとして認識できません：\(path)"
    case .fileOperation(let operation, let path, let reason):
      return "\(operation)に失敗しました：\(path)（\(reason)）"
    case .agentDetectionFailed(let reasons):
      return "稼働中の AI CLI を確認できないため，変更を中止しました：\(reasons.joined(separator: "，"))"
    }
  }
}

// MARK: - サブプロセス実行

struct CommandRequest: Sendable {
  let executablePath: String
  let arguments: [String]
  var environment: [String: String] = ProcessInfo.processInfo.environment
  var currentDirectory: String?
  var timeoutSeconds: Double = ScanLimits.commandTimeoutSeconds

  var summary: String {
    ([PathTool.baseName(executablePath)] + arguments).joined(separator: " ")
  }
}

struct CommandResult: Sendable {
  let exitCode: Int32
  let standardOutput: Data
  let standardError: Data

  var outputText: String { String(decoding: standardOutput, as: UTF8.self) }
  var errorText: String {
    String(decoding: standardError, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

/// 複数スレッドから安全に読み書きできる値の入れ物．
final class LockedValue<Value: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Value

  init(_ value: Value) { self.value = value }

  func set(_ newValue: Value) { lock.withLock { value = newValue } }
  func get() -> Value { lock.withLock { value } }
}

/// サブプロセスを起動し，出力と終了コードを返す．
enum CommandRunner {
  private static let queue = DispatchQueue(label: "wt-gc.command", attributes: .concurrent)

  static func run(_ request: CommandRequest) async throws -> CommandResult {
    // 待機で Swift Concurrency のスレッドを塞がないよう，専用キューで実行する．
    try await withCheckedThrowingContinuation { continuation in
      queue.async {
        continuation.resume(with: Result { try runBlocking(request) })
      }
    }
  }

  private static func runBlocking(_ request: CommandRequest) throws -> CommandResult {
    let process = Process()
    let outputPipe = Pipe()
    let errorPipe = Pipe()
    process.executableURL = URL(fileURLWithPath: request.executablePath)
    process.arguments = request.arguments
    process.environment = request.environment
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = outputPipe
    process.standardError = errorPipe
    if let directory = request.currentDirectory {
      process.currentDirectoryURL = URL(fileURLWithPath: directory)
    }
    // waitUntilExit は終了の検知が遅く，大量の起動では待ち時間が目立つため，通知で受け取る．
    let exitSignal = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exitSignal.signal() }
    try process.run()

    let processId = process.processIdentifier
    let didTimeOut = LockedValue(false)
    let timeoutItem = DispatchWorkItem {
      didTimeOut.set(true)
      kill(processId, SIGKILL)
    }
    queue.asyncAfter(deadline: .now() + request.timeoutSeconds, execute: timeoutItem)

    // 標準出力と標準エラーを同時に読み，パイプの詰まりによる停止を防ぐ．
    let errorData = LockedValue(Data())
    let errorHandle = errorPipe.fileHandleForReading
    let errorGroup = DispatchGroup()
    queue.async(group: errorGroup) {
      errorData.set((try? errorHandle.readToEnd()) ?? Data())
    }
    let outputResult = Result { try outputPipe.fileHandleForReading.readToEnd() ?? Data() }
    errorGroup.wait()
    exitSignal.wait()
    timeoutItem.cancel()

    if didTimeOut.get() {
      throw WtGcError.commandTimedOut(request.summary)
    }
    return CommandResult(
      exitCode: process.terminationStatus,
      standardOutput: try outputResult.get(),
      standardError: errorData.get()
    )
  }
}

/// PATH と既知の場所から実行ファイルを探す．
enum ExecutableLocator {
  private static let fallbackDirectories = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]

  static func find(_ name: String) throws -> String {
    let searchPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
    let directories = searchPath.split(separator: ":").map(String.init) + fallbackDirectories
    for directory in directories where directory.hasPrefix("/") {
      let candidate = directory + "/" + name
      if FileManager.default.isExecutableFile(atPath: candidate) {
        return candidate
      }
    }
    throw WtGcError.executableNotFound(name)
  }
}

/// 同時実行数を制限する非同期セマフォ．
actor AsyncSemaphore {
  private let limit: Int
  private var runningCount = 0
  private var waiters: [CheckedContinuation<Void, Never>] = []
  /// 同時に実行された数の最大値（テストで上限を確かめるために記録する）．
  private(set) var peakCount = 0

  init(limit: Int) { self.limit = limit }

  func withPermit<Value: Sendable>(
    _ operation: @Sendable () async throws -> Value
  ) async rethrows -> Value {
    await acquire()
    defer { release() }
    return try await operation()
  }

  private func acquire() async {
    if runningCount < limit {
      runningCount += 1
      peakCount = max(peakCount, runningCount)
      return
    }
    // 空きは release から直接引き継ぐので，ここでは数を増やさない．
    await withCheckedContinuation { waiters.append($0) }
  }

  private func release() {
    if waiters.isEmpty {
      runningCount -= 1
    } else {
      waiters.removeFirst().resume()
    }
  }
}

// MARK: - パスとファイル

enum PathTool {
  /// シンボリックリンクを解決した絶対パスを返す．
  static func canonical(_ path: String) -> String? {
    guard let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
  }

  /// child が parent と同じか，その配下にあるかをパス要素の境界で判定する．
  static func isSameOrInside(_ child: String, of parent: String) -> Bool {
    if child == parent { return true }
    return child.hasPrefix(parent.hasSuffix("/") ? parent : parent + "/")
  }

  /// 文字列の中に path が現れるかを，パス要素の境界で判定する．
  static func isMentioned(_ path: String, in text: String) -> Bool {
    var searchStart = text.startIndex
    while let range = text.range(
      of: path, options: .literal, range: searchStart..<text.endIndex)
    {
      guard range.upperBound < text.endIndex else { return true }
      let next = text[range.upperBound]
      // App の後に App-foo のような名前が続く場合は，別のパスとみなす．
      if !next.isLetter, !next.isNumber, !"-_.".contains(next) { return true }
      searchStart = range.upperBound
    }
    return false
  }

  /// すべてのパスに共通する，最も深い親ディレクトリを返す．
  static func commonAncestor(_ paths: [String]) -> String {
    let componentLists = paths.map { $0.split(separator: "/") }
    guard var common = componentLists.first else { return "/" }
    for components in componentLists.dropFirst() {
      common = zip(common, components).prefix { $0.0 == $0.1 }.map(\.0)
    }
    return "/" + common.joined(separator: "/")
  }

  static func baseName(_ path: String) -> String {
    (path as NSString).lastPathComponent
  }

  static func parent(_ path: String) -> String {
    (path as NSString).deletingLastPathComponent
  }

  /// 先頭の ~ を展開する．シェルや git と同じ場所になるよう，環境変数 HOME を優先する．
  static func expandTilde(
    _ path: String, environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> String {
    guard path == "~" || path.hasPrefix("~/"),
      let home = environment["HOME"], home.hasPrefix("/")
    else { return (path as NSString).expandingTildeInPath }
    return (home as NSString).appendingPathComponent(String(path.dropFirst()))
  }

  static func exists(_ path: String) -> Bool {
    FileManager.default.fileExists(atPath: path)
  }

  /// リンクをたどらずに情報を取得する．
  static func linkStatus(_ path: String) -> stat? {
    var info = stat()
    return lstat(path, &info) == 0 ? info : nil
  }

  static func isRealDirectory(_ path: String) -> Bool {
    guard let info = linkStatus(path) else { return false }
    return info.st_mode & S_IFMT == S_IFDIR
  }

  static func modificationDate(_ path: String) -> Date? {
    guard let info = linkStatus(path) else { return nil }
    return Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
  }
}

/// 1 階層分のディレクトリの内容．
struct DirectoryListing: Sendable {
  /// シンボリックリンクを含まない子ディレクトリ名．
  var directoryNames: [String] = []
  /// .git（ディレクトリまたはファイル）があるか．
  var hasGitEntry = false

  static func read(_ path: String) throws -> DirectoryListing {
    guard let stream = opendir(path) else {
      throw WtGcError.unreadableDirectory(path)
    }
    defer { closedir(stream) }
    var listing = DirectoryListing()
    while let entry = readdir(stream) {
      let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
        pointer.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
          String(cString: $0)
        }
      }
      if name == "." || name == ".." { continue }
      if name == ".git" { listing.hasGitEntry = true }
      let type = Int32(entry.pointee.d_type)
      if type == DT_DIR || (type == DT_UNKNOWN && PathTool.isRealDirectory(path + "/" + name)) {
        listing.directoryNames.append(name)
      }
    }
    return listing
  }
}

/// 再帰探索で見つかった作業ツリーの候補．
struct DiscoveryResult: Sendable {
  var checkoutPaths: [String] = []
  var unreadablePaths: [String] = []
}

/// 除外ディレクトリを枝刈りしながら .git を探す．
enum DirectoryWalker {
  static func discover(root: String, maxDepth: Int) throws -> DiscoveryResult {
    var result = DiscoveryResult()
    var pending: [(path: String, depth: Int)] = [(root, 0)]
    while let current = pending.popLast() {
      let listing: DirectoryListing
      do {
        listing = try DirectoryListing.read(current.path)
      } catch {
        // 開始地点が読めないときは走査が成立しないので，エラーとして返す．
        if current.depth == 0 { throw error }
        result.unreadablePaths.append(current.path)
        continue
      }
      if listing.hasGitEntry { result.checkoutPaths.append(current.path) }
      guard current.depth < maxDepth else { continue }
      let prefix = current.path.hasSuffix("/") ? current.path : current.path + "/"
      for name in listing.directoryNames where !ScanLimits.excludedDirectoryNames.contains(name) {
        pending.append((prefix + name, current.depth + 1))
      }
    }
    result.checkoutPaths.sort()
    return result
  }
}

/// 作業ツリーの中にあるキャッシュと，入れ子になった別の作業ツリー．
struct ContentSurvey: Sendable {
  var cachePaths: [String] = []
  var nestedCheckoutPaths: [String] = []

  static func survey(worktreePath: String) -> ContentSurvey {
    var result = ContentSurvey()
    var pending: [(path: String, depth: Int)] = [(worktreePath, 0)]
    while let current = pending.popLast() {
      // 読めない階層は，キャッシュの減量候補から外れるだけなので読み飛ばす．
      guard let listing = try? DirectoryListing.read(current.path) else { continue }
      if current.depth > 0, listing.hasGitEntry {
        result.nestedCheckoutPaths.append(current.path)
        continue
      }
      for name in listing.directoryNames {
        let childPath = current.path + "/" + name
        if ScanLimits.cacheDirectoryNames.contains(name) {
          result.cachePaths.append(childPath)
        } else if !ScanLimits.excludedDirectoryNames.contains(name),
          current.depth < ScanLimits.maxSurveyDepth
        {
          pending.append((childPath, current.depth + 1))
        }
      }
    }
    result.cachePaths.sort()
    result.nestedCheckoutPaths.sort()
    return result
  }
}

/// ディレクトリが実際に占めている容量を求める．
enum DirectorySizer {
  /// stat の st_blocks が表す 1 ブロックのバイト数．
  private static let bytesPerBlock: Int64 = 512

  static func allocatedBytes(_ path: String) -> Int64 {
    guard let duplicatedPath = strdup(path) else { return 0 }
    defer { free(duplicatedPath) }
    var arguments: [UnsafeMutablePointer<CChar>?] = [duplicatedPath, nil]
    guard let stream = fts_open(&arguments, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else {
      return 0
    }
    defer { fts_close(stream) }
    var totalBytes: Int64 = 0
    while let entry = fts_read(stream) {
      // ディレクトリは行きと帰りで 2 回現れるので，帰りは数えない．
      if Int32(entry.pointee.fts_info) == FTS_DP { continue }
      guard let status = entry.pointee.fts_statp else { continue }
      totalBytes += Int64(status.pointee.st_blocks) * bytesPerBlock
    }
    return totalBytes
  }
}

// MARK: - git

/// git の呼び出しを 1 か所にまとめ，同時実行数と環境変数を管理する．
struct GitClient: Sendable {
  /// 呼び出し元の git フックなどから引き継ぐと，別のリポジトリを操作してしまう変数．
  private static let inheritedRepositoryVariables = [
    "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_PREFIX",
    "GIT_OBJECT_DIRECTORY", "GIT_NAMESPACE",
  ]

  let semaphore: AsyncSemaphore
  private let executablePath: String
  private let baseEnvironment: [String: String]

  init(extraEnvironment: [String: String] = [:]) throws {
    executablePath = try ExecutableLocator.find("git")
    semaphore = AsyncSemaphore(limit: ScanLimits.maxConcurrentGitTasks)
    var environment = ProcessInfo.processInfo.environment
    for name in Self.inheritedRepositoryVariables { environment[name] = nil }
    environment["LC_ALL"] = "C"
    environment["GIT_TERMINAL_PROMPT"] = "0"
    environment.merge(extraEnvironment) { _, new in new }
    baseEnvironment = environment
  }

  /// 読み取り用．任意ロックを取らないので，並列中の index.lock と競合しない．
  func read(_ arguments: [String], at path: String) async throws -> Data {
    var environment = baseEnvironment
    environment["GIT_OPTIONAL_LOCKS"] = "0"
    return try await run(
      arguments, at: path, environment: environment,
      timeoutSeconds: ScanLimits.commandTimeoutSeconds)
  }

  /// 変更用．git 自身のロックと安全確認をそのまま使う．
  func write(_ arguments: [String], at path: String) async throws {
    _ = try await run(
      arguments, at: path, environment: baseEnvironment,
      timeoutSeconds: ScanLimits.writeTimeoutSeconds)
  }

  private func run(
    _ arguments: [String], at path: String, environment: [String: String],
    timeoutSeconds: Double
  ) async throws -> Data {
    let request = CommandRequest(
      executablePath: executablePath, arguments: ["-C", path] + arguments,
      environment: environment, timeoutSeconds: timeoutSeconds)
    let result = try await semaphore.withPermit { try await CommandRunner.run(request) }
    guard result.exitCode == 0 else {
      let detail = result.errorText.isEmpty ? "終了コード \(result.exitCode)" : result.errorText
      throw WtGcError.commandFailed(command: request.summary, detail: detail)
    }
    return result.standardOutput
  }
}

/// 作業ツリー 1 つの位置情報．
struct Checkout: Sendable, Equatable {
  let path: String
  let gitDirectory: String
  let commonDirectory: String

  /// git worktree add で作られた作業ツリーか（本体とサブモジュールは false）．
  var isLinkedWorktree: Bool { gitDirectory != commonDirectory }
  var isLocked: Bool { PathTool.exists(gitDirectory + "/locked") }

  /// チェックアウト中のブランチが既定ブランチか．読めないときは false とし，PR を調べる側に倒す．
  var isOnDefaultBranch: Bool {
    let prefix = "ref: refs/heads/"
    guard let text = try? String(contentsOfFile: gitDirectory + "/HEAD", encoding: .utf8),
      text.hasPrefix(prefix)
    else { return false }
    let branch = text.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
    return ScanLimits.defaultBranchNames.contains(branch)
  }

  /// 共通 git ディレクトリから親リポジトリの名前を求める．
  var repositoryName: String {
    let name = PathTool.baseName(commonDirectory)
    if name.hasPrefix(".") { return PathTool.baseName(PathTool.parent(commonDirectory)) }
    return name.hasSuffix(".git") ? (name as NSString).deletingPathExtension : name
  }
}

/// 上流ブランチの状態．
enum UpstreamState: Sendable, Equatable {
  /// 上流が設定されていない．
  case notConfigured
  /// 設定はあるが参照先がなく，未 push 数を判定できない．
  case missing
  /// 同じリポジトリのローカルブランチを上流にしている．
  case localBranch
  case tracking(unpushedCount: Int)

  var unpushedCount: Int? {
    if case .tracking(let count) = self { return count }
    return nil
  }
}

/// git status --porcelain=v2 --branch -z の解析結果．
struct ParsedStatus: Sendable, Equatable {
  var branch = ""
  var headCommit = ""
  var upstreamName: String?
  var aheadCount: Int?
  var changedPaths: [String] = []
  /// git が無視しているパス．変更としては数えない．
  var ignoredPaths: [String] = []

  var isDirty: Bool { !changedPaths.isEmpty }
  var upstream: UpstreamState {
    guard upstreamName != nil else { return .notConfigured }
    guard let aheadCount else { return .missing }
    return .tracking(unpushedCount: aheadCount)
  }

  /// レコードの種類ごとの，パスより前にある空白の数．
  private static let separatorCounts: [Character: Int] = [
    "1": 8, "2": 9, "u": 10, "?": 1, "!": 1,
  ]

  static func parse(_ data: Data) -> ParsedStatus {
    var status = ParsedStatus()
    var records = data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }.makeIterator()
    while let record = records.next() {
      guard let kind = record.first else { continue }
      if kind == "#" {
        status.applyHeader(record)
        continue
      }
      let fields = record.split(
        separator: " ", maxSplits: separatorCounts[kind] ?? 0, omittingEmptySubsequences: false)
      let path = String(fields.last ?? "")
      if kind == "!" {
        status.ignoredPaths.append(path)
        continue
      }
      status.changedPaths.append(path)
      // 名前の変更では，直後のレコードが変更前のパスになる．
      if kind == "2" { _ = records.next() }
    }
    return status
  }

  private mutating func applyHeader(_ record: String) {
    let fieldCount = 3
    let fields = record.split(separator: " ", maxSplits: fieldCount - 1).map(String.init)
    guard fields.count == fieldCount else { return }
    switch fields[1] {
    case "branch.oid":
      headCommit = fields[2]
    case "branch.head":
      branch = fields[2]
    case "branch.upstream":
      upstreamName = fields[2]
    case "branch.ab":
      aheadCount = fields[2].split(separator: " ").first.flatMap { Int($0.dropFirst()) }
    default:
      break
    }
  }
}

// MARK: - PR

struct PullRequest: Codable, Sendable, Equatable {
  static let openState = "OPEN"
  static let finishedStates: Set<String> = ["MERGED", "CLOSED"]

  let number: Int
  let headRefName: String
  /// PR の先頭コミット．同じ名前の別ブランチとの取り違えを防ぐために使う．
  let headRefOid: String
  let state: String
}

/// PR を問い合わせるリポジトリの範囲．
enum PullRequestScope: Sendable {
  /// 既定ブランチ以外をチェックアウトしているリポジトリ（一覧表示用）．
  case nonDefaultBranches
  /// linked worktree を持つリポジトリ（削除の判定用）．
  case linkedWorktrees

  func needsQuery(_ checkouts: [Checkout]) -> Bool {
    switch self {
    case .nonDefaultBranches: return checkouts.contains { !$0.isOnDefaultBranch }
    case .linkedWorktrees: return checkouts.contains(where: \.isLinkedWorktree)
    }
  }
}

protocol PullRequestProviding: Sendable {
  func fetchPullRequests(repositoryPath: String) async throws -> [PullRequest]
}

/// gh コマンドで PR の一覧を取得する．
struct GhPullRequestProvider: PullRequestProviding {
  private let semaphore = AsyncSemaphore(limit: ScanLimits.maxConcurrentGhTasks)

  func fetchPullRequests(repositoryPath: String) async throws -> [PullRequest] {
    var environment = ProcessInfo.processInfo.environment
    environment["GH_PROMPT_DISABLED"] = "1"
    environment["NO_COLOR"] = "1"
    environment["GIT_OPTIONAL_LOCKS"] = "0"
    let request = CommandRequest(
      executablePath: try ExecutableLocator.find("gh"),
      arguments: [
        "pr", "list", "--state", "all", "--limit", String(ScanLimits.pullRequestLimit),
        "--json", "number,headRefName,headRefOid,state",
      ],
      environment: environment,
      currentDirectory: repositoryPath,
      timeoutSeconds: ScanLimits.ghTimeoutSeconds
    )
    let result = try await semaphore.withPermit { try await CommandRunner.run(request) }
    guard result.exitCode == 0 else {
      throw WtGcError.commandFailed(command: "gh pr list", detail: result.errorText)
    }
    return try JSONDecoder().decode([PullRequest].self, from: result.standardOutput)
  }
}

/// ブランチに紐付く PR の検索結果．
enum PullRequestLookup: Sendable, Equatable {
  case found(PullRequest)
  case notFound
  /// 問い合わせの範囲外なので調べていない．
  case notQueried
  /// --no-gh の指定，または取得の失敗により分からない．
  case unavailable

  var pullRequest: PullRequest? {
    if case .found(let pullRequest) = self { return pullRequest }
    return nil
  }
}

/// 親リポジトリ単位で取得した PR の一覧．
enum RepositoryPullRequests: Sendable {
  case available([PullRequest])
  case notQueried
  case unavailable(reason: String)

  func lookup(branch: String) -> PullRequestLookup {
    let pullRequests: [PullRequest]
    switch self {
    case .available(let list): pullRequests = list
    case .notQueried: return .notQueried
    case .unavailable: return .unavailable
    }
    let matches = pullRequests.filter { $0.headRefName == branch }
    // 同じブランチ名の PR が複数あるときは，開いているものを優先して保護側に倒す．
    let selected =
      matches.first { $0.state == PullRequest.openState } ?? matches.max { $0.number < $1.number }
    return selected.map(PullRequestLookup.found) ?? .notFound
  }
}

// MARK: - 走査

struct CacheDirectory: Sendable, Equatable {
  let path: String
  let bytes: Int64
}

/// PR とプロセスの調査を待たずに分かる，作業ツリー 1 つの情報．
struct CheckoutFacts: Sendable {
  let checkout: Checkout
  let status: ParsedStatus
  let upstream: UpstreamState
  let caches: [CacheDirectory]
  let nestedCheckoutPaths: [String]
  let idleDays: Int
}

/// 作業ツリー 1 つの検査結果．
struct Inspection: Sendable {
  let checkout: Checkout
  let branch: String
  let headCommit: String
  let isDirty: Bool
  /// 無視されているファイルのうち，作り直せると判断できないもの．
  let preciousIgnoredPaths: [String]
  let upstream: UpstreamState
  let pullRequest: PullRequestLookup
  /// HEAD のコミットが PR に含まれているか．
  let isHeadInPullRequest: Bool
  let usage: CheckoutUsage
  let caches: [CacheDirectory]
  let nestedCheckoutPaths: [String]
  let idleDays: Int

  var cacheBytes: Int64 { caches.reduce(0) { $0 + $1.bytes } }
}

/// 検査できなかった作業ツリー．
struct ScanFailure: Sendable {
  let path: String
  let reason: String
}

struct CheckoutDiscovery: Sendable {
  var checkouts: [Checkout] = []
  var failures: [ScanFailure] = []
}

struct ScanResult: Sendable {
  var inspections: [Inspection] = []
  var failures: [ScanFailure] = []
  /// 共通 git ディレクトリをキーにした PR の一覧．
  var pullRequests: [String: RepositoryPullRequests] = [:]
  var agents = ActiveAgentSnapshot()
}

/// 作業ツリーの発見と，git による並列検査を担当する．
struct WorktreeScanner: Sendable {
  let git: GitClient
  /// nil のときは PR を問い合わせない（--no-gh）．
  let pullRequestProvider: (any PullRequestProviding)?
  var pullRequestScope = PullRequestScope.linkedWorktrees
  let agentProvider: any ActiveAgentProviding

  func scan(root: String, maxDepth: Int = ScanLimits.maxScanDepth) async throws -> ScanResult {
    try await scan(discovery: discoverCheckouts(root: root, maxDepth: maxDepth))
  }

  func scan(discovery: CheckoutDiscovery) async throws -> ScanResult {
    // 時間のかかる gh と lsof を待つ間に git の検査を進め，最後に結果を突き合わせる．
    let usageTask = Task {
      let snapshot = await agentProvider.snapshot()
      return (snapshot, snapshot.assignUsage(to: discovery.checkouts.map(\.path)))
    }
    let pullRequestTask = Task { await fetchPullRequests(checkouts: discovery.checkouts) }

    var result = ScanResult(failures: discovery.failures)
    await withTaskGroup(of: Result<Inspection, InspectionError>.self) { group in
      for checkout in discovery.checkouts {
        group.addTask {
          do {
            let facts = try await gatherFacts(checkout)
            let pullRequests = await pullRequestTask.value[checkout.commonDirectory]
            let usage = await usageTask.value.1[checkout.path] ?? CheckoutUsage()
            return .success(
              try await complete(facts, pullRequests: pullRequests, usage: usage))
          } catch {
            return .failure(InspectionError(path: checkout.path, reason: String(describing: error)))
          }
        }
      }
      for await outcome in group {
        switch outcome {
        case .success(let inspection):
          result.inspections.append(inspection)
        case .failure(let error):
          result.failures.append(ScanFailure(path: error.path, reason: error.reason))
        }
      }
    }
    result.agents = await usageTask.value.0
    result.pullRequests = await pullRequestTask.value
    result.inspections.sort { $0.checkout.path < $1.checkout.path }
    result.failures.sort { $0.path < $1.path }
    return result
  }

  /// .git を探し，それぞれの git ディレクトリの位置を解決する．
  func discoverCheckouts(root: String, maxDepth: Int) async throws -> CheckoutDiscovery {
    guard let canonicalRoot = PathTool.canonical(root) else { throw WtGcError.invalidPath(root) }
    let found = try DirectoryWalker.discover(root: canonicalRoot, maxDepth: maxDepth)
    var discovery = CheckoutDiscovery()
    discovery.failures = found.unreadablePaths.map {
      ScanFailure(path: $0, reason: "ディレクトリを読み取れません")
    }
    await withTaskGroup(of: Result<Checkout, InspectionError>.self) { group in
      for path in found.checkoutPaths {
        group.addTask {
          do {
            return .success(try await resolveCheckout(path))
          } catch {
            return .failure(InspectionError(path: path, reason: String(describing: error)))
          }
        }
      }
      for await outcome in group {
        switch outcome {
        case .success(let checkout):
          discovery.checkouts.append(checkout)
        case .failure(let error):
          discovery.failures.append(ScanFailure(path: error.path, reason: error.reason))
        }
      }
    }
    discovery.checkouts.sort { $0.path < $1.path }
    return discovery
  }

  func resolveCheckout(_ path: String) async throws -> Checkout {
    let output = try await git.read(
      ["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-dir", "--git-common-dir"],
      at: path)
    let paths = String(decoding: output, as: UTF8.self).split(separator: "\n")
      .compactMap { PathTool.canonical(String($0)) }
    let expectedPathCount = 3
    // 壊れた .git を飛ばして上位のリポジトリが返ることがあるため，一致を確かめる．
    guard paths.count == expectedPathCount, paths[0] == PathTool.canonical(path) else {
      throw WtGcError.notCheckoutRoot(path)
    }
    return Checkout(path: paths[0], gitDirectory: paths[1], commonDirectory: paths[2])
  }

  /// 作業ツリー 1 つを検査する．削除直前の再確認でも同じ処理を使う．
  func inspect(
    _ checkout: Checkout, pullRequests: RepositoryPullRequests?, usage: CheckoutUsage
  ) async throws -> Inspection {
    try await complete(gatherFacts(checkout), pullRequests: pullRequests, usage: usage)
  }

  /// 作業ツリーと git ディレクトリだけから分かる情報を集める．
  private func gatherFacts(_ checkout: Checkout) async throws -> CheckoutFacts {
    let status = try await readStatus(checkout)
    let survey = ContentSurvey.survey(worktreePath: checkout.path)
    let cachePaths = try await excludeTrackedCaches(survey.cachePaths, worktreePath: checkout.path)
    return CheckoutFacts(
      checkout: checkout,
      status: status,
      upstream: try await resolveUpstream(status.upstream, checkout: checkout),
      caches: cachePaths.map {
        CacheDirectory(path: $0, bytes: DirectorySizer.allocatedBytes($0))
      },
      nestedCheckoutPaths: survey.nestedCheckoutPaths,
      idleDays: idleDays(checkout: checkout, changedPaths: status.changedPaths, now: Date())
    )
  }

  /// 集めた情報に，PR とプロセスの調査結果を合わせる．
  private func complete(
    _ facts: CheckoutFacts, pullRequests: RepositoryPullRequests?, usage: CheckoutUsage
  ) async throws -> Inspection {
    let checkout = facts.checkout
    let status = facts.status
    let pullRequest = pullRequests?.lookup(branch: status.branch) ?? .unavailable
    return Inspection(
      checkout: checkout,
      branch: status.branch,
      headCommit: status.headCommit,
      isDirty: status.isDirty,
      preciousIgnoredPaths: status.ignoredPaths.filter { !RegenerableFiles.contains($0) },
      upstream: facts.upstream,
      pullRequest: pullRequest,
      isHeadInPullRequest: try await isHead(
        status.headCommit, in: pullRequest.pullRequest, checkout: checkout),
      usage: usage,
      caches: facts.caches,
      nestedCheckoutPaths: facts.nestedCheckoutPaths,
      idleDays: facts.idleDays
    )
  }

  /// 利用者の git 設定で検査結果が変わらないよう，関係する項目を明示する．
  private func readStatus(_ checkout: Checkout) async throws -> ParsedStatus {
    var arguments = [
      "status", "--porcelain=v2", "--branch", "--ahead-behind", "-z",
      "--untracked-files=normal", "--ignore-submodules=none",
    ]
    // 無視されたファイルは，worktree を削除する判断にだけ必要になる．
    if checkout.isLinkedWorktree { arguments.append("--ignored=matching") }
    return ParsedStatus.parse(try await git.read(arguments, at: checkout.path))
  }

  /// 同名の別ブランチや，マージ後に積まれたコミットを，マージ済みと取り違えないように確かめる．
  private func isHead(
    _ headCommit: String, in pullRequest: PullRequest?, checkout: Checkout
  ) async throws -> Bool {
    guard let pullRequest else { return false }
    if pullRequest.headRefOid == headCommit { return true }
    guard checkout.isLinkedWorktree else { return false }
    do {
      _ = try await git.read(
        ["merge-base", "--is-ancestor", headCommit, pullRequest.headRefOid], at: checkout.path)
      return true
    } catch WtGcError.commandFailed {
      // 祖先でない場合と，PR のコミットが手元にない場合は，どちらも確認できないものとして扱う．
      return false
    }
  }

  /// 上流がローカルブランチの場合は push 済みと言えないので区別する．
  private func resolveUpstream(
    _ upstream: UpstreamState, checkout: Checkout
  ) async throws -> UpstreamState {
    guard checkout.isLinkedWorktree, case .tracking = upstream else { return upstream }
    let output = try await git.read(
      ["rev-parse", "--symbolic-full-name", "@{upstream}"], at: checkout.path)
    let isRemote = String(decoding: output, as: UTF8.self).hasPrefix("refs/remotes/")
    return isRemote ? upstream : .localBranch
  }

  /// git で管理されているファイルを含むディレクトリは，再生成できないので候補から外す．
  private func excludeTrackedCaches(
    _ cachePaths: [String], worktreePath: String
  ) async throws -> [String] {
    guard !cachePaths.isEmpty else { return [] }
    let output = try await git.read(
      ["--literal-pathspecs", "ls-files", "-z", "--"] + cachePaths, at: worktreePath)
    let trackedPaths = output.split(separator: 0).map {
      worktreePath + "/" + String(decoding: $0, as: UTF8.self)
    }
    return cachePaths.filter { cachePath in
      !trackedPaths.contains { PathTool.isSameOrInside($0, of: cachePath) }
    }
  }

  /// HEAD，index，reflog，変更中のファイルのうち，最も新しい更新からの経過日数を求める．
  private func idleDays(checkout: Checkout, changedPaths: [String], now: Date) -> Int {
    let gitFiles = ["HEAD", "index", "logs/HEAD"].map { checkout.gitDirectory + "/" + $0 }
    let changedFiles = changedPaths.map { checkout.path + "/" + $0 }
    let dates = (gitFiles + changedFiles).compactMap(PathTool.modificationDate)
    // 日時が 1 つも取れないときは，使用中とみなして減量の対象から外す．
    guard let latest = dates.max() else { return 0 }
    return max(0, Int(now.timeIntervalSince(latest)) / TimeUnit.secondsPerDay)
  }

  /// 親リポジトリごとに 1 回だけ PR を取得する．
  private func fetchPullRequests(
    checkouts: [Checkout]
  ) async -> [String: RepositoryPullRequests] {
    guard let provider = pullRequestProvider else { return [:] }
    let repositories = Dictionary(grouping: checkouts, by: \.commonDirectory)
    let targets = repositories.filter { pullRequestScope.needsQuery($0.value) }
    let skipped = repositories.keys.filter { targets[$0] == nil }
    return await withTaskGroup(of: (String, RepositoryPullRequests).self) { group in
      for (commonDirectory, members) in targets {
        let path = members[0].path
        group.addTask {
          do {
            let pullRequests = try await provider.fetchPullRequests(repositoryPath: path)
            return (commonDirectory, .available(pullRequests))
          } catch {
            return (commonDirectory, .unavailable(reason: String(describing: error)))
          }
        }
      }
      let initial = Dictionary(
        uniqueKeysWithValues: skipped.map { ($0, RepositoryPullRequests.notQueried) })
      return await group.reduce(into: initial) { $0[$1.0] = $1.1 }
    }
  }
}

/// 並列タスクの中で起きた失敗を，対象のパスと一緒に運ぶ．
struct InspectionError: Error {
  let path: String
  let reason: String
}
