import Darwin
import Foundation

// MARK: - 安全判定

/// 完全削除または減量の対象から外した理由．
enum ProtectionReason: Sendable, Equatable, CustomStringConvertible {
  case mainCheckout
  case locked
  case dirty
  case ignoredFiles([String])
  case noUpstream
  case upstreamMissing
  case localUpstream
  case unpushed(Int)
  case noPullRequest
  case pullRequestNotQueried
  case pullRequestUnavailable
  case pullRequestNotFinished(number: Int, state: String)
  case pullRequestHeadMismatch(number: Int)
  case activeAgent([Int32])
  case inUse([RunningProcess])
  case nestedCheckout
  case recentlyUsed(idleDays: Int)
  case noCache

  /// 理由の説明に並べる項目の最大数．
  private static let maxListedItems = 3

  /// worktrees.json に書き出す符号．
  var code: String {
    switch self {
    case .mainCheckout: return "main_checkout"
    case .locked: return "locked"
    case .dirty: return "dirty"
    case .ignoredFiles: return "ignored_files"
    case .noUpstream: return "no_upstream"
    case .upstreamMissing: return "upstream_missing"
    case .localUpstream: return "local_upstream"
    case .unpushed: return "unpushed"
    case .noPullRequest: return "no_pull_request"
    case .pullRequestNotQueried: return "pull_request_not_queried"
    case .pullRequestUnavailable: return "pull_request_unavailable"
    case .pullRequestNotFinished: return "pull_request_not_finished"
    case .pullRequestHeadMismatch: return "pull_request_head_mismatch"
    case .activeAgent: return "active_agent"
    case .inUse: return "in_use"
    case .nestedCheckout: return "nested_checkout"
    case .recentlyUsed: return "recently_used"
    case .noCache: return "no_cache"
    }
  }

  var description: String {
    switch self {
    case .mainCheckout: return "本体の作業ツリー"
    case .locked: return "git worktree lock で固定中"
    case .dirty: return "未コミットの変更あり"
    case .ignoredFiles(let paths):
      return "作り直せない可能性がある無視ファイル：\(Self.list(paths))"
    case .noUpstream: return "上流ブランチ未設定"
    case .upstreamMissing: return "上流ブランチが見つからない"
    case .localUpstream: return "上流がローカルブランチ"
    case .unpushed(let count): return "未 push \(count) 件"
    case .noPullRequest: return "PR 未作成"
    case .pullRequestNotQueried: return "PR は未確認（既定ブランチのみのリポジトリ）"
    case .pullRequestUnavailable: return "PR の状態が不明"
    case .pullRequestHeadMismatch(let number):
      return "HEAD が PR #\(number) に含まれると確認できない"
    case .pullRequestNotFinished(let number, let state): return "PR #\(number) が \(state)"
    case .activeAgent(let pids):
      return "AI CLI が稼働中（PID \(pids.map(String.init).joined(separator: " "))）"
    case .inUse(let processes):
      return "プロセスが使用中：\(Self.list(processes.map { "\($0.name) \($0.pid)" }))"
    case .nestedCheckout: return "内部に別の作業ツリーあり"
    case .recentlyUsed(let idleDays): return "最終更新から \(idleDays) 日"
    case .noCache: return "キャッシュなし"
    }
  }

  private static func list(_ items: [String]) -> String {
    let listed = items.prefix(maxListedItems).joined(separator: "，")
    let restCount = items.count - maxListedItems
    return restCount > 0 ? "\(listed)，他 \(restCount) 件" : listed
  }
}

enum CandidateAction: String, Sendable {
  case prune
  case cachesOnly = "caches-only"
  case keep
}

/// 設計書 4 章の条件と，追加の保護条件を判定する．理由が 1 つでもあれば保護する．
enum SafetyPolicy {
  static let defaultIdleDays = 7

  static func pruneProtections(for inspection: Inspection) -> [ProtectionReason] {
    var reasons: [ProtectionReason] = []
    if !inspection.checkout.isLinkedWorktree { reasons.append(.mainCheckout) }
    if inspection.checkout.isLocked { reasons.append(.locked) }
    if inspection.isDirty { reasons.append(.dirty) }
    if !inspection.preciousIgnoredPaths.isEmpty {
      reasons.append(.ignoredFiles(inspection.preciousIgnoredPaths))
    }
    if let reason = upstreamProtection(inspection.upstream) { reasons.append(reason) }
    if let reason = pullRequestProtection(inspection) { reasons.append(reason) }
    reasons += usageProtections(inspection.usage)
    if !inspection.nestedCheckoutPaths.isEmpty { reasons.append(.nestedCheckout) }
    return reasons
  }

  static func cacheProtections(
    for inspection: Inspection, minimumIdleDays: Int, includesMain: Bool = false
  ) -> [ProtectionReason] {
    var reasons: [ProtectionReason] = []
    if !inspection.checkout.isLinkedWorktree, !includesMain { reasons.append(.mainCheckout) }
    reasons += usageProtections(inspection.usage)
    if inspection.idleDays < minimumIdleDays {
      reasons.append(.recentlyUsed(idleDays: inspection.idleDays))
    }
    if inspection.caches.isEmpty { reasons.append(.noCache) }
    return reasons
  }

  static func candidateAction(for inspection: Inspection) -> CandidateAction {
    if pruneProtections(for: inspection).isEmpty { return .prune }
    let reasons = cacheProtections(for: inspection, minimumIdleDays: defaultIdleDays)
    return reasons.isEmpty ? .cachesOnly : .keep
  }

  private static func usageProtections(_ usage: CheckoutUsage) -> [ProtectionReason] {
    var reasons: [ProtectionReason] = []
    if !usage.agentPids.isEmpty { reasons.append(.activeAgent(usage.agentPids)) }
    if !usage.otherProcesses.isEmpty { reasons.append(.inUse(usage.otherProcesses)) }
    return reasons
  }

  private static func upstreamProtection(_ upstream: UpstreamState) -> ProtectionReason? {
    switch upstream {
    case .notConfigured: return .noUpstream
    case .missing: return .upstreamMissing
    case .localBranch: return .localUpstream
    case .tracking(let count): return count == 0 ? nil : .unpushed(count)
    }
  }

  private static func pullRequestProtection(_ inspection: Inspection) -> ProtectionReason? {
    switch inspection.pullRequest {
    case .notFound: return .noPullRequest
    case .notQueried: return .pullRequestNotQueried
    case .unavailable: return .pullRequestUnavailable
    case .found(let pullRequest):
      guard PullRequest.finishedStates.contains(pullRequest.state) else {
        return .pullRequestNotFinished(number: pullRequest.number, state: pullRequest.state)
      }
      return inspection.isHeadInPullRequest
        ? nil : .pullRequestHeadMismatch(number: pullRequest.number)
    }
  }
}

// MARK: - 削除処理

struct PruneOptions: Sendable, Equatable {
  /// false のときは表示だけを行い，何も変更しない．
  var shouldApply = false
  var cachesOnly = false
  /// true のときは，本体の作業ツリーのキャッシュも減量の対象にする．
  var includesMain = false
  var minimumIdleDays = SafetyPolicy.defaultIdleDays
}

struct PruneOutcome: Sendable {
  enum Status: Sendable, Equatable {
    case planned
    case done
    /// 実行直前の再確認で条件を満たさなくなった．
    case skipped([ProtectionReason])
    case failed(String)
  }

  let path: String
  let bytes: Int64
  let status: Status
  /// 完全削除した worktree を元に戻すコマンド．
  var restoreCommand: String?
}

struct PruneReport: Sendable {
  var outcomes: [PruneOutcome] = []
  var protected: [(path: String, reasons: [ProtectionReason])] = []
  /// .metadata_never_index を置いた（dry-run では置く予定の）ディレクトリ．
  var markedCaches: [String] = []
  var markerFailures: [String] = []
  /// worktrees.json から削除済みの worktree を外せなかった理由．
  var stateFailure: String?

  var hasFailure: Bool {
    !markerFailures.isEmpty || stateFailure != nil
      || outcomes.contains {
        if case .failed = $0.status { return true }
        return false
      }
  }
}

/// 走査結果をもとに，worktree の削除とキャッシュの減量を行う．
struct Pruner: Sendable {
  private static let markerFileMode: mode_t = 0o644

  let scanner: WorktreeScanner
  let stateStore: StateStore

  func run(scan: ScanResult, options: PruneOptions) async throws -> PruneReport {
    if options.shouldApply, !scan.agents.failureReasons.isEmpty {
      throw WtGcError.agentDetectionFailed(scan.agents.failureReasons)
    }
    var report = PruneReport()
    for inspection in scan.inspections {
      let reasons = protections(for: inspection, options: options)
      guard reasons.isEmpty else {
        report.protected.append((inspection.checkout.path, reasons))
        continue
      }
      let outcome =
        options.shouldApply
        ? await apply(inspection, scan: scan, options: options)
        : plan(inspection, options: options)
      report.outcomes.append(outcome)
    }
    if options.shouldApply, !options.cachesOnly { synchronizeState(report: &report) }
    placeIndexMarkers(scan: scan, shouldApply: options.shouldApply, report: &report)
    return report
  }

  private func protections(
    for inspection: Inspection, options: PruneOptions
  ) -> [ProtectionReason] {
    options.cachesOnly
      ? SafetyPolicy.cacheProtections(
        for: inspection, minimumIdleDays: options.minimumIdleDays,
        includesMain: options.includesMain)
      : SafetyPolicy.pruneProtections(for: inspection)
  }

  private func plan(_ inspection: Inspection, options: PruneOptions) -> PruneOutcome {
    PruneOutcome(
      path: inspection.checkout.path, bytes: reclaimableBytes(inspection, options: options),
      status: .planned)
  }

  private func reclaimableBytes(_ inspection: Inspection, options: PruneOptions) -> Int64 {
    options.cachesOnly
      ? inspection.cacheBytes : DirectorySizer.allocatedBytes(inspection.checkout.path)
  }

  /// 走査から時間が経っているため，直前にもう一度検査してから変更する．
  private func apply(
    _ inspection: Inspection, scan: ScanResult, options: PruneOptions
  ) async -> PruneOutcome {
    let path = inspection.checkout.path
    let bytes = reclaimableBytes(inspection, options: options)
    do {
      let current = try await reinspect(inspection.checkout, scan: scan)
      let reasons = protections(for: current, options: options)
      guard reasons.isEmpty else {
        return PruneOutcome(path: path, bytes: 0, status: .skipped(reasons))
      }
      if options.cachesOnly {
        try removeCaches(current)
        return PruneOutcome(path: path, bytes: bytes, status: .done)
      }
      // 記録できないときは復元の手がかりが残らないため，削除しない．
      let record = RemovalRecord(inspection: current, removedAt: Date())
      try stateStore.appendHistory(record)
      try await removeWorktree(current.checkout)
      return PruneOutcome(
        path: path, bytes: bytes, status: .done, restoreCommand: record.restoreCommand)
    } catch {
      return PruneOutcome(path: path, bytes: 0, status: .failed(String(describing: error)))
    }
  }

  private func reinspect(_ checkout: Checkout, scan: ScanResult) async throws -> Inspection {
    let agents = await scanner.agentProvider.snapshot()
    guard agents.failureReasons.isEmpty else {
      throw WtGcError.agentDetectionFailed(agents.failureReasons)
    }
    let checkoutPaths = scan.inspections.map(\.checkout.path)
    let usage = agents.assignUsage(to: checkoutPaths)[checkout.path] ?? CheckoutUsage()
    return try await scanner.inspect(
      checkout, pullRequests: scan.pullRequests[checkout.commonDirectory], usage: usage)
  }

  /// --force を付けず，変更が残っていれば git 自身にも拒否させる．ブランチは残る．
  private func removeWorktree(_ checkout: Checkout) async throws {
    try await scanner.git.write(
      ["worktree", "remove", "--", checkout.path], at: checkout.commonDirectory)
  }

  /// 削除した worktree が，状態ファイルを読む道具の候補に残らないようにする．
  private func synchronizeState(report: inout PruneReport) {
    let removedPaths = report.outcomes.filter { $0.status == .done }.map(\.path)
    do {
      try stateStore.removeWorktrees(at: Set(removedPaths))
    } catch {
      report.stateFailure = String(describing: error)
    }
  }

  private func removeCaches(_ inspection: Inspection) throws {
    for cache in inspection.caches {
      let isExpectedName = ScanLimits.cacheDirectoryNames.contains(PathTool.baseName(cache.path))
      // リンク先の実体を消さないよう，削除の直前にも種類と場所を確かめる．
      guard isExpectedName, PathTool.isRealDirectory(cache.path),
        PathTool.isSameOrInside(cache.path, of: inspection.checkout.path)
      else { throw WtGcError.invalidPath(cache.path) }
      do {
        try FileManager.default.removeItem(atPath: cache.path)
      } catch {
        throw WtGcError.fileOperation(
          operation: "キャッシュの削除", path: cache.path, reason: error.localizedDescription)
      }
    }
  }

  // MARK: Spotlight 対策

  /// 残っているキャッシュに .metadata_never_index を置き，索引の作成を止める．
  private func placeIndexMarkers(scan: ScanResult, shouldApply: Bool, report: inout PruneReport) {
    for cache in scan.inspections.flatMap(\.caches) where PathTool.isRealDirectory(cache.path) {
      let markerPath = cache.path + "/.metadata_never_index"
      guard PathTool.linkStatus(markerPath) == nil else { continue }
      if shouldApply {
        let descriptor = open(markerPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, Self.markerFileMode)
        guard descriptor >= 0 else {
          report.markerFailures.append(markerPath)
          continue
        }
        close(descriptor)
      }
      report.markedCaches.append(cache.path)
    }
  }
}
