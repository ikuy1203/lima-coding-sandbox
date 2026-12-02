#!/bin/bash
# VM 内の tmux セッションに接続する（無ければ新規作成する）
#
# --check が指定されたときは、起動処理に入る前に SESSION 名の形式のみを検証する。
# limactl shell はゲスト側でログインシェルを経由するため、/etc/profile.d/terminfo-fallback.sh と
# ~/.profile が適用された状態で tmux が起動する。
set -eu -o pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/lib.sh"

NAME=$(resolve_name) || exit $?
session=$(normalize "${SESSION:-}")

if [ -n "${session}" ]; then
  case "${session}" in
    -*|*:*|*.*|*[[:cntrl:]]*)
      echo >&2 "エラー: SESSION に使用できない文字（先頭の '-'、':'、'.'、制御文字）が含まれています: ${session}"
      exit 1
      ;;
  esac
fi

if [ "${1:-}" = "--check" ]; then
  exit 0
fi

if [ -n "${session}" ]; then
  # shellcheck disable=SC2016
  exec limactl shell "${NAME}" bash -c 'unset TMUX; exec tmux new-session -A -s "$1"' _ "${session}"
fi

exec limactl shell "${NAME}" bash -c 'unset TMUX; if tmux has-session 2>/dev/null; then exec tmux attach-session; else exec tmux new-session -A -s main; fi'
