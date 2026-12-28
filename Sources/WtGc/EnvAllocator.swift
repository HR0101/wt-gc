import CryptoKit
import Foundation

/// worktree に割り当てたポートと一時ディレクトリ．
struct EnvAllocation: Sendable, Equatable {
  let port: Int
  let temporaryDirectory: String
  let derivedDataPath: String

  /// eval でそのまま取り込める export 文．
  var exportLines: String {
    [
      "export DEVFLOW_PORT=\(port)",
      "export DEVFLOW_TMP_DIR=\(Self.shellQuote(temporaryDirectory))",
      "export DEVFLOW_DERIVED_DATA=\(Self.shellQuote(derivedDataPath))",
    ].joined(separator: "\n")
  }

  /// シェルに展開されないよう，単一引用符で囲む．
  static func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }
}

/// パスのハッシュから，常に同じポートと一時パスを決める．ファイルは一切作らない．
enum EnvAllocator {
  private static let portBase = 30_000
  private static let portRange: UInt64 = 10_000
  /// ポートの計算に使うハッシュ先頭のバイト数．
  private static let portHashByteCount = 8
  /// ディレクトリ名に使うハッシュの 16 進文字数．
  private static let shortHashLength = 12
  private static let bitsPerByte: UInt64 = 8
  private static let temporaryRoot = "/tmp/devflow-wt"

  static func allocate(canonicalPath: String) -> EnvAllocation {
    let digest = Array(SHA256.hash(data: Data(canonicalPath.utf8)))
    let hashValue = digest.prefix(portHashByteCount).reduce(UInt64(0)) {
      ($0 << bitsPerByte) | UInt64($1)
    }
    let hexText = digest.map { String(format: "%02x", $0) }.joined()
    let temporaryDirectory = "\(temporaryRoot)/\(hexText.prefix(shortHashLength))/"
    return EnvAllocation(
      port: portBase + Int(hashValue % portRange),
      temporaryDirectory: temporaryDirectory,
      derivedDataPath: temporaryDirectory + "DerivedData"
    )
  }

  /// サブディレクトリから呼ばれても同じ値になるよう，作業ツリーの最上位を求める．
  static func resolveWorktreePath(_ path: String, git: GitClient) async throws -> String {
    guard let canonicalPath = PathTool.canonical(path), PathTool.isRealDirectory(canonicalPath) else {
      throw WtGcError.invalidPath(path)
    }
    do {
      let output = try await git.read(["rev-parse", "--show-toplevel"], at: canonicalPath)
      let topLevel = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .newlines)
      return PathTool.canonical(topLevel) ?? canonicalPath
    } catch WtGcError.commandFailed {
      // git の管理外では，指定されたディレクトリ自身を基準にする．
      return canonicalPath
    }
  }
}
