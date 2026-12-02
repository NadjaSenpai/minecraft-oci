#!/usr/bin/env bash
#
# setup.sh — Minecraft (PaperMC) + GeyserMC/Floodgate クロスプレイサーバー構築
#
# 対象: OCI Always Free ARM64 / Ubuntu 22.04 LTS・24.04 LTS。VM 上で root (sudo) 実行。
# 冪等: 再実行可。world と既存の設定ファイル・jar は上書きしない。
#       既存サーバーでは /etc/default/minecraft の MC バージョン・メモリ・ポート等を引き継ぐ。
#       MC バージョンの変更は setup.sh ではなく minecraft-update で行う (world 変換・バックアップを伴うため)。
#
# 対話実行: 端末から `sudo ./setup.sh` すると、未設定の項目を対話で尋ねます。
# 環境変数で渡した項目は対話をスキップ (例: sudo ADMIN_PLAYER=YourName ./setup.sh):
#
#   MC_VERSION    Minecraft バージョン            (既定: 26.3。"latest" で最新安定版を自動解決)
#                 サポート対象は 1.21.9 以上 / 26.x 以降。
#   AUTO_UPDATE   定期自動更新 (systemd timer)     (既定: false。true で毎日、同じ MC バージョン内の
#                 Paper ビルド・プラグインを更新。MC バージョン自体は自動では上げない)
#   ADMIN_PLAYER  whitelist + op する Java 名      (既定: 空 = 登録しない)
#   BEDROCK_PLAYER whitelist + op する Bedrock ゲーマータグ (既定: 空)
#   MEMORY        ヒープサイズ(GB整数)            (既定: 総RAMの約75%)
#   ACCEPT_EULA   Minecraft EULA への同意          (既定: true)
#   MC_USER       実行ユーザー                     (既定: minecraft)
#   MC_DIR        サーバーディレクトリ             (既定: /opt/minecraft)
#   JAVA_PORT     Java版ポート                     (既定: 25565)
#   BEDROCK_PORT  Bedrock版(Geyser)ポート          (既定: 19132)
#
# ゲームプレイ設定 (未指定なら書かず Minecraft 既定に従う。対話では「詳細設定」で尋ねる):
#   LEVEL_SEED / MOTD / DIFFICULTY / GAMEMODE / MAX_PLAYERS / PVP /
#   VIEW_DISTANCE / SIMULATION_DISTANCE / HARDCORE
#   (MOTD は 1 行。&a などのカラーコードは § に変換。PVP はゲームルールとして起動後に設定)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

# env で値が渡されたかを記録 (デフォルト適用前に。対話の判定に使う)
_MC_VERSION_SET="${MC_VERSION+x}"
_ADMIN_SET="${ADMIN_PLAYER+x}"
_BEDROCK_SET="${BEDROCK_PLAYER+x}"
_MEMORY_SET="${MEMORY+x}"
_LEVEL_SEED_SET="${LEVEL_SEED+x}"
_MOTD_SET="${MOTD+x}"
_DIFFICULTY_SET="${DIFFICULTY+x}"
_GAMEMODE_SET="${GAMEMODE+x}"
_MAX_PLAYERS_SET="${MAX_PLAYERS+x}"
_PVP_SET="${PVP+x}"
_VIEW_DISTANCE_SET="${VIEW_DISTANCE+x}"
_SIMULATION_DISTANCE_SET="${SIMULATION_DISTANCE+x}"
_HARDCORE_SET="${HARDCORE+x}"

_MC_USER_SET="${MC_USER+x}"
_MC_DIR_SET="${MC_DIR+x}"
_JAVA_PORT_SET="${JAVA_PORT+x}"
_BEDROCK_PORT_SET="${BEDROCK_PORT+x}"

# --- 既存インストールの引き継ぎ (再実行時) ---------------------------------------
# 環境ファイルの値を、env で明示されていない項目の既定値にする。
# (メモリ・ポート等のカスタム値を既定値に戻してしまわないため)
_prev_env() {  # _prev_env <変数名> -> 環境ファイル中の値 (無ければ空)
  [ -r "$MCOCI_ENV_FILE" ] || return 0
  # 呼び出し元の環境変数を拾わないよう、先に unset してからファイルだけを読む
  # shellcheck disable=SC1090  # 実行時に決まる環境ファイルを読む
  ( unset "$1"; . "$MCOCI_ENV_FILE" >/dev/null 2>&1 || true; printf '%s' "${!1:-}" )
}
[ -n "$_MC_USER_SET" ]      || MC_USER="$(_prev_env MC_USER)"
[ -n "$_MC_DIR_SET" ]       || MC_DIR="$(_prev_env MC_DIR)"
[ -n "$_JAVA_PORT_SET" ]    || JAVA_PORT="$(_prev_env JAVA_PORT)"
[ -n "$_BEDROCK_PORT_SET" ] || BEDROCK_PORT="$(_prev_env BEDROCK_PORT)"
MC_DIR="${MC_DIR:-/opt/minecraft}"

# 既存サーバーの MC バージョンは setup.sh では変えない。
# 環境ファイルの MC_VERSION と実際の paper.jar がずれると、minecraft-update が
# バージョン変更を検出できず、world 変換後に旧 jar へロールバックしてしまうため。
EXISTING_VERSION=""
if [ -f "$MC_DIR/paper.jar" ]; then
  EXISTING_VERSION="$(_prev_env MC_VERSION)"
  if [ -z "$EXISTING_VERSION" ]; then
    [ -n "$_MC_VERSION_SET" ] && [ "${MC_VERSION:-}" != "latest" ] \
      || die "既存の paper.jar がありますが、そのバージョンが記録されていません。稼働中のバージョンを MC_VERSION=<バージョン> で指定して再実行してください (latest 不可)。"
    EXISTING_VERSION="$MC_VERSION"
  elif [ -n "$_MC_VERSION_SET" ] && [ "${MC_VERSION:-}" != "$EXISTING_VERSION" ]; then
    die "既存サーバー (MC $EXISTING_VERSION) を検出しました。setup.sh では MC バージョンを変更できません。
  MC_VERSION を指定せずに setup.sh を再実行してから、sudo MC_VERSION=${MC_VERSION:-<バージョン>} minecraft-update で上げてください。"
  fi
  MC_VERSION="$EXISTING_VERSION"
  _MC_VERSION_SET=x  # 対話で尋ねない
  [ -n "$_MEMORY_SET" ] || MEMORY="$(_prev_env MEMORY_GB)"
fi

MC_VERSION="${MC_VERSION:-26.3}"
AUTO_UPDATE="${AUTO_UPDATE:-false}"
ADMIN_PLAYER="${ADMIN_PLAYER:-}"
BEDROCK_PLAYER="${BEDROCK_PLAYER:-}"
MEMORY="${MEMORY:-}"
ACCEPT_EULA="${ACCEPT_EULA:-true}"
MC_USER="${MC_USER:-minecraft}"
MC_DIR="${MC_DIR:-/opt/minecraft}"
JAVA_PORT="${JAVA_PORT:-25565}"
BEDROCK_PORT="${BEDROCK_PORT:-19132}"

LEVEL_SEED="${LEVEL_SEED:-}"
MOTD="${MOTD:-}"
DIFFICULTY="${DIFFICULTY:-}"
GAMEMODE="${GAMEMODE:-}"
MAX_PLAYERS="${MAX_PLAYERS:-}"
PVP="${PVP:-}"
VIEW_DISTANCE="${VIEW_DISTANCE:-}"
SIMULATION_DISTANCE="${SIMULATION_DISTANCE:-}"
HARDCORE="${HARDCORE:-}"

STEP=0
TOTAL_STEPS=12
SCRIPT_START="$(date +%s)"
_elapsed() { printf '%ds' "$(( $(date +%s) - SCRIPT_START ))"; }
step() { STEP=$((STEP+1)); printf '\n\033[1;36m━━━ [%d/%d] %s\033[0m \033[2m(%s / 経過 %s)\033[0m\n' "$STEP" "$TOTAL_STEPS" "$*" "$(date '+%H:%M:%S')" "$(_elapsed)"; }

# --- 設定値バリデーション ------------------------------------------------------
# server.properties は不正値を既定にリセットするため、書く前に検証する。
validate_gameplay() {
  [ -z "$DIFFICULTY" ] || valid_enum "$DIFFICULTY" "peaceful easy normal hard" \
    || die "DIFFICULTY が不正です: '$DIFFICULTY' (peaceful easy normal hard)"
  [ -z "$GAMEMODE" ] || valid_enum "$GAMEMODE" "survival creative adventure spectator" \
    || die "GAMEMODE が不正です: '$GAMEMODE' (survival creative adventure spectator)"
  [ -z "$MAX_PLAYERS" ] || valid_int_range "$MAX_PLAYERS" 0 2147483647 \
    || die "MAX_PLAYERS が不正です: '$MAX_PLAYERS' (0 以上の整数)"
  [ -z "$VIEW_DISTANCE" ] || valid_int_range "$VIEW_DISTANCE" 3 32 \
    || die "VIEW_DISTANCE が不正です: '$VIEW_DISTANCE' (3〜32)"
  [ -z "$SIMULATION_DISTANCE" ] || valid_int_range "$SIMULATION_DISTANCE" 3 32 \
    || die "SIMULATION_DISTANCE が不正です: '$SIMULATION_DISTANCE' (3〜32)"
  [ -z "$PVP" ] || valid_bool "$PVP" || die "PVP が不正です: '$PVP' (true/false)"
  [ -z "$HARDCORE" ] || valid_bool "$HARDCORE" || die "HARDCORE が不正です: '$HARDCORE' (true/false)"
  [ -z "$MOTD" ] || valid_motd "$MOTD" || die "MOTD は 1 行で、バックスラッシュを含めないでください"
  [ -z "$LEVEL_SEED" ] || valid_single_line "$LEVEL_SEED" || die "LEVEL_SEED に改行・制御文字は使えません"
  [ -z "$ADMIN_PLAYER" ] || valid_java_name "$ADMIN_PLAYER" || die "ADMIN_PLAYER が Java 名として不正です: '$ADMIN_PLAYER'"
  [ -z "$BEDROCK_PLAYER" ] || valid_gamertag "$BEDROCK_PLAYER" || die "BEDROCK_PLAYER がゲーマータグとして不正です: '$BEDROCK_PLAYER'"
  [ -z "$MEMORY" ] || valid_int_range "$MEMORY" 1 1024 || die "MEMORY は GB 単位の整数で指定してください: '$MEMORY'"
  valid_int_range "$JAVA_PORT" 1 65535 || die "JAVA_PORT が不正です: '$JAVA_PORT'"
  valid_int_range "$BEDROCK_PORT" 1 65535 || die "BEDROCK_PORT が不正です: '$BEDROCK_PORT'"
  return 0
}
validate_gameplay

# ---------------------------------------------------------------------------
# 1. 事前チェック
# ---------------------------------------------------------------------------
step "事前チェック"
require_root
ok "root 権限を確認"
if [ -n "$EXISTING_VERSION" ]; then
  warn "既存サーバー (MC $EXISTING_VERSION) を検出。構成を引き継いでスクリプト・unit・run.sh を更新し、最後にサーバーを再起動します。"
  warn "world・設定ファイル・jar は変更しません。MC バージョンを上げるのは、完了後に sudo MC_VERSION=<新バージョン> minecraft-update で。"
fi

if [ -t 0 ] && [ -e /dev/tty ]; then
  _ask() {  # _ask <質問> <既定値> -> 回答を stdout へ
    local a
    if [ -n "${2:-}" ]; then printf '%s [%s]: ' "$1" "$2" >/dev/tty; else printf '%s: ' "$1" >/dev/tty; fi
    IFS= read -r a </dev/tty || a=""
    printf '%s' "${a:-${2:-}}"
  }
  # _ask_valid <質問> <既定値> <バリデータ> <引数...>: 通るまで再入力。空はスキップ。
  _ask_valid() {
    local q=$1 def=$2 fn=$3 ans; shift 3
    while :; do
      ans="$(_ask "$q" "$def")"
      [ -z "$ans" ] && return 0
      if "$fn" "$ans" "$@"; then printf '%s' "$ans"; return 0; fi
      printf '  \033[1;33m! 入力が不正です: %s\033[0m\n' "$ans" >/dev/tty
    done
  }
  printf '\n  \033[1m=== 対話設定 (そのまま Enter で既定値) ===\033[0m\n' >/dev/tty
  [ -n "$_MC_VERSION_SET" ] || MC_VERSION="$(_ask 'Minecraft バージョン (latest で最新安定版)' "$MC_VERSION")"
  [ -n "$_ADMIN_SET" ]      || ADMIN_PLAYER="$(_ask_valid 'Java版 管理者名 (whitelist+op、空=なし)' "$ADMIN_PLAYER" valid_java_name)"
  [ -n "$_BEDROCK_SET" ]    || BEDROCK_PLAYER="$(_ask_valid 'Bedrock版 管理者ゲーマータグ (whitelist+op、空=なし)' "$BEDROCK_PLAYER" valid_gamertag)"
  [ -n "$_MEMORY_SET" ]     || MEMORY="$(_ask_valid 'ヒープGB (空=総RAMの約75%を自動)' "$MEMORY" valid_int_range 1 1024)"

  # ゲームプレイ設定は新規構築時のみ (既存環境では mc-config を使う)。
  if [ ! -f "$MC_DIR/server.properties" ]; then
    if [ -z "$_LEVEL_SEED_SET" ] && [ ! -d "$MC_DIR/world" ]; then
      LEVEL_SEED="$(_ask_valid 'ワールドのシード値 (空=ランダム)' "$LEVEL_SEED" valid_single_line)"
    fi
    case "$(_ask '詳細設定をカスタマイズしますか? [y/N]' 'N')" in
      y|Y|yes|Yes|YES)
        [ -n "$_MOTD_SET" ]       || MOTD="$(_ask_valid 'サーバーの説明文 motd (&a 等でカラー、既定: A Minecraft Server)' "$MOTD" valid_motd)"
        [ -n "$_DIFFICULTY_SET" ] || DIFFICULTY="$(_ask_valid '難易度 peaceful/easy/normal/hard (既定: easy)' "$DIFFICULTY" valid_enum 'peaceful easy normal hard')"
        [ -n "$_GAMEMODE_SET" ]   || GAMEMODE="$(_ask_valid 'ゲームモード survival/creative/adventure/spectator (既定: survival)' "$GAMEMODE" valid_enum 'survival creative adventure spectator')"
        [ -n "$_MAX_PLAYERS_SET" ] || MAX_PLAYERS="$(_ask_valid '最大同時接続人数 (既定: 20)' "$MAX_PLAYERS" valid_int_range 0 2147483647)"
        [ -n "$_PVP_SET" ]        || PVP="$(_ask_valid 'プレイヤー間戦闘 pvp true/false (既定: true)' "$PVP" valid_bool)"
        [ -n "$_VIEW_DISTANCE_SET" ] || VIEW_DISTANCE="$(_ask_valid '描画距離 3〜32 (既定: 10)' "$VIEW_DISTANCE" valid_int_range 3 32)"
        [ -n "$_SIMULATION_DISTANCE_SET" ] || SIMULATION_DISTANCE="$(_ask_valid 'シミュレーション距離 3〜32 (既定: 10)' "$SIMULATION_DISTANCE" valid_int_range 3 32)"
        [ -n "$_HARDCORE_SET" ]   || HARDCORE="$(_ask_valid 'ハードコア true/false (既定: false)' "$HARDCORE" valid_bool)"
        ;;
    esac
  else
    printf '  \033[2m既存の server.properties を検出。ゲームプレイ設定の変更は mc-config を使ってください。\033[0m\n' >/dev/tty
  fi
  printf '\n' >/dev/tty
fi

if [ -r /etc/os-release ]; then
  # shellcheck disable=SC1091
  . /etc/os-release
  if [ "${ID:-}" = "ubuntu" ]; then ok "OS: ${PRETTY_NAME:-Ubuntu}"
  else warn "Ubuntu 以外を検出 (${ID:-unknown})。Ubuntu 22.04 / 24.04 向けスクリプトです。"; fi
fi
ARCH="$(uname -m)"
if [ "$ARCH" = "aarch64" ]; then ok "アーキテクチャ: $ARCH"; else warn "ARM64 以外を検出 ($ARCH)。OCI ARM 向けに作られています。"; fi

[ "$ACCEPT_EULA" = "true" ] || die "Minecraft EULA 未同意です。ACCEPT_EULA=true で同意したものとして続行します (https://aka.ms/MinecraftEULA)。"
ok "Minecraft EULA に同意 (https://aka.ms/MinecraftEULA)"

# ---------------------------------------------------------------------------
# 2. 依存パッケージ & バージョン解決
# ---------------------------------------------------------------------------
step "依存パッケージ & バージョン解決"
export DEBIAN_FRONTEND=noninteractive
echo "iptables-persistent iptables-persistent/autosave_v4 boolean true" | debconf-set-selections
echo "iptables-persistent iptables-persistent/autosave_v6 boolean true" | debconf-set-selections
log "apt パッケージインデックスを更新..."
apt-get update -qq
apt-get install -y curl jq tmux perl ca-certificates gnupg iptables iptables-persistent netfilter-persistent
ok "依存パッケージ導入完了"

if [ "$MC_VERSION" = "latest" ]; then
  log "MC_VERSION=latest → PaperMC の最新安定版を解決..."
  MC_VERSION="$(resolve_latest_paper_version)" || die "最新バージョンの解決に失敗しました。MC_VERSION を明示してください。"
  ok "解決: MC_VERSION=$MC_VERSION"
fi
is_supported_mc "$MC_VERSION" || die "MC_VERSION=$MC_VERSION はサポート対象外です (1.21.9 以上 / 26.x 以降)。"

VERSION_JSON="$(paper_version_json "$MC_VERSION")" || die "PaperMC API で $MC_VERSION の情報を取得できません。存在するバージョンか確認してください。"
_support="$(printf '%s' "$VERSION_JSON" | jq -r '.version.support.status // empty')"
[ "$_support" = "UNSUPPORTED" ] && warn "Paper $MC_VERSION はサポート終了済みです。新しいバージョンの利用を検討してください。"
JAVA_MIN="$(paper_java_min "$VERSION_JSON")"; JAVA_MIN="${JAVA_MIN:-$FALLBACK_JAVA_MIN}"
JVM_FLAGS="$(paper_jvm_flags "$VERSION_JSON")"
log "設定: MC=$MC_VERSION / Java=${ADMIN_PLAYER:-(なし)} / Bedrock=${BEDROCK_PLAYER:-(なし)} / MEM=${MEMORY:-自動} / DIR=$MC_DIR"

# ---------------------------------------------------------------------------
# 3. Java (Eclipse Temurin)
# ---------------------------------------------------------------------------
step "Java (Eclipse Temurin ${JAVA_MIN})"
JAVA_BIN="$(ensure_temurin "$JAVA_MIN")" || die "Temurin ${JAVA_MIN} を導入できませんでした。"
ok "Java: $("$JAVA_BIN" -version 2>&1 | head -1)"

# ---------------------------------------------------------------------------
# 4. 専用ユーザー・ディレクトリ・ヘルパー
# ---------------------------------------------------------------------------
step "専用ユーザー・ディレクトリ・ヘルパー"
# tmux はペイン起動にログインシェルを使うため、サービス用ユーザーにも有効なシェルが必要。
if ! id "$MC_USER" >/dev/null 2>&1; then
  useradd --system --create-home --home-dir "$MC_DIR" --shell /bin/bash "$MC_USER"
  ok "システムユーザー $MC_USER を作成"
else
  usermod --shell /bin/bash "$MC_USER"
  ok "ユーザー $MC_USER は既存"
fi
install -d -o "$MC_USER" -g "$MC_USER" -m 0755 "$MC_DIR" "$MC_DIR/plugins"

install -d -m 0755 "$MCOCI_LIB_DIR"
install -m 0644 "$SCRIPT_DIR/lib/common.sh" "$MCOCI_LIB_DIR/common.sh"
for helper in mc-console mc-whitelist mc-config mc-backup; do
  install -m 0755 "$SCRIPT_DIR/$helper" "/usr/local/bin/$helper"
done
install -m 0755 "$SCRIPT_DIR/update.sh" /usr/local/sbin/minecraft-update
ok "ヘルパーを配置 (/usr/local/bin/mc-*, /usr/local/sbin/minecraft-update, $MCOCI_LIB_DIR)"

# ---------------------------------------------------------------------------
# 5. PaperMC
# ---------------------------------------------------------------------------
step "PaperMC"
if [ ! -f "$MC_DIR/paper.jar" ]; then
  IFS=$'\t' read -r PAPER_BUILD PAPER_URL PAPER_SHA < <(paper_build "$MC_VERSION") \
    || die "PaperMC ビルドの解決に失敗 (MC_VERSION=$MC_VERSION)。"
  download_verified "$PAPER_URL" "$MC_DIR/paper.jar" "$PAPER_SHA" "Paper $MC_VERSION build #$PAPER_BUILD" \
    || die "paper.jar の取得に失敗しました。"
  ok "paper.jar 取得完了 (build #$PAPER_BUILD, sha256 検証済み)"
else
  ok "paper.jar は既存。更新は sudo minecraft-update を使用してください"
fi

# ---------------------------------------------------------------------------
# 6. プラグイン (Geyser + Floodgate)
# ---------------------------------------------------------------------------
step "プラグイン (Geyser / Floodgate)"
for p in geyser:Geyser-Spigot.jar floodgate:floodgate-spigot.jar; do
  proj="${p%%:*}" jar="${p#*:}"
  if [ ! -f "$MC_DIR/plugins/$jar" ]; then
    IFS=$'\t' read -r b url sha < <(geyser_build "$proj") || die "$proj のビルド解決に失敗しました。"
    download_verified "$url" "$MC_DIR/plugins/$jar" "$sha" "$proj $b" || die "$jar の取得に失敗しました。"
    ok "$jar 取得完了 ($b)"
  else
    ok "$jar は既存 (スキップ)"
  fi
done

# ---------------------------------------------------------------------------
# 7. EULA・メモリ・環境ファイル
# ---------------------------------------------------------------------------
step "EULA・メモリ・環境ファイル"
as_mc sh -c "echo 'eula=true' > '$MC_DIR/eula.txt'"
TOTAL_GB="$(awk '/MemTotal/{print int($2/1024/1024)}' /proc/meminfo)"
AUTO_GB="$(( TOTAL_GB * 3 / 4 ))"
[ "$AUTO_GB" -lt 1 ] && AUTO_GB=1
MEMORY_GB="${MEMORY:-$AUTO_GB}"
ok "ヒープサイズ: ${MEMORY_GB}G (総RAM ${TOTAL_GB}G)"

[ -f "$MCOCI_ENV_FILE" ] || printf '# Minecraft サーバー設定 (systemd EnvironmentFile)。update.sh / mc-* / ダッシュボードが参照。\n' > "$MCOCI_ENV_FILE"
set_env_var MC_VERSION "$MC_VERSION"
set_env_var MEMORY_GB "$MEMORY_GB"
set_env_var MC_DIR "$MC_DIR"
set_env_var MC_USER "$MC_USER"
set_env_var JAVA_BIN "$JAVA_BIN"
set_env_var JVM_FLAGS "$JVM_FLAGS"
set_env_var JAVA_PORT "$JAVA_PORT"
set_env_var BEDROCK_PORT "$BEDROCK_PORT"
ok "環境ファイルを更新: $MCOCI_ENV_FILE"

# ---------------------------------------------------------------------------
# 8. 起動スクリプト (run.sh)
# ---------------------------------------------------------------------------
step "起動スクリプト (run.sh)"
cat > "$MC_DIR/run.sh" <<'RUNEOF'
#!/usr/bin/env bash
# setup.sh が生成。JVM フラグは PaperMC API の推奨値 (/etc/default/minecraft の JVM_FLAGS)。
set -euo pipefail
if [ -r /etc/default/minecraft ]; then . /etc/default/minecraft; fi
MEMORY_GB="${MEMORY_GB:-4}"
MC_DIR="${MC_DIR:-/opt/minecraft}"
cd "$MC_DIR"

# API から取れなかった場合のフォールバック (Paper 26.3 の推奨値)。
DEFAULT_FLAGS="-XX:+UseCompactObjectHeaders -XX:+AlwaysPreTouch -XX:+DisableExplicitGC -XX:+PerfDisableSharedMem -XX:+UnlockExperimentalVMOptions -XX:+UseG1GC -XX:G1HeapRegionSize=8M -XX:G1MaxNewSizePercent=40 -XX:G1MixedGCCountTarget=4 -XX:G1MixedGCLiveThresholdPercent=90 -XX:G1NewSizePercent=30 -XX:G1RSetUpdatingPauseTimePercent=5 -XX:G1ReservePercent=20 -XX:InitiatingHeapOccupancyPercent=15 -XX:MaxTenuringThreshold=1 -XX:SurvivorRatio=32"
read -r -a FLAGS <<< "${JVM_FLAGS:-$DEFAULT_FLAGS}"

# 12G 以上のヒープでは Aikar の大ヒープ向け値に差し替える。
if [ "$MEMORY_GB" -ge 12 ]; then
  for i in "${!FLAGS[@]}"; do
    case "${FLAGS[$i]}" in
      -XX:G1NewSizePercent=*)               FLAGS[i]=-XX:G1NewSizePercent=40 ;;
      -XX:G1MaxNewSizePercent=*)            FLAGS[i]=-XX:G1MaxNewSizePercent=50 ;;
      -XX:G1HeapRegionSize=*)               FLAGS[i]=-XX:G1HeapRegionSize=16M ;;
      -XX:G1ReservePercent=*)               FLAGS[i]=-XX:G1ReservePercent=15 ;;
      -XX:InitiatingHeapOccupancyPercent=*) FLAGS[i]=-XX:InitiatingHeapOccupancyPercent=20 ;;
    esac
  done
fi

# exec により java がこのプロセスを引き継ぐ ($$ は不変) → PIDFile が java を指す
echo $$ > "${RUNTIME_DIRECTORY:-/run/minecraft}/server.pid"
exec "${JAVA_BIN:-java}" -Xms"${MEMORY_GB}"G -Xmx"${MEMORY_GB}"G "${FLAGS[@]}" -jar paper.jar --nogui
RUNEOF
chmod +x "$MC_DIR/run.sh"
chown "$MC_USER":"$MC_USER" "$MC_DIR/run.sh"
ok "run.sh を生成 (Xms=Xmx=${MEMORY_GB}G, フラグ: ${JVM_FLAGS:+PaperMC API 推奨}${JVM_FLAGS:-内蔵既定})"

# ---------------------------------------------------------------------------
# 9. 先行書込 → ブートストラップ起動 → Geyser パッチ (初回のみ)
# ---------------------------------------------------------------------------
step "初回ブートストラップ & 設定パッチ"
PROP="$MC_DIR/server.properties"
GEYSER_CFG="$MC_DIR/plugins/Geyser-Spigot/config.yml"

if [ ! -f "$GEYSER_CFG" ] || [ ! -f "$PROP" ]; then
  # systemd 側が動いていると port / world を取り合うので先に止める。
  systemctl stop "$SERVICE_NAME" 2>/dev/null || true
  systemctl reset-failed "$SERVICE_NAME" 2>/dev/null || true
  pkill -u "$MC_USER" -f 'paper.jar --nogui' 2>/dev/null || true

  # level-seed 等の生成時設定は world 生成前に書く必要があるため、初回 boot 前に先行作成。
  if [ ! -f "$PROP" ]; then
    log "初回 boot 前に server.properties を先行作成..."
    as_mc touch "$PROP"
    set_prop "$PROP" white-list true
    set_prop "$PROP" enforce-whitelist true
    set_prop "$PROP" online-mode true
    set_prop "$PROP" server-port "$JAVA_PORT"
    if [ -n "$LEVEL_SEED" ]; then
      if [ -d "$MC_DIR/world" ]; then warn "既存の world があるため LEVEL_SEED は無視されます。"
      else set_prop "$PROP" level-seed "$(props_escape "$LEVEL_SEED")"; fi
    fi
    [ -z "$MOTD" ]                || set_prop "$PROP" motd "$(motd_to_props "$MOTD")"
    [ -z "$DIFFICULTY" ]          || set_prop "$PROP" difficulty "$DIFFICULTY"
    [ -z "$GAMEMODE" ]            || set_prop "$PROP" gamemode "$GAMEMODE"
    [ -z "$MAX_PLAYERS" ]         || set_prop "$PROP" max-players "$MAX_PLAYERS"
    [ -z "$VIEW_DISTANCE" ]       || set_prop "$PROP" view-distance "$VIEW_DISTANCE"
    [ -z "$SIMULATION_DISTANCE" ] || set_prop "$PROP" simulation-distance "$SIMULATION_DISTANCE"
    [ -z "$HARDCORE" ]            || set_prop "$PROP" hardcore "$HARDCORE"
    ok "server.properties を先行作成"
  fi

  log "サーバーを一度起動して設定ファイルを生成します (ワールド生成のため数分かかります)..."
  BOOT_LOG="$MC_DIR/bootstrap.log"
  rm -f "$BOOT_LOG"
  # Paper 26.x は Done 直後の stdin "stop" が NPE で失敗するため、SIGTERM で正常停止させる。
  as_mc bash -c 'cd "$1" && exec timeout 600 "$2" -Xms1G -Xmx2G -jar paper.jar --nogui > "$3" 2>&1' _ \
    "$MC_DIR" "$JAVA_BIN" "$BOOT_LOG" &
  BOOT_PID=$!
  wait_log_marker "$BOOT_LOG" none 'Done \(' 600 || warn "ブートストラップの完了を確認できませんでした。"
  pkill -TERM -u "$MC_USER" -f 'paper.jar --nogui' 2>/dev/null || true
  wait "$BOOT_PID" 2>/dev/null || true
  rm -f "$BOOT_LOG"

  [ -f "$PROP" ] || die "server.properties が生成されませんでした。ログ: $MC_DIR/logs/latest.log"
  set_prop "$PROP" white-list true
  set_prop "$PROP" enforce-whitelist true
  set_prop "$PROP" online-mode true
  set_prop "$PROP" server-port "$JAVA_PORT"
  if [ -f "$GEYSER_CFG" ]; then
    sed -i 's|^\( *auth-type:\).*|\1 floodgate|' "$GEYSER_CFG"
    ok "Geyser auth-type を floodgate に設定"
  else
    warn "Geyser config.yml が見つかりません。auth-type のパッチをスキップしました。"
  fi
  chown -R "$MC_USER":"$MC_USER" "$MC_DIR"
  ok "設定パッチ完了"
else
  ok "設定ファイルは生成済み。ブートストラップをスキップ (既存設定を保護)"
fi

# Bedrock ポートは毎回 Geyser 設定に反映する (冪等)。bedrock: セクション直下の最初の port: を書き換え。
if [ -f "$GEYSER_CFG" ]; then
  _tmp="$(mktemp)"
  awk -v port="$BEDROCK_PORT" '
    /^[^[:space:]#]/ { sect = $0 }
    sect ~ /^bedrock:/ && !done && /^[[:space:]]+port:/ { sub(/port:.*/, "port: " port); done = 1 }
    { print }' "$GEYSER_CFG" > "$_tmp"
  cat "$_tmp" > "$GEYSER_CFG"; rm -f "$_tmp"
  ok "Geyser の Bedrock ポート: $BEDROCK_PORT"
fi

# 管理者を whitelist + op。Done 直後のコンソールコマンドは NPE になりうるため、
# サーバー停止中に whitelist.json / ops.json へ直接書く。
if [ -n "$ADMIN_PLAYER" ] || [ -n "$BEDROCK_PLAYER" ]; then
  systemctl stop "$SERVICE_NAME" 2>/dev/null || true
fi
if [ -n "$ADMIN_PLAYER" ]; then
  if ADMIN_UUID="$(java_uuid "$ADMIN_PLAYER")"; then
    json_upsert "$MC_DIR/whitelist.json" "$ADMIN_UUID" "$ADMIN_PLAYER"
    json_upsert "$MC_DIR/ops.json" "$ADMIN_UUID" "$ADMIN_PLAYER" op
    ok "$ADMIN_PLAYER を whitelist + op ($ADMIN_UUID)"
  else
    warn "$ADMIN_PLAYER の UUID を解決できませんでした。後で sudo mc-whitelist $ADMIN_PLAYER を実行してください。"
  fi
else
  warn "ADMIN_PLAYER 未指定。white-list=true のため、sudo mc-whitelist <名前> で追加するまで誰も参加できません。"
fi
if [ -n "$BEDROCK_PLAYER" ]; then
  if BR_UUID="$(bedrock_uuid "$BEDROCK_PLAYER")"; then
    BR_NAME="$(floodgate_name "$BEDROCK_PLAYER")"
    json_upsert "$MC_DIR/whitelist.json" "$BR_UUID" "$BR_NAME"
    json_upsert "$MC_DIR/ops.json" "$BR_UUID" "$BR_NAME" op
    ok "$BR_NAME を whitelist + op ($BR_UUID)"
  else
    warn "$BEDROCK_PLAYER の XUID を解決できませんでした (ゲーマータグを確認)。"
  fi
fi

# ---------------------------------------------------------------------------
# 10. systemd サービス
# ---------------------------------------------------------------------------
step "systemd サービス"
cat > "/etc/systemd/system/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=Minecraft Server (PaperMC + Geyser/Floodgate)
After=network-online.target
Wants=network-online.target

[Service]
Type=forking
User=${MC_USER}
Group=${MC_USER}
WorkingDirectory=${MC_DIR}
EnvironmentFile=${MCOCI_ENV_FILE}
RuntimeDirectory=minecraft
PIDFile=/run/minecraft/server.pid
# tmux でコンソールを保持しつつ起動 (socket: -L ${TMUX_SOCKET})
ExecStart=/usr/bin/tmux -L ${TMUX_SOCKET} new-session -d -s ${TMUX_SESSION} ${MC_DIR}/run.sh
# 正常終了: コンソールに stop を送り、java の終了を待つ
ExecStop=/bin/sh -c '/usr/bin/tmux -L ${TMUX_SOCKET} send-keys -t ${TMUX_SESSION} -l stop; /usr/bin/tmux -L ${TMUX_SOCKET} send-keys -t ${TMUX_SESSION} Enter; while kill -0 \$MAINPID 2>/dev/null; do sleep 1; done'
# java は tmux 経由の孫プロセスで終了コードが取れないため always。
# (systemctl stop による停止後は再起動しない)
Restart=always
RestartSec=10
TimeoutStopSec=120
# 最小限のハードニング。PrivateTmp は tmux ソケット共有を壊すため有効化しないこと。
NoNewPrivileges=true
ProtectSystem=full
ProtectHome=true

[Install]
WantedBy=multi-user.target
EOF

# 定期自動更新: 同じ MC バージョン内の Paper ビルドとプラグインのみ (MC_VERSION は上げない)。
# 更新前に mc-backup を取り、失敗時は旧 jar に戻す (update.sh 参照)。
cat > "/etc/systemd/system/${SERVICE_NAME}-update.service" <<EOF
[Unit]
Description=Minecraft Server auto-update (Paper build / plugins, same MC version)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/minecraft-update
EOF
cat > "/etc/systemd/system/${SERVICE_NAME}-update.timer" <<EOF
[Unit]
Description=Minecraft Server auto-update timer

[Timer]
OnCalendar=*-*-* 05:00:00
RandomizedDelaySec=1800
Persistent=true

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || true
if [ "$AUTO_UPDATE" = "true" ]; then
  systemctl enable --now "${SERVICE_NAME}-update.timer" >/dev/null 2>&1 || true
  ok "自動更新 timer を有効化 (毎日 05:00 前後、同一 MC バージョン内のみ)"
else
  systemctl disable --now "${SERVICE_NAME}-update.timer" >/dev/null 2>&1 || true
  log "自動更新 timer は無効 (有効化: sudo systemctl enable --now ${SERVICE_NAME}-update.timer)"
fi

# ---------------------------------------------------------------------------
# 11. 起動 & 起動待ち
# ---------------------------------------------------------------------------
step "サーバー起動"
_inode="$(file_inode "$MC_DIR/logs/latest.log")"
systemctl restart "$SERVICE_NAME"
log "起動完了 (Done) を待っています..."
if wait_log_marker "$MC_DIR/logs/latest.log" "$_inode" 'Done \(' 600; then
  ok "サーバー起動完了"
  # pvp はゲームルール (world 永続)。Done 直後は失敗しうるので、ログで確認できるまで再送する。
  if [ -n "$PVP" ]; then
    sleep 5
    if console_send_confirm "gamerule pvp $PVP" '[Gg]ame ?rule.*pvp'; then
      ok "ゲームルール pvp=$PVP を設定"
    else
      warn "pvp=$PVP の設定を確認できませんでした。sudo mc-config pvp $PVP を実行してください。"
    fi
  fi
else
  warn "起動完了を確認できませんでした。ログ: $MC_DIR/logs/latest.log / systemctl status $SERVICE_NAME"
fi

# ---------------------------------------------------------------------------
# 12. ファイアウォール (iptables)
# ---------------------------------------------------------------------------
step "ファイアウォール (iptables)"
ensure_rule() {
  if iptables -C INPUT -p "$1" --dport "$2" -j ACCEPT 2>/dev/null; then ok "既存ルール: $1/$2"
  else iptables -I INPUT -p "$1" --dport "$2" -j ACCEPT; ok "追加: $1/$2"; fi
}
ensure_rule tcp "$JAVA_PORT"
ensure_rule udp "$BEDROCK_PORT"
netfilter-persistent save
netfilter-persistent reload
ok "iptables 設定完了"

PUBLIC_IP="$(curl -fsS --max-time 5 https://api.ipify.org 2>/dev/null || echo '<サーバーのパブリックIP>')"
cat <<EOF

============================================================
 セットアップ完了  (所要時間 $(_elapsed))
============================================================

 Java版接続    : ${PUBLIC_IP}:${JAVA_PORT}
 Bedrock版接続 : ${PUBLIC_IP}  ポート ${BEDROCK_PORT}

 サービス操作 : sudo systemctl {status,restart,stop} ${SERVICE_NAME}
 コンソール   : sudo mc-console   (デタッチ: Ctrl-b → d)
 更新         : sudo minecraft-update            (同じ MC バージョン内)
                sudo MC_VERSION=latest minecraft-update   (MC バージョンも上げる・戻せない)
 ログ         : ${MC_DIR}/logs/latest.log
 自動更新     : $([ "$AUTO_UPDATE" = "true" ] && echo 有効 || echo 無効)

 【重要】OCI 側のポート開放が別途必要です
 OCI コンソール → ネットワーキング → VCN → サブネット → セキュリティリスト:
   - TCP  ${JAVA_PORT}   (Java版)
   - UDP  ${BEDROCK_PORT}  (Bedrock版 / Geyser)

EOF
