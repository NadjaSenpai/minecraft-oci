package main

// server.properties / whitelist.json の読み書き。
// - 読み→変更→書きはミューテックスで直列化 (同時リクエストで更新が消えないように)
// - 書き込みは一時ファイル + rename でアトミックに (途中失敗でファイルを壊さない)
// - whitelist.json が壊れていたら上書きせずエラー (全員消える事故を防ぐ)

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"unicode"
	"unicode/utf16"
)

var fileMu sync.Mutex

func propsPath() string     { return filepath.Join(cfg.MCDir, "server.properties") }
func whitelistPath() string { return filepath.Join(cfg.MCDir, "whitelist.json") }

// writeFileAtomic は同じディレクトリの一時ファイルに書いてから rename する。
func writeFileAtomic(path string, data []byte, perm os.FileMode) error {
	f, err := os.CreateTemp(filepath.Dir(path), "."+filepath.Base(path)+".tmp-*")
	if err != nil {
		return err
	}
	tmp := f.Name()
	defer os.Remove(tmp) // rename 成功後は no-op
	if _, err := f.Write(data); err != nil {
		f.Close()
		return err
	}
	if err := f.Sync(); err != nil {
		f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	if err := os.Chmod(tmp, perm); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// --- server.properties --------------------------------------------------------

func parseProps(data []byte) map[string]string {
	m := map[string]string{}
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimRight(line, "\r")
		if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, "!") {
			continue
		}
		if i := strings.IndexByte(line, '='); i >= 0 {
			m[line[:i]] = line[i+1:]
		}
	}
	return m
}

func readProps() map[string]string {
	data, err := os.ReadFile(propsPath())
	if err != nil {
		return map[string]string{}
	}
	return parseProps(data)
}

// setPropIn は data 中の key を value に置換 (無ければ追記) した内容を返す。
// value は properties エスケープ済みであること。
func setPropIn(data []byte, key, value string) ([]byte, error) {
	if strings.ContainsAny(value, "\r\n") {
		return nil, errors.New("value must be a single line")
	}
	lines := strings.Split(string(data), "\n")
	found := false
	for i, line := range lines {
		if strings.HasPrefix(line, key+"=") {
			lines[i] = key + "=" + value
			found = true
			break
		}
	}
	if !found {
		if n := len(lines); n > 0 && lines[n-1] == "" {
			lines[n-1] = key + "=" + value
			lines = append(lines, "")
		} else {
			lines = append(lines, key+"="+value)
		}
	}
	return []byte(strings.Join(lines, "\n")), nil
}

func setProp(key, value string) error {
	fileMu.Lock()
	defer fileMu.Unlock()
	path := propsPath()
	data, err := os.ReadFile(path)
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	out, err := setPropIn(data, key, value)
	if err != nil {
		return err
	}
	return writeFileAtomic(path, out, 0o644)
}

// propsEscape は非 ASCII を \uXXXX (UTF-16、サロゲートペア対応) にする。
// Java の Properties はファイルの文字コードに関係なくこの表記を解釈する。
func propsEscape(s string) string {
	var b strings.Builder
	for _, r := range s {
		if r < 0x80 {
			b.WriteRune(r)
			continue
		}
		for _, u := range utf16.Encode([]rune{r}) {
			fmt.Fprintf(&b, `\u%04X`, u)
		}
	}
	return b.String()
}

// propsUnescape は \uXXXX を文字に戻す (表示用)。
func propsUnescape(s string) string {
	var b strings.Builder
	var units []uint16
	flush := func() {
		if len(units) > 0 {
			b.WriteString(string(utf16.Decode(units)))
			units = units[:0]
		}
	}
	for i := 0; i < len(s); {
		if i+6 <= len(s) && s[i] == '\\' && s[i+1] == 'u' {
			if v, err := strconv.ParseUint(s[i+2:i+6], 16, 16); err == nil {
				units = append(units, uint16(v))
				i += 6
				continue
			}
		}
		flush()
		b.WriteByte(s[i])
		i++
	}
	flush()
	return b.String()
}

var colorCodeRe = regexp.MustCompile(`&([0-9a-fk-orA-FK-OR])`)

// motdToProps は &<色/書式コード> を § にして properties エスケープする。
// "Tom & Jerry" のような単独の & は残す。
func motdToProps(v string) string { return propsEscape(colorCodeRe.ReplaceAllString(v, "§$1")) }

// motdFromProps は表示用に § を & に戻す。
func motdFromProps(v string) string { return strings.ReplaceAll(propsUnescape(v), "§", "&") }

// --- whitelist.json -----------------------------------------------------------

type wlEntry struct {
	UUID string `json:"uuid"`
	Name string `json:"name"`
}

func readWhitelist() ([]wlEntry, error) {
	entries := []wlEntry{}
	data, err := os.ReadFile(whitelistPath())
	if errors.Is(err, fs.ErrNotExist) {
		return entries, nil
	}
	if err != nil {
		return nil, err
	}
	if len(bytes.TrimSpace(data)) == 0 {
		return entries, nil
	}
	if err := json.Unmarshal(data, &entries); err != nil {
		return nil, fmt.Errorf("whitelist.json が JSON として読めません (上書きを避けるため中断): %w", err)
	}
	return entries, nil
}

// updateWhitelist はロック下で読み→fn で変更→アトミック書き込みを行う。
func updateWhitelist(fn func([]wlEntry) []wlEntry) error {
	fileMu.Lock()
	defer fileMu.Unlock()
	cur, err := readWhitelist()
	if err != nil {
		return err
	}
	data, err := json.MarshalIndent(fn(cur), "", "  ")
	if err != nil {
		return err
	}
	return writeFileAtomic(whitelistPath(), append(data, '\n'), 0o644)
}

// floodgateName は Floodgate が付ける表示名 (username-prefix + 空白を _ に置換)。
func floodgateName(gamertag string) string {
	prefix := "."
	if data, err := os.ReadFile(filepath.Join(cfg.MCDir, "plugins", "floodgate", "config.yml")); err == nil {
		for _, line := range strings.Split(string(data), "\n") {
			if rest, ok := strings.CutPrefix(line, "username-prefix:"); ok {
				prefix = strings.Trim(strings.TrimSpace(rest), `"'`)
				break
			}
		}
	}
	return prefix + strings.ReplaceAll(gamertag, " ", "_")
}

// --- validation ---------------------------------------------------------------

var (
	javaNameRe = regexp.MustCompile(`^[A-Za-z0-9_]{3,16}$`)
	gamertagRe = regexp.MustCompile(`^[A-Za-z0-9 ]{1,16}$`)
	uuidRe     = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)
)

// singleLine は改行・制御文字を含まない 1 行か (server.properties / コンソール注入対策)。
func singleLine(s string) bool {
	for _, r := range s {
		if unicode.IsControl(r) {
			return false
		}
	}
	return true
}

func validateValue(key, value string) error {
	switch key {
	case "difficulty":
		if !inSet(value, "peaceful", "easy", "normal", "hard") {
			return fmt.Errorf("difficulty must be peaceful/easy/normal/hard")
		}
	case "gamemode":
		if !inSet(value, "survival", "creative", "adventure", "spectator") {
			return fmt.Errorf("gamemode must be survival/creative/adventure/spectator")
		}
	case "max-players":
		if n, err := strconv.Atoi(value); err != nil || n < 0 {
			return fmt.Errorf("max-players must be an integer >= 0")
		}
	case "view-distance", "simulation-distance":
		if n, err := strconv.Atoi(value); err != nil || n < 3 || n > 32 {
			return fmt.Errorf("%s must be an integer 3..32", key)
		}
	case "pvp", "hardcore":
		if value != "true" && value != "false" {
			return fmt.Errorf("%s must be true or false", key)
		}
	case "motd":
		if !singleLine(value) || strings.Contains(value, `\`) || len(value) > 256 {
			return fmt.Errorf("motd must be a single line (max 256 bytes) without backslashes")
		}
	default:
		return fmt.Errorf("unknown key")
	}
	return nil
}
