package main

// コンソール: 出力は latest.log の SSE tail、入力は tmux send-keys。

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

// validConsoleCommand: 1 行・制御文字なし・先頭が '-' でない (tmux のオプション扱いを避ける)。
func validConsoleCommand(cmd string) bool {
	return strings.TrimSpace(cmd) != "" && singleLine(cmd) && !strings.HasPrefix(cmd, "-") && len(cmd) <= 1024
}

// tmuxSend はコンソールに 1 行送る。-l でキー名解釈を無効化する
// (無いと "C-c" や "Enter" などがキー入力として java に届き、サーバーが止まりうる)。
func tmuxSend(command string) error {
	if !validConsoleCommand(command) {
		return errors.New("command must be a single line without control characters")
	}
	if out, err := exec.Command("tmux", "-L", cfg.TmuxSocket, "send-keys", "-t", cfg.TmuxSession, "-l", command).CombinedOutput(); err != nil {
		return fmt.Errorf("tmux: %v: %s", err, strings.TrimSpace(string(out)))
	}
	return exec.Command("tmux", "-L", cfg.TmuxSocket, "send-keys", "-t", cfg.TmuxSession, "Enter").Run()
}

func serverRunning() bool {
	return exec.Command("tmux", "-L", cfg.TmuxSocket, "has-session", "-t", cfg.TmuxSession).Run() == nil
}

func handleConsoleSend(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Command string `json:"command"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		httpErr(w, 400, "bad request")
		return
	}
	cmd := strings.TrimPrefix(strings.TrimSpace(body.Command), "/")
	if !validConsoleCommand(cmd) {
		httpErr(w, 400, "command must be a single line without control characters")
		return
	}
	if !serverRunning() {
		httpErr(w, 409, "server is not running")
		return
	}
	if err := tmuxSend(cmd); err != nil {
		httpErr(w, 500, err.Error())
		return
	}
	logf("console by %s: %s", userOr(r), cmd)
	writeJSON(w, 200, map[string]any{"ok": true})
}

const (
	backlogLines = 200
	backlogBytes = 128 << 10
)

// readBacklog は末尾 backlogBytes だけ読み、最後の backlogLines 行と、その時点の
// ファイル情報・読み終わりオフセットを返す (巨大な latest.log を丸読みしない)。
func readBacklog(path string) (lines []string, fi os.FileInfo, offset int64, err error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, nil, 0, err
	}
	defer f.Close()
	if fi, err = f.Stat(); err != nil {
		return nil, nil, 0, err
	}
	start := fi.Size() - backlogBytes
	if start < 0 {
		start = 0
	}
	if _, err = f.Seek(start, io.SeekStart); err != nil {
		return nil, nil, 0, err
	}
	data, err := io.ReadAll(io.LimitReader(f, fi.Size()-start))
	if err != nil {
		return nil, nil, 0, err
	}
	if start > 0 { // 途中から読んだ最初の不完全な行を捨てる
		if i := bytes.IndexByte(data, '\n'); i >= 0 {
			data = data[i+1:]
		}
	}
	// 末尾の不完全な行は次回の tail で読む
	// data は (Size - len(data)) の位置から始まるので、完結行の終わり = その位置 + end
	end := bytes.LastIndexByte(data, '\n') + 1
	offset = fi.Size() - int64(len(data)) + int64(end)
	for _, l := range strings.Split(strings.TrimRight(string(data[:end]), "\n"), "\n") {
		if l != "" {
			lines = append(lines, l)
		}
	}
	if len(lines) > backlogLines {
		lines = lines[len(lines)-backlogLines:]
	}
	return lines, fi, offset, nil
}

func handleConsoleStream(w http.ResponseWriter, r *http.Request) {
	flusher, ok := w.(http.Flusher)
	if !ok {
		httpErr(w, 500, "streaming unsupported")
		return
	}
	h := w.Header()
	h.Set("Content-Type", "text/event-stream")
	h.Set("Cache-Control", "no-cache")
	h.Set("X-Accel-Buffering", "no")

	ctx := r.Context()
	logPath := filepath.Join(cfg.MCDir, "logs", "latest.log")

	send := func(line string) bool {
		if _, err := fmt.Fprintf(w, "data: %s\n\n", strings.ReplaceAll(line, "\r", "")); err != nil {
			return false
		}
		return true
	}

	var cur os.FileInfo
	var offset int64
	if lines, fi, off, err := readBacklog(logPath); err == nil {
		cur, offset = fi, off
		for _, l := range lines {
			if !send(l) {
				return
			}
		}
	}
	flusher.Flush()

	ticker := time.NewTicker(700 * time.Millisecond)
	defer ticker.Stop()
	idle := 0
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
		fi, err := os.Stat(logPath)
		if err != nil {
			continue
		}
		// 再起動時に log4j が latest.log を作り直す → 別ファイルなら先頭から
		if cur == nil || !os.SameFile(cur, fi) || fi.Size() < offset {
			cur, offset = fi, 0
		}
		if fi.Size() == offset {
			if idle++; idle >= 20 { // ~14 秒ごとにキープアライブ
				idle = 0
				if _, err := fmt.Fprint(w, ": ping\n\n"); err != nil {
					return
				}
				flusher.Flush()
			}
			continue
		}
		idle = 0
		f, err := os.Open(logPath)
		if err != nil {
			continue
		}
		if _, err := f.Seek(offset, io.SeekStart); err != nil {
			f.Close()
			continue
		}
		data, _ := io.ReadAll(io.LimitReader(f, 4<<20))
		f.Close()
		idx := bytes.LastIndexByte(data, '\n')
		if idx < 0 {
			continue // 行が完結するまで待つ
		}
		chunk := data[:idx+1]
		offset += int64(len(chunk))
		for _, l := range strings.Split(strings.TrimRight(string(chunk), "\n"), "\n") {
			if !send(l) {
				return
			}
		}
		flusher.Flush()
	}
}
