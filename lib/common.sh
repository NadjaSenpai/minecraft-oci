# shellcheck shell=bash
#
# lib/common.sh — minecraft-oci の各スクリプトが共有する関数群。
#
# setup.sh が /usr/local/lib/minecraft-oci/common.sh にインストールする。
# リポジトリ内から実行した場合はリポジトリの lib/common.sh を優先して読む。
# 呼び出し側は `set -euo pipefail` 前提。

# shellcheck disable=SC2034  # 以下の定数は source した側のスクリプトが使う
MCOCI_LIB_LOADED=1

# ---------------------------------------------------------------------------
# 定数・既定値
# ---------------------------------------------------------------------------
MCOCI_ENV_FILE="/etc/default/minecraft"
# shellcheck disable=SC2034
MCOCI_LIB_DIR="/usr/local/lib/minecraft-oci"
TMUX_SOCKET="minecraft"
TMUX_SESSION="minecraft"
SERVICE_NAME="minecraft"
PAPER_API="https://fill.papermc.io/v3/projects/paper"
GEYSER_API="https://download.geysermc.org/v2/projects"
HTTP_UA="minecraft-oci (+self-hosted)"
# 環境変数ファイル/API が取れないときのフォールバック (Paper 26.x の要件)。
# shellcheck disable=SC2034
FALLBACK_JAVA_MIN=25

# ---------------------------------------------------------------------------
# 出力
# ---------------------------------------------------------------------------
log()  { printf '  \033[1;32m•\033[0m %s\n' "$*"; }
ok()   { printf '  \033[1;32m✓\033[0m %s\n' "$*"; }
warn() { printf '  \033[1;33m! %s\033[0m\n' "$*" >&2; }
err()  { printf '\033[1;31m✗ %s\033[0m\n' "$*" >&2; }
die()  { printf '\n\033[1;31m✗ ERROR: %s\033[0m\n' "$*" >&2; exit 1; }

require_root() { [ "$(id -u)" -eq 0 ] || die "root で実行してください (sudo $(basename "$0") ...)"; }

# ---------------------------------------------------------------------------
# 環境ファイル (/etc/default/minecraft)
# ---------------------------------------------------------------------------
# 読み込み (存在すれば)。呼び出し側で上書きしたい値は事前に退避すること。
load_env() {
  if [ -r "$MCOCI_ENV_FILE" ]; then
    # shellcheck disable=SC1090
    . "$MCOCI_ENV_FILE"
  fi
  MC_USER="${MC_USER:-minecraft}"
  MC_DIR="${MC_DIR:-/opt/minecraft}"
}

# set_env_var <key> <value>: 環境ファイルに KEY="value" を upsert する。
# systemd EnvironmentFile / bash source / ダッシュボードの全てが読める形式で書く。
set_env_var() {
  local key=$1 val=$2 file="${3:-$MCOCI_ENV_FILE}" tmp
  case "$val" in *'"'*|*'$'*|*'`'*|*'\'*|*$'\n'*) die "環境ファイルに書けない文字を含む値です: $key";; esac
  tmp="$(mktemp)"
  if [ -f "$file" ]; then grep -v "^${key}=" "$file" > "$tmp" || true; fi
  printf '%s="%s"\n' "$key" "$val" >> "$tmp"
  install -m 0644 "$tmp" "$file"
  rm -f "$tmp"
}

# ---------------------------------------------------------------------------
# minecraft ユーザーとして実行 / tmux コンソール
# ---------------------------------------------------------------------------
# as_mc <cmd...>: 現在ユーザーが MC_USER ならそのまま、root なら sudo -u で実行。
as_mc() {
  if [ "$(id -un)" = "$MC_USER" ]; then "$@"; else sudo -u "$MC_USER" -- "$@"; fi
}

mc_tmux() { as_mc tmux -L "$TMUX_SOCKET" "$@"; }

server_running() { mc_tmux has-session -t "$TMUX_SESSION" 2>/dev/null; }

# console_send <command>: コンソールに 1 行送る。
# -l でキー名解釈を無効化する (無いと "C-c" 等がキー入力として java に届く)。
console_send() {
  local cmd=$1
  # 先頭 '-' は tmux のオプションと解釈されうるため拒否 (Minecraft コマンドで使うことはない)。
  { valid_single_line "$cmd" && [ -n "$cmd" ] && [ "${cmd#-}" = "$cmd" ]; } \
    || { err "コンソールに送れないコマンドです (空・改行/制御文字・先頭が '-')"; return 1; }
  mc_tmux send-keys -t "$TMUX_SESSION" -l "$cmd" && mc_tmux send-keys -t "$TMUX_SESSION" Enter
}

# ---------------------------------------------------------------------------
# バリデーション
# ---------------------------------------------------------------------------
valid_enum() {  # valid_enum <value> <allowed(空白区切り)>
  local v=$1 a
  for a in $2; do [ "$v" = "$a" ] && return 0; done
  return 1
}

valid_int_range() {  # valid_int_range <value> <min> <max>
  local v=$1 min=$2 max=$3
  [[ "$v" =~ ^-?[0-9]{1,10}$ ]] || return 1
  [ "$v" -ge "$min" ] && [ "$v" -le "$max" ]
}

valid_bool() { case "$1" in true|false) return 0;; *) return 1;; esac; }

# 改行・制御文字を含まない 1 行か (server.properties / コンソール注入対策)。
valid_single_line() { [[ "$1" != *[[:cntrl:]]* ]]; }

valid_java_name() { [[ "$1" =~ ^[A-Za-z0-9_]{3,16}$ ]]; }
# Xbox ゲーマータグ: 英数字と空白 (クラシックは最大15、新形式は接尾辞込みで長め)。
valid_gamertag() { [[ "$1" =~ ^[A-Za-z0-9\ ]{1,16}$ ]]; }

# motd: 1 行・バックスラッシュ無し (properties のエスケープ解釈を避ける)。
valid_motd() { valid_single_line "$1" && [[ "$1" != *'\'* ]]; }

# ---------------------------------------------------------------------------
# Minecraft バージョン
# ---------------------------------------------------------------------------
# サポート対象 (1.21.9 以上、または年次版 26.x 以降) か。
# pvp がゲームルールになった版以降のみを対象にする (それ以前は Paper もサポート終了)。
is_supported_mc() {
  local ver=$1 major rest minor patch
  major="${ver%%.*}"
  [[ "$major" =~ ^[0-9]+$ ]] || return 1
  [ "$major" -gt 21 ] && return 0
  [ "$major" -eq 1 ] || return 1
  rest="${ver#*.}"; minor="${rest%%.*}"
  [[ "$minor" =~ ^[0-9]+$ ]] || return 1
  [ "$minor" -gt 21 ] && return 0
  [ "$minor" -eq 21 ] || return 1
  [ "$rest" = "$minor" ] && return 1      # "1.21"
  patch="${rest#*.}"; patch="${patch%%[!0-9]*}"
  [ -n "$patch" ] && [ "$patch" -ge 9 ]
}

# version_lt <a> <b>: a < b なら真 (sort -V)。
version_lt() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" = "$1" ]; }

# ---------------------------------------------------------------------------
# server.properties
# ---------------------------------------------------------------------------
# props_escape <value>: properties 用に非 ASCII を \uXXXX に (UTF-16 サロゲート対応)。
props_escape() {
  printf '%s' "$1" | perl -CS -pe 's/([^\x00-\x7f])/my $c=ord($1); $c>0xFFFF ? do { $c-=0x10000; sprintf("\\u%04X\\u%04X",0xD800+($c>>10),0xDC00+($c&0x3FF)) } : sprintf("\\u%04X",$c)/ge'
}

# props_unescape <value>: \uXXXX を文字に戻す (表示用)。
props_unescape() {
  printf '%s' "$1" | perl -CS -pe 's/\\u([dD][89abAB][0-9a-fA-F]{2})\\u([dD][c-fC-F][0-9a-fA-F]{2})/chr(0x10000+((hex($1)-0xD800)<<10)+(hex($2)-0xDC00))/ge; s/\\u([0-9a-fA-F]{4})/chr(hex($1))/ge'
}

# motd_to_props <value>: &<色/書式コード> を § に変換してから properties エスケープ。
# "Tom & Jerry" のような単独の & は残す。
motd_to_props() {
  local v
  v="$(printf '%s' "$1" | perl -CS -pe 's/&([0-9a-fk-orA-FK-OR])/\x{00A7}$1/g')"
  props_escape "$v"
}

# motd_from_props <value>: 表示用に § を & に戻す。
motd_from_props() {
  props_unescape "$1" | perl -CS -pe 's/\x{00A7}/&/g'
}

get_prop() {  # get_prop <file> <key>
  [ -f "$1" ] || return 0
  sed -n "s|^${2}=||p" "$1" | head -1
}

# set_prop <file> <key> <value>: 既存値を置換、無ければ追記 (値は呼び出し側でエスケープ済み)。
set_prop() {
  local file=$1 key=$2 val=$3 tmp
  valid_single_line "$val" || die "server.properties に改行・制御文字は書けません ($key)"
  tmp="$(mktemp)"
  if [ -f "$file" ] && grep -q "^${key}=" "$file"; then
    KEY="$key" VAL="$val" awk 'BEGIN{k=ENVIRON["KEY"]"="} index($0,k)==1 && !d {print k ENVIRON["VAL"]; d=1; next} {print}' "$file" > "$tmp"
  else
    { [ -f "$file" ] && cat "$file"; printf '%s=%s\n' "$key" "$val"; } > "$tmp"
  fi
  cat "$tmp" > "$file"   # 所有者・パーミッションを保ったまま置換
  rm -f "$tmp"
}

# ---------------------------------------------------------------------------
# HTTP / PaperMC API
# ---------------------------------------------------------------------------
# PaperMC fill API の JSON を取得する。CDN が Content-Encoding: gzip を実体と不整合に
# 返すことがあるため、curl に展開させず生で取得し、gzip なら自前で展開する。
paper_meta() {  # paper_meta <url>
  local tmp; tmp="$(mktemp)"
  if ! curl -fsSL --retry 3 -A "$HTTP_UA" "$1" -o "$tmp"; then rm -f "$tmp"; return 1; fi
  if gzip -t "$tmp" 2>/dev/null; then gzip -dc "$tmp"; else cat "$tmp"; fi
  rm -f "$tmp"
}

# 全 MC バージョンを新しい順に調べ、latest build が STABLE な最初の版を返す。
resolve_latest_paper_version() {
  local versions_json v channel
  versions_json="$(paper_meta "$PAPER_API")" || return 1
  while IFS= read -r v; do
    case "$v" in *-*) continue ;; esac
    channel="$(paper_meta "$PAPER_API/versions/${v}/builds/latest" 2>/dev/null | jq -r '.channel // empty')" || continue
    if [ "$channel" = "STABLE" ]; then printf '%s' "$v"; return 0; fi
  done < <(printf '%s' "$versions_json" | jq -r '.versions | to_entries[] | .value[]')
  return 1
}

# paper_version_json <ver>: バージョン情報 (Java 要件・推奨フラグ・サポート状況)。
paper_version_json() { paper_meta "$PAPER_API/versions/$1"; }

# paper_java_min <version_json>
paper_java_min() { printf '%s' "$1" | jq -r '.version.java.version.minimum // empty'; }
# paper_jvm_flags <version_json>: 推奨フラグを空白区切りで。
paper_jvm_flags() { printf '%s' "$1" | jq -r '(.version.java.flags.recommended // []) | join(" ")'; }

# paper_build <ver>: "build<TAB>url<TAB>sha256" を返す。
paper_build() {
  paper_meta "$PAPER_API/versions/$1/builds/latest" \
    | jq -r '[.id, .downloads."server:default".url, .downloads."server:default".checksums.sha256] | map(tostring) | join("\t")'
}

# geyser_build <geyser|floodgate>: "build<TAB>url<TAB>sha256"
geyser_build() {
  local p=$1
  curl -fsSL --retry 3 -A "$HTTP_UA" "$GEYSER_API/$p/versions/latest/builds/latest" \
    | jq -r --arg api "$GEYSER_API" --arg p "$p" '
        [ (.version + "-b" + (.build | tostring)),
          ($api + "/" + $p + "/versions/" + .version + "/builds/" + (.build | tostring) + "/downloads/spigot"),
          (.downloads.spigot.sha256 // "") ] | join("\t")'
}

# download_verified <url> <dest> <sha256> <label>: MC_USER で dest.part に落とし、
# sha256 を検証してから dest へ rename する (途中失敗で本番ファイルを壊さない)。
download_verified() {
  local url=$1 dest=$2 sha=$3 label=$4 got
  log "ダウンロード: $label"
  as_mc curl -fL --retry 3 --progress-bar -A "$HTTP_UA" "$url" -o "$dest.part" || { rm -f "$dest.part"; return 1; }
  if [ -n "$sha" ] && [ "$sha" != "null" ]; then
    got="$(sha256sum "$dest.part" | cut -d' ' -f1)"
    if [ "$got" != "$sha" ]; then
      rm -f "$dest.part"
      err "sha256 不一致: $label (expected $sha, got $got)"
      return 1
    fi
  else
    warn "$label: チェックサムが API から取得できなかったため検証をスキップ"
  fi
  as_mc mv -f "$dest.part" "$dest"
}

sha256_of() { [ -f "$1" ] && sha256sum "$1" | cut -d' ' -f1; }

# ---------------------------------------------------------------------------
# Java (Eclipse Temurin)
# ---------------------------------------------------------------------------
find_temurin() { ls -d /usr/lib/jvm/temurin-"$1"-jdk-*/bin/java 2>/dev/null | head -1 || true; }

# ensure_temurin <major>: 未導入なら Adoptium リポジトリを登録して導入。java のパスを stdout へ。
ensure_temurin() {
  local v=$1 bin codename
  bin="$(find_temurin "$v")"
  if [ -z "$bin" ]; then
    if [ ! -f /etc/apt/sources.list.d/adoptium.list ]; then
      log "Adoptium リポジトリを登録..." >&2
      install -d -m 0755 /etc/apt/keyrings
      curl -fsSL https://packages.adoptium.net/artifactory/api/gpg/key/public \
        | gpg --dearmor --yes -o /etc/apt/keyrings/adoptium.gpg
      chmod a+r /etc/apt/keyrings/adoptium.gpg
      codename="$(. /etc/os-release && echo "${VERSION_CODENAME:-noble}")"
      echo "deb [signed-by=/etc/apt/keyrings/adoptium.gpg] https://packages.adoptium.net/artifactory/deb ${codename} main" \
        > /etc/apt/sources.list.d/adoptium.list
    fi
    log "temurin-${v}-jdk を導入..." >&2
    DEBIAN_FRONTEND=noninteractive apt-get update -qq >&2
    DEBIAN_FRONTEND=noninteractive apt-get install -y "temurin-${v}-jdk" >&2
    bin="$(find_temurin "$v")"
  fi
  [ -n "$bin" ] && [ -x "$bin" ] || return 1
  printf '%s' "$bin"
}

# ---------------------------------------------------------------------------
# 起動待ち
# ---------------------------------------------------------------------------
file_inode() { stat -c %i "$1" 2>/dev/null || echo none; }

# wait_log_marker <log> <起動前の inode> <マーカー正規表現> [タイムアウト秒]
# 起動前と inode が変わった (= log4j が latest.log をローテートした) 後のファイルで
# マーカーを待つ。前回起動分の "Done (" を誤検知しないため。
# systemd unit が failed になったら即失敗する。
wait_log_marker() {
  local logf=$1 old_inode=$2 marker=$3 timeout="${4:-600}" start el prog last_hb=0 cur
  start="$(date +%s)"
  while :; do
    el=$(( $(date +%s) - start ))
    cur="$(file_inode "$logf")"
    if [ "$cur" != none ] && [ "$cur" != "$old_inode" ]; then
      prog="$(grep -oE 'Preparing (spawn area|start region)[^0-9]*[0-9]+%' "$logf" 2>/dev/null | tail -1 || true)"
      if grep -qE "$marker" "$logf" 2>/dev/null; then printf '\r\033[K'; return 0; fi
    else
      prog=""
    fi
    if [ -t 1 ]; then printf '\r\033[K  \033[2m%s\033[0m  経過 %ds' "${prog:-起動処理中...}" "$el"; fi
    if [ $((el - last_hb)) -ge 30 ]; then
      [ -t 1 ] && printf '\n'
      log "${prog:-起動処理中...} (経過 ${el}s)"
      last_hb=$el
    fi
    if systemctl is-failed --quiet "$SERVICE_NAME" 2>/dev/null; then printf '\r\033[K'; return 1; fi
    [ "$el" -ge "$timeout" ] && { printf '\r\033[K'; return 1; }
    sleep 2
  done
}

# console_send_confirm <command> <確認用正規表現> [試行回数]
# 送信後、ログに確認パターンが新たに出るまで待つ。出なければ再送する。
# (26.x では Done 直後のコマンドが NPE で失敗することがあるため)
console_send_confirm() {
  local cmd=$1 pat=$2 tries="${3:-5}" logf="$MC_DIR/logs/latest.log" n i j
  for ((i = 1; i <= tries; i++)); do
    n="$(wc -l < "$logf" 2>/dev/null || echo 0)"
    console_send "$cmd" || return 1
    for ((j = 0; j < 10; j++)); do
      sleep 1
      if tail -n +"$((n + 1))" "$logf" 2>/dev/null | grep -qE "$pat"; then return 0; fi
    done
  done
  return 1
}

# ---------------------------------------------------------------------------
# プレイヤー解決 / whitelist・ops
# ---------------------------------------------------------------------------
java_uuid() {  # java_uuid <name> -> ハイフン付き UUID
  local id
  valid_java_name "$1" || return 1
  id="$(curl -fsSL --retry 2 -A "$HTTP_UA" "https://api.mojang.com/users/profiles/minecraft/$1" | jq -r '.id // empty')" || return 1
  [ "${#id}" -eq 32 ] || return 1
  printf '%s-%s-%s-%s-%s' "${id:0:8}" "${id:8:4}" "${id:12:4}" "${id:16:4}" "${id:20:12}"
}

bedrock_uuid() {  # bedrock_uuid <gamertag> -> Floodgate UUID (new UUID(0, xuid))
  local xuid hex enc
  valid_gamertag "$1" || return 1
  enc="${1// /%20}"
  xuid="$(curl -fsSL --retry 2 -A "$HTTP_UA" "https://api.geysermc.org/v2/xbox/xuid/$enc" | jq -r '.xuid // empty')" || return 1
  [[ "$xuid" =~ ^[0-9]+$ ]] || return 1
  hex="$(printf '%016x' "$xuid")"
  printf '00000000-0000-0000-%s-%s' "${hex:0:4}" "${hex:4:12}"
}

# Floodgate が付ける表示名 (prefix は config.yml の username-prefix、空白は _ に置換)。
floodgate_name() {
  local cfg="$MC_DIR/plugins/floodgate/config.yml" prefix="."
  if [ -f "$cfg" ]; then
    prefix="$(sed -n 's/^username-prefix:[[:space:]]*//p' "$cfg" | head -1 | tr -d "\"'")"
  fi
  printf '%s%s' "$prefix" "${1// /_}"
}

# json_upsert <file> <uuid> <name> [op]: uuid 一致を置換、無ければ追加。op 指定で ops.json 形式。
json_upsert() {
  local file=$1 uuid=$2 name=$3 op="${4:-}" tmp cur='[]'
  if [ -f "$file" ]; then
    jq -e 'type == "array"' "$file" >/dev/null 2>&1 \
      || die "$file が JSON 配列として読めません (破損?)。上書きを避けるため中断します。手動で確認してください。"
    cur="$(cat "$file")"
  fi
  tmp="$(mktemp)"
  printf '%s' "$cur" | jq --arg u "$uuid" --arg n "$name" --arg op "$op" '
    map(select(.uuid != $u)) +
    [ if $op == "" then {uuid: $u, name: $n}
      else {uuid: $u, name: $n, level: 4, bypassesPlayerLimit: false} end ]' > "$tmp"
  cat "$tmp" > "$file"
  rm -f "$tmp"
  chown "$MC_USER":"$MC_USER" "$file" 2>/dev/null || true
}

# json_remove_name <file> <name>: name 一致 (大文字小文字無視) のエントリを削除。削除件数を stdout へ。
json_remove_name() {
  local file=$1 name=$2 tmp before after
  [ -f "$file" ] || { echo 0; return 0; }
  tmp="$(mktemp)"
  before="$(jq 'length' "$file")" || die "$file が JSON として読めません"
  jq --arg n "$name" 'map(select((.name | ascii_downcase) != ($n | ascii_downcase)))' "$file" > "$tmp"
  after="$(jq 'length' "$tmp")"
  cat "$tmp" > "$file"; rm -f "$tmp"
  echo $((before - after))
}
