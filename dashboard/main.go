// Command minecraft-dashboard is a thin web layer over the existing
// systemd + tmux + mc-* control plane. It runs as the `minecraft` user and is
// meant to sit behind Cloudflare Tunnel + Access (bind 127.0.0.1 only).
//
// It shells out to: tmux (console, owned by the minecraft user — no sudo),
// `sudo systemctl --no-block {start,stop,restart} minecraft` (the only privileged
// action), and /usr/local/bin/mc-backup. It edits server.properties /
// whitelist.json directly (the minecraft user owns them).
//
// Every request is checked against the Cloudflare Access JWT when
// CF_ACCESS_TEAM_DOMAIN / CF_ACCESS_AUD are set (see access.go).
package main

import (
	"context"
	"embed"
	"encoding/json"
	"fmt"
	"io/fs"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
)

//go:embed web
var webFS embed.FS

type Config struct {
	Listen      string
	MCDir       string
	MCUser      string
	MCVersion   string
	Service     string
	TmuxSocket  string
	TmuxSession string
}

var cfg Config

var httpClient = &http.Client{Timeout: 10 * time.Second}

var gameplayKeys = []string{
	"motd", "difficulty", "gamemode", "max-players",
	"pvp", "view-distance", "simulation-distance", "hardcore",
}

var backupRe = regexp.MustCompile(`^world-[0-9]{8}-[0-9]{6}\.tar\.gz$`)

func main() {
	env := loadEnvFile("/etc/default/minecraft")
	cfg = Config{
		Listen:      getenv("DASHBOARD_LISTEN", "127.0.0.1:8765"),
		MCDir:       firstNonEmpty(os.Getenv("MC_DIR"), env["MC_DIR"], "/opt/minecraft"),
		MCUser:      firstNonEmpty(os.Getenv("MC_USER"), env["MC_USER"], "minecraft"),
		MCVersion:   firstNonEmpty(env["MC_VERSION"], os.Getenv("MC_VERSION")),
		Service:     "minecraft",
		TmuxSocket:  "minecraft",
		TmuxSession: "minecraft",
	}

	var access *accessVerifier
	team, aud := os.Getenv("CF_ACCESS_TEAM_DOMAIN"), os.Getenv("CF_ACCESS_AUD")
	switch {
	case team != "" && aud != "":
		access = newAccessVerifier(team, aud)
		logf("Cloudflare Access verification enabled (issuer %s)", access.issuer)
	case os.Getenv("DASHBOARD_ALLOW_UNAUTHENTICATED") == "true":
		logf("WARNING: Cloudflare Access verification is DISABLED (DASHBOARD_ALLOW_UNAUTHENTICATED=true). Do not expose this dashboard.")
	default:
		fatal(fmt.Errorf("CF_ACCESS_TEAM_DOMAIN and CF_ACCESS_AUD must be set (or DASHBOARD_ALLOW_UNAUTHENTICATED=true for local-only use); see /etc/default/minecraft-dashboard"))
	}

	sub, err := fs.Sub(webFS, "web")
	if err != nil {
		fatal(err)
	}

	mux := http.NewServeMux()
	mux.HandleFunc("GET /api/status", handleStatus)
	mux.HandleFunc("GET /api/players", handlePlayers)
	mux.HandleFunc("POST /api/power/{action}", handlePower)
	mux.HandleFunc("GET /api/console/stream", handleConsoleStream)
	mux.HandleFunc("POST /api/console", handleConsoleSend)
	mux.HandleFunc("GET /api/config", handleConfigGet)
	mux.HandleFunc("POST /api/config", handleConfigSet)
	mux.HandleFunc("GET /api/whitelist", handleWhitelistGet)
	mux.HandleFunc("POST /api/whitelist", handleWhitelistAdd)
	mux.HandleFunc("DELETE /api/whitelist/{uuid}", handleWhitelistRemove)
	mux.HandleFunc("POST /api/backup", handleBackupRun)
	mux.HandleFunc("GET /api/backups", handleBackupList)
	mux.HandleFunc("GET /api/backups/{file}", handleBackupDownload)
	mux.HandleFunc("DELETE /api/backups/{file}", handleBackupDelete)
	mux.Handle("GET /", http.FileServer(http.FS(sub)))

	srv := &http.Server{
		Addr:              cfg.Listen,
		Handler:           securityHeaders(guard(access, mux)),
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       120 * time.Second,
		// WriteTimeout は SSE と大きなバックアップ DL のため設定しない
	}
	logf("minecraft-dashboard listening on %s (MC_DIR=%s user=%s version=%s)",
		cfg.Listen, cfg.MCDir, cfg.MCUser, cfg.MCVersion)
	if err := srv.ListenAndServe(); err != nil {
		fatal(err)
	}
}

func securityHeaders(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		h := w.Header()
		h.Set("X-Content-Type-Options", "nosniff")
		h.Set("X-Frame-Options", "DENY")
		h.Set("Referrer-Policy", "no-referrer")
		h.Set("Content-Security-Policy", "default-src 'self'; style-src 'self' 'unsafe-inline'; frame-ancestors 'none'")
		next.ServeHTTP(w, r)
	})
}

// --- status / power -------------------------------------------------------------

func handleStatus(w http.ResponseWriter, r *http.Request) {
	out, _ := exec.Command("systemctl", "is-active", cfg.Service).Output()
	state := strings.TrimSpace(string(out))
	writeJSON(w, 200, map[string]any{
		"running": state == "active",
		"state":   state,
		"version": mcVersion(),
		"user":    requestUser(r),
	})
}

func handlePlayers(w http.ResponseWriter, r *http.Request) {
	port := 25565
	if p, err := strconv.Atoi(readProps()["server-port"]); err == nil && p > 0 {
		port = p
	}
	online, max, names, err := slpPlayers("127.0.0.1", port)
	if err != nil {
		writeJSON(w, 200, map[string]any{"available": false, "online": 0, "max": 0, "players": []string{}})
		return
	}
	if names == nil {
		names = []string{}
	}
	writeJSON(w, 200, map[string]any{"available": true, "online": online, "max": max, "players": names})
}

// handlePower は --no-block で即座に返す (stop は最大 120 秒かかり、
// Cloudflare の約 100 秒タイムアウトに引っかかるため)。状態は /api/status で追う。
func handlePower(w http.ResponseWriter, r *http.Request) {
	action := r.PathValue("action")
	if !inSet(action, "start", "stop", "restart") {
		httpErr(w, 400, "invalid action")
		return
	}
	out, err := exec.Command("sudo", "-n", "/usr/bin/systemctl", "--no-block", action, cfg.Service).CombinedOutput()
	if err != nil {
		httpErr(w, 500, fmt.Sprintf("%v: %s", err, strings.TrimSpace(string(out))))
		return
	}
	logf("power %s by %s", action, userOr(r))
	writeJSON(w, 200, map[string]any{"ok": true, "action": action})
}

// --- config ---------------------------------------------------------------------

func handleConfigGet(w http.ResponseWriter, r *http.Request) {
	props := readProps()
	out := map[string]string{}
	for _, k := range gameplayKeys {
		switch k {
		case "pvp":
			out[k] = "" // ゲームルール (world に保存) のため properties からは読めない
		case "motd":
			out[k] = motdFromProps(props[k])
		default:
			out[k] = props[k]
		}
	}
	writeJSON(w, 200, map[string]any{"version": mcVersion(), "config": out})
}

func handleConfigSet(w http.ResponseWriter, r *http.Request) {
	var b struct {
		Key   string `json:"key"`
		Value string `json:"value"`
	}
	if err := json.NewDecoder(r.Body).Decode(&b); err != nil {
		httpErr(w, 400, "bad request")
		return
	}
	if !contains(gameplayKeys, b.Key) {
		httpErr(w, 400, "unknown or protected key")
		return
	}
	if err := validateValue(b.Key, b.Value); err != nil {
		httpErr(w, 400, err.Error())
		return
	}

	note := "restart required"
	var err error
	switch b.Key {
	case "pvp":
		if !serverRunning() {
			httpErr(w, 409, "pvp はゲームルールのため、サーバー起動中にのみ設定できます")
			return
		}
		err = tmuxSend("gamerule pvp " + b.Value)
		note = "gamerule sent (world-persisted)"
	case "difficulty", "gamemode":
		if err = setProp(b.Key, b.Value); err == nil && serverRunning() {
			cmd := "difficulty "
			if b.Key == "gamemode" {
				cmd = "defaultgamemode "
			}
			err = tmuxSend(cmd + b.Value)
			note = "applied live"
		}
	case "motd":
		err = setProp(b.Key, motdToProps(b.Value))
	default: // max-players, view-distance, simulation-distance, hardcore
		err = setProp(b.Key, b.Value)
	}
	if err != nil {
		httpErr(w, 500, err.Error())
		return
	}
	logf("config %s=%q by %s", b.Key, b.Value, userOr(r))
	writeJSON(w, 200, map[string]any{"ok": true, "key": b.Key, "note": note})
}

// --- whitelist ------------------------------------------------------------------

func handleWhitelistGet(w http.ResponseWriter, r *http.Request) {
	list, err := readWhitelist()
	if err != nil {
		httpErr(w, 500, err.Error())
		return
	}
	writeJSON(w, 200, list)
}

func handleWhitelistAdd(w http.ResponseWriter, r *http.Request) {
	var b struct {
		Name    string `json:"name"`
		Bedrock bool   `json:"bedrock"`
	}
	if err := json.NewDecoder(r.Body).Decode(&b); err != nil {
		httpErr(w, 400, "bad request")
		return
	}
	b.Name = strings.TrimSpace(b.Name)
	var uuid, entryName string
	var err error
	if b.Bedrock {
		if !gamertagRe.MatchString(b.Name) {
			httpErr(w, 400, "invalid gamertag")
			return
		}
		uuid, err = bedrockUUID(b.Name)
		entryName = floodgateName(b.Name)
	} else {
		if !javaNameRe.MatchString(b.Name) {
			httpErr(w, 400, "invalid Java name (3-16 chars: A-Z a-z 0-9 _)")
			return
		}
		uuid, err = javaUUID(b.Name)
		entryName = b.Name
	}
	if err != nil {
		httpErr(w, 400, err.Error())
		return
	}
	err = updateWhitelist(func(cur []wlEntry) []wlEntry {
		out := make([]wlEntry, 0, len(cur)+1)
		for _, e := range cur {
			if !strings.EqualFold(e.UUID, uuid) {
				out = append(out, e)
			}
		}
		return append(out, wlEntry{UUID: uuid, Name: entryName})
	})
	if err != nil {
		httpErr(w, 500, err.Error())
		return
	}
	reloaded := reloadWhitelist()
	logf("whitelist add %s (%s) by %s", entryName, uuid, userOr(r))
	writeJSON(w, 200, map[string]any{"ok": true, "uuid": uuid, "name": entryName, "reloaded": reloaded})
}

func handleWhitelistRemove(w http.ResponseWriter, r *http.Request) {
	uuid := r.PathValue("uuid")
	if !uuidRe.MatchString(uuid) {
		httpErr(w, 400, "invalid uuid")
		return
	}
	removed := false
	err := updateWhitelist(func(cur []wlEntry) []wlEntry {
		out := make([]wlEntry, 0, len(cur))
		for _, e := range cur {
			if strings.EqualFold(e.UUID, uuid) {
				removed = true
				continue
			}
			out = append(out, e)
		}
		return out
	})
	if err != nil {
		httpErr(w, 500, err.Error())
		return
	}
	if !removed {
		httpErr(w, 404, "not in whitelist")
		return
	}
	reloaded := reloadWhitelist()
	logf("whitelist remove %s by %s", uuid, userOr(r))
	writeJSON(w, 200, map[string]any{"ok": true, "reloaded": reloaded})
}

func reloadWhitelist() bool {
	if !serverRunning() {
		return false
	}
	return tmuxSend("whitelist reload") == nil
}

func javaUUID(name string) (string, error) {
	var resp struct {
		ID string `json:"id"`
	}
	if err := getJSON("https://api.mojang.com/users/profiles/minecraft/"+url.PathEscape(name), &resp); err != nil {
		return "", fmt.Errorf("could not resolve Java UUID for %q: %v", name, err)
	}
	if len(resp.ID) != 32 {
		return "", fmt.Errorf("could not resolve Java UUID for %q", name)
	}
	id := resp.ID
	return fmt.Sprintf("%s-%s-%s-%s-%s", id[0:8], id[8:12], id[12:16], id[16:20], id[20:32]), nil
}

func bedrockUUID(name string) (string, error) {
	var resp struct {
		XUID json.Number `json:"xuid"`
	}
	if err := getJSON("https://api.geysermc.org/v2/xbox/xuid/"+url.PathEscape(name), &resp); err != nil {
		return "", fmt.Errorf("could not resolve XUID for %q: %v", name, err)
	}
	xi, err := strconv.ParseUint(resp.XUID.String(), 10, 64)
	if err != nil {
		return "", fmt.Errorf("could not resolve XUID for %q", name)
	}
	return floodgateUUID(xi), nil
}

// floodgateUUID は Floodgate の new UUID(0, xuid) 表記。
func floodgateUUID(xuid uint64) string {
	hex := fmt.Sprintf("%016x", xuid)
	return fmt.Sprintf("00000000-0000-0000-%s-%s", hex[0:4], hex[4:16])
}

// --- backups --------------------------------------------------------------------

func handleBackupRun(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Minute)
	defer cancel()
	out, err := exec.CommandContext(ctx, "/usr/local/bin/mc-backup").CombinedOutput()
	if err != nil {
		httpErr(w, 500, fmt.Sprintf("%v: %s", err, strings.TrimSpace(string(out))))
		return
	}
	logf("backup by %s", userOr(r))
	writeJSON(w, 200, map[string]any{"ok": true, "output": string(out)})
}

func handleBackupList(w http.ResponseWriter, r *http.Request) {
	type item struct {
		Name     string `json:"name"`
		Size     int64  `json:"size"`
		Modified string `json:"modified"`
	}
	list := []item{}
	ents, _ := os.ReadDir(filepath.Join(cfg.MCDir, "backups"))
	for _, e := range ents {
		if e.IsDir() || !backupRe.MatchString(e.Name()) {
			continue
		}
		fi, err := e.Info()
		if err != nil {
			continue
		}
		list = append(list, item{e.Name(), fi.Size(), fi.ModTime().Format(time.RFC3339)})
	}
	sort.Slice(list, func(i, j int) bool { return list[i].Name > list[j].Name })
	writeJSON(w, 200, list)
}

func handleBackupDownload(w http.ResponseWriter, r *http.Request) {
	name := r.PathValue("file")
	if !backupRe.MatchString(name) {
		httpErr(w, 400, "invalid backup name")
		return
	}
	w.Header().Set("Content-Disposition", `attachment; filename="`+name+`"`)
	http.ServeFile(w, r, filepath.Join(cfg.MCDir, "backups", name))
}

func handleBackupDelete(w http.ResponseWriter, r *http.Request) {
	name := r.PathValue("file")
	if !backupRe.MatchString(name) {
		httpErr(w, 400, "invalid backup name")
		return
	}
	if err := os.Remove(filepath.Join(cfg.MCDir, "backups", name)); err != nil {
		httpErr(w, 404, err.Error())
		return
	}
	logf("backup delete %s by %s", name, userOr(r))
	writeJSON(w, 200, map[string]any{"ok": true})
}

// --- small utilities ------------------------------------------------------------

func getJSON(u string, v any) error {
	req, err := http.NewRequest(http.MethodGet, u, nil)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", "minecraft-oci-dashboard")
	resp, err := httpClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return fmt.Errorf("http %d", resp.StatusCode)
	}
	return json.NewDecoder(resp.Body).Decode(v)
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func httpErr(w http.ResponseWriter, code int, msg string) {
	writeJSON(w, code, map[string]any{"error": msg})
}

func inSet(v string, set ...string) bool { return contains(set, v) }

func contains(sl []string, v string) bool {
	for _, s := range sl {
		if s == v {
			return true
		}
	}
	return false
}

// loadEnvFile は KEY=value / KEY="value" 形式を読む。
func loadEnvFile(path string) map[string]string {
	m := map[string]string{}
	data, err := os.ReadFile(path)
	if err != nil {
		return m
	}
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if i := strings.IndexByte(line, '='); i >= 0 {
			v := strings.TrimSpace(line[i+1:])
			if len(v) >= 2 && (v[0] == '"' || v[0] == '\'') && v[len(v)-1] == v[0] {
				v = v[1 : len(v)-1]
			}
			m[strings.TrimSpace(line[:i])] = v
		}
	}
	return m
}

func getenv(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if v != "" {
			return v
		}
	}
	return ""
}

func userOr(r *http.Request) string {
	if u := requestUser(r); u != "" {
		return u
	}
	return "(unauthenticated)"
}

func logf(format string, args ...any) {
	fmt.Fprintf(os.Stderr, format+"\n", args...)
}

func fatal(err error) {
	fmt.Fprintln(os.Stderr, "fatal:", err)
	os.Exit(1)
}

// mcVersion は環境ファイルを毎回読む (update.sh が MC_VERSION を書き換えても追従するため)。
func mcVersion() string {
	return firstNonEmpty(loadEnvFile("/etc/default/minecraft")["MC_VERSION"], cfg.MCVersion)
}
