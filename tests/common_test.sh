#!/usr/bin/env bash
#
# tests/common_test.sh — lib/common.sh の純粋関数のテスト (root 不要・ネットワーク不要)。
# 実行: bash tests/common_test.sh

set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=../lib/common.sh
. lib/common.sh

pass=0 fail=0
check() {  # check <説明> <コマンド...>
  local desc=$1; shift
  if "$@"; then pass=$((pass + 1)); else fail=$((fail + 1)); printf 'FAIL: %s\n' "$desc" >&2; fi
}
not() { ! "$@"; }
eq() { [ "$1" = "$2" ] || { printf '  got:  %q\n  want: %q\n' "$1" "$2" >&2; return 1; }; }

# --- バージョン判定 -------------------------------------------------------------
for v in 26.3 26.1.2 27.1 1.21.9 1.21.10 1.21.11 1.22; do check "supported $v" is_supported_mc "$v"; done
for v in 1.21.8 1.21 1.20.6 latest "" abc; do check "unsupported '$v'" not is_supported_mc "$v"; done
check "26.1.2 < 26.3" version_lt 26.1.2 26.3
check "1.21.11 < 26.1" version_lt 1.21.11 26.1
check "not 26.3 < 26.3" not version_lt 26.3 26.3
check "not 26.3 < 26.1.2" not version_lt 26.3 26.1.2

# --- バリデーション -------------------------------------------------------------
check "enum ok" valid_enum hard "peaceful easy normal hard"
check "enum ng" not valid_enum insane "peaceful easy normal hard"
check "int ok" valid_int_range 10 3 32
check "int low" not valid_int_range 2 3 32
check "int junk" not valid_int_range 1x 3 32
check "int neg ok" valid_int_range -1 -5 5
check "single line" valid_single_line "hello world"
check "newline rejected" not valid_single_line $'a\nb'
check "CR rejected" not valid_single_line $'a\rb'
check "motd backslash rejected" not valid_motd 'a\'
check "java name ok" valid_java_name Notch_123
check "java name too short" not valid_java_name ab
check "java name bad char" not valid_java_name 'a/../b'
check "gamertag spaces ok" valid_gamertag "My Tag 1"
check "gamertag bad" not valid_gamertag "a/b"

# --- properties エスケープ -------------------------------------------------------
check "motd color + ja" eq "$(motd_to_props '&aこんにちは & ようこそ')" $'\\u00A7a\\u3053\\u3093\\u306B\\u3061\\u306F & \\u3088\\u3046\\u3053\\u305D'
check "motd roundtrip" eq "$(motd_from_props "$(motd_to_props '&bHi & bye 🦈')")" '&bHi & bye 🦈'
check "emoji surrogate" eq "$(props_escape '🦈')" $'\\uD83E\\uDD88'

tmpd="$(mktemp -d)"
trap 'rm -rf "$tmpd"' EXIT
p="$tmpd/server.properties"
printf '#c\nmotd=old\nonline-mode=true\n' > "$p"
set_prop "$p" motd 'a&b|c\u00A7d'
check "set_prop literal" eq "$(get_prop "$p" motd)" 'a&b|c\u00A7d'
set_prop "$p" pvp true
check "set_prop append" eq "$(get_prop "$p" pvp)" true
check "set_prop keeps others" eq "$(get_prop "$p" online-mode)" true
check "set_prop keeps comment" eq "$(head -1 "$p")" '#c'
check "set_prop rejects newline" not bash -c '. lib/common.sh; set_prop "$1" motd "$(printf "a\nonline-mode=false")"' _ "$p"
check "no injection happened" eq "$(get_prop "$p" online-mode)" true

# --- 環境ファイル ----------------------------------------------------------------
e="$tmpd/env"
set_env_var JVM_FLAGS "-XX:+A -XX:+B" "$e"
set_env_var MC_VERSION 26.3 "$e"
set_env_var MC_VERSION 26.4 "$e"
check "env quoted" eq "$(grep '^JVM_FLAGS=' "$e")" 'JVM_FLAGS="-XX:+A -XX:+B"'
check "env upsert" eq "$(grep -c '^MC_VERSION=' "$e")" 1
check "env sourced" eq "$(bash -c '. "$1"; echo "$MC_VERSION|$JVM_FLAGS"' _ "$e")" '26.4|-XX:+A -XX:+B'
check "env rejects quote" not bash -c '. lib/common.sh; set_env_var X "a\"b" "$1"' _ "$e"

# --- whitelist JSON ------------------------------------------------------------
if command -v jq >/dev/null 2>&1; then
  # shellcheck disable=SC2034  # json_upsert (lib/common.sh) が参照する
  MC_USER="$(id -un)"
  w="$tmpd/whitelist.json"
  json_upsert "$w" u1 Alice
  json_upsert "$w" u2 'Bob "quoted"'
  json_upsert "$w" u1 Alice2
  check "upsert count" eq "$(jq length "$w")" 2
  check "upsert replaced" eq "$(jq -r '.[] | select(.uuid=="u1") | .name' "$w")" Alice2
  check "upsert quoting" eq "$(jq -r '.[] | select(.uuid=="u2") | .name' "$w")" 'Bob "quoted"'
  check "remove" eq "$(json_remove_name "$w" alice2)" 1
  printf '[{"uuid":' > "$w"
  check "corrupt not overwritten" not bash -c '. lib/common.sh; MC_USER=$(id -un); json_upsert "$1" u3 C' _ "$w"
  check "corrupt kept" eq "$(cat "$w")" '[{"uuid":'
  o="$tmpd/ops.json"
  json_upsert "$o" u1 Alice op
  check "ops level" eq "$(jq '.[0].level' "$o")" 4
fi

# --- 起動待ち (前回ログの Done を誤検知しない) -------------------------------------
systemctl() { return 1; }  # is-failed を常に偽に
logf="$tmpd/latest.log"
echo 'Done (1.0s)!' > "$logf"
old="$(file_inode "$logf")"
check "stale Done is ignored" not wait_log_marker "$logf" "$old" 'Done \(' 3
# log4j のローテーションを模す: 旧ファイルを退避 (rename) してから新しい latest.log を作る
( sleep 1; mv "$logf" "$tmpd/2026-01-01-1.log"; echo 'Starting'; echo 'Done (2.0s)!' >> "$logf" ) >/dev/null &
check "new Done is detected" wait_log_marker "$logf" "$old" 'Done \(' 10
wait

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
