# トラブルシューティング

起動時のエラー切り分け、プロビジョニングのリトライ・検証仕様、および一時的なネットワーク障害時の対処方法を説明します。基本的な使い方は [README.md](../README.md) を参照してください。

## 起動時の probe（`Waiting for the optional requirement ...`）で止まるとき

`limactl start` が `Waiting for the optional requirement ...` から進まないとき（タイムアウトの既定値の 10 分が過ぎるとエラーで終了します）は、表示されている requirement を確認してください。

- `no host directories to be mounted`: ホストのディレクトリがマウントされています。[ホストのマウントが混入しないように](security.md#ホストのマウントが混入しないように)を参照してください
- `connections to the host loopback ...`: ホストループバック遮断用ルール（nftables）の読み込みに失敗している可能性があります。VM 内で `sudo systemctl status lima-coding-sandbox-firewall` およびログを確認してください
- それ以外: プロビジョニングスクリプトが失敗している可能性があります。Lima はスクリプトが失敗しても起動処理を続けるため、`probes` でツールのインストールと Docker の起動を確認しています。ゲストのログを確認してください

```sh
make logs   # または limactl shell coding-sandbox sudo tail -n 100 /var/log/cloud-init-output.log
```

## プロビジョニングの仕組みと検証仕様

### 外部ダウンロードのタイムアウト・リトライ・一時ファイル保護

プロビジョニングスクリプトは VM を起動するたびに実行され、インストール済みのソフトウェアは飛ばすように作ってあります。外部インストーラスクリプト（herdr, agy, copilot, mise）や apt リポジトリの鍵（GitHub CLI, Docker Engine）の取得には、接続タイムアウト（既定 10 秒）・試行上限（既定 60 秒）・総時間上限（既定 180 秒）・限定回数のリトライ（既定 3 回、2/4/8 秒の指数バックオフ）を設けており、一時的な通信障害（タイムアウトや HTTP 5xx、接続切断等）からは自動で回復します。また、`provision/tmux.sh` による TPM および tmux プラグインの GitHub からのクローンにも試行上限・総時間上限・指数バックオフリトライと一時ステージングディレクトリを設けており、すべての外部スクリプト・鍵・プラグインは取得・検証の完了後に配置されるため、通信切断などで壊れたファイルや不完全なディレクトリが残ることはありません。

### 実動作検証とバージョン固定の検証

各 CLI ツール（herdr, agy, copilot, mise）および GitHub CLI（gh）は、単なるファイルの存在確認だけでなく、タイムアウト付きの `--version` 実行により実動作を確認します。既存のバイナリが破損していた場合（実行不可、タイムアウト、非ゼロ終了）は自動で除去されて再インストールが行われます。また、`COPILOT_VERSION` や `MISE_VERSION` でバージョンを指定して作成した場合は、導入直後に `--version` の出力と指定版の完全一致を検証します。存在しないバージョンの指定や、指定が無視されて最新版へ暗黙にフォールバックされた場合はエラーとなり、未検証のバイナリを残さず安全に失敗します（指定したバージョンが効くのは初回インストール時のみで、以後に `copilot update` や `mise self-update` で手動更新されたバージョンは再起動時にも維持されます）。

また Git のコミット署名についても、秘密鍵・公開鍵のペア整合性と一時リポジトリでの署名・ローカル検証をプロビジョニングおよび起動時 probes の双方で確認し、意図しない設定破損や起動失敗を防止します。

### 各配布方式のチェックサム・署名検証

各配布方式のチェックサム・署名検証の仕組みと制約は以下のとおりです:
- **GitHub Copilot CLI**: 公式インストーラが GitHub Releases からアーカイブと `SHA256SUMS.txt` を取得し、`sha256sum` で SHA-256 チェックサムを検証します（不一致時は中断）。ただし `SHA256SUMS.txt` の取得自体が失敗した場合は検証をスキップして続行する制約（fail-open）があるため、本サンドボックスでは導入後のバージョン一致・実動作確認を厳格に行います。
- **mise**: 公式インストーラが解決したバージョンとスクリプト自身の埋め込みバージョンを比較し、同一であれば埋め込みチェックサム、異なる場合は GitHub Releases から `SHASUMS256.txt` を取得して照合します。チェックサムが取得できない場合や不一致時は即座に中断します（fail-closed）。
- **herdr**: 公式インストーラが `latest.json` に記載された `sha256` と取得バイナリを照合して検証します（独立した署名ファイルは公開されていません）。バージョン指定には未対応です。
- **Antigravity CLI**: 公式インストーラが Google Cloud Storage から `checksums.txt` を取得して照合します（`checksums.txt` 不在時はスキップされる制約があります）。バージョン指定には未対応で、バックグラウンドで自動更新されます。
- **apt パッケージ（gh, docker）**: 公式リポジトリの GPG 公開鍵リング（`githubcli-archive-keyring.gpg`、`docker.asc`）を登録し、APT パッケージマネージャ自身の暗号署名検証（InRelease / Release.gpg）によって改ざん防止と完全性を担保しています。
- **tmux プラグイン（TPM 等）**: HTTPS 経由の `git clone --depth 1 --single-branch --recursive` で取得します（`catppuccin/tmux` は `v2.3.2` タグに固定、その他のプラグインは既定ブランチを取得）。一時ディレクトリへのクローン完了後に、有効な Git リポジトリ（`HEAD` コミットおよびリモート設定の非空）であることと各プラグインの実行エントリーポイント（`tpm` / `bin/install_plugins` / `*.tmux`）の存在・実行権限を検証してから配置します（配置先は TPM の仕様に合わせ、設定ファイル内で `set-environment -g TMUX_PLUGIN_MANAGER_PATH` を指定している場合はそのパス、`${XDG_CONFIG_HOME:-~/.config}/tmux/tmux.conf` が存在する場合は `${XDG_CONFIG_HOME:-~/.config}/tmux/plugins/`、それ以外は `~/.tmux/plugins/`。なお `~/.tmux.conf` と XDG 設定の両方が同時に存在する場合は TPM の仕様に合わせて XDG 側のみを解析対象とし、`~` / `$HOME` / 非単一引用の `${HOME}` 以外の変数や相対パスを含む `TMUX_PLUGIN_MANAGER_PATH` が指定されている場合は誤配置を防ぐため警告を出してスキップします）。

> [!NOTE]
> スクリプトが設けているタイムアウト・リトライおよび一時ファイル管理は、本プロジェクトが直接取得する**インストーラスクリプト自体の取得および apt 鍵の取得**を対象としています。各ツールの公式インストーラ内部で行われる本体アーカイブ等のダウンロードの挙動（タイムアウト設定の有無、失敗時の終了コード、部分配置や残存ファイルの後始末）は、各上流ツールの実装に依存します（外側の `curl` オプションは引き継がれません）。上流インストーラ内部の取得で失敗した場合は、`/var/log/cloud-init-output.log` のエラーログを確認してください。

## 一時的な障害からの回復とタイムアウトの延長

ネットワークの一時的な障害などで失敗したときは、VM を起動し直すと、インストールされていないものだけをもう一度インストールします。

```sh
make restart   # または limactl stop coding-sandbox && limactl start coding-sandbox
```

回線が遅く、初回のプロビジョニングが 10 分以内に終わらないときは、タイムアウトを延ばして作成してください。

```sh
make start TIMEOUT=30m   # または limactl start --timeout=30m ./coding-sandbox.yaml
```

タイムアウトでエラーになった後も VM は動き続け、プロビジョニングも続きます。終わったかどうかは `make logs`（`/var/log/cloud-init-output.log`）で確認できます。
