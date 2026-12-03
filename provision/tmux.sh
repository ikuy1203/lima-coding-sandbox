#!/bin/bash
# tmux の設定ファイルと TPM プラグインを配置する（mode: user / 通常ユーザで実行）
#
# 配置先:
# - 設定ファイル: ~/.tmux.conf（既に ~/.tmux.conf または ${XDG_CONFIG_HOME:-~/.config}/tmux/tmux.conf が
#   存在する場合は利用者の設定を尊重して上書きしない）
# - プラグイン: 設定ファイル内の set-environment -g TMUX_PLUGIN_MANAGER_PATH >
#   ${XDG_CONFIG_HOME:-~/.config}/tmux/plugins/（XDG 設定が存在する場合）> ~/.tmux/plugins/
#   の順で TPM の仕様に合わせて配置先を決定する（既定では tpm / tmux-sensible /
#   catppuccin/tmux#v2.3.2 / tmux-resurrect / tmux-continuum を事前クローンする）
#   ※ ~/.tmux.conf と XDG 設定の両方が存在する場合は TPM に合わせて XDG 側のみを解析対象とする
#   ※ TMUX_PLUGIN_MANAGER_PATH に ~ / $HOME（非単一引用の ${HOME} を含む）以外の変数や相対パスが
#      指定されている場合は誤配置を防ぐため警告を出してスキップする
#
# - 有効な設定ファイルで宣言されている管理対象プラグインのみを導入するため、
#   利用者が設定ファイルからプラグイン行を削除した場合は再起動しても復活させない
# - 各プラグインは Git リポジトリ（HEAD コミットおよびリモート設定の非空）に加え、実行エントリーポイント
#   （tpm / bin/install_plugins / *.tmux）の存在と実行権限を検証し、欠損・破損時は自動修復する
# - プラグインのクローンにはタイムアウト・指数バックオフリトライ・一時ステージングディレクトリを設け、
#   一時的な通信障害から回復でき、失敗時に不完全なディレクトリを残さない
# - Lima は起動のたびにこのスクリプトを実行するため、冪等に作ってある
set -eux -o pipefail

tmp_paths=()
cleanup() {
  if [ "${#tmp_paths[@]}" -gt 0 ]; then
    rm -rf "${tmp_paths[@]}"
  fi
}
trap cleanup EXIT

inspect_tmux_plugins() {
  local config_file="$1"
  awk '
    {
      line = $0
      sub(/\r$/, "", line)
      if (line ~ /^[ \t]*#/) next
      if (line !~ /^[ \t]*set(-option)?[ \t]+-[a-zA-Z]*g[a-zA-Z]*[ \t]+@plugin[ \t]+/) next
      sub(/^[ \t]*set(-option)?[ \t]+-[a-zA-Z]*g[a-zA-Z]*[ \t]+@plugin[ \t]+/, "", line)
      val = ""
      c = substr(line, 1, 1)
      if (c == "\047") {
        rest = substr(line, 2)
        pos = index(rest, "\047")
        if (pos > 0) val = substr(rest, 1, pos - 1)
      } else if (c == "\"") {
        rest = substr(line, 2)
        pos = index(rest, "\"")
        if (pos > 0) val = substr(rest, 1, pos - 1)
      } else {
        sub(/[ \t]+#.*$/, "", line)
        sub(/[ \t]+$/, "", line)
        val = line
      }
      if (val == "") next
      branch = ""
      hpos = index(val, "#")
      if (hpos > 0) {
        branch = substr(val, hpos + 1)
        repo = substr(val, 1, hpos - 1)
      } else {
        repo = val
      }
      sub(/^https?:\/\/(git::@)?github\.com\//, "", repo)
      sub(/\.git$/, "", repo)
      if (repo == "tmux-plugins/tpm" || repo == "tmux-plugins/tmux-sensible" || repo == "catppuccin/tmux" || repo == "tmux-plugins/tmux-resurrect" || repo == "tmux-plugins/tmux-continuum") {
        n = split(repo, parts, "/")
        dir_name = parts[n]
        if (!(dir_name in seen)) {
          seen[dir_name] = 1
          order[++count] = dir_name
        }
        repo_map[dir_name] = repo
        branch_map[dir_name] = branch
      }
    }
    END {
      for (i = 1; i <= count; i++) {
        d = order[i]
        print d "|" repo_map[d] "|" branch_map[d]
      }
    }
  ' "${config_file}"
}

is_valid_plugin_repo() {
  local dir="$1"
  local plugin_name="${2:-$(basename "${dir}")}"
  [ -d "${dir}" ] || return 1
  [ -e "${dir}/.git" ] || return 1
  GIT_CEILING_DIRECTORIES="$(dirname "${dir}")" git -C "${dir}" rev-parse --verify HEAD >/dev/null 2>&1 || return 1
  local remotes
  remotes=$(GIT_CEILING_DIRECTORIES="$(dirname "${dir}")" git -C "${dir}" remote 2>/dev/null || true)
  [ -n "${remotes}" ] || return 1

  case "${plugin_name}" in
    tpm)
      [ -f "${dir}/tpm" ] && [ -x "${dir}/tpm" ] && [ -s "${dir}/tpm" ] && \
        [ -f "${dir}/bin/install_plugins" ] && [ -x "${dir}/bin/install_plugins" ] && [ -s "${dir}/bin/install_plugins" ] || return 1
      ;;
    tmux-sensible)
      [ -f "${dir}/sensible.tmux" ] && [ -x "${dir}/sensible.tmux" ] && [ -s "${dir}/sensible.tmux" ] || return 1
      ;;
    tmux)
      [ -f "${dir}/catppuccin.tmux" ] && [ -x "${dir}/catppuccin.tmux" ] && [ -s "${dir}/catppuccin.tmux" ] || return 1
      ;;
    tmux-resurrect)
      [ -f "${dir}/resurrect.tmux" ] && [ -x "${dir}/resurrect.tmux" ] && [ -s "${dir}/resurrect.tmux" ] || return 1
      ;;
    tmux-continuum)
      [ -f "${dir}/continuum.tmux" ] && [ -x "${dir}/continuum.tmux" ] && [ -s "${dir}/continuum.tmux" ] || return 1
      ;;
    *)
      return 1
      ;;
  esac
  return 0
}

resolve_tmux_paths() {
  local home_conf="$1"
  local xdg_conf="$2"
  RESOLVED_TMUX_STATE=""
  RESOLVED_TMUX_CONF=""
  RESOLVED_TMUX_PLUGINS_DIR=""
  RESOLVED_TMUX_MESSAGE=""

  if [ -f "${xdg_conf}" ]; then
    RESOLVED_TMUX_STATE="active"
    RESOLVED_TMUX_CONF="${xdg_conf}"
  elif [ -f "${home_conf}" ]; then
    RESOLVED_TMUX_STATE="active"
    RESOLVED_TMUX_CONF="${home_conf}"
  elif [ -L "${home_conf}" ]; then
    RESOLVED_TMUX_STATE="skip"
    RESOLVED_TMUX_MESSAGE="${home_conf} is a dangling symlink"
  elif [ -L "${xdg_conf}" ]; then
    RESOLVED_TMUX_STATE="skip"
    RESOLVED_TMUX_MESSAGE="${xdg_conf} is a dangling symlink"
  elif [ -e "${home_conf}" ]; then
    RESOLVED_TMUX_STATE="skip"
    RESOLVED_TMUX_MESSAGE="${home_conf} is not a regular file"
  elif [ -e "${xdg_conf}" ]; then
    RESOLVED_TMUX_STATE="skip"
    RESOLVED_TMUX_MESSAGE="${xdg_conf} is not a regular file"
  else
    RESOLVED_TMUX_STATE="missing"
    RESOLVED_TMUX_MESSAGE="${home_conf} not found"
  fi

  local custom_plugins_dir=""
  if [ "${RESOLVED_TMUX_STATE}" = "active" ]; then
    custom_plugins_dir=$(awk -v home_dir="${HOME}" '
      {
        line = $0
        sub(/\r$/, "", line)
        if (line ~ /^[ \t]*#/) next
        if (line ~ /^[ \t]*set(-environment|env)[ \t]+-[a-zA-Z]*g[a-zA-Z]*u[a-zA-Z]*[ \t]+TMUX_PLUGIN_MANAGER_PATH([ \t]|$)/ ||
            line ~ /^[ \t]*set(-environment|env)[ \t]+-[a-zA-Z]*u[a-zA-Z]*g[a-zA-Z]*[ \t]+TMUX_PLUGIN_MANAGER_PATH([ \t]|$)/) {
          custom_path = ""
          custom_qtype = ""
          next
        }
        if (line !~ /^[ \t]*set(-environment|env)[ \t]+-[a-zA-Z]*g[a-zA-Z]*[ \t]+TMUX_PLUGIN_MANAGER_PATH[ \t]+/) next
        sub(/^[ \t]*set(-environment|env)[ \t]+-[a-zA-Z]*g[a-zA-Z]*[ \t]+TMUX_PLUGIN_MANAGER_PATH[ \t]+/, "", line)
        val = ""
        qtype = ""
        c = substr(line, 1, 1)
        if (c == "\047") {
          rest = substr(line, 2)
          pos = index(rest, "\047")
          if (pos > 0) {
            val = substr(rest, 1, pos - 1)
            qtype = "sq"
          }
        } else if (c == "\"") {
          rest = substr(line, 2)
          pos = index(rest, "\"")
          if (pos > 0) {
            val = substr(rest, 1, pos - 1)
            qtype = "dq"
          }
        } else {
          sub(/[ \t]+#.*$/, "", line)
          sub(/[ \t]+$/, "", line)
          val = line
          qtype = "raw"
        }
        if (val != "") {
          custom_path = val
          custom_qtype = qtype
        }
      }
      END {
        if (custom_path != "") {
          raw_path = custom_path
          if (custom_path == "~") {
            custom_path = home_dir
          } else if (substr(custom_path, 1, 2) == "~/") {
            custom_path = home_dir substr(custom_path, 2)
          } else if (custom_path == "$HOME" || (custom_qtype != "sq" && custom_path == "${HOME}")) {
            custom_path = home_dir
          } else if (substr(custom_path, 1, 6) == "$HOME/") {
            custom_path = home_dir substr(custom_path, 6)
          } else if (custom_qtype != "sq" && substr(custom_path, 1, 8) == "${HOME}/") {
            custom_path = home_dir substr(custom_path, 8)
          }
          sub(/\/+$/, "", custom_path)
          if (custom_path == "") custom_path = "/"
          if (substr(custom_path, 1, 1) != "/" || custom_path == "/" || index(custom_path, "$") > 0) {
            print "invalid:" raw_path
          } else {
            print "valid:" custom_path
          }
        }
      }
    ' "${RESOLVED_TMUX_CONF}")
  fi

  case "${custom_plugins_dir}" in
    invalid:*)
      RESOLVED_TMUX_STATE="skip"
      RESOLVED_TMUX_MESSAGE="unsupported TMUX_PLUGIN_MANAGER_PATH '${custom_plugins_dir#invalid:}' in ${RESOLVED_TMUX_CONF}"
      ;;
    valid:*)
      RESOLVED_TMUX_PLUGINS_DIR="${custom_plugins_dir#valid:}"
      ;;
    *)
      if [ -f "${xdg_conf}" ]; then
        RESOLVED_TMUX_PLUGINS_DIR="$(dirname "${xdg_conf}")/plugins"
      else
        RESOLVED_TMUX_PLUGINS_DIR="${HOME}/.tmux/plugins"
      fi
      ;;
  esac
}

write_default_tmux_conf() {
  local dest="$1"
  local tmp_conf
  tmp_conf=$(mktemp)
  tmp_paths+=("${tmp_conf}")

  cat >"${tmp_conf}" <<'EOF'
# List of plugins
set -g @plugin 'tmux-plugins/tpm'
set -g @plugin 'tmux-plugins/tmux-sensible'
set -g @plugin 'catppuccin/tmux#v2.3.2'
set -g @plugin 'tmux-plugins/tmux-resurrect'
set -g @plugin 'tmux-plugins/tmux-continuum'

# Plugin options
set -g @catppuccin_flavor "mocha"
set -g @catppuccin_window_status_style "rounded"
set -g @catppuccin_window_text " #W"
set -g @catppuccin_window_current_text " #W"
set -g @continuum-restore "on"

# Status bar
set -g status-left ""
set -g status-right-length 100
set -g status-right "#{E:@catppuccin_status_application}"
set -ag status-right "#{E:@catppuccin_status_session}"
set -ag status-right "#{E:@catppuccin_status_host}"
set -ag status-right "#{E:@catppuccin_status_uptime}"

# 256色・TrueColor・ハイパーリンク・クリップボード対応 (OSC 52 / Ghostty)
set -s default-terminal "tmux-256color"
set -as terminal-features "xterm*:clipboard:RGB:hyperlinks"
set -s set-clipboard on

# ベル通知を全ウィンドウで有効化し、視覚ベルを無効化（SSH 経由でホストのターミナルへ伝える）
set -g bell-action any
set -g visual-bell off

# マウス操作を有効化
set -g mouse on

# ウィンドウ・ペイン番号を1始まりにする（キーボードで押しやすくする）
set -g base-index 1
setw -g pane-base-index 1
set -g renumber-windows on

# 新規ウィンドウ・ペイン分割でカレントディレクトリを引き継ぐ（\ で左右、- で上下）
bind c new-window -c "#{pane_current_path}"
bind '\' split-window -h -c "#{pane_current_path}"
bind - split-window -v -c "#{pane_current_path}"
unbind '"'
unbind %

# Vim風のペイン移動（h, j, k, l）
bind h select-pane -L
bind j select-pane -D
bind k select-pane -U
bind l select-pane -R

# Vim風のペインリサイズ（Shift + h, j, k, l で連続リサイズ）
bind -r H resize-pane -L 5
bind -r J resize-pane -D 5
bind -r K resize-pane -U 5
bind -r L resize-pane -R 5

# Prefix + l をペイン移動に割り当てた代替として Tab で直前のウィンドウへ移動
bind Tab last-window

# コピーモードを Vim 風キーバインドに設定
setw -g mode-keys vi
bind -T copy-mode-vi v send-keys -X begin-selection
bind -T copy-mode-vi y send-keys -X copy-selection-and-cancel

# 設定ファイルのリロード（Prefix + r）
bind r source-file ~/.tmux.conf \; display-message "Reloaded ~/.tmux.conf"

# TPM が未インストールの場合は自動クローン
if-shell "test ! -d ~/.tmux/plugins/tpm" \
  "run 'git clone https://github.com/tmux-plugins/tpm ~/.tmux/plugins/tpm && ~/.tmux/plugins/tpm/bin/install_plugins'"

# Initialize TMUX plugin manager (keep this line at the very bottom of tmux.conf)
run '~/.tmux/plugins/tpm/tpm'
EOF

  install -m 0644 "${tmp_conf}" "${dest}"
}

clone_plugin_repo() {
  local dir_name="$1"
  local repo="$2"
  local branch="$3"
  local plugins_dir="$4"
  local dest_dir="${plugins_dir}/${dir_name}"

  local base_url="${TMUX_GIT_BASE_URL:-https://github.com}"
  local url="${base_url%/}/${repo}.git"

  local max_time="${DOWNLOAD_MAX_TIME:-60}"
  local retry_count="${DOWNLOAD_RETRY_COUNT:-3}"
  local retry_delay="${DOWNLOAD_RETRY_DELAY:-2}"
  local total_max_time="${DOWNLOAD_TOTAL_MAX_TIME:-180}"

  local max_attempts=$((retry_count + 1))
  local deadline=$((SECONDS + total_max_time))
  local attempt=1
  local last_reason="unknown error"

  install -m 0755 -d "${plugins_dir}"
  local stage_root
  stage_root=$(mktemp -d "${plugins_dir}/.tmp.${dir_name}.XXXXXX")
  tmp_paths+=("${stage_root}")
  local target_stage="${stage_root}/repo"

  local cloned=0
  while [ "${attempt}" -le "${max_attempts}" ]; do
    local remaining=$((deadline - SECONDS))
    if [ "${remaining}" -le 0 ]; then
      rm -rf "${target_stage}"
      echo >&2 "error: failed to clone ${url}: exceeded total timeout (${total_max_time}s) after $((attempt - 1)) attempt(s) (last error: ${last_reason})"
      return 1
    fi

    local attempt_max_time="${max_time}"
    if [ "${remaining}" -lt "${attempt_max_time}" ]; then
      attempt_max_time="${remaining}"
    fi

    rm -rf "${target_stage}"
    local clone_args=(clone --depth 1 --single-branch --recursive)
    if [ -n "${branch}" ]; then
      clone_args+=(-b "${branch}")
    fi
    clone_args+=("${url}" "${target_stage}")

    local rc=0
    if GIT_TERMINAL_PROMPT=0 timeout -k 2 "${attempt_max_time}" git "${clone_args[@]}"; then
      rc=0
    else
      rc=$?
    fi

    if [ "${rc}" -eq 0 ]; then
      if is_valid_plugin_repo "${target_stage}" "${dir_name}"; then
        cloned=1
        break
      fi
      last_reason="cloned repository failed verification"
    elif [ "${rc}" -eq 124 ]; then
      last_reason="git clone timed out after ${attempt_max_time}s"
    else
      last_reason="git clone exited with code ${rc}"
    fi

    rm -rf "${target_stage}"

    if [ "${attempt}" -ge "${max_attempts}" ]; then
      break
    fi

    remaining=$((deadline - SECONDS))
    if [ "${remaining}" -le 0 ]; then
      echo >&2 "error: failed to clone ${url}: exceeded total timeout (${total_max_time}s) at attempt ${attempt}/${max_attempts} (${last_reason})"
      return 1
    fi

    if [ "${retry_delay}" -gt 0 ]; then
      local sleep_sec="${retry_delay}"
      if [ "${sleep_sec}" -gt "${remaining}" ]; then
        sleep_sec="${remaining}"
      fi
      echo >&2 "warning: failed to clone ${url} (attempt ${attempt}/${max_attempts}: ${last_reason}); retrying in ${sleep_sec}s..."
      sleep "${sleep_sec}"
      retry_delay=$((retry_delay * 2))
    else
      echo >&2 "warning: failed to clone ${url} (attempt ${attempt}/${max_attempts}: ${last_reason}); retrying..."
    fi

    attempt=$((attempt + 1))
  done

  if [ "${cloned}" -ne 1 ]; then
    echo >&2 "error: failed to clone ${url} after ${attempt} attempt(s) (${last_reason})"
    return 1
  fi

  local backup_root=""
  if [ -e "${dest_dir}" ] || [ -L "${dest_dir}" ]; then
    backup_root=$(mktemp -d "${plugins_dir}/.bak.${dir_name}.XXXXXX")
    mv "${dest_dir}" "${backup_root}/old"
  fi

  if ! mv "${target_stage}" "${dest_dir}"; then
    if [ -n "${backup_root}" ] && { [ -e "${backup_root}/old" ] || [ -L "${backup_root}/old" ]; }; then
      if mv "${backup_root}/old" "${dest_dir}"; then
        rm -rf "${backup_root}"
      else
        echo >&2 "warning: failed to restore previous tmux plugin from backup; preserved at ${backup_root}/old"
      fi
    fi
    echo >&2 "error: failed to install tmux plugin to ${dest_dir}"
    return 1
  fi

  if [ -n "${backup_root}" ]; then
    rm -rf "${backup_root}"
  fi
  rm -rf "${stage_root}"
  return 0
}

home_conf="${HOME}/.tmux.conf"
xdg_conf="${XDG_CONFIG_HOME:-${HOME}/.config}/tmux/tmux.conf"

if [ ! -e "${home_conf}" ] && [ ! -L "${home_conf}" ] && [ ! -e "${xdg_conf}" ] && [ ! -L "${xdg_conf}" ]; then
  write_default_tmux_conf "${home_conf}"
fi

resolve_tmux_paths "${home_conf}" "${xdg_conf}"
case "${RESOLVED_TMUX_STATE}" in
  active)
    active_conf="${RESOLVED_TMUX_CONF}"
    plugins_dir="${RESOLVED_TMUX_PLUGINS_DIR}"
    ;;
  skip)
    echo >&2 "warning: ${RESOLVED_TMUX_MESSAGE}; skipping tmux plugin provisioning to preserve user config"
    exit 0
    ;;
  *)
    echo >&2 "error: unexpected tmux config state (${RESOLVED_TMUX_MESSAGE})"
    exit 1
    ;;
esac

plugins_out=$(inspect_tmux_plugins "${active_conf}")
while IFS= read -r entry; do
  [ -n "${entry}" ] || continue
  IFS='|' read -r dir_name repo branch <<< "${entry}"
  dest_dir="${plugins_dir}/${dir_name}"
  if is_valid_plugin_repo "${dest_dir}" "${dir_name}"; then
    continue
  fi
  if [ -e "${dest_dir}" ] || [ -L "${dest_dir}" ]; then
    echo >&2 "warning: existing tmux plugin at ${dest_dir} is incomplete or broken; reinstalling"
  fi
  clone_plugin_repo "${dir_name}" "${repo}" "${branch}" "${plugins_dir}"
done <<< "${plugins_out}"
