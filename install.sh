#!/bin/bash
# wt-gc を release ビルドし，~/.local/bin/wt-gc へ配置する．
set -euo pipefail

readonly projectDir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
readonly installDir="${HOME}/.local/bin"
readonly binaryName="wt-gc"
readonly binaryMode="755"

temporaryPath=""

fail() {
  echo "install.sh: $1" >&2
  exit 1
}

cleanUp() {
  if [[ -n "${temporaryPath}" ]]; then
    rm -f "${temporaryPath}"
  fi
}

buildRelease() {
  command -v swift >/dev/null 2>&1 || fail "swift が見つかりません．Xcode を導入してください．"
  swift build -c release --package-path "${projectDir}" || fail "ビルドに失敗しました．"
}

# 実行中の wt-gc を壊さないよう，同じ場所の一時ファイルから mv で置き換える．
installBinary() {
  local binDir
  binDir="$(swift build -c release --package-path "${projectDir}" --show-bin-path)"
  [[ -x "${binDir}/${binaryName}" ]] || fail "ビルド結果が見つかりません：${binDir}/${binaryName}"
  mkdir -p "${installDir}"
  temporaryPath="$(mktemp "${installDir}/.${binaryName}.XXXXXX")"
  cp "${binDir}/${binaryName}" "${temporaryPath}"
  chmod "${binaryMode}" "${temporaryPath}"
  mv -f "${temporaryPath}" "${installDir}/${binaryName}"
  temporaryPath=""
  echo "配置しました：${installDir}/${binaryName}"
}

warnIfNotInPath() {
  case ":${PATH}:" in
    *":${installDir}:"*) ;;
    *) echo "注意：${installDir} が PATH に含まれていません．" >&2 ;;
  esac
}

trap cleanUp EXIT
buildRelease
installBinary
warnIfNotInPath
