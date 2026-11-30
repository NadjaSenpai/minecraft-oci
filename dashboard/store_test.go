package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func withTempMCDir(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	old := cfg
	cfg.MCDir = dir
	t.Cleanup(func() { cfg = old })
	return dir
}

func TestSetPropIn(t *testing.T) {
	in := []byte("#comment\nmotd=old\ndifficulty=easy\n")
	out, err := setPropIn(in, "motd", "new")
	if err != nil {
		t.Fatal(err)
	}
	if got := parseProps(out)["motd"]; got != "new" {
		t.Fatalf("motd = %q", got)
	}
	if !strings.HasPrefix(string(out), "#comment\n") {
		t.Fatalf("comment lost: %q", out)
	}
	out, _ = setPropIn(out, "pvp", "true")
	if got := parseProps(out)["pvp"]; got != "true" {
		t.Fatalf("append failed: %q", out)
	}
	if !strings.HasSuffix(string(out), "\n") {
		t.Fatalf("trailing newline lost: %q", out)
	}
}

func TestSetPropRejectsNewlineInjection(t *testing.T) {
	if _, err := setPropIn(nil, "motd", "hi\nonline-mode=false"); err == nil {
		t.Fatal("expected error for multi-line value")
	}
	if err := validateValue("motd", "hi\nonline-mode=false"); err == nil {
		t.Fatal("validateValue accepted newline")
	}
	if err := validateValue("motd", `line\`); err == nil {
		t.Fatal("validateValue accepted backslash (line continuation)")
	}
}

func TestSetPropAtomicAndPreservesOthers(t *testing.T) {
	dir := withTempMCDir(t)
	p := filepath.Join(dir, "server.properties")
	if err := os.WriteFile(p, []byte("online-mode=true\nmotd=a\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := setProp("motd", motdToProps("&aこんにちは & ようこそ")); err != nil {
		t.Fatal(err)
	}
	props := readProps()
	if props["online-mode"] != "true" {
		t.Fatalf("online-mode lost: %v", props)
	}
	want := "\\u00A7a\\u3053\\u3093\\u306B\\u3061\\u306F & \\u3088\\u3046\\u3053\\u305D"
	if props["motd"] != want {
		t.Fatalf("motd = %q, want %q", props["motd"], want)
	}
	if got := motdFromProps(props["motd"]); got != "&aこんにちは & ようこそ" {
		t.Fatalf("roundtrip = %q", got)
	}
	ents, _ := os.ReadDir(dir)
	if len(ents) != 1 {
		t.Fatalf("temp files left behind: %v", ents)
	}
}

func TestPropsEscapeSurrogates(t *testing.T) {
	s := "🦈"
	esc := propsEscape(s)
	if esc != "\\uD83E\\uDD88" {
		t.Fatalf("escape = %q", esc)
	}
	if propsUnescape(esc) != s {
		t.Fatalf("unescape = %q", propsUnescape(esc))
	}
}

func TestWhitelistCorruptIsNotOverwritten(t *testing.T) {
	dir := withTempMCDir(t)
	p := filepath.Join(dir, "whitelist.json")
	if err := os.WriteFile(p, []byte(`[{"uuid":"x","name":"a"},`), 0o644); err != nil {
		t.Fatal(err)
	}
	err := updateWhitelist(func(cur []wlEntry) []wlEntry { return append(cur, wlEntry{"y", "b"}) })
	if err == nil {
		t.Fatal("expected error on corrupt whitelist")
	}
	data, _ := os.ReadFile(p)
	if string(data) != `[{"uuid":"x","name":"a"},` {
		t.Fatalf("corrupt file was modified: %q", data)
	}
}

func TestWhitelistUpdate(t *testing.T) {
	withTempMCDir(t)
	add := func(u, n string) {
		t.Helper()
		if err := updateWhitelist(func(cur []wlEntry) []wlEntry { return append(cur, wlEntry{u, n}) }); err != nil {
			t.Fatal(err)
		}
	}
	add("u1", "a")
	add("u2", "b")
	list, err := readWhitelist()
	if err != nil || len(list) != 2 {
		t.Fatalf("list=%v err=%v", list, err)
	}
}

func TestFloodgateName(t *testing.T) {
	dir := withTempMCDir(t)
	if got := floodgateName("My Tag"); got != ".My_Tag" {
		t.Fatalf("default = %q", got)
	}
	cfgDir := filepath.Join(dir, "plugins", "floodgate")
	_ = os.MkdirAll(cfgDir, 0o755)
	_ = os.WriteFile(filepath.Join(cfgDir, "config.yml"), []byte("key-file-name: key.pem\nusername-prefix: \"*\"\n"), 0o644)
	if got := floodgateName("Tag"); got != "*Tag" {
		t.Fatalf("custom prefix = %q", got)
	}
}

func TestFloodgateUUID(t *testing.T) {
	if got := floodgateUUID(2535428489613946); got != "00000000-0000-0000-0009-01f5727a127a" {
		t.Fatalf("got %q", got)
	}
}

func TestValidateValue(t *testing.T) {
	ok := map[string]string{"difficulty": "hard", "gamemode": "creative", "max-players": "0",
		"view-distance": "32", "simulation-distance": "3", "pvp": "false", "hardcore": "true", "motd": "&bHello"}
	for k, v := range ok {
		if err := validateValue(k, v); err != nil {
			t.Errorf("%s=%s: %v", k, v, err)
		}
	}
	bad := map[string]string{"difficulty": "insane", "max-players": "-1", "view-distance": "2",
		"pvp": "yes", "online-mode": "false"}
	for k, v := range bad {
		if err := validateValue(k, v); err == nil {
			t.Errorf("%s=%s: expected error", k, v)
		}
	}
}

func TestLoadEnvFileQuotes(t *testing.T) {
	p := filepath.Join(t.TempDir(), "env")
	_ = os.WriteFile(p, []byte("# c\nMC_VERSION=\"26.3\"\nJVM_FLAGS=\"-XX:+A -XX:+B\"\nPLAIN=x\n"), 0o644)
	m := loadEnvFile(p)
	if m["MC_VERSION"] != "26.3" || m["JVM_FLAGS"] != "-XX:+A -XX:+B" || m["PLAIN"] != "x" {
		t.Fatalf("got %v", m)
	}
}
