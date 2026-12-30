import Darwin
import Foundation

// MARK: - 引数の解析

struct StatusOptions: Sendable, Equatable {
  /// nil は，--root の指定がないことを表す．
  var root: String?
  var maxDepth = ScanLimits.maxScanDepth
  var outputsJson = false
  var usesGh = true
  /// true のときは worktrees.json を更新しない．
  var isDryRun = false
}

enum Command: Sendable, Equatable {
  case help
  case status(StatusOptions)
  case prune(root: String?, options: PruneOptions)
  case env(path: String)
  case health(root: String?, outputsJson: Bool)
}

/// 走査を始めるディレクトリを決める．--root，環境変数，既定の場所の順に優先する．
enum ScanRoot {
  static let variableName = "WT_GC_ROOT"
  private static let defaultPath = "~/Projects"

  /// 削除の範囲が実行場所で変わらないよう，見つからないときに現在のディレクトリは使わない．
  static func resolve(
    _ option: String?, environment: [String: String] = ProcessInfo.processInfo.environment
  ) throws -> String {
    let configured = environment[variableName].flatMap { $0.isEmpty ? nil : $0 }
    let expanded = PathTool.expandTilde(
      option ?? configured ?? defaultPath, environment: environment)
    guard let path = PathTool.canonical(expanded) else {
      throw WtGcError.scanRootNotFound(expanded)
    }
    return path
  }
}

enum CommandLineParser {
  static let helpText = """
    wt-gc：git worktree の棚卸し，キャッシュ減量，安全な削除を行う CLI

    使い方：
      wt-gc status [--root PATH] [--max-depth N] [--json] [--no-gh] [--dry-run]
      wt-gc prune  [--root PATH] [--dry-run | --apply] [--caches-only [--include-main] [--days N]]
      wt-gc env    [--path PATH]
      wt-gc health [--root PATH] [--json]

    オプション：
      --root PATH     走査を始めるディレクトリ（既定：WT_GC_ROOT，なければ ~/Projects）
      --max-depth N   最大探索深度（既定：4）
      --json          JSON で出力する
      --no-gh         gh による PR の確認を行わない
      --dry-run       status では状態ファイルを更新せず，prune では表示だけを行う（prune の既定）
      --apply         prune の変更を実際に行う
      --caches-only   worktree を残し，.build，DerivedData，node_modules だけを削除する
      --include-main  --caches-only の対象に，本体の作業ツリーも含める
      --days N        --caches-only の対象にする未更新日数（既定：7）
      --path PATH     env の対象ディレクトリ（既定：現在のディレクトリ）

    環境変数：
      WT_GC_ROOT          --root を省略したときの走査先
      DEVFLOW_STATE_DIR   状態ファイルの場所（既定：~/.local/state/devflow）
    """

  static func parse(_ arguments: [String]) throws -> Command {
    guard let name = arguments.first else { return .help }
    var reader = OptionReader(arguments: Array(arguments.dropFirst()))
    if ["help", "--help", "-h"].contains(name) || reader.containsHelp { return .help }
    switch name {
    case "status": return try parseStatus(&reader)
    case "prune": return try parsePrune(&reader)
    case "env": return try parseEnv(&reader)
    case "health": return try parseHealth(&reader)
    default: throw WtGcError.usage("不明なサブコマンドです：\(name)")
    }
  }

  private static func parseStatus(_ reader: inout OptionReader) throws -> Command {
    var options = StatusOptions()
    while let option = reader.next() {
      switch option {
      case "--root": options.root = try reader.value(for: option)
      case "--max-depth": options.maxDepth = try reader.nonNegativeInteger(for: option)
      case "--json": options.outputsJson = true
      case "--no-gh": options.usesGh = false
      case "--dry-run": options.isDryRun = true
      default: throw unknownOption(option)
      }
    }
    return .status(options)
  }

  private static func parsePrune(_ reader: inout OptionReader) throws -> Command {
    var root: String?
    var options = PruneOptions()
    var isDryRun = false
    var days: Int?
    while let option = reader.next() {
      switch option {
      case "--root": root = try reader.value(for: option)
      case "--dry-run": isDryRun = true
      case "--apply": options.shouldApply = true
      case "--caches-only": options.cachesOnly = true
      case "--include-main": options.includesMain = true
      case "--days": days = try reader.nonNegativeInteger(for: option)
      default: throw unknownOption(option)
      }
    }
    if isDryRun, options.shouldApply {
      throw WtGcError.usage("--dry-run と --apply は同時に指定できません．")
    }
    if options.includesMain, !options.cachesOnly {
      throw WtGcError.usage("--include-main は --caches-only と一緒に指定してください．")
    }
    if let days {
      guard options.cachesOnly else {
        throw WtGcError.usage("--days は --caches-only と一緒に指定してください．")
      }
      options.minimumIdleDays = days
    }
    return .prune(root: root, options: options)
  }

  private static func parseEnv(_ reader: inout OptionReader) throws -> Command {
    var path = "."
    while let option = reader.next() {
      guard option == "--path" else { throw unknownOption(option) }
      path = try reader.value(for: option)
    }
    return .env(path: path)
  }

  private static func parseHealth(_ reader: inout OptionReader) throws -> Command {
    var root: String?
    var outputsJson = false
    while let option = reader.next() {
      switch option {
      case "--root": root = try reader.value(for: option)
      case "--json": outputsJson = true
      default: throw unknownOption(option)
      }
    }
    return .health(root: root, outputsJson: outputsJson)
  }

  private static func unknownOption(_ option: String) -> WtGcError {
    .usage("不明なオプションです：\(option)")
  }
}

/// 引数を先頭から順に読み取る．
struct OptionReader {
  private var arguments: ArraySlice<String>

  init(arguments: [String]) { self.arguments = arguments[...] }

  var containsHelp: Bool { arguments.contains("--help") || arguments.contains("-h") }

  mutating func next() -> String? { arguments.popFirst() }

  mutating func value(for option: String) throws -> String {
    guard let value = arguments.popFirst(), !value.isEmpty, !value.hasPrefix("--") else {
      throw WtGcError.usage("\(option) には値が必要です．")
    }
    return value
  }

  mutating func nonNegativeInteger(for option: String) throws -> Int {
    let text = try value(for: option)
    guard let number = Int(text), number >= 0 else {
      throw WtGcError.usage("\(option) には 0 以上の整数を指定してください：\(text)")
    }
    return number
  }
}

// MARK: - 表示

enum ByteText {
  private static let bytesPerMegabyte = 1_048_576.0

  static func megabytes(_ bytes: Int64) -> String {
    String(format: "%.1f", Double(bytes) / bytesPerMegabyte)
  }
}

/// status の固定幅テーブルを組み立てる．
enum StatusTable {
  private static let headers = [
    "WORKTREE", "BRANCH", "DIRTY", "UNPUSHED", "PR", "CACHE_MB", "IDLE_D", "ACTIVE_PID", "ACTION",
  ]
  /// 長い名前でも行が崩れないようにする 1 列の最大幅．
  private static let maxColumnWidth = 44
  /// この値以上の文字は，端末で 2 桁分の幅を使うものとして数える．
  private static let wideScalarStart: UInt32 = 0x1100
  private static let ellipsis = "..."

  static func render(inspections: [Inspection], root: String) -> String {
    let rows = [headers] + inspections.map { row(for: $0, root: root) }
    let widths = headers.indices.map { column in
      rows.map { displayWidth($0[column]) }.max() ?? 0
    }
    return rows.map { cells in
      zip(cells, widths).map { cell, width in
        cell + String(repeating: " ", count: width - displayWidth(cell))
      }.joined(separator: "  ").trimmingCharacters(in: .whitespaces)
    }.joined(separator: "\n")
  }

  private static func row(for inspection: Inspection, root: String) -> [String] {
    let pids = inspection.usage.agentPids.map(String.init).joined(separator: ",")
    return [
      relativePath(inspection.checkout.path, root: root),
      inspection.branch,
      inspection.isDirty ? "yes" : "no",
      inspection.upstream.unpushedCount.map(String.init) ?? "-",
      pullRequestText(inspection.pullRequest),
      ByteText.megabytes(inspection.cacheBytes),
      String(inspection.idleDays),
      pids.isEmpty ? "-" : pids,
      SafetyPolicy.candidateAction(for: inspection).rawValue,
    ].map(shorten)
  }

  private static func relativePath(_ path: String, root: String) -> String {
    if path == root { return "." }
    return PathTool.isSameOrInside(path, of: root)
      ? String(path.dropFirst(root.hasSuffix("/") ? root.count : root.count + 1)) : path
  }

  private static func pullRequestText(_ lookup: PullRequestLookup) -> String {
    switch lookup {
    case .found(let pullRequest): return "#\(pullRequest.number) \(pullRequest.state)"
    case .notFound, .notQueried: return "-"
    case .unavailable: return "?"
    }
  }

  private static func displayWidth(_ text: String) -> Int {
    text.unicodeScalars.reduce(0) { $0 + ($1.value >= wideScalarStart ? 2 : 1) }
  }

  /// 似た名前を見分けられるよう，末尾を残して先頭側を省略する．
  private static func shorten(_ text: String) -> String {
    guard displayWidth(text) > maxColumnWidth else { return text }
    var suffix = Substring(text)
    while displayWidth(String(suffix)) > maxColumnWidth - ellipsis.count { suffix.removeFirst() }
    return ellipsis + suffix
  }
}

/// status の結果を 1 行にまとめる．
enum StatusSummary {
  static func render(inspections: [Inspection]) -> String {
    let actions = inspections.map(SafetyPolicy.candidateAction)
    let counts = [CandidateAction.prune, .cachesOnly, .keep].map { action in
      "\(action.rawValue) \(actions.count { $0 == action }) 件"
    }
    let cacheBytes = inspections.reduce(0) { $0 + $1.cacheBytes }
    return "合計 \(inspections.count) 件（\(counts.joined(separator: "，"))），"
      + "キャッシュ \(ByteText.megabytes(cacheBytes)) MB．"
  }
}

enum PruneText {
  static func render(_ report: PruneReport, options: PruneOptions) -> String {
    let title = options.cachesOnly ? "キャッシュ減量" : "worktree の完全削除"
    let mode = options.shouldApply ? "apply" : "dry-run，変更なし"
    var lines = ["\(title)（\(mode)）"]
    lines += report.outcomes.map(outcomeLine)
    lines += report.protected.compactMap { path, reasons in
      // 本体の作業ツリーと，減らすキャッシュがないものは，一覧に載せても判断に役立たない．
      if reasons.contains(.mainCheckout) || reasons.contains(.noCache) { return nil }
      return "  保護      \(path)（\(join(reasons))）"
    }
    lines += summaryLines(report, options: options)
    return lines.joined(separator: "\n")
  }

  private static func outcomeLine(_ outcome: PruneOutcome) -> String {
    let size = "\(ByteText.megabytes(outcome.bytes)) MB"
    switch outcome.status {
    case .planned: return "  対象      \(outcome.path)（\(size)）"
    case .done: return "  完了      \(outcome.path)（\(size)）"
    case .skipped(let reasons): return "  中止      \(outcome.path)（\(join(reasons))）"
    case .failed(let reason): return "  失敗      \(outcome.path)（\(reason)）"
    }
  }

  private static func summaryLines(_ report: PruneReport, options: PruneOptions) -> [String] {
    let affected = report.outcomes.filter { $0.status == .planned || $0.status == .done }
    let megabytes = ByteText.megabytes(affected.reduce(0) { $0 + $1.bytes })
    let sizeLabel = options.shouldApply ? "削減容量" : "削減見込み"
    let markerLabel = options.shouldApply ? "配置しました" : "配置する予定です"
    var lines = ["対象 \(affected.count) 件，\(sizeLabel) \(megabytes) MB．"]
    if !report.markedCaches.isEmpty {
      lines.append(".metadata_never_index を \(report.markedCaches.count) か所に\(markerLabel)．")
    }
    lines += report.markerFailures.map { "配置に失敗しました：\($0)" }
    if let reason = report.stateFailure {
      lines.append("worktrees.json を更新できませんでした：\(reason)")
    }
    let restoreCommands = report.outcomes.compactMap(\.restoreCommand)
    if !restoreCommands.isEmpty {
      lines.append("元に戻すには，次のコマンドを実行してください．")
      lines += restoreCommands.map { "  \($0)" }
    }
    if !options.shouldApply { lines.append("実際に変更するには --apply を付けてください．") }
    return lines
  }

  private static func join(_ reasons: [ProtectionReason]) -> String {
    reasons.map(\.description).joined(separator: "，")
  }
}

enum HealthText {
  static func render(_ report: HealthReport) -> String {
    let memory = report.memory
    let swapText = memory.swapUsedMb.map { "\($0) MB" } ?? "不明"
    let diskText = memory.diskFreeGb.map { "\($0) GB" } ?? "不明"
    var lines = [
      "メモリ圧迫：\(memory.pressureLevel)", "スワップ使用量：\(swapText)", "ディスク空き容量：\(diskText)",
    ]
    lines += report.warnings.map { "警告：\(warningText($0))" }
    if report.warnings.isEmpty { lines.append("警告はありません．") }
    return lines.joined(separator: "\n")
  }

  private static func warningText(_ warning: HealthWarning) -> String {
    let path = warning.path ?? "不明"
    let age = warning.ageSeconds ?? 0
    let pid = warning.pid.map(String.init) ?? "不明"
    switch warning.kind {
    case .staleIndexLock:
      return "古い index.lock が残っています：\(path)（\(age) 秒経過）"
    case .orphanSourceKitLsp:
      return "削除済みの場所を参照する sourcekit-lsp があります：PID \(pid)，\(path)"
    case .idleSourceKitLsp:
      return "長時間動いていない sourcekit-lsp があります：PID \(pid)，\(path)（起動から \(age) 秒）"
    case .staleRegistration:
      let command = "git -C \(EnvAllocation.shellQuote(path)) worktree prune --dry-run --verbose"
      return "ディレクトリのない worktree の登録が \(warning.count ?? 0) 件あります：\(path)"
        + "（確認するには \(command)）"
    case .highSwap:
      return "スワップ使用量が \(HealthMonitor.swapWarningMb) MB を超えています"
    case .lowDisk:
      return "ディスク空き容量が \(Int(HealthMonitor.diskWarningGb)) GB 未満です"
    }
  }
}

// MARK: - サブコマンドの実行

/// 部品を組み立てて，サブコマンドを実行する．
struct CommandExecutor: Sendable {
  let stateStore: StateStore
  let git: GitClient
  private let processInspector = ProcessInspector()

  func execute(_ command: Command) async throws -> Int32 {
    switch command {
    case .help:
      print(CommandLineParser.helpText)
      return ExitCode.success
    case .status(let options):
      return try await runStatus(options)
    case .prune(let root, let options):
      return try await runPrune(root: root, options: options)
    case .env(let path):
      return try await runEnv(path: path)
    case .health(let root, let outputsJson):
      return try await runHealth(root: root, outputsJson: outputsJson)
    }
  }

  private var healthMonitor: HealthMonitor { HealthMonitor(inspector: processInspector, git: git) }

  private func makeScanner(
    usesGh: Bool, scope: PullRequestScope = .linkedWorktrees
  ) -> WorktreeScanner {
    WorktreeScanner(
      git: git,
      pullRequestProvider: usesGh ? GhPullRequestProvider() : nil,
      pullRequestScope: scope,
      agentProvider: ActiveAgentDetector(
        sessionReader: SessionReader(directory: stateStore.sessionsDirectory),
        inspector: processInspector)
    )
  }

  private func runStatus(_ options: StatusOptions) async throws -> Int32 {
    let root = try ScanRoot.resolve(options.root)
    let scanner = makeScanner(usesGh: options.usesGh, scope: .nonDefaultBranches)
    let discovery = try await scanner.discoverCheckouts(root: root, maxDepth: options.maxDepth)
    async let healthResult = healthMonitor.report(checkouts: discovery.checkouts)
    let scan = try await scanner.scan(discovery: discovery)
    let (health, notes) = await healthResult
    let document = WorktreesDocument(
      updatedAt: health.updatedAt, memory: health.memory, warnings: health.warnings,
      worktrees: scan.inspections.map(WorktreeRecord.init))

    if options.outputsJson {
      print(String(decoding: try JsonOutput.encode(document), as: UTF8.self))
    } else {
      print(StatusTable.render(inspections: scan.inspections, root: root))
    }
    Console.note(StatusSummary.render(inspections: scan.inspections))
    reportScanProblems(scan)
    notes.forEach(Console.note)
    if !health.warnings.isEmpty {
      Console.note("衛生チェックの警告が \(health.warnings.count) 件あります．wt-gc health で確認できます．")
    }
    if !options.isDryRun { try stateStore.saveMerging(document, scannedRoot: root) }
    return ExitCode.success
  }

  private func runPrune(root: String?, options: PruneOptions) async throws -> Int32 {
    // キャッシュの減量は PR の状態に依存しないので，gh を呼ばない．
    let scanner = makeScanner(usesGh: !options.cachesOnly)
    let scan = try await scanner.scan(root: try ScanRoot.resolve(root))
    let report = try await Pruner(scanner: scanner, stateStore: stateStore).run(
      scan: scan, options: options)
    print(PruneText.render(report, options: options))
    reportScanProblems(scan)
    return report.hasFailure ? ExitCode.failure : ExitCode.success
  }

  private func runEnv(path: String) async throws -> Int32 {
    let worktreePath = try await EnvAllocator.resolveWorktreePath(
      PathTool.expandTilde(path), git: git)
    print(EnvAllocator.allocate(canonicalPath: worktreePath).exportLines)
    return ExitCode.success
  }

  private func runHealth(root: String?, outputsJson: Bool) async throws -> Int32 {
    let discovery = try await makeScanner(usesGh: false).discoverCheckouts(
      root: try ScanRoot.resolve(root), maxDepth: ScanLimits.maxScanDepth)
    let (report, notes) = await healthMonitor.report(
      checkouts: discovery.checkouts)
    if outputsJson {
      print(String(decoding: try JsonOutput.encode(report), as: UTF8.self))
    } else {
      print(HealthText.render(report))
    }
    notes.forEach(Console.note)
    reportFailures(discovery.failures)
    return ExitCode.success
  }

  private func reportScanProblems(_ scan: ScanResult) {
    reportFailures(scan.failures)
    let unavailableCount = scan.pullRequests.values.filter {
      if case .unavailable = $0 { return true }
      return false
    }.count
    if unavailableCount > 0 {
      Console.note("PR を確認できないリポジトリが \(unavailableCount) 件あります（GitHub の remote がない場合を含む）．")
    }
    scan.agents.failureReasons.forEach { Console.note("AI CLI の検出が不完全です：\($0)") }
  }

  private func reportFailures(_ failures: [ScanFailure]) {
    failures.forEach { Console.note("検査できませんでした：\($0.path)（\($0.reason)）") }
  }
}

enum ExitCode {
  static let success: Int32 = 0
  static let failure: Int32 = 1
  static let usage: Int32 = 2
}

enum Console {
  /// 標準出力は表や JSON，export だけに使い，補足は標準エラーに出す．
  static func note(_ message: String) {
    FileHandle.standardError.write(Data("wt-gc: \(message)\n".utf8))
  }
}

@main
struct WtGcMain {
  static func main() async {
    exit(await run(arguments: Array(CommandLine.arguments.dropFirst())))
  }

  private static func run(arguments: [String]) async -> Int32 {
    do {
      let command = try CommandLineParser.parse(arguments)
      let executor = CommandExecutor(stateStore: .fromEnvironment(), git: try GitClient())
      return try await executor.execute(command)
    } catch WtGcError.usage(let message) {
      Console.note(message)
      Console.note("使い方は wt-gc --help で確認できます．")
      return ExitCode.usage
    } catch {
      Console.note(String(describing: error))
      return ExitCode.failure
    }
  }
}
