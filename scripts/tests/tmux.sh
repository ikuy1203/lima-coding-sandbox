#!/bin/bash
# scripts/test.sh から読み込まれるテストスイート
# shellcheck disable=SC2030,SC2031,SC2329

# -----------------------------------------------------------------------------
# Test Suite 3b: provision/tmux.sh (config generation, plugin clones, idempotency, retry & repair)
# -----------------------------------------------------------------------------
test_tmux_provisioning() {
  local suite="provision/tmux.sh"
  local test_dir="${MASTER_TEST_DIR}/tmux_provisioning"
  rm -rf "${test_dir}"
  mkdir -p "${test_dir}"

  local remotes_dir="${test_dir}/remotes"
  mkdir -p "${remotes_dir}/tmux-plugins" "${remotes_dir}/catppuccin"

  # 各管理対象プラグインの実行エントリーポイント付きでローカルベアリポジトリを作成する
  create_bare_plugin_repo() {
    local slug="$1"
    local tag_name="${2:-}"
    local bare_path="${remotes_dir}/${slug}.git"
    local work_dir="${test_dir}/work_${slug//\//_}"
    mkdir -p "${work_dir}"
    (
      export GIT_CONFIG_GLOBAL=/dev/null
      git init --bare -q -b main "${bare_path}"
      git -C "${work_dir}" init -q -b main
      printf '# %s\n' "${slug}" > "${work_dir}/README.md"
      case "${slug}" in
        tmux-plugins/tpm)
          mkdir -p "${work_dir}/bin"
          printf '#!/usr/bin/env bash\nexit 0\n' > "${work_dir}/tpm"
          printf '#!/usr/bin/env bash\nexit 0\n' > "${work_dir}/bin/install_plugins"
          chmod +x "${work_dir}/tpm" "${work_dir}/bin/install_plugins"
          git -C "${work_dir}" add README.md tpm bin/install_plugins
          git -C "${work_dir}" update-index --chmod=+x tpm bin/install_plugins
          ;;
        tmux-plugins/tmux-sensible)
          printf '#!/usr/bin/env bash\nexit 0\n' > "${work_dir}/sensible.tmux"
          chmod +x "${work_dir}/sensible.tmux"
          git -C "${work_dir}" add README.md sensible.tmux
          git -C "${work_dir}" update-index --chmod=+x sensible.tmux
          ;;
        catppuccin/tmux)
          printf '#!/usr/bin/env bash\nexit 0\n' > "${work_dir}/catppuccin.tmux"
          chmod +x "${work_dir}/catppuccin.tmux"
          git -C "${work_dir}" add README.md catppuccin.tmux
          git -C "${work_dir}" update-index --chmod=+x catppuccin.tmux
          ;;
        tmux-plugins/tmux-resurrect)
          printf '#!/usr/bin/env bash\nexit 0\n' > "${work_dir}/resurrect.tmux"
          chmod +x "${work_dir}/resurrect.tmux"
          git -C "${work_dir}" add README.md resurrect.tmux
          git -C "${work_dir}" update-index --chmod=+x resurrect.tmux
          ;;
        tmux-plugins/tmux-continuum)
          printf '#!/usr/bin/env bash\nexit 0\n' > "${work_dir}/continuum.tmux"
          chmod +x "${work_dir}/continuum.tmux"
          git -C "${work_dir}" add README.md continuum.tmux
          git -C "${work_dir}" update-index --chmod=+x continuum.tmux
          ;;
      esac
      git -C "${work_dir}" -c user.name=Test -c user.email=test@example.com commit -q -m "initial"
      if [ -n "${tag_name}" ]; then
        git -C "${work_dir}" tag "${tag_name}"
      fi
      git -C "${work_dir}" remote add origin "${bare_path}"
      git -C "${work_dir}" push -q origin main
      if [ -n "${tag_name}" ]; then
        git -C "${work_dir}" push -q origin "${tag_name}"
      fi
    )
    rm -rf "${work_dir}"
  }

  create_bare_plugin_repo "tmux-plugins/tpm"
  create_bare_plugin_repo "tmux-plugins/tmux-sensible"
  create_bare_plugin_repo "catppuccin/tmux" "v2.3.2"
  create_bare_plugin_repo "tmux-plugins/tmux-resurrect"
  create_bare_plugin_repo "tmux-plugins/tmux-continuum"

  local real_git
  real_git=$(command -v git)

  # 3b.1 初回実行で ~/.tmux.conf と全 5 プラグインが配置され、2 回目実行は冪等（clone されない）であること
  log_test "${suite}: initial provisioning creates ~/.tmux.conf and clones all 5 plugins idempotently"
  local home1="${test_dir}/home1"
  local wrap_bin1="${test_dir}/wrap_bin1"
  local clone_log1="${test_dir}/clone1.log"
  mkdir -p "${home1}" "${wrap_bin1}"
  : > "${clone_log1}"

  cat > "${wrap_bin1}/git" << EOF
#!/bin/bash
set -eu
if [ "\${1:-}" = "clone" ]; then
  printf '%s\n' "\$*" >> "${clone_log1}"
fi
exec "${real_git}" "\$@"
EOF
  chmod +x "${wrap_bin1}/git"

  local run1_ok=0 run2_ok=0
  (
    export HOME="${home1}"
    export GIT_CONFIG_GLOBAL=/dev/null
    export PATH="${wrap_bin1}:${PATH}"
    export TMUX_GIT_BASE_URL="file://${remotes_dir}"
    export DOWNLOAD_RETRY_DELAY=0
    bash "${REPO_ROOT}/provision/tmux.sh" >/dev/null 2>&1
  ) && run1_ok=1

  local clones_first
  clones_first=$(wc -l < "${clone_log1}" | tr -d ' ')

  (
    export HOME="${home1}"
    export GIT_CONFIG_GLOBAL=/dev/null
    export PATH="${wrap_bin1}:${PATH}"
    export TMUX_GIT_BASE_URL="file://${remotes_dir}"
    export DOWNLOAD_RETRY_DELAY=0
    bash "${REPO_ROOT}/provision/tmux.sh" >/dev/null 2>&1
  ) && run2_ok=1

  local clones_second
  clones_second=$(wc -l < "${clone_log1}" | tr -d ' ')

  local all_plugins_ok=1 pdir
  for pdir in tpm tmux-sensible tmux tmux-resurrect tmux-continuum; do
    if [ ! -e "${home1}/.tmux/plugins/${pdir}/.git" ] || \
       ! GIT_CONFIG_GLOBAL=/dev/null git -C "${home1}/.tmux/plugins/${pdir}" rev-parse --verify HEAD >/dev/null 2>&1; then
      all_plugins_ok=0
    fi
  done

  local catppuccin_tag
  catppuccin_tag=$(GIT_CONFIG_GLOBAL=/dev/null git -C "${home1}/.tmux/plugins/tmux" describe --tags --exact-match 2>/dev/null || true)

  local tmux_key_ok=1
  # tmux がない環境では実バイナリでのバインド検証をスキップする（設定行の grep 検証は常時実行）
  if command -v tmux >/dev/null 2>&1; then
    # macOS の Unix ドメインソケット長上限（104 バイト）を避けるため /tmp 配下の短いパスを使う
    local verify_sock_dir verify_sock verify_keys
    verify_sock_dir=$(mktemp -d /tmp/lcs-tmux.XXXXXX)
    verify_sock="${verify_sock_dir}/s"
    verify_keys=$(
      unset TMUX
      HOME="${home1}" tmux -S "${verify_sock}" -f "${home1}/.tmux.conf" new-session -d -s verify \; list-keys -T prefix 2>/dev/null || true
    )
    HOME="${home1}" tmux -S "${verify_sock}" kill-server >/dev/null 2>&1 || true
    rm -rf "${verify_sock_dir}"
    if ! printf '%s\n' "${verify_keys}" | grep -F 'split-window -h -c "#{pane_current_path}"' | grep -Eq 'bind-key[[:space:]]+-T prefix \\\\[[:space:]]+'; then
      tmux_key_ok=0
    fi
  fi

  if [ "${run1_ok}" -eq 1 ] && [ "${run2_ok}" -eq 1 ] && \
     [ "${clones_first}" -eq 5 ] && [ "${clones_second}" -eq 5 ] && \
     [ "${all_plugins_ok}" -eq 1 ] && [ "${catppuccin_tag}" = "v2.3.2" ] && \
     [ -x "${home1}/.tmux/plugins/tpm/tpm" ] && [ -x "${home1}/.tmux/plugins/tmux/catppuccin.tmux" ] && \
     grep -Fq '@catppuccin_status_host' "${home1}/.tmux.conf" && \
     grep -Fq 'set -g bell-action any' "${home1}/.tmux.conf" && \
     grep -Fq 'set -g visual-bell off' "${home1}/.tmux.conf" && \
     grep -Fq 'xterm*:clipboard:RGB:hyperlinks' "${home1}/.tmux.conf" && \
     grep -Fxq "bind '\\' split-window -h -c \"#{pane_current_path}\"" "${home1}/.tmux.conf" && \
     [ "${tmux_key_ok}" -eq 1 ] && \
     ! grep -qi 'fish' "${home1}/.tmux.conf"; then
    log_pass "${suite}: initial provisioning creates ~/.tmux.conf and clones all 5 plugins idempotently"
  else
    log_fail "${suite}: initial/idempotent provisioning failed (run1=${run1_ok}, run2=${run2_ok}, c1=${clones_first}, c2=${clones_second}, plugins=${all_plugins_ok}, tag=${catppuccin_tag}, key=${tmux_key_ok})"
  fi

  # 3b.2 既存の ~/.tmux.conf および XDG 設定（プラグイン宣言あり）を保護し、TPM と同じ配置先を使うこと
  log_test "${suite}: preserves existing ~/.tmux.conf and XDG tmux.conf (with XDG/custom plugins dir) and respects removed plugins"
  local home2="${test_dir}/home2"
  mkdir -p "${home2}"
  cat > "${home2}/.tmux.conf" << 'EOF'
# custom user config
set -g @plugin 'tmux-plugins/tpm'
set -g @plugin 'tmux-plugins/tmux-sensible'
EOF

  local custom_ok=0
  (
    export HOME="${home2}"
    export GIT_CONFIG_GLOBAL=/dev/null
    export TMUX_GIT_BASE_URL="file://${remotes_dir}"
    export DOWNLOAD_RETRY_DELAY=0
    bash "${REPO_ROOT}/provision/tmux.sh" >/dev/null 2>&1
  ) && custom_ok=1

  local home2_xdg="${test_dir}/home2_xdg"
  mkdir -p "${home2_xdg}/.config/tmux"
  cat > "${home2_xdg}/.config/tmux/tmux.conf" << 'EOF'
# custom xdg config
set -g @plugin 'tmux-plugins/tpm'
set -g @plugin 'catppuccin/tmux#v2.3.2'
EOF

  local xdg_ok=0
  (
    export HOME="${home2_xdg}"
    export GIT_CONFIG_GLOBAL=/dev/null
    export TMUX_GIT_BASE_URL="file://${remotes_dir}"
    export DOWNLOAD_RETRY_DELAY=0
    bash "${REPO_ROOT}/provision/tmux.sh" >/dev/null 2>&1
  ) && xdg_ok=1

  # ~/.tmux.conf 内で set-environment -g TMUX_PLUGIN_MANAGER_PATH を指定している場合はそのパスへ配置されること
  local home2_custom_dir="${test_dir}/home2_custom_dir"
  mkdir -p "${home2_custom_dir}"
  cat > "${home2_custom_dir}/.tmux.conf" << 'EOF'
set-environment -g TMUX_PLUGIN_MANAGER_PATH '~/custom-tmux-plugins/'
set -g @plugin 'tmux-plugins/tpm'
EOF
  local custom_dir_ok=0
  (
    export HOME="${home2_custom_dir}"
    export GIT_CONFIG_GLOBAL=/dev/null
    export TMUX_GIT_BASE_URL="file://${remotes_dir}"
    export DOWNLOAD_RETRY_DELAY=0
    bash "${REPO_ROOT}/provision/tmux.sh" >/dev/null 2>&1
  ) && custom_dir_ok=1

  # TMUX_PLUGIN_MANAGER_PATH に $HOME 以外の変数や相対パスが指定されている場合は警告を出してスキップし、相対ディレクトリを作らないこと
  local home2_unsupported="${test_dir}/home2_unsupported"
  local unsupported_var_stderr="${test_dir}/unsupported_var.stderr"
  local unsupported_rel_stderr="${test_dir}/unsupported_rel.stderr"
  mkdir -p "${home2_unsupported}"
  cat > "${home2_unsupported}/.tmux.conf" << 'EOF'
set-environment -g TMUX_PLUGIN_MANAGER_PATH "$XDG_DATA_HOME/tmux/plugins"
set -g @plugin 'tmux-plugins/tpm'
EOF
  local unsup_var_ok=0
  (
    cd "${home2_unsupported}"
    export HOME="${home2_unsupported}"
    export GIT_CONFIG_GLOBAL=/dev/null
    export TMUX_GIT_BASE_URL="file://${remotes_dir}"
    export DOWNLOAD_RETRY_DELAY=0
    bash "${REPO_ROOT}/provision/tmux.sh" >/dev/null 2>"${unsupported_var_stderr}"
  ) && unsup_var_ok=1

  cat > "${home2_unsupported}/.tmux.conf" << 'EOF'
set-environment -g TMUX_PLUGIN_MANAGER_PATH 'relative/plugins'
set -g @plugin 'tmux-plugins/tpm'
EOF
  local unsup_rel_ok=0
  (
    cd "${home2_unsupported}"
    export HOME="${home2_unsupported}"
    export GIT_CONFIG_GLOBAL=/dev/null
    export TMUX_GIT_BASE_URL="file://${remotes_dir}"
    export DOWNLOAD_RETRY_DELAY=0
    bash "${REPO_ROOT}/provision/tmux.sh" >/dev/null 2>"${unsupported_rel_stderr}"
  ) && unsup_rel_ok=1

  # ~/.tmux.conf がディレクトリ（非通常ファイル）の場合は上書きせず警告を出して正常終了すること
  local home2_dir="${test_dir}/home2_dir"
  local dir_conf_stderr="${test_dir}/dir_conf.stderr"
  mkdir -p "${home2_dir}/.tmux.conf"
  local dir_conf_ok=0
  (
    export HOME="${home2_dir}"
    export GIT_CONFIG_GLOBAL=/dev/null
    export TMUX_GIT_BASE_URL="file://${remotes_dir}"
    export DOWNLOAD_RETRY_DELAY=0
    bash "${REPO_ROOT}/provision/tmux.sh" >/dev/null 2>"${dir_conf_stderr}"
  ) && dir_conf_ok=1

  if [ "${custom_ok}" -eq 1 ] && \
     grep -Fq '# custom user config' "${home2}/.tmux.conf" && \
     [ -x "${home2}/.tmux/plugins/tpm/tpm" ] && \
     [ -x "${home2}/.tmux/plugins/tmux-sensible/sensible.tmux" ] && \
     [ ! -e "${home2}/.tmux/plugins/tmux-continuum" ] && \
     [ ! -e "${home2}/.tmux/plugins/tmux" ] && \
     [ "${xdg_ok}" -eq 1 ] && \
     [ ! -e "${home2_xdg}/.tmux.conf" ] && \
     grep -Fq '# custom xdg config' "${home2_xdg}/.config/tmux/tmux.conf" && \
     [ -x "${home2_xdg}/.config/tmux/plugins/tpm/tpm" ] && \
     [ -x "${home2_xdg}/.config/tmux/plugins/tmux/catppuccin.tmux" ] && \
     [ ! -e "${home2_xdg}/.tmux/plugins" ] && \
     [ "${custom_dir_ok}" -eq 1 ] && \
     [ -x "${home2_custom_dir}/custom-tmux-plugins/tpm/tpm" ] && \
     [ ! -e "${home2_custom_dir}/.tmux/plugins" ] && \
     [ "${unsup_var_ok}" -eq 1 ] && grep -q "unsupported TMUX_PLUGIN_MANAGER_PATH" "${unsupported_var_stderr}" && \
     [ "${unsup_rel_ok}" -eq 1 ] && grep -q "unsupported TMUX_PLUGIN_MANAGER_PATH" "${unsupported_rel_stderr}" && \
     [ ! -e "${home2_unsupported}/\$XDG_DATA_HOME" ] && [ ! -e "${home2_unsupported}/relative" ] && [ ! -e "${home2_unsupported}/.tmux" ] && \
     [ "${dir_conf_ok}" -eq 1 ] && [ -d "${home2_dir}/.tmux.conf" ] && \
     grep -q "is not a regular file" "${dir_conf_stderr}"; then
    log_pass "${suite}: preserves existing ~/.tmux.conf and XDG tmux.conf (with XDG/custom plugins dir) and respects removed plugins"
  else
    log_fail "${suite}: existing config / XDG / custom plugin path checks failed (custom=${custom_ok}, xdg=${xdg_ok}, custom_dir=${custom_dir_ok}, unsup_var=${unsup_var_ok}, unsup_rel=${unsup_rel_ok}, dir_conf=${dir_conf_ok})"
  fi

  # 3b.3 一時的な git clone 失敗からのリトライ回復、恒久失敗時のステージング残骸クリーンアップ、破損・欠損修復
  log_test "${suite}: retries transient git clone failures, cleans up on failure, and repairs broken/incomplete plugins"
  local home3="${test_dir}/home3"
  local wrap_bin3="${test_dir}/wrap_bin3"
  local count_file3="${test_dir}/git_count3"
  mkdir -p "${home3}" "${wrap_bin3}"
  cat > "${home3}/.tmux.conf" << 'EOF'
set -g @plugin 'tmux-plugins/tpm'
set -g @plugin 'catppuccin/tmux#v2.3.2'
EOF

  cat > "${wrap_bin3}/git" << EOF
#!/bin/bash
set -eu
if [ "\${1:-}" = "clone" ]; then
  count=0
  if [ -f "${count_file3}" ]; then
    count=\$(cat "${count_file3}")
  fi
  count=\$((count + 1))
  printf '%s' "\${count}" > "${count_file3}"
  if [ "\${STUB_GIT_ALWAYS_FAIL:-0}" = "1" ]; then
    exit 128
  fi
  if [ "\${count}" -le 2 ]; then
    exit 128
  fi
fi
exec "${real_git}" "\$@"
EOF
  chmod +x "${wrap_bin3}/git"

  # 破損した非 Git ディレクトリを事前配置
  mkdir -p "${home3}/.tmux/plugins/tpm"
  printf 'broken-content\n' > "${home3}/.tmux/plugins/tpm/corrupted.txt"

  # 恒久失敗させ、ステージング残骸（.tmp.*）が残らず既存の破損ディレクトリも保護されることを確認
  local perm_fail_rc=0
  (
    export HOME="${home3}"
    export GIT_CONFIG_GLOBAL=/dev/null
    export PATH="${wrap_bin3}:${PATH}"
    export TMUX_GIT_BASE_URL="file://${remotes_dir}"
    export STUB_GIT_ALWAYS_FAIL=1
    export DOWNLOAD_RETRY_COUNT=1
    export DOWNLOAD_RETRY_DELAY=0
    bash "${REPO_ROOT}/provision/tmux.sh" >/dev/null 2>&1
  ) || perm_fail_rc=$?

  local leftovers_after_fail
  leftovers_after_fail=$(find "${home3}/.tmux/plugins" -maxdepth 1 \( -name '.tmp.*' -o -name '.bak.*' \) | wc -l | tr -d ' ')
  local preserved_broken=0
  if [ -f "${home3}/.tmux/plugins/tpm/corrupted.txt" ]; then
    preserved_broken=1
  fi

  # 2 回失敗後 3 回目で成功する設定で実行し、リトライ回復と破損ディレクトリ修復を確認
  rm -f "${count_file3}"
  local retry_ok=0
  (
    export HOME="${home3}"
    export GIT_CONFIG_GLOBAL=/dev/null
    export PATH="${wrap_bin3}:${PATH}"
    export TMUX_GIT_BASE_URL="file://${remotes_dir}"
    export DOWNLOAD_RETRY_COUNT=3
    export DOWNLOAD_RETRY_DELAY=0
    bash "${REPO_ROOT}/provision/tmux.sh" >/dev/null 2>&1
  ) && retry_ok=1

  local retry_attempts=0
  if [ -f "${count_file3}" ]; then
    retry_attempts=$(cat "${count_file3}")
  fi
  local leftovers_after_retry
  leftovers_after_retry=$(find "${home3}/.tmux/plugins" -maxdepth 1 \( -name '.tmp.*' -o -name '.bak.*' \) | wc -l | tr -d ' ')

  # エントリーポイント欠損（catppuccin.tmux 削除）とリモート削除（tpm の origin 削除）の双方を検知・修復すること
  rm -f "${home3}/.tmux/plugins/tmux/catppuccin.tmux"
  GIT_CONFIG_GLOBAL=/dev/null git -C "${home3}/.tmux/plugins/tpm" remote remove origin
  local repair_ok=0
  (
    export HOME="${home3}"
    export GIT_CONFIG_GLOBAL=/dev/null
    export TMUX_GIT_BASE_URL="file://${remotes_dir}"
    export DOWNLOAD_RETRY_DELAY=0
    bash "${REPO_ROOT}/provision/tmux.sh" >/dev/null 2>&1
  ) && repair_ok=1

  local tpm_remotes_after_repair
  tpm_remotes_after_repair=$(GIT_CONFIG_GLOBAL=/dev/null git -C "${home3}/.tmux/plugins/tpm" remote 2>/dev/null || true)

  if [ "${perm_fail_rc}" -ne 0 ] && [ "${leftovers_after_fail}" -eq 0 ] && [ "${preserved_broken}" -eq 1 ] && \
     [ "${retry_ok}" -eq 1 ] && [ "${retry_attempts}" -eq 4 ] && [ "${leftovers_after_retry}" -eq 0 ] && \
     [ -e "${home3}/.tmux/plugins/tpm/.git" ] && [ ! -e "${home3}/.tmux/plugins/tpm/corrupted.txt" ] && \
     [ "${repair_ok}" -eq 1 ] && [ -x "${home3}/.tmux/plugins/tmux/catppuccin.tmux" ] && [ -n "${tpm_remotes_after_repair}" ]; then
    log_pass "${suite}: retries transient git clone failures, cleans up on failure, and repairs broken/incomplete plugins"
  else
    log_fail "${suite}: retry/cleanup/repair checks failed (perm_fail=${perm_fail_rc}, left_fail=${leftovers_after_fail}, preserved=${preserved_broken}, retry_ok=${retry_ok}, attempts=${retry_attempts}, left_retry=${leftovers_after_retry}, repair_ok=${repair_ok}, remotes=${tpm_remotes_after_repair})"
  fi

  # 3b.4 配置 mv と復元 mv の双方が失敗したとき、バックアップを削除せず保持してパスを警告出力すること
  log_test "${suite}: preserves backup and warns when both install mv and rollback mv fail"
  local home4="${test_dir}/home4"
  local wrap_bin4="${test_dir}/wrap_bin4"
  local mv_fail_stderr="${test_dir}/mv_fail.stderr"
  mkdir -p "${home4}/.tmux/plugins/tpm" "${wrap_bin4}"
  cat > "${home4}/.tmux.conf" << 'EOF'
set -g @plugin 'tmux-plugins/tpm'
EOF
  printf 'original-data\n' > "${home4}/.tmux/plugins/tpm/keep.txt"

  local real_mv
  real_mv=$(command -v mv)
  cat > "${wrap_bin4}/mv" << EOF
#!/bin/bash
set -eu
case "\${2:-}" in
  */plugins/tpm)
    exit 1
    ;;
esac
exec "${real_mv}" "\$@"
EOF
  chmod +x "${wrap_bin4}/mv"

  local mv_fail_rc=0
  (
    export HOME="${home4}"
    export GIT_CONFIG_GLOBAL=/dev/null
    export PATH="${wrap_bin4}:${PATH}"
    export TMUX_GIT_BASE_URL="file://${remotes_dir}"
    export DOWNLOAD_RETRY_DELAY=0
    bash "${REPO_ROOT}/provision/tmux.sh" >/dev/null 2>"${mv_fail_stderr}"
  ) || mv_fail_rc=$?

  local preserved_backup_file
  preserved_backup_file=$(find "${home4}/.tmux/plugins" -path '*/.bak.tpm.*/old/keep.txt' -print -quit)
  local tmp_leftovers4
  tmp_leftovers4=$(find "${home4}/.tmux/plugins" -maxdepth 1 -name '.tmp.*' | wc -l | tr -d ' ')

  if [ "${mv_fail_rc}" -ne 0 ] && [ -n "${preserved_backup_file}" ] && \
     [ "${tmp_leftovers4}" -eq 0 ] && \
     grep -q "preserved at " "${mv_fail_stderr}"; then
    log_pass "${suite}: preserves backup and warns when both install mv and rollback mv fail"
  else
    log_fail "${suite}: backup preservation on rollback failure failed (rc=${mv_fail_rc}, backup=${preserved_backup_file}, tmp_left=${tmp_leftovers4})"
  fi

  # 3b.5 scripts/test.sh がホストの TMUX_PLUGIN_MANAGER_PATH 等を unset して隔離すること
  log_test "${suite}: scripts/test.sh unsets host TMUX_* env vars to protect host plugins"
  local runner_unset_ok=0
  if [ -z "${TMUX_PLUGIN_MANAGER_PATH+x}" ] && \
     [ -z "${TMUX_GIT_BASE_URL+x}" ] && \
     [ -z "${TMUX_HOME_CONF+x}" ] && \
     [ -z "${TMUX_XDG_CONF+x}" ]; then
    local preamble_unset_ok=0
    (
      export TMUX_PLUGIN_MANAGER_PATH="/preset/plugins"
      export TMUX_GIT_BASE_URL="https://preset.invalid"
      export TMUX_HOME_CONF="/preset/home.conf"
      export TMUX_XDG_CONF="/preset/xdg.conf"
      unset_cmds=$(awk '/^MASTER_TEST_DIR=/ { exit } /^unset / || cont { print; cont = ($0 ~ /\\$/) }' "${REPO_ROOT}/scripts/test.sh")
      eval "${unset_cmds}"
      [ -z "${TMUX_PLUGIN_MANAGER_PATH+x}" ] && \
        [ -z "${TMUX_GIT_BASE_URL+x}" ] && \
        [ -z "${TMUX_HOME_CONF+x}" ] && \
        [ -z "${TMUX_XDG_CONF+x}" ]
    ) && preamble_unset_ok=1
    if [ "${preamble_unset_ok}" -eq 1 ]; then
      runner_unset_ok=1
    fi
  fi
  if [ "${runner_unset_ok}" -eq 1 ]; then
    log_pass "${suite}: scripts/test.sh unsets host TMUX_* env vars to protect host plugins"
  else
    log_fail "${suite}: scripts/test.sh does not properly isolate host TMUX_* env vars"
  fi
}
