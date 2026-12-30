import Foundation
import Testing

@testable import WtGc

// MARK: - テスト用の部品

/// gh を呼ばずに，決めておいた PR を返す．
private struct StubPullRequestProvider: PullRequestProviding {
  let pullRequests: [PullRequest]

  func fetchPullRequests(repositoryPath: String) async throws -> [PullRequest] { pullRequests }
}

private struct FailingPullRequestProvider: PullRequestProviding {
  func fetchPullRequests(repositoryPath: String) async throws -> [PullRequest] {
    throw WtGcError.commandFailed(command: "gh pr list", detail: "テスト用の失敗")
  }
}

/// 実際のプロセスを調べずに，決めておいた結果を返す．
private struct StubAgentProvider: ActiveAgentProviding {
  var result = ActiveAgentSnapshot()

  func snapshot() async -> ActiveAgentSnapshot { result }
}

/// 一時ディレクトリに，bare の remote と親リポジトリを用意する．
private final class GitFixture: Sendable {
  static let isolatedEnvironment = [
    "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.invalid",
    "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.invalid",
  ]

  let base: String
  let root: String
  let mainPath: String
  let git: GitClient

  var stateStore: StateStore { StateStore(directory: base + "/state") }

  init() async throws {
    let created = NSTemporaryDirectory() + "wt-gc-tests-" + UUID().uuidString
    try FileManager.default.createDirectory(
      atPath: created + "/Projects", withIntermediateDirectories: true)
    base = try #require(PathTool.canonical(created))
    root = base + "/Projects"
    mainPath = root + "/App"
    git = try GitClient(extraEnvironment: Self.isolatedEnvironment)
    try await git.write(["init", "--bare", "-b", "main", base + "/remote.git"], at: base)
    try await git.write(["init", "-b", "main", mainPath], at: base)
    try write("node_modules/\n.build/\nDerivedData/\n.claude/\n", to: mainPath + "/.gitignore")
    try await commit(at: mainPath, message: "初期化")
    try await git.write(["remote", "add", "origin", base + "/remote.git"], at: mainPath)
    try await git.write(["push", "-u", "origin", "main"], at: mainPath)
  }

  deinit { try? FileManager.default.removeItem(atPath: base) }

  func write(_ text: String, to path: String) throws {
    try FileManager.default.createDirectory(
      atPath: PathTool.parent(path), withIntermediateDirectories: true)
    try text.write(toFile: path, atomically: true, encoding: .utf8)
  }

  func commit(at path: String, message: String) async throws {
    try await git.write(["add", "-A"], at: path)
    try await git.write(["commit", "-m", message], at: path)
  }

  /// worktree を作る．isPushed が true なら，commit を push して上流も設定する．
  @discardableResult
  func addWorktree(_ name: String, isPushed: Bool = true) async throws -> String {
    let path = root + "/App-" + name
    try await git.write(["worktree", "add", "--no-track", "-b", name, path, "main"], at: mainPath)
    try write(name, to: path + "/feature.txt")
    try await commit(at: path, message: name)
    if isPushed { try await git.write(["push", "-u", "origin", name], at: path) }
    return path
  }

  /// キャッシュを 1 つ作り，そのディレクトリのパスを返す．
  @discardableResult
  func addCache(_ name: String, in worktreePath: String) throws -> String {
    let path = worktreePath + "/" + name
    try write(String(repeating: "x", count: 10_000), to: path + "/data.bin")
    return path
  }

  /// 指定した日数だけ使われていない状態にする．
  func makeIdle(_ worktreePath: String, days: Int) async throws {
    let output = try await git.read(["rev-parse", "--absolute-git-dir"], at: worktreePath)
    let gitDirectory = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .newlines)
    for name in ["HEAD", "index", "logs/HEAD"] {
      try setAge(gitDirectory + "/" + name, seconds: days * TimeUnit.secondsPerDay + 60)
    }
  }

  func setAge(_ path: String, seconds: Int) throws {
    let date = Date().addingTimeInterval(-Double(seconds))
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
  }

  func scanner(
    pullRequests: any PullRequestProviding, agents: ActiveAgentSnapshot = ActiveAgentSnapshot()
  ) -> WorktreeScanner {
    WorktreeScanner(
      git: git, pullRequestProvider: pullRequests, agentProvider: StubAgentProvider(result: agents))
  }

  func scanner(
    merged branches: [String], agents: ActiveAgentSnapshot = ActiveAgentSnapshot()
  ) async throws -> WorktreeScanner {
    var pullRequests: [PullRequest] = []
    for (index, branch) in branches.enumerated() {
      pullRequests.append(try await pullRequest(index + 1, branch: branch))
    }
    return scanner(pullRequests: StubPullRequestProvider(pullRequests: pullRequests), agents: agents)
  }

  /// ブランチの現在の先頭コミットを指す PR を作る．
  func pullRequest(
    _ number: Int, branch: String, state: String = "MERGED"
  ) async throws -> PullRequest {
    PullRequest(
      number: number, headRefName: branch,
      headRefOid: try await commitId("refs/heads/" + branch), state: state)
  }

  func commitId(_ revision: String) async throws -> String {
    let output = try await git.read(["rev-parse", revision], at: mainPath)
    return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .newlines)
  }

  /// 親リポジトリの info/exclude に，無視する名前を追加する．
  func ignore(_ patterns: [String]) throws {
    try write(patterns.joined(separator: "\n") + "\n", to: mainPath + "/.git/info/exclude")
  }

  /// 決めておいた PR を返す偽の gh を作り，置いたディレクトリを返す．
  /// waitingDirectory を指定すると，そこを作業場所にして 1 秒待ってから返す．
  func installFakeGh(
    _ pullRequests: [PullRequest], waitingDirectory: String? = nil
  ) throws -> String {
    let waitLine = waitingDirectory.map { "cd '\($0)' && sleep 1\n" } ?? ""
    let json = String(decoding: try JSONEncoder().encode(pullRequests), as: UTF8.self)
    let toolDirectory = base + "/bin"
    // 呼び出しを記録し，問い合わせの回数と引数も確かめられるようにする．
    try write(
      "#!/bin/sh\necho \"$*\" >> '\(base)/gh.log'\n\(waitLine)echo '\(json)'\n",
      to: toolDirectory + "/gh")
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: toolDirectory + "/gh")
    return toolDirectory
  }

  func prune(_ scanner: WorktreeScanner, options: PruneOptions) async throws -> PruneReport {
    let scan = try await scanner.scan(root: root)
    #expect(scan.failures.isEmpty)
    return try await Pruner(scanner: scanner, stateStore: stateStore).run(scan: scan, options: options)
  }

  /// ディレクトリ配下のパス，種類，更新時刻，大きさを記録する．
  static func snapshot(_ path: String) throws -> [String: String] {
    let names = try FileManager.default.subpathsOfDirectory(atPath: path) + ["."]
    return names.reduce(into: [:]) { result, name in
      guard let info = PathTool.linkStatus(path + "/" + name) else { return }
      let time = info.st_mtimespec
      result[name] = "\(info.st_mode) \(info.st_size) \(time.tv_sec).\(time.tv_nsec)"
    }
  }
}

/// テストと同じ場所にビルドされた wt-gc を実行する．
private enum BuiltBinary {
  static func run(
    _ arguments: [String], stateDirectory: String, currentDirectory: String? = nil,
    toolDirectory: String? = nil
  ) async throws -> CommandResult {
    let bundlePath = Bundle(for: GitFixture.self).bundlePath
    var environment = ProcessInfo.processInfo.environment
    environment.merge(GitFixture.isolatedEnvironment) { _, new in new }
    environment[StateStore.directoryVariableName] = stateDirectory
    // PATH の先頭に置いた偽の gh を，本物より先に見つけさせる．
    if let toolDirectory {
      environment["PATH"] = toolDirectory + ":" + (environment["PATH"] ?? "")
    }
    return try await CommandRunner.run(
      CommandRequest(
        executablePath: PathTool.parent(bundlePath) + "/wt-gc", arguments: arguments,
        environment: environment, currentDirectory: currentDirectory))
  }
}

private func makeDocument(_ inspections: [Inspection]) -> WorktreesDocument {
  WorktreesDocument(
    updatedAt: 1, memory: MemoryState(pressureLevel: "normal"), warnings: [],
    worktrees: inspections.map(WorktreeRecord.init))
}

private func loadDocument(_ store: StateStore) throws -> WorktreesDocument {
  let data = try Data(contentsOf: URL(fileURLWithPath: store.worktreesPath))
  return try JSONDecoder().decode(WorktreesDocument.self, from: data)
}

/// 問い合わせを受けたリポジトリを記録する．
private actor RecordingPullRequestProvider: PullRequestProviding {
  private(set) var requestedPaths: [String] = []

  func fetchPullRequests(repositoryPath: String) async throws -> [PullRequest] {
    requestedPaths.append(repositoryPath)
    return []
  }
}

private let applyPrune = PruneOptions(shouldApply: true)
private let applyCachesOnly = PruneOptions(shouldApply: true, cachesOnly: true)

// MARK: - 検証ケース 1：安全保護

@Suite("検証ケース 1：安全保護")
struct SafetyTests {
  @Test("条件を満たす worktree だけを削除し，dirty，未 push，PR 未作成，上流未設定は残す")
  func pruneRemovesOnlySafeWorktree() async throws {
    let fixture = try await GitFixture()
    let safe = try await fixture.addWorktree("safe")
    let dirty = try await fixture.addWorktree("dirty")
    try fixture.write("変更", to: dirty + "/feature.txt")
    let untracked = try await fixture.addWorktree("untracked")
    try fixture.write("新規", to: untracked + "/new.txt")
    let unpushed = try await fixture.addWorktree("unpushed")
    try fixture.write("追加", to: unpushed + "/more.txt")
    try await fixture.commit(at: unpushed, message: "未 push")
    let noPullRequest = try await fixture.addWorktree("no-pr")
    let noUpstream = try await fixture.addWorktree("no-upstream", isPushed: false)

    // no-pr 以外は MERGED とし，保護される理由を 1 つずつに絞る．
    let scanner = try await fixture.scanner(
      merged: ["safe", "dirty", "untracked", "unpushed", "no-upstream", "main"])
    let report = try await fixture.prune(scanner, options: applyPrune)

    #expect(report.outcomes.map(\.path) == [safe])
    #expect(report.outcomes.map(\.status) == [.done])
    #expect(!PathTool.exists(safe))
    let reasons = Dictionary(uniqueKeysWithValues: report.protected.map { ($0.path, $0.reasons) })
    #expect(
      reasons == [
        fixture.mainPath: [.mainCheckout], dirty: [.dirty], untracked: [.dirty],
        unpushed: [.unpushed(1)], noPullRequest: [.noPullRequest], noUpstream: [.noUpstream],
      ])
    for path in reasons.keys { #expect(PathTool.exists(path + "/.gitignore")) }
    // worktree を消しても，ブランチは残る．
    _ = try await fixture.git.read(["rev-parse", "--verify", "refs/heads/safe"], at: fixture.mainPath)
  }

  @Test("実行ファイルの wt-gc prune は，--apply のときだけ安全な worktree を削除する")
  func pruneCommandProtectsUnsafeWorktrees() async throws {
    let fixture = try await GitFixture()
    let safe = try await fixture.addWorktree("safe")
    let dirty = try await fixture.addWorktree("dirty")
    try fixture.write("変更", to: dirty + "/feature.txt")
    let unpushed = try await fixture.addWorktree("unpushed")
    try fixture.write("追加", to: unpushed + "/more.txt")
    try await fixture.commit(at: unpushed, message: "未 push")
    let noPullRequest = try await fixture.addWorktree("no-pr")
    let noUpstream = try await fixture.addWorktree("no-upstream", isPushed: false)

    var merged: [PullRequest] = []
    for (index, branch) in ["safe", "dirty", "unpushed", "no-upstream"].enumerated() {
      merged.append(try await fixture.pullRequest(index + 1, branch: branch))
    }
    let toolDirectory = try fixture.installFakeGh(merged)

    let before = try GitFixture.snapshot(fixture.root)
    let arguments = ["prune", "--root", fixture.root]
    let dryRun = try await BuiltBinary.run(
      arguments, stateDirectory: fixture.base + "/state", toolDirectory: toolDirectory)
    #expect(dryRun.exitCode == 0)
    #expect(dryRun.outputText.contains("対象      \(safe)"))
    #expect(try GitFixture.snapshot(fixture.root) == before)
    #expect(
      try String(contentsOfFile: fixture.base + "/gh.log", encoding: .utf8)
        == "pr list --state all --limit 200 --json number,headRefName,headRefOid,state\n")

    let applied = try await BuiltBinary.run(
      arguments + ["--apply"], stateDirectory: fixture.base + "/state", toolDirectory: toolDirectory)
    #expect(applied.exitCode == 0, "\(applied.errorText)")
    #expect(applied.outputText.contains("完了      \(safe)"))
    #expect(!PathTool.exists(safe))
    for path in [fixture.mainPath, dirty, unpushed, noPullRequest, noUpstream] {
      #expect(PathTool.exists(path + "/.gitignore"))
    }
  }

  @Test("PR が開いている，PR を確認できない，上流が消えた，ローカル上流，固定中の場合は残す")
  func pruneProtectsUncertainStates() async throws {
    let fixture = try await GitFixture()
    let reopened = try await fixture.addWorktree("reopened")
    let upstreamGone = try await fixture.addWorktree("gone")
    try await fixture.git.write(["push", "origin", "--delete", "gone"], at: fixture.mainPath)
    let localUpstream = try await fixture.addWorktree("local", isPushed: false)
    try await fixture.git.write(["branch", "base", "local"], at: fixture.mainPath)
    try await fixture.git.write(["branch", "--set-upstream-to=base", "local"], at: localUpstream)
    let locked = try await fixture.addWorktree("locked")
    try await fixture.git.write(["worktree", "lock", locked], at: fixture.mainPath)

    var merged: [PullRequest] = []
    for branch in ["reopened", "gone", "local", "locked"] {
      merged.append(try await fixture.pullRequest(9, branch: branch))
    }
    let opened = try await fixture.pullRequest(3, branch: "reopened", state: "OPEN")
    let scanner = fixture.scanner(
      pullRequests: StubPullRequestProvider(pullRequests: merged + [opened]))
    let report = try await fixture.prune(scanner, options: applyPrune)

    #expect(report.outcomes.isEmpty)
    let reasons = Dictionary(uniqueKeysWithValues: report.protected.map { ($0.path, $0.reasons) })
    #expect(reasons[reopened] == [.pullRequestNotFinished(number: 3, state: "OPEN")])
    #expect(reasons[upstreamGone] == [.upstreamMissing])
    #expect(reasons[localUpstream] == [.localUpstream])
    #expect(reasons[locked] == [.locked])

    let failing = fixture.scanner(pullRequests: FailingPullRequestProvider())
    let failingReport = try await fixture.prune(failing, options: applyPrune)
    #expect(failingReport.outcomes.isEmpty)
    #expect(PathTool.exists(reopened))
  }

  @Test("稼働中の AI CLI がある worktree と，内部に別の worktree がある場合は残す")
  func pruneProtectsActiveAndNestedWorktrees() async throws {
    let fixture = try await GitFixture()
    let active = try await fixture.addWorktree("active")
    // 名前の先頭が同じ worktree を，作業中と取り違えないことも確かめる．
    let similarName = try await fixture.addWorktree("active2")
    let outer = try await fixture.addWorktree("outer")
    let nested = outer + "/.claude/worktrees/inner"
    try await fixture.git.write(["worktree", "add", "-b", "inner", nested], at: fixture.mainPath)

    let agents = ActiveAgentSnapshot(
      agents: [ActiveAgent(pid: 4242, workingDirectory: active + "/Sources")])
    let scanner = try await fixture.scanner(merged: ["active", "active2", "outer"], agents: agents)
    let report = try await fixture.prune(scanner, options: applyPrune)

    #expect(report.outcomes.map(\.path) == [similarName])
    #expect(PathTool.exists(active) && PathTool.exists(nested))
    let reasons = Dictionary(uniqueKeysWithValues: report.protected.map { ($0.path, $0.reasons) })
    #expect(reasons[active] == [.activeAgent([4242])])
    #expect(reasons[outer] == [.ignoredFiles([".claude/"]), .nestedCheckout])
  }

  @Test("作り直せない無視ファイルがある worktree は残し，キャッシュ類だけなら削除する")
  func pruneProtectsPreciousIgnoredFiles() async throws {
    let fixture = try await GitFixture()
    try fixture.ignore(["data/", ".env.local", "__pycache__/", "*.tsbuildinfo", ".DS_Store"])
    let regenerable = try await fixture.addWorktree("regenerable")
    for name in ["Scripts/__pycache__/a.pyc", "node_modules/x.js", "app.tsbuildinfo", ".DS_Store"] {
      try fixture.write("x", to: regenerable + "/" + name)
    }
    let precious = try await fixture.addWorktree("precious")
    try fixture.write("x", to: precious + "/data/records.db")
    try fixture.write("x", to: precious + "/.env.local")
    try fixture.write("x", to: precious + "/node_modules/x.js")

    let scanner = try await fixture.scanner(merged: ["regenerable", "precious"])
    let report = try await fixture.prune(scanner, options: applyPrune)
    #expect(report.outcomes.map(\.path) == [regenerable])
    #expect(report.outcomes.map(\.status) == [.done])
    let reasons = Dictionary(uniqueKeysWithValues: report.protected.map { ($0.path, $0.reasons) })
    #expect(reasons[precious] == [.ignoredFiles([".env.local", "data/"])])
    #expect(PathTool.exists(precious + "/data/records.db"))
  }

  @Test("HEAD が PR に含まれると確認できない worktree は残す")
  func pruneRequiresHeadToBelongToPullRequest() async throws {
    let fixture = try await GitFixture()
    // behind は PR の途中のコミットを指しており，内容はすべて PR に含まれる．
    let behind = try await fixture.addWorktree("behind")
    try fixture.write("続き", to: behind + "/next.txt")
    try await fixture.commit(at: behind, message: "PR の先頭")
    let behindPullRequest = try await fixture.pullRequest(1, branch: "behind")
    try await fixture.git.write(["reset", "--hard", "HEAD~1"], at: behind)
    // advanced には，PR の後に積んで push したコミットがある．
    let advanced = try await fixture.addWorktree("advanced")
    let advancedPullRequest = try await fixture.pullRequest(2, branch: "advanced")
    try fixture.write("マージ後", to: advanced + "/after.txt")
    try await fixture.commit(at: advanced, message: "マージ後")
    try await fixture.git.write(["push"], at: advanced)
    // reused は，手元にないコミットを指す同名の PR だけがある．
    let reused = try await fixture.addWorktree("reused")
    let reusedPullRequest = PullRequest(
      number: 3, headRefName: "reused", headRefOid: String(repeating: "1", count: 40),
      state: "MERGED")

    let scanner = fixture.scanner(
      pullRequests: StubPullRequestProvider(
        pullRequests: [behindPullRequest, advancedPullRequest, reusedPullRequest]))
    let report = try await fixture.prune(scanner, options: applyPrune)
    #expect(report.outcomes.map(\.path) == [behind])
    #expect(report.outcomes.map(\.status) == [.done])
    let reasons = Dictionary(uniqueKeysWithValues: report.protected.map { ($0.path, $0.reasons) })
    #expect(reasons[advanced] == [.pullRequestHeadMismatch(number: 2)])
    #expect(reasons[reused] == [.pullRequestHeadMismatch(number: 3)])
  }

  @Test("プロセスが使用中の worktree は残し，wt-gc 自身の gh や git は使用中と数えない")
  func pruneProtectsWorktreesUsedByProcesses() async throws {
    let fixture = try await GitFixture()
    let safe = try await fixture.addWorktree("safe")
    let shell = try await fixture.addWorktree("shell")
    let server = try await fixture.addWorktree("server")
    // server を先頭に含む名前の worktree を，使用中と取り違えないことも確かめる．
    let similarName = try await fixture.addWorktree("server-old")

    let shellProcess = try Self.launch("/bin/sleep", ["60"], in: shell)
    defer { shellProcess.terminate() }
    let serverProcess = try Self.launch("/usr/bin/tail", ["-f", server + "/feature.txt"], in: "/")
    defer { serverProcess.terminate() }

    var merged: [PullRequest] = []
    for (index, branch) in ["safe", "shell", "server", "server-old"].enumerated() {
      merged.append(try await fixture.pullRequest(index + 1, branch: branch))
    }
    // wt-gc が起動した gh を safe の中で待たせ，プロセスの調査と時間を重ねる．
    let toolDirectory = try fixture.installFakeGh(merged, waitingDirectory: safe)
    let result = try await BuiltBinary.run(
      ["prune", "--apply", "--root", fixture.root], stateDirectory: fixture.stateStore.directory,
      currentDirectory: "/", toolDirectory: toolDirectory)

    #expect(result.exitCode == 0, "\(result.errorText)")
    #expect(!PathTool.exists(safe) && !PathTool.exists(similarName))
    #expect(PathTool.exists(shell) && PathTool.exists(server))
    #expect(
      result.outputText.contains("\(shell)（プロセスが使用中：sleep \(shellProcess.processIdentifier)）"))
    #expect(
      result.outputText.contains("\(server)（プロセスが使用中：tail \(serverProcess.processIdentifier)）"))
  }

  private static func launch(
    _ executablePath: String, _ arguments: [String], in directory: String
  ) throws -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executablePath)
    process.arguments = arguments
    process.currentDirectoryURL = URL(fileURLWithPath: directory)
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    return process
  }

  @Test("自分の子孫は数えず，祖先は作業ディレクトリだけを数える")
  func processFamilySeparatesOwnProcesses() {
    let entry = { (pid: Int32, parentPid: Int32) in
      ProcessEntry(
        pid: pid, parentPid: parentPid, userId: 501, elapsedSeconds: 1, cpuPercent: 0,
        command: "test")
    }
    let family = ProcessFamily(
      processes: [entry(0, 0), entry(1, 0), entry(10, 1), entry(20, 10), entry(30, 20), entry(40, 1)],
      ownPid: 20)
    #expect(family.ownPids == [20, 30])
    #expect(family.ancestorPids == [0, 1, 10])
    #expect(PathTool.isMentioned("/w/App", in: "node /w/App/server.js"))
    #expect(PathTool.isMentioned("/w/App", in: "node --cwd=/w/App-old /w/App"))
    #expect(!PathTool.isMentioned("/w/App", in: "node /w/App-old/server.js"))
  }

  @Test("削除の履歴から復元でき，状態ファイルからは削除した worktree だけが外れる")
  func prunedWorktreeCanBeRestored() async throws {
    let fixture = try await GitFixture()
    let safe = try await fixture.addWorktree("safe")
    let headCommit = try await fixture.commitId("refs/heads/safe")
    let store = fixture.stateStore
    let scanner = try await fixture.scanner(merged: ["safe"])
    let scan = try await scanner.scan(root: fixture.root)
    try store.save(makeDocument(scan.inspections))

    let report = try await fixture.prune(scanner, options: applyPrune)
    #expect(report.outcomes.map(\.status) == [.done])
    #expect(!report.hasFailure)
    #expect(try loadDocument(store).worktrees.map(\.path) == [fixture.mainPath])

    let history = try Data(contentsOf: URL(fileURLWithPath: store.historyPath))
    let record = try JSONDecoder().decode(RemovalRecord.self, from: history)
    #expect(record.path == safe && record.branch == "safe" && record.headCommit == headCommit)
    #expect(report.outcomes.first?.restoreCommand == record.restoreCommand)
    let info = try #require(PathTool.linkStatus(store.historyPath))
    #expect(info.st_mode & 0o777 == 0o600)

    let restored = try await CommandRunner.run(
      CommandRequest(executablePath: "/bin/sh", arguments: ["-c", record.restoreCommand]))
    #expect(restored.exitCode == 0, "\(restored.errorText)")
    #expect(PathTool.exists(safe + "/feature.txt"))
  }

  @Test("履歴を記録できないときは，worktree を削除しない")
  func pruneRequiresHistory() async throws {
    let fixture = try await GitFixture()
    let safe = try await fixture.addWorktree("safe")
    // 状態ディレクトリの場所に通常のファイルを置き，書き込みを失敗させる．
    try fixture.write("", to: fixture.stateStore.directory)
    let report = try await fixture.prune(
      fixture.scanner(merged: ["safe"]), options: applyPrune)
    #expect(report.hasFailure)
    #expect(PathTool.exists(safe + "/feature.txt"))
  }

  @Test("--include-main を付けたときだけ，本体の作業ツリーのキャッシュも減量する")
  func includeMainReducesMainCaches() async throws {
    #expect(throws: WtGcError.self) { try CommandLineParser.parse(["prune", "--include-main"]) }
    let fixture = try await GitFixture()
    let cache = try fixture.addCache(".build", in: fixture.mainPath)
    try await fixture.makeIdle(fixture.mainPath, days: 8)

    let excluded = try await fixture.prune(fixture.scanner(merged: []), options: applyCachesOnly)
    #expect(excluded.outcomes.isEmpty)
    #expect(PathTool.exists(cache + "/data.bin"))

    var options = applyCachesOnly
    options.includesMain = true
    let server = RunningProcess(
      pid: 7, name: "node", workingDirectory: "/",
      arguments: "node \(fixture.mainPath)/server.js")
    let busyScanner = try await fixture.scanner(
      merged: [], agents: ActiveAgentSnapshot(processes: [server]))
    let busy = try await fixture.prune(busyScanner, options: options)
    #expect(busy.protected.map(\.reasons) == [[.inUse([server])]])
    #expect(PathTool.exists(cache + "/data.bin"))

    let included = try await fixture.prune(fixture.scanner(merged: []), options: options)
    #expect(included.outcomes.map(\.status) == [.done])
    #expect(!PathTool.exists(cache))
    #expect(PathTool.exists(fixture.mainPath + "/.gitignore"))
  }

  @Test("AI CLI の検出が不完全なときは，--apply を中止する")
  func pruneStopsWhenDetectionIsIncomplete() async throws {
    let fixture = try await GitFixture()
    let safe = try await fixture.addWorktree("safe")
    let scanner = try await fixture.scanner(
      merged: ["safe"], agents: ActiveAgentSnapshot(failureReasons: ["テスト"]))
    await #expect(throws: WtGcError.agentDetectionFailed(["テスト"])) {
      try await fixture.prune(scanner, options: applyPrune)
    }
    #expect(PathTool.exists(safe))
  }

  @Test("走査の後に変更された worktree は，直前の再確認で残す")
  func pruneRechecksBeforeRemoval() async throws {
    let fixture = try await GitFixture()
    let safe = try await fixture.addWorktree("safe")
    let scanner = try await fixture.scanner(merged: ["safe"])
    let scan = try await scanner.scan(root: fixture.root)
    try fixture.write("走査後の変更", to: safe + "/late.txt")
    let report = try await Pruner(scanner: scanner, stateStore: fixture.stateStore).run(
      scan: scan, options: applyPrune)
    #expect(report.outcomes.map(\.status) == [.skipped([.dirty])])
    #expect(PathTool.exists(safe + "/late.txt"))
  }

  @Test("既定は dry-run で，何も変更しない")
  func pruneDefaultsToDryRun() async throws {
    #expect(
      try CommandLineParser.parse(["prune"])
        == .prune(root: nil, options: PruneOptions()))
    #expect(PruneOptions().shouldApply == false)
    #expect(throws: WtGcError.self) { try CommandLineParser.parse(["prune", "--apply", "--dry-run"]) }
    #expect(throws: WtGcError.self) { try CommandLineParser.parse(["prune", "--aply"]) }
    #expect(throws: WtGcError.self) { try CommandLineParser.parse(["prune", "--days", "3"]) }

    let fixture = try await GitFixture()
    let safe = try await fixture.addWorktree("safe")
    try fixture.addCache(".build", in: safe)
    let before = try GitFixture.snapshot(fixture.base)
    let report = try await fixture.prune(fixture.scanner(merged: ["safe"]), options: PruneOptions())
    #expect(report.outcomes.map(\.status) == [.planned])
    #expect(report.markedCaches == [safe + "/.build"])
    #expect(try GitFixture.snapshot(fixture.base) == before)
  }

  @Test("--caches-only は，古い worktree のキャッシュだけを消す")
  func cachesOnlyKeepsWorktree() async throws {
    let fixture = try await GitFixture()
    let old = try await fixture.addWorktree("old", isPushed: false)
    let oldCaches = try [".build", "DerivedData", "web/node_modules"].map {
      try fixture.addCache($0, in: old)
    }
    // リンク先の実体と，git で管理されているキャッシュ名のディレクトリは消さない．
    let mainCache = try fixture.addCache("node_modules", in: fixture.mainPath)
    try FileManager.default.createSymbolicLink(
      atPath: old + "/node_modules", withDestinationPath: mainCache)
    let tracked = try fixture.addCache("vendor/node_modules", in: old)
    try await fixture.git.write(["add", "-f", tracked], at: old)
    try await fixture.git.write(["commit", "-m", "管理対象"], at: old)
    // リンクは「node_modules/」の除外規則に一致しないので，変更扱いにならないよう別に除外する．
    try await fixture.git.write(["config", "core.excludesFile", fixture.base + "/ignore"], at: old)
    try fixture.write("node_modules\n", to: fixture.base + "/ignore")
    try await fixture.makeIdle(old, days: 8)

    let recent = try await fixture.addWorktree("recent", isPushed: false)
    let recentCache = try fixture.addCache(".build", in: recent)

    let report = try await fixture.prune(fixture.scanner(merged: []), options: applyCachesOnly)
    #expect(report.outcomes.map(\.path) == [old])
    #expect(report.outcomes.map(\.status) == [.done])
    #expect((report.outcomes.first?.bytes ?? 0) > 0)
    for cache in oldCaches { #expect(!PathTool.exists(cache)) }
    #expect(PathTool.exists(old + "/feature.txt"))
    #expect(PathTool.exists(tracked + "/data.bin"))
    #expect(PathTool.exists(mainCache + "/data.bin"))
    #expect(PathTool.exists(recentCache + "/data.bin"))
    #expect(PathTool.exists(recentCache + "/.metadata_never_index"))
    #expect(!PathTool.exists(tracked + "/.metadata_never_index"))
  }
}

// MARK: - 検証ケース 2：枝刈りとロック

@Suite("検証ケース 2：枝刈りとロックの非競合")
struct ScanTests {
  @Test("除外ディレクトリに潜らず，深さの上限を守る")
  func walkerSkipsExcludedDirectories() async throws {
    let fixture = try await GitFixture()
    for name in ScanLimits.excludedDirectoryNames where name != ".git" {
      try await fixture.git.write(["init", fixture.root + "/\(name)/hidden"], at: fixture.base)
    }
    try await fixture.git.write(["init", fixture.root + "/App/.build/checkouts/dep"], at: fixture.base)
    try await fixture.git.write(["init", fixture.root + "/a/b/c/depth4"], at: fixture.base)
    try await fixture.git.write(["init", fixture.root + "/a/b/c/d/depth5"], at: fixture.base)

    let scan = try await fixture.scanner(merged: []).scan(root: fixture.root)
    #expect(scan.failures.isEmpty)
    #expect(
      scan.inspections.map(\.checkout.path) == [fixture.mainPath, fixture.root + "/a/b/c/depth4"])
  }

  @Test("600 秒を超えた index.lock だけを警告し，走査はロックに妨げられない")
  func onlyStaleLocksAreReported() async throws {
    let fixture = try await GitFixture()
    let stale = try await fixture.addWorktree("stale")
    try await fixture.addWorktree("fresh")
    let staleSeconds = HealthMonitor.staleLockSeconds + 60
    let gitDirectory = fixture.mainPath + "/.git"
    let mainLock = gitDirectory + "/index.lock"
    let linkedLock = gitDirectory + "/worktrees/App-stale/index.lock"
    let freshLock = gitDirectory + "/worktrees/App-fresh/index.lock"
    for path in [mainLock, linkedLock, freshLock] { try fixture.write("", to: path) }
    try fixture.setAge(mainLock, seconds: staleSeconds)
    try fixture.setAge(linkedLock, seconds: staleSeconds)
    try fixture.setAge(freshLock, seconds: HealthMonitor.staleLockSeconds - 60)

    let scanner = try await fixture.scanner(merged: ["stale"])
    let scan = try await scanner.scan(root: fixture.root)
    #expect(scan.failures.isEmpty)
    #expect(scan.inspections.count == 3)
    #expect(scan.inspections.contains { $0.checkout.path == stale })

    let monitor = HealthMonitor(inspector: ProcessInspector(), git: fixture.git)
    let warnings = try await monitor.staleLockWarnings(
      checkouts: scan.inspections.map(\.checkout), processes: [], now: Date())
    #expect(Set(warnings.map(\.path)) == [mainLock, linkedLock])
    #expect(warnings.allSatisfy { ($0.ageSeconds ?? 0) >= HealthMonitor.staleLockSeconds })
    // 警告だけを行い，ロックは消さない．
    for path in [mainLock, linkedLock, freshLock] { #expect(PathTool.exists(path)) }

    // 同じリポジトリの中で動く git があるときは警告しない．
    let holder = Process()
    holder.executableURL = URL(fileURLWithPath: "/bin/sleep")
    holder.arguments = ["30"]
    holder.currentDirectoryURL = URL(fileURLWithPath: stale)
    try holder.run()
    defer { holder.terminate() }
    let gitProcess = ProcessEntry(
      pid: holder.processIdentifier, parentPid: 1, userId: getuid(), elapsedSeconds: 1, cpuPercent: 0,
      command: "/usr/bin/git")
    let busyWarnings = try await monitor.staleLockWarnings(
      checkouts: scan.inspections.map(\.checkout), processes: [gitProcess], now: Date())
    #expect(busyWarnings.isEmpty)
  }

  @Test("PR を調べる必要があるリポジトリにだけ問い合わせる")
  func pullRequestsAreFetchedOnlyWhenNeeded() async throws {
    let fixture = try await GitFixture()
    let requestedCount = { (scope: PullRequestScope) async throws -> Int in
      let provider = RecordingPullRequestProvider()
      var scanner = fixture.scanner(pullRequests: provider)
      scanner.pullRequestScope = scope
      _ = try await scanner.scan(root: fixture.root)
      return await provider.requestedPaths.count
    }
    #expect(try await requestedCount(.nonDefaultBranches) == 0)
    #expect(try await requestedCount(.linkedWorktrees) == 0)
    let scan = try await fixture.scanner(merged: ["main"]).scan(root: fixture.root)
    #expect(scan.inspections.map(\.pullRequest) == [.notQueried])

    try await fixture.git.write(["switch", "-c", "topic"], at: fixture.mainPath)
    #expect(try await requestedCount(.nonDefaultBranches) == 1)
    #expect(try await requestedCount(.linkedWorktrees) == 0)
    try await fixture.addWorktree("one")
    try await fixture.addWorktree("two")
    #expect(try await requestedCount(.linkedWorktrees) == 1)
  }

  @Test("ディレクトリが消えた worktree の登録を数え，自動では消さない")
  func staleRegistrationsAreReported() async throws {
    let fixture = try await GitFixture()
    try await fixture.addWorktree("kept")
    let removed = try await fixture.addWorktree("removed")
    let checkouts = [try await fixture.scanner(merged: []).resolveCheckout(fixture.mainPath)]
    let monitor = HealthMonitor(inspector: ProcessInspector(), git: fixture.git)
    #expect(await monitor.staleRegistrationWarnings(checkouts: checkouts).warnings.isEmpty)

    try FileManager.default.removeItem(atPath: removed)
    let result = await monitor.staleRegistrationWarnings(checkouts: checkouts)
    #expect(result.notes.isEmpty)
    #expect(
      result.warnings == [
        HealthWarning(kind: .staleRegistration, path: fixture.mainPath + "/.git", count: 1)
      ])
    #expect(PathTool.exists(fixture.mainPath + "/.git/worktrees/App-removed"))
  }

  @Test("git の同時実行数は 8 を超えない")
  func gitConcurrencyIsLimited() async throws {
    let fixture = try await GitFixture()
    let git = fixture.git
    let path = fixture.mainPath
    try await withThrowingTaskGroup(of: Void.self) { group in
      for _ in 0..<40 {
        group.addTask { _ = try await git.read(["status", "--porcelain"], at: path) }
      }
      try await group.waitForAll()
    }
    #expect(ScanLimits.maxConcurrentGitTasks == 8)
    #expect(await git.semaphore.peakCount == ScanLimits.maxConcurrentGitTasks)
  }

  @Test("読み取りでは GIT_OPTIONAL_LOCKS=0 が渡る")
  func readsDisableOptionalLocks() async throws {
    let fixture = try await GitFixture()
    let output = try await fixture.git.read(
      ["-c", "alias.show-locks=!echo $GIT_OPTIONAL_LOCKS", "show-locks"], at: fixture.mainPath)
    #expect(String(decoding: output, as: UTF8.self) == "0\n")
  }

  @Test("日本語のパスでも，プロセスの作業ディレクトリを取得できる")
  func workingDirectorySupportsJapanese() async throws {
    let fixture = try await GitFixture()
    let directory = fixture.base + "/輪講 資料"
    try fixture.write("", to: directory + "/a.txt")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sleep")
    process.arguments = ["30"]
    process.currentDirectoryURL = URL(fileURLWithPath: directory)
    try process.run()
    defer { process.terminate() }
    let pid = process.processIdentifier
    #expect(try await ProcessInspector().workingDirectories(of: [pid]) == [pid: directory])
  }

  @Test("AI CLI と，コマンド出力の解析")
  func parsersHandleRealFormats() {
    #expect(ActiveAgentDetector.isAgent(command: "claude", arguments: "claude"))
    #expect(
      ActiveAgentDetector.isAgent(
        command: "/Users/a/.local/share/claude/versions/2.1.358", arguments: ""))
    #expect(ActiveAgentDetector.isAgent(command: "node", arguments: "node /opt/bin/codex.js exec"))
    let cursorDirectory = "/Users/a/.local/share/cursor-agent/versions/2025.10.01"
    #expect(
      ActiveAgentDetector.isAgent(
        command: cursorDirectory + "/node",
        arguments: "\(cursorDirectory)/node --use-system-ca \(cursorDirectory)/index.js"))
    #expect(!ActiveAgentDetector.isAgent(command: "node", arguments: "node server.js"))
    #expect(ProcessEntry.parseElapsed("02-17:28:04") == 235_684)
    #expect(ProcessEntry.parseElapsed("04:17") == 257)
    #expect(HealthMonitor.parseSwapUsedMb("total = 3072.00M  used = 2366.88M  free = 1M") == 2_366)
    #expect(HealthMonitor.pressureLevel(freePercent: 61) == "normal")
    let warnings = HealthMonitor.memoryWarnings(
      MemoryState(pressureLevel: "normal", swapUsedMb: 2_049, diskFreeGb: 29.9))
    #expect(warnings.map(\.kind) == [.highSwap, .lowDisk])
  }

  @Test("削除済みの場所を参照する sourcekit-lsp を検知する")
  func orphanSourceKitIsReported() {
    let server = ProcessEntry(
      pid: 77, parentPid: 1, userId: getuid(), elapsedSeconds: 60, cpuPercent: 5, command: "sourcekit-lsp")
    let missing = "/nonexistent/App-old"
    let orphan = HealthMonitor.sourceKitWarning(
      server: server, openPaths: ["/", missing + "/.build/index/db"])
    #expect(orphan?.kind == .orphanSourceKitLsp)
    #expect(orphan?.path == missing)
    #expect(HealthMonitor.sourceKitWarning(server: server, openPaths: ["/tmp"]) == nil)
  }
}

// MARK: - 検証ケース 3：割当と原子更新

@Suite("検証ケース 3：決定論的割当と原子更新")
struct AllocationAndStateTests {
  @Test("env は常に同じ値を出力し，作業ツリーを変更しない")
  func envIsDeterministicAndReadOnly() async throws {
    let fixture = try await GitFixture()
    let worktree = try await fixture.addWorktree("env")
    try fixture.write("", to: worktree + "/Sources/a.swift")
    let stateDirectory = fixture.base + "/state"
    let before = try GitFixture.snapshot(fixture.root)

    let first = try await BuiltBinary.run(["env", "--path", worktree], stateDirectory: stateDirectory)
    let second = try await BuiltBinary.run(
      ["env"], stateDirectory: stateDirectory, currentDirectory: worktree + "/Sources")
    #expect(first.exitCode == 0)
    #expect(first.outputText == second.outputText)
    #expect(try GitFixture.snapshot(fixture.root) == before)
    #expect(!PathTool.exists(stateDirectory))

    let allocation = EnvAllocator.allocate(canonicalPath: worktree)
    #expect((30_000..<40_000).contains(allocation.port))
    #expect(first.outputText == allocation.exportLines + "\n")
    #expect(!PathTool.exists(allocation.temporaryDirectory))
    #expect(first.outputText.split(separator: "\n").allSatisfy { $0.hasPrefix("export DEVFLOW_") })

    // 別の実装（Python の hashlib）で求めた値と照合し，計算式の変化を検出する．
    let known = EnvAllocator.allocate(canonicalPath: "/tmp/example")
    #expect(known.port == KnownAllocation.port)
    #expect(known.temporaryDirectory == KnownAllocation.temporaryDirectory)
    #expect(EnvAllocation.shellQuote("a'b") == "'a'\\''b'")
  }

  @Test("並列に書き込んでも，読み手には常に完全な JSON が見え，権限は 0600 になる")
  func stateFileIsReplacedAtomically() async throws {
    let fixture = try await GitFixture()
    let scan = try await fixture.scanner(merged: []).scan(root: fixture.root)
    let record = WorktreeRecord(inspection: try #require(scan.inspections.first))
    let store = StateStore(directory: fixture.base + "/state/devflow")
    // 書き手ごとに長さを変え，混ざった内容や途中の内容を見つけやすくする．
    let makeDocument = { @Sendable (count: Int) in
      WorktreesDocument(
        updatedAt: count, memory: MemoryState(pressureLevel: "normal"), warnings: [],
        worktrees: Array(repeating: record, count: count))
    }
    try store.save(makeDocument(1))

    try await withThrowingTaskGroup(of: Void.self) { group in
      for writer in 1...20 {
        group.addTask {
          for step in 0..<5 { try store.save(makeDocument(writer * 10 + step)) }
        }
        group.addTask {
          for _ in 0..<20 {
            let data = try Data(contentsOf: URL(fileURLWithPath: store.worktreesPath))
            let document = try JSONDecoder().decode(WorktreesDocument.self, from: data)
            #expect(document.worktrees.count == document.updatedAt)
          }
        }
      }
      try await group.waitForAll()
    }
    let info = try #require(PathTool.linkStatus(store.worktreesPath))
    #expect(info.st_mode & 0o777 == 0o600)
    #expect(try FileManager.default.contentsOfDirectory(atPath: store.directory) == ["worktrees.json"])
  }

  @Test("status を複数プロセスで同時に実行しても，worktrees.json は壊れない")
  func concurrentStatusProcessesKeepStateValid() async throws {
    let fixture = try await GitFixture()
    try await fixture.addWorktree("one", isPushed: false)
    let stateDirectory = fixture.base + "/state"
    let arguments = ["status", "--no-gh", "--root", fixture.root]

    let dryRun = try await BuiltBinary.run(arguments + ["--dry-run"], stateDirectory: stateDirectory)
    #expect(dryRun.exitCode == 0)
    #expect(!PathTool.exists(stateDirectory))

    try await withThrowingTaskGroup(of: Int32.self) { group in
      for _ in 0..<6 {
        group.addTask {
          try await BuiltBinary.run(arguments, stateDirectory: stateDirectory).exitCode
        }
      }
      for try await exitCode in group { #expect(exitCode == 0) }
    }
    let path = stateDirectory + "/worktrees.json"
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    let document = try JSONDecoder().decode(WorktreesDocument.self, from: data)
    #expect(document.schemaVersion == 1)
    #expect(document.worktrees.map(\.repo) == ["App", "App"])
    #expect(document.worktrees.map(\.branch) == ["main", "one"])
    // 値がない項目も，キーを省かずに null で出力する．
    #expect(String(decoding: data, as: UTF8.self).contains("\"prNumber\" : null"))
  }

  @Test("走査先は --root，WT_GC_ROOT，~/Projects の順に決まり，なければ指定方法を示す")
  func scanRootFollowsPriority() async throws {
    let fixture = try await GitFixture()
    let other = fixture.base + "/other"
    let explicit = fixture.base + "/explicit"
    for path in [other, explicit] {
      try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }
    let home = ["HOME": fixture.base]
    let configured = home.merging([ScanRoot.variableName: "~/other"]) { _, new in new }
    #expect(try ScanRoot.resolve(nil, environment: home) == fixture.root)
    #expect(try ScanRoot.resolve(nil, environment: configured) == other)
    #expect(try ScanRoot.resolve("~/explicit", environment: configured) == explicit)
    let emptyVariable = home.merging([ScanRoot.variableName: ""]) { _, new in new }
    #expect(try ScanRoot.resolve(nil, environment: emptyVariable) == fixture.root)

    // 既定の場所がない人にも，次に何をすればよいかを伝える．
    do {
      let path = try ScanRoot.resolve(nil, environment: ["HOME": other])
      Issue.record("走査先がないのに，\(path) が選ばれました．")
    } catch {
      let message = String(describing: error)
      for expected in [other + "/Projects", "--root", ScanRoot.variableName] {
        #expect(message.contains(expected))
      }
    }
  }

  @Test("~ は環境変数 HOME で展開し，使えない値のときは OS の情報を使う")
  func tildeFollowsHomeVariable() {
    let home = ["HOME": "/Users/a"]
    #expect(PathTool.expandTilde("~", environment: home) == "/Users/a")
    #expect(PathTool.expandTilde("~/x y", environment: home) == "/Users/a/x y")
    #expect(PathTool.expandTilde("/tmp/~/x", environment: home) == "/tmp/~/x")
    #expect(StateStore.fromEnvironment(home).directory == "/Users/a/.local/state/devflow")
    let systemHome = ("~" as NSString).expandingTildeInPath
    for invalidHome in ["", "relative"] {
      #expect(PathTool.expandTilde("~", environment: ["HOME": invalidHome]) == systemHome)
    }
    #expect(PathTool.expandTilde("~root", environment: home) == "/var/root")
  }

  @Test("一部だけを走査しても，範囲外の worktree の情報は残る")
  func partialStatusKeepsOtherWorktrees() async throws {
    let fixture = try await GitFixture()
    let first = try await fixture.addWorktree("first", isPushed: false)
    let second = try await fixture.addWorktree("second", isPushed: false)
    let gone = try await fixture.addWorktree("gone", isPushed: false)
    let state = fixture.stateStore.directory
    let status = ["status", "--no-gh", "--root"]
    #expect(try await BuiltBinary.run(status + [fixture.root], stateDirectory: state).exitCode == 0)
    #expect(try loadDocument(fixture.stateStore).worktrees.count == 4)

    try fixture.write("変更", to: first + "/feature.txt")
    try FileManager.default.removeItem(atPath: gone)
    #expect(try await BuiltBinary.run(status + [first], stateDirectory: state).exitCode == 0)
    let worktrees = try loadDocument(fixture.stateStore).worktrees
    // 範囲内は更新し，範囲外は残し，ディレクトリが消えたものは外す．
    #expect(worktrees.map(\.path) == [fixture.mainPath, first, second])
    #expect(worktrees.map(\.dirty) == [false, true, false])
    #expect(worktrees.last?.protectionReasons.contains("no_upstream") == true)
    #expect(try FileManager.default.contentsOfDirectory(atPath: state) == ["worktrees.json"])
  }

  @Test("sessions から，生存している PID だけを読み取る")
  func sessionsExposeOnlyLiveProcesses() async throws {
    let fixture = try await GitFixture()
    let reader = SessionReader(directory: fixture.base + "/sessions")
    #expect(reader.readActiveAgents().failureReasons.isEmpty)
    let livePid = getpid()
    try fixture.write(
      "{\"pid\": \(livePid), \"cwd\": \"\(fixture.mainPath)\"}", to: reader.directory + "/live.json")
    try fixture.write(
      "{\"pid\": \(Int32.max), \"cwd\": \"\(fixture.mainPath)\"}", to: reader.directory + "/dead.json")
    let snapshot = reader.readActiveAgents()
    #expect(snapshot.agents == [ActiveAgent(pid: livePid, workingDirectory: fixture.mainPath)])
    #expect(snapshot.failureReasons.isEmpty)
    try fixture.write("{", to: reader.directory + "/broken.json")
    #expect(reader.readActiveAgents().failureReasons.count == 1)
  }
}

/// Python の hashlib で求めた「/tmp/example」の期待値．
private enum KnownAllocation {
  static let port = 38840
  static let temporaryDirectory = "/tmp/devflow-wt/f33aa9244af5/"
}
