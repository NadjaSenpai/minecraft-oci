#!/usr/bin/env bash
#
# install.sh — minecraft-dashboard を導入する。
#
# 前提: setup.sh で systemd+tmux の Minecraft サーバーが構築済み (minecraft ユーザー存在)。
# バイナリ: 手元で `make -C dashboard build-arm64` (または README のコマンド) でビルドし、
#   dashboard/minecraft-dashboard に置いてから実行 (箱に Go 不要)。
#   箱に Go 1.22+ があり、バイナリが無ければ自動で go build する。
#
# 環境変数 (未指定なら対話で尋ねる。既存の /etc/default/minecraft-dashboard の値は保持):
#   DASHBOARD_PORT         待受ポート (既定 8765。127.0.0.1 のみ bind)
#   CF_ACCESS_TEAM_DOMAIN  Cloudflare Zero Trust のチーム名 (例: myteam / myteam.cloudflareaccess.com)
#   CF_ACCESS_AUD          Access アプリの Application Audience (AUD) タグ
#   未設定のままにすると認証なし (DASHBOARD_ALLOW_UNAUTHENTICATED=true) で起動する。
#   その状態で Cloudflare Tunnel に公開しないこと。

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=../lib/common.sh
. "$REPO_DIR/lib/common.sh"
load_env

BIN="$SCRIPT_DIR/minecraft-dashboard"
DASH_ENV="/etc/default/minecraft-dashboard"

require_root
id "$MC_USER" >/dev/null 2>&1 || die "$MC_USER ユーザーがいません。先に setup.sh を実行してください。"
[ "$MC_USER" = minecraft ] || warn "MC_USER=$MC_USER: unit / sudoers は minecraft ユーザー前提です。手動で調整してください。"

# 既存設定を読む (env 指定 > 既存ファイル > 既定)
_old_team="" _old_aud="" _old_listen=""
if [ -r "$DASH_ENV" ]; then
  _old_team="$(sed -n 's/^CF_ACCESS_TEAM_DOMAIN="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "$DASH_ENV")"
  _old_aud="$(sed -n 's/^CF_ACCESS_AUD="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "$DASH_ENV")"
  _old_listen="$(sed -n 's/^DASHBOARD_LISTEN="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "$DASH_ENV")"
fi
DASH_PORT="${DASHBOARD_PORT:-${_old_listen##*:}}"
DASH_PORT="${DASH_PORT:-8765}"
valid_int_range "$DASH_PORT" 1 65535 || die "DASHBOARD_PORT が不正です: $DASH_PORT"
CF_TEAM="${CF_ACCESS_TEAM_DOMAIN:-$_old_team}"
CF_AUD="${CF_ACCESS_AUD:-$_old_aud}"

if [ -t 0 ] && { [ -z "$CF_TEAM" ] || [ -z "$CF_AUD" ]; }; then
  printf '\n Cloudflare Access の検証設定 (Zero Trust → Access → Applications → 対象アプリ → Overview)\n' >/dev/tty
  printf ' まだ Access アプリを作っていなければ空 Enter で後回しにできます (認証なしで起動)。\n' >/dev/tty
  printf '  チーム名 (例: myteam): ' >/dev/tty; IFS= read -r CF_TEAM </dev/tty || CF_TEAM=""
  printf '  Application Audience (AUD) タグ: ' >/dev/tty; IFS= read -r CF_AUD </dev/tty || CF_AUD=""
fi

[ -z "$CF_TEAM" ] || [[ "$CF_TEAM" =~ ^(https://)?[A-Za-z0-9.-]+/?$ ]] || die "CF_ACCESS_TEAM_DOMAIN が不正です: $CF_TEAM"
[ -z "$CF_AUD" ] || [[ "$CF_AUD" =~ ^[A-Za-z0-9]+$ ]] || die "CF_ACCESS_AUD が不正です (英数字のみ)"

# 1) バイナリ
if [ ! -x "$BIN" ]; then
  if command -v go >/dev/null 2>&1; then
    log "バイナリが無いので go build します..."
    ( cd "$SCRIPT_DIR" && go build -trimpath -ldflags "-s -w" -o minecraft-dashboard . )
  else
    die "ビルド済みバイナリ ($BIN) も Go も見つかりません。手元でビルドして scp してください (README 参照)。"
  fi
fi
install -m 0755 "$BIN" /usr/local/bin/minecraft-dashboard
ok "minecraft-dashboard を /usr/local/bin に配置"

# 2) 共通ライブラリ + mc-backup (setup.sh 済みなら上書き更新)
install -d -m 0755 "$MCOCI_LIB_DIR"
install -m 0644 "$REPO_DIR/lib/common.sh" "$MCOCI_LIB_DIR/common.sh"
install -m 0755 "$REPO_DIR/mc-backup" /usr/local/bin/mc-backup
ok "mc-backup / common.sh を配置"

# 3) sudoers (systemctl --no-block 3コマンドのみ)。visudo で検証してから配置。
TMP_SUDO="$(mktemp)"
cp "$SCRIPT_DIR/minecraft-dashboard.sudoers" "$TMP_SUDO"
if visudo -cf "$TMP_SUDO" >/dev/null 2>&1; then
  install -m 0440 "$TMP_SUDO" /etc/sudoers.d/minecraft-dashboard
  rm -f "$TMP_SUDO"
  ok "sudoers を配置: /etc/sudoers.d/minecraft-dashboard"
else
  rm -f "$TMP_SUDO"
  die "sudoers の検証に失敗しました。"
fi

# 4) 設定ファイル
{
  echo "# minecraft-dashboard 設定 (install.sh が生成)"
  echo "DASHBOARD_LISTEN=\"127.0.0.1:${DASH_PORT}\""
  if [ -n "$CF_TEAM" ] && [ -n "$CF_AUD" ]; then
    echo "CF_ACCESS_TEAM_DOMAIN=\"${CF_TEAM}\""
    echo "CF_ACCESS_AUD=\"${CF_AUD}\""
  else
    echo "# Cloudflare Access 未設定: 認証なしで起動 (Tunnel で公開しないこと)"
    echo "DASHBOARD_ALLOW_UNAUTHENTICATED=\"true\""
  fi
} > "$DASH_ENV.tmp"
install -m 0640 -g "$MC_USER" "$DASH_ENV.tmp" "$DASH_ENV"
rm -f "$DASH_ENV.tmp"
ok "設定を書き込み: $DASH_ENV"

# 5) systemd unit
install -m 0644 "$SCRIPT_DIR/minecraft-dashboard.service" /etc/systemd/system/minecraft-dashboard.service
systemctl daemon-reload
systemctl enable minecraft-dashboard >/dev/null 2>&1 || true
systemctl restart minecraft-dashboard
ok "minecraft-dashboard を起動 (127.0.0.1:${DASH_PORT})"

if [ -z "$CF_TEAM" ] || [ -z "$CF_AUD" ]; then
  printf '\n\033[1;33m! Cloudflare Access の検証が無効です。Tunnel で公開する前に、\n  sudo CF_ACCESS_TEAM_DOMAIN=<team> CF_ACCESS_AUD=<aud> ./dashboard/install.sh\n  を再実行してください。\033[0m\n'
fi

cat <<EOF

============================================================
 ダッシュボード導入 完了
============================================================
 ローカル確認: curl -s http://127.0.0.1:${DASH_PORT}/api/status
   (Access 検証が有効な場合は 401 になるのが正常)

 公開 (Cloudflare Tunnel + Access、UI ポートは開けない):
   0. cloudflared 未導入なら (Ubuntu/ARM64):
        curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg | sudo gpg --dearmor -o /usr/share/keyrings/cloudflare-main.gpg
        echo "deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared \$(lsb_release -cs) main" \\
          | sudo tee /etc/apt/sources.list.d/cloudflared.list
        sudo apt-get update && sudo apt-get install -y cloudflared
   1. Zero Trust でトンネル作成 → cloudflared service install <TOKEN>
   2. Public Hostname: dash.example.com → Service HTTP, URL http://localhost:${DASH_PORT}
   3. Access: Self-hosted app に dash.example.com + Allow/Include/Emails ポリシー
   4. そのアプリの AUD タグとチーム名で本スクリプトを再実行 (daemon 側でも JWT を検証)

 状態確認: systemctl status minecraft-dashboard
 ログ:     journalctl -u minecraft-dashboard -f
EOF
