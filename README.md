# minecraft-oci

[![ci](https://github.com/NadjaSenpai/minecraft-oci/actions/workflows/ci.yml/badge.svg)](https://github.com/NadjaSenpai/minecraft-oci/actions/workflows/ci.yml)

OCI Always Free の ARM インスタンス上に、**PaperMC + GeyserMC/Floodgate** のクロスプレイ対応
Minecraft サーバーを構築するスクリプト一式と、その上に乗せる**軽量 Web ダッシュボード**です。

サーバー本体は **systemd + tmux** で常駐運用(クラッシュ自動再起動・コンソール操作可)。
Web ダッシュボード(`dashboard/`)は、その制御プレーン(`systemctl`/tmux/`mc-*`)を叩くだけの
**Go 単一バイナリ**で、公開は **Cloudflare Tunnel + Access**(管理ポートは晒さない)。

## 特徴

- **Java 自動選択** — MC バージョンが要求する Eclipse Temurin を PaperMC API から判定して導入(26.x は Java 25)。
- **JVM フラグも API から** — PaperMC API の推奨フラグ(`UseCompactObjectHeaders` 等)を使用。12G 以上のヒープは Aikar の大ヒープ向け値に調整。
- **PaperMC** — バージョン固定・ビルドは API で自動解決・**sha256 検証**。
- **クロスプレイ** — GeyserMC + Floodgate を導入し `auth-type: floodgate` / Bedrock ポートまで自動設定。
- **安全な更新** — DL・検証 → バックアップ → 停止 → 差し替え → 起動。失敗時は旧 jar に自動ロールバック。
- **Web ダッシュボード** — 起動/停止・ライブコンソール・設定編集・whitelist・バックアップをブラウザから。
- **ゼロ開放ポートで公開** — `cloudflared` で `localhost` をトンネルし、Cloudflare Access で認証(daemon 側でも JWT 検証)。

## 動作対象

- OCI Always Free の **ARM64 (aarch64)** / **Ubuntu 22.04・24.04 LTS** / root (sudo) 実行。
- Minecraft **1.21.9 以上 / 26.x 以降**(既定 26.3)。

## クイックスタート

```bash
# 1) サーバー構築(対話 or 環境変数)
sudo apt-get update && sudo apt-get install -y git
git clone https://github.com/NadjaSenpai/minecraft-oci.git && cd minecraft-oci
sudo ./setup.sh

# 2) Web ダッシュボード導入(任意。バイナリの用意は下記いずれか)
sudo ./dashboard/install.sh
```

公開リポジトリなので clone に認証は不要です。

ダッシュボードのバイナリ(`dashboard/minecraft-dashboard`)はリポジトリに含めていません。
`install.sh` の実行前に、次のいずれかで用意してください:

| 方法 | 手順 |
|---|---|
| CI の成果物を使う | `gh run download -R NadjaSenpai/minecraft-oci -n minecraft-dashboard-linux-arm64 -D dashboard/`(GitHub へのログインが必要) |
| 手元でクロスコンパイル | `make -C dashboard build-arm64` → `scp dashboard/minecraft-dashboard <oci>:~/minecraft-oci/dashboard/`(手元に Go 1.22+) |
| 箱の上でビルド | 箱に Go 1.22+ があれば、バイナリが無いとき `install.sh` が自動で `go build` |

CI の成果物を使った場合は、`install.sh` の前に `chmod +x dashboard/minecraft-dashboard` を実行してください
(ダウンロードした成果物では実行権限が外れているため)。

### 既存サーバーを更新する(旧版の setup.sh で構築済みの場合)

`setup.sh` は再実行できます。既存サーバーで実行すると、`/etc/default/minecraft` の
MC バージョン・メモリ・ポート・ディレクトリを引き継ぎ、スクリプト・systemd unit・`run.sh`
だけを更新して最後にサーバーを再起動します(world・設定ファイル・jar は変更しません)。
**MC バージョンは `setup.sh` では変えられない**ので、上げるときは続けて `minecraft-update` を使います。

```bash
# リポジトリの履歴を作り直したため、旧 clone は git pull できません。作り直します
mv ~/minecraft-oci ~/minecraft-oci.old
git clone https://github.com/NadjaSenpai/minecraft-oci.git ~/minecraft-oci && cd ~/minecraft-oci

sudo ./setup.sh                          # 構成を引き継いで更新 (MC バージョンは据え置き)
# ↓ここで backups/ の最新アーカイブを VM の外へコピーしておくと安心
sudo MC_VERSION=26.3 minecraft-update    # 自動バックアップ → 26.3 へ (world 変換・戻せない)
sudo ./dashboard/install.sh              # ダッシュボードを使っている場合 (Access の AUD 設定が必要)
```

`setup.sh` に今と違う `MC_VERSION` を渡すとエラーで止まります。
環境ファイルにバージョンの記録がない古い環境では、稼働中のバージョンを `MC_VERSION=<バージョン>` で明示してください。

### setup.sh の環境変数

`setup.sh` の主な環境変数: `MC_VERSION`(既定 26.3。`latest` で最新安定版)/ `ADMIN_PLAYER` /
`BEDROCK_PLAYER` / `MEMORY` / `JAVA_PORT`(25565)/ `BEDROCK_PORT`(19132)/
`AUTO_UPDATE`(既定 false。true で毎日、**同じ MC バージョン内**の Paper ビルドとプラグインを更新)。
ゲームプレイ設定(`MOTD`/`DIFFICULTY` 等)も初回構築時に対話 or 環境変数で投入でき、後から
`mc-config` で変更します。

## CLI ヘルパ

```bash
sudo systemctl {status,restart,stop} minecraft   # サービス操作
sudo mc-console                                   # tmux コンソール (デタッチ: Ctrl-b → d。Ctrl-c はサーバー停止)
sudo mc-config                                    # ゲームプレイ設定8項目を一覧/編集
sudo mc-whitelist <Java名>                        # whitelist 追加 (-b <ゲーマータグ> / -d <名前> 削除 / -l 一覧)
sudo mc-backup                                    # world を整合スナップショットで tar.gz (世代保持、既定 7)
sudo minecraft-update                             # 同じ MC バージョン内で Paper/プラグイン/Java を最新化
sudo MC_VERSION=latest minecraft-update           # MC バージョンも上げる (world 変換・ダウングレード不可)
sudo ./uninstall.sh                               # 完全アンインストール (world 含む。要確認)
```

`mc-config` の対象8項目: `motd` / `difficulty` / `gamemode` / `max-players` / `pvp` /
`view-distance` / `simulation-distance` / `hardcore`。`difficulty`/`gamemode` は稼働中なら即反映、
`pvp` はゲームルール(稼働中のみ設定可・world に保存)、その他は再起動で反映(`--restart` で即時)。
motd は 1 行で、`&a` などのカラーコードは `§` に、日本語は `\uXXXX` に変換して書き込みます。

### MC バージョンを上げるとき

26.1 以降、world の保存形式は一方通行です(全ディメンションが `world/dimensions/` 配下に移動し、
古いバージョンでは開けない)。`minecraft-update` は更新前に必ず `mc-backup` を取りますが、
大きな更新の前は `backups/` のアーカイブを VM の外にもコピーしておくのが安全です。

## Web ダッシュボード(`dashboard/`)

`minecraft` ユーザーで動く Go 単一バイナリ(標準ライブラリのみ)。`127.0.0.1` のみ bind し、
`systemctl --no-block` の 3 操作だけ narrow sudoers で許可、それ以外は所有者として直接行います。

| 機能 | 仕組み |
|---|---|
| 起動/停止/再起動 | `sudo systemctl --no-block {start,stop,restart} minecraft`(確認ダイアログあり) |
| ライブコンソール | 出力=`latest.log` を **SSE で tail** / 入力=`tmux send-keys -l`(1 行のみ) |
| 設定編集(8項目) | `server.properties` をアトミックに編集(+稼働中はコンソールへ即反映)。`online-mode`/`white-list` は対象外 |
| whitelist | 追加/削除。Java=Mojang UUID / Bedrock=XUID→Floodgate UUID + `whitelist reload` |
| バックアップ | `mc-backup` の実行・一覧・DL・削除 |
| プレイヤー一覧 | Server List Ping を `127.0.0.1:server-port` に |

### 公開(Cloudflare Tunnel + Access)

UI ポートは**開けません**。`cloudflared` で `localhost:8765`(既定)をトンネルします。

0. cloudflared 未導入なら(Ubuntu / ARM64):
   ```bash
   curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg | sudo gpg --dearmor -o /usr/share/keyrings/cloudflare-main.gpg
   echo "deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared $(lsb_release -cs) main" \
     | sudo tee /etc/apt/sources.list.d/cloudflared.list
   sudo apt-get update && sudo apt-get install -y cloudflared
   ```
1. Zero Trust でトンネル作成 → `cloudflared service install <TOKEN>`
2. Public Hostname: `dash.example.com` → Service **HTTP** / `localhost:8765`
3. Access: Self-hosted app に `dash.example.com` + ポリシー(Allow / Include / Emails)
4. そのアプリの **AUD タグ**とチーム名を daemon に設定(Access の設定ミスに対する多層防御):
   ```bash
   sudo CF_ACCESS_TEAM_DOMAIN=<team> CF_ACCESS_AUD=<aud> ./dashboard/install.sh
   ```
   設定は `/etc/default/minecraft-dashboard` に保存されます。未設定の場合は
   `DASHBOARD_ALLOW_UNAUTHENTICATED=true` で起動するため、その状態で公開しないでください。

## OCI 側のポート開放(別途必須)

VM 内 iptables とは別に、OCI の VCN セキュリティリスト(または NSG)で以下の Ingress を許可:

- TCP `25565` — Java 版
- UDP `19132` — Bedrock 版 / Geyser

(ダッシュボードの UI ポートは開けないこと。Cloudflare Tunnel 経由のみ。)

## 開発

```bash
bash tests/common_test.sh          # lib/common.sh のテスト (root・ネットワーク不要)
make -C dashboard test vet         # Go のテスト / vet
make -C dashboard build-arm64      # OCI 向けバイナリ (コミットしない)
```

CI(`.github/workflows/ci.yml`)は push / PR ごとに shellcheck・テスト・arm64 ビルドを実行します。
ビルドしたバイナリは artifact `minecraft-dashboard-linux-arm64` として取得できます(取得方法はクイックスタートを参照)。

## ファイル構成

| パス | 役割 | インストール先 |
|---|---|---|
| `setup.sh` | サーバー構築 | — |
| `update.sh` | 安全な更新(バックアップ・ロールバック付き) | `/usr/local/sbin/minecraft-update` |
| `uninstall.sh` | 完全アンインストール(バックアップは既定で /root へ退避) | — |
| `lib/common.sh` | スクリプト共通関数 | `/usr/local/lib/minecraft-oci/` |
| `mc-console` / `mc-config` / `mc-whitelist` / `mc-backup` | CLI ヘルパ | `/usr/local/bin/` |
| `dashboard/` | Web ダッシュボード(Go・埋め込み UI・unit・sudoers・install.sh) | `/usr/local/bin/minecraft-dashboard` |
| `tests/` | シェルのテスト | — |

## ライセンス

[MIT](LICENSE)
