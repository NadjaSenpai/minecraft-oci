#!/usr/bin/env bash
#
# update.sh — PaperMC とプラグイン (Geyser/Floodgate) を更新する。
# setup.sh が /usr/local/sbin/minecraft-update としてインストールする (自動更新 timer もこれを実行)。
#
# 手順 (サーバー停止時間を最小にし、失敗しても止まりっぱなしにしない):
#   1. 新しい jar を *.part にダウンロードし sha256 を検証 (この間サーバーは稼働したまま)
#   2. 変更が無ければ何もせず終了
#   3. mc-backup で world をバックアップ (稼働中の整合スナップショット)
#   4. 停止 → 旧 jar を *.bak に退避 → 差し替え → 起動
#   5. 停止後に失敗したら旧 jar に戻して起動し直す
#
# 使い方:
#   sudo minecraft-update                         同じ MC バージョン内の最新ビルドへ
#   sudo MC_VERSION=latest minecraft-update       最新安定版の MC へ (world 変換・ダウングレード不可)
#   sudo MC_VERSION=26.3 minecraft-update         指定バージョンへ
#   SKIP_BACKUP=true                              更新前バックアップを省略 (非推奨)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
for _lib in "$SCRIPT_DIR/lib/common.sh" /usr/local/lib/minecraft-oci/common.sh; do
  # shellcheck source=lib/common.sh
  if [ -r "$_lib" ]; then . "$_lib"; break; fi
done
[ -n "${MCOCI_LIB_LOADED:-}" ] || { echo "lib/common.sh が見つかりません (setup.sh を実行してください)" >&2; exit 1; }

STEP=0
TOTAL_STEPS=5
SCRIPT_START="$(date +%s)"
_elapsed() { printf '%ds' "$(( $(date +%s) - SCRIPT_START ))"; }
step() { STEP=$((STEP+1)); printf '\n\033[1;36m━━━ [%d/%d] %s\033[0m \033[2m(%s / 経過 %s)\033[0m\n' "$STEP" "$TOTAL_STEPS" "$*" "$(date '+%H:%M:%S')" "$(_elapsed)"; }

require_root
[ -r "$MCOCI_ENV_FILE" ] || die "$MCOCI_ENV_FILE が見つかりません。先に setup.sh を実行してください。"
MC_VERSION_OVERRIDE="${MC_VERSION:-}"
SKIP_BACKUP="${SKIP_BACKUP:-false}"
load_env
CURRENT_VERSION="${MC_VERSION:-}"
TARGET_VERSION="${MC_VERSION_OVERRIDE:-$CURRENT_VERSION}"
[ -n "$TARGET_VERSION" ] || die "MC_VERSION が未設定です。"

# 多重実行防止 (timer と手動の衝突など)
exec 9>/run/lock/minecraft-update.lock
flock -n 9 || die "別の update.sh が実行中です。"

# ---------------------------------------------------------------------------
# 1. バージョンと Java
# ---------------------------------------------------------------------------
step "バージョン解決 & Java"
if [ "$TARGET_VERSION" = "latest" ]; then
  TARGET_VERSION="$(resolve_latest_paper_version)" || die "最新バージョンの解決に失敗しました。"
  ok "最新安定版: $TARGET_VERSION"
fi
is_supported_mc "$TARGET_VERSION" || die "MC_VERSION=$TARGET_VERSION はサポート対象外です (1.21.9 以上 / 26.x 以降)。"
if [ -n "$CURRENT_VERSION" ] && version_lt "$TARGET_VERSION" "$CURRENT_VERSION"; then
  die "ダウングレード ($CURRENT_VERSION → $TARGET_VERSION) はできません (world が新しい形式に変換済み)。"
fi
VERSION_CHANGED=false
[ "$TARGET_VERSION" != "$CURRENT_VERSION" ] && VERSION_CHANGED=true
if [ "$VERSION_CHANGED" = true ]; then
  warn "MC バージョンを ${CURRENT_VERSION:-?} → $TARGET_VERSION に上げます。world は変換され、元に戻せません。"
fi

VERSION_JSON="$(paper_version_json "$TARGET_VERSION")" || die "PaperMC API で $TARGET_VERSION の情報を取得できません。"
JAVA_MIN="$(paper_java_min "$VERSION_JSON")"; JAVA_MIN="${JAVA_MIN:-$FALLBACK_JAVA_MIN}"
NEW_JVM_FLAGS="$(paper_jvm_flags "$VERSION_JSON")"
NEW_JAVA_BIN="$(ensure_temurin "$JAVA_MIN")" || die "Temurin ${JAVA_MIN} を導入できませんでした。"
ok "Java ${JAVA_MIN}: $NEW_JAVA_BIN"

# ---------------------------------------------------------------------------
# 2. ダウンロード & 検証 (サーバー稼働中)
# ---------------------------------------------------------------------------
step "ダウンロード & 検証"
# 差し替え対象: "<本番パス>\t<ラベル>" の配列。*.part に置いてから差し替える。
STAGED=()

stage() {  # stage <dest> <url> <sha256> <label>
  local dest=$1 url=$2 sha=$3 label=$4
  if [ -n "$sha" ] && [ "$sha" = "$(sha256_of "$dest" || true)" ]; then
    ok "$label: 最新 (変更なし)"
    return 0
  fi
  # download_verified は dest へ rename するので、一旦 *.new に落としてから後で差し替える
  download_verified "$url" "$dest.new" "$sha" "$label" || die "$label のダウンロードに失敗しました (サーバーは稼働したまま・変更なし)。"
  STAGED+=("$dest")
}

IFS=$'\t' read -r PAPER_BUILD PAPER_URL PAPER_SHA < <(paper_build "$TARGET_VERSION") \
  || die "PaperMC ビルドの解決に失敗 (MC_VERSION=$TARGET_VERSION)。"
stage "$MC_DIR/paper.jar" "$PAPER_URL" "$PAPER_SHA" "Paper $TARGET_VERSION build #$PAPER_BUILD"
for p in geyser:Geyser-Spigot.jar floodgate:floodgate-spigot.jar; do
  proj="${p%%:*}" jar="${p#*:}"
  IFS=$'\t' read -r b url sha < <(geyser_build "$proj") || die "$proj のビルド解決に失敗しました。"
  stage "$MC_DIR/plugins/$jar" "$url" "$sha" "$proj $b"
done

ENV_CHANGED=false
[ "$NEW_JAVA_BIN" != "${JAVA_BIN:-}" ] && ENV_CHANGED=true
[ "$NEW_JVM_FLAGS" != "${JVM_FLAGS:-}" ] && ENV_CHANGED=true

if [ "${#STAGED[@]}" -eq 0 ] && [ "$VERSION_CHANGED" = false ] && [ "$ENV_CHANGED" = false ]; then
  printf '\n\033[1;32m✓ すべて最新です。再起動は行いません。\033[0m\n\n'
  exit 0
fi

# ---------------------------------------------------------------------------
# 3. バックアップ
# ---------------------------------------------------------------------------
step "更新前バックアップ"
if [ "$SKIP_BACKUP" = "true" ]; then
  warn "SKIP_BACKUP=true のためバックアップを省略します。"
else
  MC_BACKUP="$(command -v mc-backup || echo "$SCRIPT_DIR/mc-backup")"
  [ -x "$MC_BACKUP" ] || die "mc-backup が見つかりません。"
  "$MC_BACKUP" || die "バックアップに失敗したため更新を中止しました (サーバーは稼働したまま・変更なし)。"
fi

# ---------------------------------------------------------------------------
# 4. 停止 → 差し替え (失敗時はロールバック)
# ---------------------------------------------------------------------------
step "停止 & 差し替え"
ENV_BACKUP="$(mktemp)"
cp "$MCOCI_ENV_FILE" "$ENV_BACKUP"
SWAPPED=()

rollback() {
  local f
  warn "失敗したため旧ファイルに戻します..."
  systemctl stop "$SERVICE_NAME" 2>/dev/null || true
  for f in "${SWAPPED[@]}"; do
    [ -f "$f.bak" ] && as_mc mv -f "$f.bak" "$f"
  done
  cp "$ENV_BACKUP" "$MCOCI_ENV_FILE"
  systemctl start "$SERVICE_NAME" || true
  warn "ロールバック完了。サーバーを旧構成で起動しました。"
}
on_exit() {
  local rc=$?
  if [ "$rc" -ne 0 ]; then rollback; fi
  rm -f "$ENV_BACKUP"
}
trap on_exit EXIT

log "ワールドを保存して停止..."
systemctl stop "$SERVICE_NAME"
ok "停止完了"

for f in "${STAGED[@]}"; do
  [ -f "$f" ] && as_mc cp -p "$f" "$f.bak"
  SWAPPED+=("$f")
  as_mc mv -f "$f.new" "$f"
done
ok "jar を差し替え (${#STAGED[@]} 件。旧版は *.bak に保持)"

set_env_var MC_VERSION "$TARGET_VERSION"
set_env_var JAVA_BIN "$NEW_JAVA_BIN"
set_env_var JVM_FLAGS "$NEW_JVM_FLAGS"
ok "環境ファイルを更新 (MC_VERSION=$TARGET_VERSION)"

# ---------------------------------------------------------------------------
# 5. 起動 & 確認
# ---------------------------------------------------------------------------
step "起動 & 確認"
_inode="$(file_inode "$MC_DIR/logs/latest.log")"
systemctl start "$SERVICE_NAME"
log "起動完了 (Done) を待っています..."
if wait_log_marker "$MC_DIR/logs/latest.log" "$_inode" 'Done \(' 900; then
  ok "サーバー起動完了"
elif [ "$VERSION_CHANGED" = true ]; then
  # world 変換が走った可能性があるため、旧 jar への自動ロールバックはしない。
  trap - EXIT; rm -f "$ENV_BACKUP"
  die "起動を確認できませんでした。MC バージョン変更後のため自動ロールバックはしません。ログを確認し、必要なら backups/ から復元してください: $MC_DIR/logs/latest.log"
else
  die "起動を確認できませんでした。"
fi

trap - EXIT
rm -f "$ENV_BACKUP"
printf '\n\033[1;32m✓ 更新完了\033[0m  (所要時間 %s)\n  Paper %s build #%s\n  ログ: %s\n\n' \
  "$(_elapsed)" "$TARGET_VERSION" "$PAPER_BUILD" "$MC_DIR/logs/latest.log"
