import Darwin
import Foundation

// MARK: - プロセス情報

struct ProcessEntry: Sendable, Equatable {
  let pid: Int32
  let parentPid: Int32
  let userId: UInt32
  let elapsedSeconds: Int
  let cpuPercent: Double
  let command: String

  var name: String { PathTool.baseName(command) }

  /// ps の 1 行（pid ppid uid stat etime pcpu comm）を解析する．終了処理中のプロセスは除く．
  static func parse(line: Substring) -> ProcessEntry? {
    let columnCount = 7
    let fields = line.split(separator: " ", maxSplits: columnCount - 1)
    guard fields.count == columnCount,
      let pid = Int32(fields[0]), let parentPid = Int32(fields[1]),
      let userId = UInt32(fields[2]), !fields[3].hasPrefix("Z"),
      let elapsedSeconds = parseElapsed(fields[4]), let cpuPercent = Double(fields[5])
    else { return nil }
    return ProcessEntry(
      pid: pid, parentPid: parentPid, userId: userId, elapsedSeconds: elapsedSeconds,
      cpuPercent: cpuPercent, command: fields[6].trimmingCharacters(in: .whitespaces))
  }

  /// [[日-]時:]分:秒 の経過時間を秒に直す．
  static func parseElapsed(_ text: Substring) -> Int? {
    let dayParts = text.split(separator: "-")
    guard let clock = dayParts.last, let days = dayParts.count == 2 ? Int(dayParts[0]) : 0 else {
      return nil
    }
    let units = clock.split(separator: ":").map { Int($0) }
    guard !units.contains(nil) else { return nil }
    let seconds = units.compactMap { $0 }.reduce(0) { $0 * TimeUnit.secondsPerMinute + $1 }
    return days * TimeUnit.secondsPerDay + seconds
  }
}

/// ps と lsof の呼び出しをまとめる．
struct ProcessInspector: Sendable {
  private static let psPath = "/bin/ps"
  private static let lsofPath = "/usr/sbin/lsof"

  func listProcesses() async throws -> [ProcessEntry] {
    let output = try await runPs(columns: "pid=,ppid=,uid=,stat=,etime=,pcpu=,comm=")
    return output.split(separator: "\n").compactMap(ProcessEntry.parse)
  }

  func listArguments() async throws -> [Int32: String] {
    let output = try await runPs(columns: "pid=,args=")
    return output.split(separator: "\n").reduce(into: [:]) { result, line in
      let fields = line.split(separator: " ", maxSplits: 1)
      guard fields.count == 2, let pid = Int32(fields[0]) else { return }
      result[pid] = String(fields[1])
    }
  }

  func workingDirectories(of pids: [Int32]) async throws -> [Int32: String] {
    guard !pids.isEmpty else { return [:] }
    return try await runLsof(["-a", "-d", "cwd", "-p", Self.joined(pids)])
      .compactMapValues(\.first)
  }

  /// 指定した利用者のすべてのプロセスについて，作業ディレクトリを 1 回の呼び出しで求める．
  func workingDirectories(ofUser userId: UInt32) async throws -> [Int32: String] {
    try await runLsof(["-a", "-d", "cwd", "-u", String(userId)]).compactMapValues(\.first)
  }

  /// 開いているファイルのパス（作業ディレクトリを含む）を返す．
  func openPaths(of pids: [Int32]) async throws -> [Int32: [String]] {
    guard !pids.isEmpty else { return [:] }
    return try await runLsof(["-p", Self.joined(pids)])
  }

  private static func joined(_ pids: [Int32]) -> String {
    pids.map(String.init).joined(separator: ",")
  }

  private func runLsof(_ filter: [String]) async throws -> [Int32: [String]] {
    let request = CommandRequest(
      executablePath: Self.lsofPath, arguments: ["-w", "-n", "-P"] + filter + ["-Fpn"],
      environment: Self.environment)
    // lsof は途中で終了した PID が 1 つでもあると 1 を返すため，出力の有無は呼び出し側で確かめる．
    let result = try await CommandRunner.run(request)
    return Self.parseOpenPaths(result.outputText)
  }

  static func parseOpenPaths(_ text: String) -> [Int32: [String]] {
    var result: [Int32: [String]] = [:]
    var currentPid: Int32?
    for line in text.split(separator: "\n") {
      if line.hasPrefix("p") {
        currentPid = Int32(line.dropFirst())
      } else if line.hasPrefix("n/"), let currentPid {
        result[currentPid, default: []].append(String(line.dropFirst()))
      }
    }
    return result
  }

  /// C ロケールでは lsof が日本語のパスを \x 表記に変えるため，UTF-8 を指定する．
  private static var environment: [String: String] {
    ProcessInfo.processInfo.environment.merging(["LC_ALL": "en_US.UTF-8"]) { _, new in new }
  }

  private func runPs(columns: String) async throws -> String {
    let request = CommandRequest(
      executablePath: Self.psPath, arguments: ["-axww", "-o", columns],
      environment: Self.environment)
    let result = try await CommandRunner.run(request)
    guard result.exitCode == 0 else {
      throw WtGcError.commandFailed(command: request.summary, detail: result.errorText)
    }
    return result.outputText
  }
}

// MARK: - 稼働中の AI CLI

struct ActiveAgent: Sendable, Equatable {
  let pid: Int32
  let workingDirectory: String
}

/// AI CLI に限らない，稼働中のプロセス 1 つの情報．
struct RunningProcess: Sendable, Equatable {
  let pid: Int32
  let name: String
  let workingDirectory: String?
  /// wt-gc を呼び出した側のプロセスでは，自分の引数との一致を避けるため nil にする．
  let arguments: String?
}

/// 作業ツリー 1 つを使っているプロセス．
struct CheckoutUsage: Sendable, Equatable {
  var agentPids: [Int32] = []
  /// AI CLI 以外のプロセス（シェルや開発サーバなど）．
  var otherProcesses: [RunningProcess] = []
}

struct ActiveAgentSnapshot: Sendable {
  var agents: [ActiveAgent] = []
  var processes: [RunningProcess] = []
  /// 空でないときは検出が不完全なので，変更を伴う操作を行わない．
  var failureReasons: [String] = []

  /// プロセスを，使っている作業ツリーに割り当てる．
  func assignUsage(to checkoutPaths: [String]) -> [String: CheckoutUsage] {
    var agentPids: [String: Set<Int32>] = [:]
    for agent in agents {
      guard let owner = Self.deepestOwner(of: agent.workingDirectory, in: checkoutPaths) else {
        continue
      }
      agentPids[owner, default: []].insert(agent.pid)
    }
    var result = agentPids.mapValues { CheckoutUsage(agentPids: $0.sorted()) }
    let ancestor = PathTool.commonAncestor(checkoutPaths)
    for process in processes {
      for path in Self.usedPaths(by: process, in: checkoutPaths, ancestor: ancestor)
      where agentPids[path]?.contains(process.pid) != true {
        result[path, default: CheckoutUsage()].otherProcesses.append(process)
      }
    }
    return result
  }

  func merging(_ other: ActiveAgentSnapshot) -> ActiveAgentSnapshot {
    ActiveAgentSnapshot(
      agents: agents + other.agents, processes: processes + other.processes,
      failureReasons: failureReasons + other.failureReasons)
  }

  /// 作業場所を含む，最も深い作業ツリーを返す．
  private static func deepestOwner(of directory: String, in checkoutPaths: [String]) -> String? {
    checkoutPaths
      .filter { PathTool.isSameOrInside(directory, of: $0) }
      .max { $0.utf8.count < $1.utf8.count }
  }

  /// 作業ディレクトリに加え，絶対パスで起動されたサーバなどを引数からも見つける．
  private static func usedPaths(
    by process: RunningProcess, in checkoutPaths: [String], ancestor: String
  ) -> Set<String> {
    var paths: Set<String> = []
    if let directory = process.workingDirectory,
      let owner = deepestOwner(of: directory, in: checkoutPaths)
    {
      paths.insert(owner)
    }
    // 共通の親が現れない引数は，どの作業ツリーとも一致しないので照合を省く．
    if let arguments = process.arguments, arguments.contains(ancestor) {
      paths.formUnion(checkoutPaths.filter { PathTool.isMentioned($0, in: arguments) })
    }
    return paths
  }
}

protocol ActiveAgentProviding: Sendable {
  func snapshot() async -> ActiveAgentSnapshot
}

/// wt-gc から見たプロセスの親子関係．
struct ProcessFamily: Sendable {
  /// wt-gc 自身と，そこから起動した子孫．
  let ownPids: Set<Int32>
  /// wt-gc を起動したシェルなどの祖先．
  let ancestorPids: Set<Int32>

  init(processes: [ProcessEntry], ownPid: Int32) {
    let parents = Dictionary(
      processes.map { ($0.pid, $0.parentPid) }, uniquingKeysWith: { first, _ in first })
    ancestorPids = Self.ancestors(of: ownPid, parents: parents)
    let descendants = parents.keys.filter {
      Self.ancestors(of: $0, parents: parents).contains(ownPid)
    }
    ownPids = Set(descendants).union([ownPid])
  }

  private static func ancestors(of pid: Int32, parents: [Int32: Int32]) -> Set<Int32> {
    var result: Set<Int32> = []
    var current = pid
    // PID 0 は自分自身を親に持つため，一度見た PID で打ち切る．
    while let parent = parents[current], result.insert(parent).inserted { current = parent }
    return result
  }
}

/// sessions の記録と，ps と lsof の結果を合わせて稼働中の AI CLI を求める．
struct ActiveAgentDetector: ActiveAgentProviding {
  private static let commandNames: Set<String> = [
    "claude", "codex", "agy", "gemini", "cursor-agent", "opencode", "aider",
  ]
  /// スクリプトとして AI CLI を動かす処理系．
  private static let interpreterNames: Set<String> = [
    "node", "bun", "deno", "python", "python3", "Python",
  ]
  /// 版番号が実行ファイル名になる Claude Code の配置場所．
  private static let versionedClaudePath = "/claude/versions/"
  /// 調査中に終了したプロセスがあった場合に，取り直す回数．
  private static let maxAttempts = 3

  let sessionReader: SessionReader
  let inspector: ProcessInspector

  func snapshot() async -> ActiveAgentSnapshot {
    sessionReader.readActiveAgents().merging(await detectFromProcesses())
  }

  private func detectFromProcesses() async -> ActiveAgentSnapshot {
    var missingPids: [Int32] = []
    for _ in 0..<Self.maxAttempts {
      do {
        let survey = try await surveyProcesses()
        if survey.missingPids.isEmpty { return survey.snapshot }
        missingPids = survey.missingPids
      } catch {
        return ActiveAgentSnapshot(failureReasons: [String(describing: error)])
      }
    }
    let pidText = missingPids.map(String.init).joined(separator: " ")
    return ActiveAgentSnapshot(failureReasons: ["作業ディレクトリを取得できない PID：\(pidText)"])
  }

  private func surveyProcesses() async throws -> (
    snapshot: ActiveAgentSnapshot, missingPids: [Int32]
  ) {
    let userId = getuid()
    // 並行して起動する gh や git を他人のプロセスと誤認しないよう，親子関係が分かる ps を先に取る．
    let allProcesses = try await inspector.listProcesses()
    let arguments = try await inspector.listArguments()
    let directories = try await inspector.workingDirectories(ofUser: userId)
    // wt-gc 自身が必ず含まれるはずなので，見つからない結果は取得の失敗とみなす．
    guard allProcesses.contains(where: { $0.pid == getpid() }), directories[getpid()] != nil else {
      throw WtGcError.commandFailed(command: "ps，lsof", detail: "プロセス一覧が不完全です")
    }
    let family = ProcessFamily(processes: allProcesses, ownPid: getpid())
    let candidates = allProcesses.filter {
      $0.userId == userId && !family.ownPids.contains($0.pid)
    }
    let agents = candidates.filter {
      Self.isAgent(command: $0.command, arguments: arguments[$0.pid] ?? "")
    }
    let snapshot = ActiveAgentSnapshot(
      agents: agents.compactMap { agent in
        directories[agent.pid].map { ActiveAgent(pid: agent.pid, workingDirectory: $0) }
      },
      processes: candidates.map { process in
        RunningProcess(
          pid: process.pid, name: process.name, workingDirectory: directories[process.pid],
          arguments: family.ancestorPids.contains(process.pid) ? nil : arguments[process.pid])
      })
    return (snapshot, agents.map(\.pid).filter { directories[$0] == nil })
  }

  static func isAgent(command: String, arguments: String) -> Bool {
    let name = PathTool.baseName(command)
    if commandNames.contains(name) || command.contains(versionedClaudePath) { return true }
    guard interpreterNames.contains(name) else { return false }
    // cursor-agent のように，名前がファイル名ではなく配置場所にだけ現れる CLI もある．
    let pathComponents = (command + " " + arguments).split { $0 == " " || $0 == "/" }
    return pathComponents.contains { component in
      commandNames.contains((String(component) as NSString).deletingPathExtension)
    }
  }
}

// MARK: - 衛生チェック

struct HealthReport: Codable, Sendable {
  var schemaVersion = WorktreesDocument.currentSchemaVersion
  let updatedAt: Int
  let memory: MemoryState
  let warnings: [HealthWarning]
}

/// メモリ，ディスク，sourcekit-lsp，index.lock を調べる．警告だけを行い，何も変更しない．
struct HealthMonitor: Sendable {
  static let swapWarningMb = 2_048
  static let diskWarningGb = 30.0
  static let staleLockSeconds = 600
  static let idleLspSeconds = 6 * TimeUnit.secondsPerHour
  /// これ未満の CPU 使用率（%）を，動いていないとみなす．
  private static let idleCpuPercent = 0.1
  private static let criticalFreePercent = 10
  private static let warnFreePercent = 25
  private static let kilobytesPerGigabyte = 1_048_576.0
  /// 小数第 1 位に丸めるための倍率．
  private static let roundingScale = 10.0
  private static let lspProcessName = "sourcekit-lsp"

  let inspector: ProcessInspector
  let git: GitClient

  func report(checkouts: [Checkout], now: Date = Date()) async -> (HealthReport, notes: [String]) {
    var notes: [String] = []
    let memory = await readMemory(notes: &notes)
    var warnings = Self.memoryWarnings(memory)
    do {
      let processes = try await inspector.listProcesses()
      warnings += try await sourceKitWarnings(processes: processes)
      warnings += try await staleLockWarnings(checkouts: checkouts, processes: processes, now: now)
    } catch {
      notes.append("プロセスの状態を確認できませんでした：\(error)")
    }
    let registrations = await staleRegistrationWarnings(checkouts: checkouts)
    warnings += registrations.warnings
    notes += registrations.notes
    let report = HealthReport(
      updatedAt: Int(now.timeIntervalSince1970), memory: memory, warnings: warnings)
    return (report, notes)
  }

  // MARK: メモリとディスク

  private func readMemory(notes: inout [String]) async -> MemoryState {
    var memory = MemoryState(pressureLevel: "unknown")
    do {
      let output = try await runTool("/usr/sbin/sysctl", ["-n", "vm.swapusage"])
      memory.swapUsedMb = Self.parseSwapUsedMb(output)
    } catch {
      notes.append(String(describing: error))
    }
    do {
      let output = try await runTool("/usr/bin/memory_pressure", ["-Q"])
      memory.pressureLevel = Self.pressureLevel(freePercent: Self.parseFreePercent(output))
    } catch {
      notes.append(String(describing: error))
    }
    do {
      let output = try await runTool("/bin/df", ["-k", "/"])
      memory.diskFreeGb = Self.parseDiskFreeGb(output)
    } catch {
      notes.append(String(describing: error))
    }
    if memory.swapUsedMb == nil || memory.diskFreeGb == nil || memory.pressureLevel == "unknown" {
      notes.append("メモリまたはディスクの一部の値を取得できませんでした．")
    }
    return memory
  }

  private func runTool(_ path: String, _ arguments: [String]) async throws -> String {
    var request = CommandRequest(executablePath: path, arguments: arguments)
    request.environment["LC_ALL"] = "C"
    let result = try await CommandRunner.run(request)
    guard result.exitCode == 0 else {
      throw WtGcError.commandFailed(command: request.summary, detail: result.errorText)
    }
    return result.outputText
  }

  /// 「used = 512.00M」の数値を取り出す．
  static func parseSwapUsedMb(_ text: String) -> Int? {
    guard let match = text.firstMatch(of: /used = ([0-9.]+)M/) else { return nil }
    return Double(match.1).map { Int($0) }
  }

  static func parseFreePercent(_ text: String) -> Int? {
    text.firstMatch(of: /free percentage: ([0-9]+)%/).flatMap { Int($0.1) }
  }

  static func pressureLevel(freePercent: Int?) -> String {
    guard let freePercent else { return "unknown" }
    if freePercent < criticalFreePercent { return "critical" }
    return freePercent < warnFreePercent ? "warn" : "normal"
  }

  /// df -k の 2 行目にある Available 列を GB に直す．
  static func parseDiskFreeGb(_ text: String) -> Double? {
    let availableColumn = 3
    guard let line = text.split(separator: "\n").dropFirst().first else { return nil }
    let fields = line.split(separator: " ")
    guard fields.count > availableColumn, let kilobytes = Double(fields[availableColumn]) else {
      return nil
    }
    return (kilobytes / kilobytesPerGigabyte * roundingScale).rounded() / roundingScale
  }

  static func memoryWarnings(_ memory: MemoryState) -> [HealthWarning] {
    var warnings: [HealthWarning] = []
    if let swapUsedMb = memory.swapUsedMb, swapUsedMb > swapWarningMb {
      warnings.append(HealthWarning(kind: .highSwap))
    }
    if let diskFreeGb = memory.diskFreeGb, diskFreeGb < diskWarningGb {
      warnings.append(HealthWarning(kind: .lowDisk))
    }
    return warnings
  }

  // MARK: sourcekit-lsp

  private func sourceKitWarnings(processes: [ProcessEntry]) async throws -> [HealthWarning] {
    let servers = processes.filter { $0.name == Self.lspProcessName && $0.userId == getuid() }
    let openPaths = try await inspector.openPaths(of: servers.map(\.pid))
    return servers.compactMap { Self.sourceKitWarning(server: $0, openPaths: openPaths[$0.pid] ?? []) }
  }

  static func sourceKitWarning(server: ProcessEntry, openPaths: [String]) -> HealthWarning? {
    let referencedPaths = referencedWorktrees(openPaths: openPaths)
    if let deletedPath = referencedPaths.first(where: { !PathTool.exists($0) }) {
      return HealthWarning(
        kind: .orphanSourceKitLsp, path: deletedPath, ageSeconds: server.elapsedSeconds,
        pid: server.pid)
    }
    if server.elapsedSeconds >= idleLspSeconds, server.cpuPercent < idleCpuPercent {
      return HealthWarning(
        kind: .idleSourceKitLsp, path: referencedPaths.first, ageSeconds: server.elapsedSeconds,
        pid: server.pid)
    }
    return nil
  }

  /// 作業ディレクトリと，開いている索引の場所から参照先の作業ツリーを求める．
  private static func referencedWorktrees(openPaths: [String]) -> [String] {
    // lsof は作業ディレクトリを最初に出力する．
    let workingDirectory = openPaths.prefix(1).filter { $0 != "/" }
    let indexedWorktrees = openPaths.compactMap { path in
      path.range(of: "/.build/").map { String(path[..<$0.lowerBound]) }
    }
    return Array(Set(indexedWorktrees)).sorted() + workingDirectory
  }

  // MARK: index.lock

  /// 古い index.lock のうち，同じリポジトリを操作中の git がないものだけを警告する．
  func staleLockWarnings(
    checkouts: [Checkout], processes: [ProcessEntry], now: Date
  ) async throws -> [HealthWarning] {
    let staleLocks = checkouts.compactMap { checkout -> (Checkout, HealthWarning)? in
      // linked worktree の index.lock は，作業ツリーではなく専用の git ディレクトリにある．
      let lockPath = checkout.gitDirectory + "/index.lock"
      guard let modifiedAt = PathTool.modificationDate(lockPath) else { return nil }
      let ageSeconds = Int(now.timeIntervalSince(modifiedAt))
      guard ageSeconds >= Self.staleLockSeconds else { return nil }
      return (
        checkout, HealthWarning(kind: .staleIndexLock, path: lockPath, ageSeconds: ageSeconds)
      )
    }
    guard !staleLocks.isEmpty else { return [] }
    let busyRepositories = try await findBusyRepositories(checkouts: checkouts, processes: processes)
    return staleLocks.filter { !busyRepositories.contains($0.0.commonDirectory) }.map(\.1)
  }

  /// 実行中の git の作業場所と引数から，操作中のリポジトリを求める．
  private func findBusyRepositories(
    checkouts: [Checkout], processes: [ProcessEntry]
  ) async throws -> Set<String> {
    // 同時に走査している wt-gc 自身の git は，利用者の操作として数えない．
    let ownPids = ProcessFamily(processes: processes, ownPid: getpid()).ownPids
    let gitPids = processes
      .filter { $0.name == "git" || $0.name.hasPrefix("git-") }
      .map(\.pid)
      .filter { !ownPids.contains($0) }
    guard !gitPids.isEmpty else { return [] }
    let directories = try await inspector.workingDirectories(of: gitPids)
    let arguments = try await inspector.listArguments()
    let busyCheckouts = checkouts.filter { checkout in
      gitPids.contains { pid in
        let isInside = directories[pid].map { directory in
          PathTool.isSameOrInside(directory, of: checkout.path)
            || PathTool.isSameOrInside(directory, of: checkout.commonDirectory)
        }
        return isInside == true || arguments[pid]?.contains(checkout.path) == true
      }
    }
    return Set(busyCheckouts.map(\.commonDirectory))
  }

  // MARK: 実体のない worktree の登録

  /// ディレクトリが消えたのに，git の登録だけが残っている worktree を数える．
  /// 未接続の外部ディスクとは見分けられないため，自動では整理しない．
  func staleRegistrationWarnings(
    checkouts: [Checkout]
  ) async -> (warnings: [HealthWarning], notes: [String]) {
    let repositories = Set(checkouts.map(\.commonDirectory)).sorted()
    return await withTaskGroup(of: (HealthWarning?, String?).self) { group in
      for repository in repositories {
        group.addTask {
          do {
            let output = try await git.read(["worktree", "list", "--porcelain"], at: repository)
            let count = Self.countPrunable(String(decoding: output, as: UTF8.self))
            guard count > 0 else { return (nil, nil) }
            return (HealthWarning(kind: .staleRegistration, path: repository, count: count), nil)
          } catch {
            return (nil, "worktree の登録を確認できませんでした：\(error)")
          }
        }
      }
      var warnings: [HealthWarning] = []
      var notes: [String] = []
      for await (warning, note) in group {
        if let warning { warnings.append(warning) }
        if let note { notes.append(note) }
      }
      return (warnings.sorted { ($0.path ?? "") < ($1.path ?? "") }, notes.sorted())
    }
  }

  static func countPrunable(_ text: String) -> Int {
    text.split(separator: "\n").count { $0 == "prunable" || $0.hasPrefix("prunable ") }
  }
}
