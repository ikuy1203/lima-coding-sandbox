#!/bin/bash
# apt パッケージをまとめてインストールする（mode: system / root で実行）
#
# 公式手順との差異:
# - GitHub CLI や Docker Engine などの各ソフトウェアの公式手順では、それぞれ個別に `apt update && apt install ...`
#   を実行するよう案内されている。
# - しかし、各スクリプトで個別に実行すると初回 VM 作成時に apt-get update が計 6 回実行され、
#   起動時間が大幅に延びてしまう。
# - そのため本環境では、サードパーティリポジトリの登録（provision/github-cli.sh, provision/docker-engine.sh）を
#   先行させ、このスクリプトで apt-get update と全 apt パッケージのインストールを 1 回に集約している。
# - サードパーティリポジトリの登録やインデックス取得に失敗している場合は、Ubuntu リポジトリに存在する古いパッケージ
#   （廃止 API を使っていて動かない Ubuntu 版 gh など）が誤ってインストールされないよう、
#   公式リポジトリの候補が利用可能な場合のみインストール対象に含める。
# - 一時的な外部リポジトリ障害（cli.github.com や download.docker.com への一時的な接続不能など）が発生しても、
#   基本的なツールや他の健全なソフトウェアのインストールが巻き添えで全て中断しないよう、
#   一括インストール失敗時にはソフトウェアグループごとのフォールバックインストールを行う。
#   フォールバックにより必要な全パッケージが揃った場合は正常終了する。
#
# パッケージを削除・変更したときは、coding-sandbox.yaml の probe（basic tools ...）のコマンド一覧と
# README.md の「基本的なツール」の表も直すこと（scripts/lint.sh で整合性を検査する）。
#
# Lima は起動のたびにこのスクリプトを実行するため、冪等に作ってある。
set -eux -o pipefail

export DEBIAN_FRONTEND=noninteractive

# 基本的なツール（Ubuntu のリポジトリ）
base_packages=(
  # イメージに同梱されているが、明示しておく
  ca-certificates curl wget git jq less openssh-client
  # gcc / g++ / make
  build-essential
  # 検索・ファイル操作（fd-find のコマンド名は fdfind。fd のシンボリックリンクを自動作成する）
  ripgrep fd-find unzip zip tree
  # シェルスクリプトの検査
  shellcheck
  # ファイアウォール（provision/host-loopback-firewall.sh で使う nft コマンド）
  nftables
  # ターミナルマルチプレクサ（設定とプラグインは provision/tmux.sh で配置）
  tmux
  # Python（python3 -m venv / pip3 / pipx）
  python3-venv python3-pip pipx
  # Node.js（node / npm / npx）
  nodejs npm
)

# 音声再生ツール（Ubuntu のリポジトリ。デバイス設定は provision/audio.sh で行う）
audio_packages=(alsa-utils mpg123)

# GitHub CLI（provision/github-cli.sh で登録した cli.github.com のリポジトリ）
github_cli_packages=(gh)

# Docker Engine（provision/docker-engine.sh で登録した download.docker.com のリポジトリ）
docker_packages=(docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin)

# 導入されるべき全パッケージ
expected_packages=(
  "${base_packages[@]}"
  "${audio_packages[@]}"
  "${github_cli_packages[@]}"
  "${docker_packages[@]}"
)

is_official_gh_repo_configured() {
  local repo_list="${GITHUB_CLI_REPO_LIST:-/etc/apt/sources.list.d/github-cli.list}"
  local keyring="${GITHUB_CLI_KEYRING:-/etc/apt/keyrings/githubcli-archive-keyring.gpg}"
  local native_arch
  native_arch="$(dpkg --print-architecture 2>/dev/null || true)"
  [ -n "${native_arch}" ] || return 1
  [ -s "${keyring}" ] && [ -s "${repo_list}" ] || return 1
  awk -v key="${keyring}" -v uri="https://cli.github.com/packages" -v arch="${native_arch}" '
    {
      line = $0
      sub(/#.*$/, "", line)
      if (line !~ /^[ \t]*deb([ \t]|$)/) next
      key_ok = 0; uri_ok = 0; suite_ok = 0; comp_ok = 0
      has_set = 0; set_has_native = 0; add_native = 0; rem_native = 0
      if (match(line, /\[[^]]+\]/)) {
        opts = substr(line, RSTART + 1, RLENGTH - 2)
        rest = substr(line, RSTART + RLENGTH)
        n_opts = split(opts, opt_arr, /[ \t]+/)
        for (i = 1; i <= n_opts; i++) {
          if (opt_arr[i] ~ /^signed-by=/) {
            val = opt_arr[i]
            sub(/^signed-by=/, "", val)
            gsub(/^"|"$/, "", val)
            if (val == key) key_ok = 1
          } else if (opt_arr[i] ~ /^arch=/) {
            val = opt_arr[i]
            sub(/^arch=/, "", val)
            gsub(/^"|"$/, "", val)
            has_set = 1
            set_has_native = 0
            n_archs = split(val, arch_arr, /,/)
            for (k = 1; k <= n_archs; k++) {
              if (arch_arr[k] == arch) set_has_native = 1
            }
          } else if (opt_arr[i] ~ /^arch\+=/) {
            val = opt_arr[i]
            sub(/^arch\+=/, "", val)
            gsub(/^"|"$/, "", val)
            n_archs = split(val, arch_arr, /,/)
            for (k = 1; k <= n_archs; k++) {
              if (arch_arr[k] == arch) add_native = 1
            }
          } else if (opt_arr[i] ~ /^arch-=/) {
            val = opt_arr[i]
            sub(/^arch-=/, "", val)
            gsub(/^"|"$/, "", val)
            n_archs = split(val, arch_arr, /,/)
            for (k = 1; k <= n_archs; k++) {
              if (arch_arr[k] == arch) rem_native = 1
            }
          }
        }
      } else {
        rest = line
        sub(/^[ \t]*deb[ \t]+/, "", rest)
      }
      has_native = (has_set ? set_has_native : 1)
      if (add_native) has_native = 1
      if (rem_native) has_native = 0
      arch_ok = has_native
      sub(/^[ \t]+/, "", rest)
      n_rest = split(rest, rest_arr, /[ \t]+/)
      if (n_rest >= 1) {
        entry_uri = rest_arr[1]
        sub(/\/+$/, "", entry_uri)
        target_uri = uri
        sub(/\/+$/, "", target_uri)
        if (entry_uri == target_uri) uri_ok = 1
      }
      if (n_rest >= 2 && rest_arr[2] == "stable") suite_ok = 1
      for (j = 3; j <= n_rest; j++) {
        if (rest_arr[j] == "main") comp_ok = 1
      }
      if (key_ok && uri_ok && suite_ok && comp_ok && arch_ok) {
        found = 1
        exit 0
      }
    }
    END { exit !found }
  ' "${repo_list}" 2>/dev/null
}

is_official_gh_installed() {
  local verify_timeout="${CLI_VERIFY_TIMEOUT:-10}"
  local gh_bin="${GH_BIN:-/usr/bin/gh}"

  # 1. gh パッケージがインストール済みか
  # shellcheck disable=SC2016
  [ "$(dpkg-query -W -f='${db:Status-Status}' gh 2>/dev/null)" = installed ] || return 1

  # 2. 公式 apt リポジトリ設定が正常に存在するか
  is_official_gh_repo_configured || return 1

  # 3. Maintainer が公式 GitHub 由来か（positive validation: メタデータ取得失敗や非公式は拒否）
  local maintainer
  maintainer=$(dpkg-query -W -f='${Maintainer}' gh 2>/dev/null) || return 1
  [ -n "${maintainer}" ] || return 1
  case "${maintainer}" in
    *"GitHub"*) ;;
    *) return 1 ;;
  esac

  # 4. 管理対象バイナリの実動作確認
  [ -x "${gh_bin}" ] || return 1
  timeout -k 2 "${verify_timeout}" "${gh_bin}" --version >/dev/null 2>&1 || return 1

  return 0
}

all_installed() {
  local package
  for package in "${expected_packages[@]}"; do
    if [ "${package}" = "gh" ]; then
      is_official_gh_installed || return 1
      continue
    fi
    # shellcheck disable=SC2016
    [ "$(dpkg-query -W -f='${db:Status-Status}' "${package}" 2>/dev/null)" = installed ] || return 1
  done
}

is_official_gh_available() {
  local repo_list="${GITHUB_CLI_REPO_LIST:-/etc/apt/sources.list.d/github-cli.list}"
  [ -f "${repo_list}" ] || return 1
  # 公式リポジトリのインデックスが取得できているか確認する。
  # 取得失敗時に Ubuntu 標準（universe）にある廃止 API を使う古い gh が
  # 誤ってインストールされるのを防ぐため、最新バージョン候補が cli.github.com 由来であることを確認する。
  # set -o pipefail の下で上流プロセスが SIGPIPE（終了コード 141）にならないよう、awk で入力を最後まで消費する
  apt-cache madison gh 2>/dev/null | awk 'NR==1 && /cli\.github\.com/ { found=1 } END { exit !found }'
}

is_official_docker_available() {
  [ -f /etc/apt/sources.list.d/docker.sources ] || return 1
  # docker-ce の公式インデックスが取得できているか確認する（同様に入力を最後まで消費する）
  apt-cache madison docker-ce 2>/dev/null | awk '/download\.docker\.com/ { found=1 } END { exit !found }'
}

# パッケージがすべてインストール済みでなければインストールする（起動のたびに apt-get update しない）
if ! all_installed; then
  # 一部の外部リポジトリに一時的に接続できなくても、取得できたインデックスでインストールを試みる
  apt-get update || true

  # 公式リポジトリが未登録またはインデックス取得に失敗している場合は、Ubuntu 側の古いパッケージ
  # （動かない gh など）が誤って入らないよう、公式のインデックスが有効な場合のみ対象に含める
  target_packages=("${base_packages[@]}" "${audio_packages[@]}")
  if is_official_gh_available; then
    target_packages+=("${github_cli_packages[@]}")
  else
    echo >&2 "warning: official gh package from cli.github.com not available; skipping gh to avoid installing broken Ubuntu version"
  fi
  if is_official_docker_available; then
    target_packages+=("${docker_packages[@]}")
  else
    echo >&2 "warning: official docker-ce package from download.docker.com not available; skipping docker packages"
  fi

  # 通常は 1 回でまとめてインストールする。失敗したとき（外部リポジトリの一時障害など）は、
  # 他の健全なソフトウェア群を巻き込まないよう、ソフトウェアグループごとに個別インストールを試みる
  if ! apt-get install -y "${target_packages[@]}"; then
    echo >&2 "warning: aggregated package installation failed; attempting group-by-group fallback"
    apt-get install -y "${base_packages[@]}" || true
    apt-get install -y "${audio_packages[@]}" || true
    if is_official_gh_available; then
      apt-get install -y "${github_cli_packages[@]}" || true
    fi
    if is_official_docker_available; then
      apt-get install -y "${docker_packages[@]}" || true
    fi
  fi

  # gh が dpkg 上は installed 判定でもバイナリ破損等で実動作に失敗している場合、
  # apt が「最新版インストール済み」としてバイナリの再配置をスキップしないよう --reinstall で修復する
  if is_official_gh_available && ! is_official_gh_installed; then
    apt-get install --reinstall -y "${github_cli_packages[@]}" || true
  fi
fi

# Ubuntu の fd-find はコマンド名が fdfind のため、エージェント等の互換性のために fd のシンボリックリンクを作成する
if command -v fdfind >/dev/null; then
  ln -sf "$(command -v fdfind)" /usr/local/bin/fd
fi

# 期待される全パッケージがインストールできたか最終判定する（フォールバックで復旧できた場合は正常終了する）
if ! all_installed; then
  echo >&2 "error: some packages failed to install"
  exit 1
fi
