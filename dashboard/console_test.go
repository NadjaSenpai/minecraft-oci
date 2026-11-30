package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestValidConsoleCommand(t *testing.T) {
	for _, c := range []string{"list", "say hello world", "whitelist add Foo", "C-c"} {
		if !validConsoleCommand(c) {
			t.Errorf("%q should be valid (sent literally with -l)", c)
		}
	}
	for _, c := range []string{"", "   ", "say a\nstop", "say \x03", "-t other", "say\r"} {
		if validConsoleCommand(c) {
			t.Errorf("%q should be rejected", c)
		}
	}
}

func TestReadBacklog(t *testing.T) {
	p := filepath.Join(t.TempDir(), "latest.log")
	var b strings.Builder
	for i := 0; i < 5000; i++ {
		fmt.Fprintf(&b, "[00:00:00 INFO]: line %04d padding padding padding\n", i)
	}
	b.WriteString("[00:00:00 INFO]: partial") // 改行なし (書き込み途中)
	if err := os.WriteFile(p, []byte(b.String()), 0o644); err != nil {
		t.Fatal(err)
	}
	lines, fi, off, err := readBacklog(p)
	if err != nil {
		t.Fatal(err)
	}
	if len(lines) != backlogLines {
		t.Fatalf("got %d lines", len(lines))
	}
	if !strings.Contains(lines[len(lines)-1], "line 4999") {
		t.Fatalf("last line = %q", lines[len(lines)-1])
	}
	if want := fi.Size() - int64(len("[00:00:00 INFO]: partial")); off != want {
		t.Fatalf("offset = %d, want %d (partial line must be re-read later)", off, want)
	}

	small := filepath.Join(t.TempDir(), "small.log")
	_ = os.WriteFile(small, []byte("a\nb\n"), 0o644)
	lines, _, off, _ = readBacklog(small)
	if len(lines) != 2 || off != 4 {
		t.Fatalf("small: lines=%v off=%d", lines, off)
	}
}
