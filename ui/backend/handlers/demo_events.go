package handlers

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Live view of the demos that are presented from a terminal. The scripts append
// JSON lines to <repo>/.demo-events/<demo>.jsonl (scripts/lib/demo-events.sh);
// this only reads them, so nothing here can start, stop or approve a demo.

// demoNames is the closed set of demos, and with it the files that can be read.
var demoNames = map[string]bool{"mesh-switch": true, "gpu-sre": true}

var demoPollInterval = 200 * time.Millisecond

// demoPidAlive reports whether pid is still this demo's script. The command
// line is checked because pids are reused.
var demoPidAlive = func(pid int, demo string) bool {
	cmdline, err := os.ReadFile(fmt.Sprintf("/proc/%d/cmdline", pid))
	return err == nil && bytes.Contains(cmdline, []byte("demo-"+demo+".sh"))
}

func demoEventsFile(demo string) string {
	dir := os.Getenv("DEMO_EVENTS_DIR")
	if dir == "" {
		dir = filepath.Join(claudeDir(), ".demo-events")
	}
	return filepath.Join(dir, demo+".jsonl")
}

// demoTail reads one run's file as it grows and tracks whether the run ended.
type demoTail struct {
	demo  string
	file  *os.File // kept open, so a replaced file always has another identity
	r     *bufio.Reader
	part  []byte // an unfinished last line
	pid   int
	ended bool
}

// reopen switches to the current file if it is not the one being read. It
// reports whether any run exists.
func (d *demoTail) reopen() bool {
	path := demoEventsFile(d.demo)
	now, err := os.Stat(path)
	if err != nil {
		return d.file != nil
	}
	if d.file != nil {
		if cur, err := d.file.Stat(); err == nil && os.SameFile(cur, now) {
			return true
		}
	}
	f, err := os.Open(path)
	if err != nil {
		return d.file != nil
	}
	d.close()
	*d = demoTail{demo: d.demo, file: f, r: bufio.NewReader(f)}
	return true
}

func (d *demoTail) close() {
	if d.file != nil {
		d.file.Close()
	}
}

// next returns the complete lines written since the last call.
func (d *demoTail) next() [][]byte {
	// Look before reading: a script that writes its end and exits in between
	// must not be taken for one that died.
	dead := d.pid != 0 && !d.ended && !demoPidAlive(d.pid, d.demo)
	var out [][]byte
	for {
		chunk, err := d.r.ReadBytes('\n')
		d.part = append(d.part, chunk...)
		if err != nil {
			if !errors.Is(err, io.EOF) {
				return out
			}
			break
		}
		line := bytes.TrimSpace(d.part)
		d.part = nil
		var e struct {
			Type string `json:"type"`
			Pid  int    `json:"pid"`
		}
		if json.Unmarshal(line, &e) != nil {
			continue
		}
		switch e.Type {
		case "start":
			d.pid = e.Pid
		case "end":
			d.ended = true
		}
		out = append(out, line)
	}
	if dead && !d.ended {
		d.ended = true
		out = append(out, []byte(`{"type":"end","result":"interrupted"}`))
	}
	return out
}

// demoRunning reports whether the demo's script is running right now.
func demoRunning(demo string) bool {
	d := &demoTail{demo: demo}
	defer d.close()
	if !d.reopen() {
		return false
	}
	d.next()
	return d.pid != 0 && !d.ended && demoPidAlive(d.pid, demo)
}

// HandleDemoEvents replays the latest run of a demo, then follows it (SSE).
// GET /api/v1/demos/{demo}/events
func HandleDemoEvents(w http.ResponseWriter, r *http.Request) {
	demo, ok := strings.CutSuffix(strings.TrimPrefix(r.URL.Path, "/api/v1/demos/"), "/events")
	if !ok || !demoNames[demo] {
		writeError(w, http.StatusNotFound, "unknown demo")
		return
	}
	if r.Method != http.MethodGet {
		writeError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	flusher, ok := startSSE(w)
	if !ok {
		writeError(w, http.StatusInternalServerError, "streaming unsupported")
		return
	}

	d := &demoTail{demo: demo}
	defer d.close()
	if !d.reopen() {
		fmt.Fprint(w, "data: {\"type\":\"idle\"}\n\n")
	}
	flusher.Flush()

	tick := time.NewTicker(demoPollInterval)
	defer tick.Stop()
	for {
		if d.reopen() {
			if lines := d.next(); len(lines) > 0 {
				for _, line := range lines {
					fmt.Fprintf(w, "data: %s\n\n", line)
				}
				flusher.Flush()
			}
		}
		select {
		case <-r.Context().Done():
			return
		case <-tick.C:
		}
	}
}
