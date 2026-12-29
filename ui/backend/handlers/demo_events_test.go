package handlers

import (
	"bufio"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

type demoFixture struct {
	t     *testing.T
	file  string
	alive atomic.Bool
	srv   *httptest.Server
}

func newDemoFixture(t *testing.T) *demoFixture {
	t.Helper()
	dir := t.TempDir()
	t.Setenv("DEMO_EVENTS_DIR", dir)
	f := &demoFixture{t: t, file: filepath.Join(dir, "mesh-switch.jsonl")}
	f.alive.Store(true)
	oldAlive, oldPoll := demoPidAlive, demoPollInterval
	demoPidAlive = func(int, string) bool { return f.alive.Load() }
	demoPollInterval = 10 * time.Millisecond
	f.srv = httptest.NewServer(http.HandlerFunc(HandleDemoEvents))
	t.Cleanup(func() {
		f.srv.CloseClientConnections()
		f.srv.Close()
		demoPidAlive, demoPollInterval = oldAlive, oldPoll
	})
	return f
}

// newRun replaces the file the way demo-events.sh does: rename into place.
func (f *demoFixture) newRun(lines string) {
	f.t.Helper()
	tmp := f.file + ".new"
	if err := os.WriteFile(tmp, []byte(lines), 0o644); err != nil {
		f.t.Fatal(err)
	}
	if err := os.Rename(tmp, f.file); err != nil {
		f.t.Fatal(err)
	}
}

func (f *demoFixture) append(s string) {
	f.t.Helper()
	h, err := os.OpenFile(f.file, os.O_APPEND|os.O_WRONLY, 0)
	if err != nil {
		f.t.Fatal(err)
	}
	defer h.Close()
	if _, err := h.WriteString(s); err != nil {
		f.t.Fatal(err)
	}
}

// open connects and returns a channel of "type" or "type:n" / "end:result".
func (f *demoFixture) open() <-chan string {
	f.t.Helper()
	res, err := http.Get(f.srv.URL + "/api/v1/demos/mesh-switch/events")
	if err != nil {
		f.t.Fatal(err)
	}
	f.t.Cleanup(func() { res.Body.Close() })
	ch := make(chan string, 100)
	go func() {
		sc := bufio.NewScanner(res.Body)
		for sc.Scan() {
			raw, ok := strings.CutPrefix(sc.Text(), "data: ")
			if !ok {
				continue
			}
			var e struct {
				Type, Result string
				N            int
			}
			_ = json.Unmarshal([]byte(raw), &e)
			switch {
			case e.Result != "":
				ch <- e.Type + ":" + e.Result
			case e.N != 0:
				ch <- fmt.Sprintf("%s:%d", e.Type, e.N)
			default:
				ch <- e.Type
			}
		}
	}()
	return ch
}

func expect(t *testing.T, ch <-chan string, want ...string) {
	t.Helper()
	for _, w := range want {
		select {
		case got := <-ch:
			if got != w {
				t.Fatalf("got event %q, want %q", got, w)
			}
		case <-time.After(2 * time.Second):
			t.Fatalf("timed out waiting for %q", w)
		}
	}
}

func expectQuiet(t *testing.T, ch <-chan string) {
	t.Helper()
	select {
	case got := <-ch:
		t.Fatalf("unexpected event %q", got)
	case <-time.After(150 * time.Millisecond):
	}
}

const demoStart = `{"type":"start","t":1,"pid":4242}` + "\n"

func TestDemoEventsReplayAndFollow(t *testing.T) {
	f := newDemoFixture(t)
	f.newRun(demoStart + `{"type":"step","n":1}` + "\n")
	ch := f.open()
	expect(t, ch, "start", "step:1")
	f.append(`{"type":"step",`)
	expectQuiet(t, ch) // half a line is not an event
	f.append(`"n":2}` + "\n")
	expect(t, ch, "step:2")
}

func TestDemoEventsIdleThenNewRuns(t *testing.T) {
	f := newDemoFixture(t)
	ch := f.open()
	expect(t, ch, "idle")
	expectQuiet(t, ch)
	f.newRun(demoStart + `{"type":"step","n":1}` + "\n")
	expect(t, ch, "start", "step:1")
	// Same length as before: only the file's identity shows it is a new run.
	f.newRun(demoStart + `{"type":"step","n":7}` + "\n")
	expect(t, ch, "start", "step:7")
}

func TestDemoEventsInterruptedOnce(t *testing.T) {
	f := newDemoFixture(t)
	f.newRun(demoStart)
	ch := f.open()
	expect(t, ch, "start")
	f.alive.Store(false)
	expect(t, ch, "end:interrupted")
	expectQuiet(t, ch)
}

func TestDemoEventsFinishedRunIsNotInterrupted(t *testing.T) {
	f := newDemoFixture(t)
	f.alive.Store(false)
	f.newRun(demoStart + `{"type":"end","result":"PASS"}` + "\n")
	ch := f.open()
	expect(t, ch, "start", "end:PASS")
	expectQuiet(t, ch)
}

func TestDemoEventsRejects(t *testing.T) {
	newDemoFixture(t)
	for _, c := range []struct {
		method, path string
		code         int
	}{
		{"GET", "/api/v1/demos/nope/events", 404},
		{"GET", "/api/v1/demos/../mesh-switch/events", 404},
		{"GET", "/api/v1/demos/mesh-switch", 404},
		{"POST", "/api/v1/demos/mesh-switch/events", 405},
	} {
		rec := httptest.NewRecorder()
		HandleDemoEvents(rec, httptest.NewRequest(c.method, c.path, nil))
		if rec.Code != c.code {
			t.Errorf("%s %s: got %d, want %d", c.method, c.path, rec.Code, c.code)
		}
	}
}

func TestDemoRunning(t *testing.T) {
	f := newDemoFixture(t)
	if demoRunning("mesh-switch") {
		t.Error("no file: should not be running")
	}
	f.newRun(demoStart)
	if !demoRunning("mesh-switch") {
		t.Error("started, pid alive: should be running")
	}
	f.alive.Store(false)
	if demoRunning("mesh-switch") {
		t.Error("pid gone: should not be running")
	}
	f.alive.Store(true)
	f.append(`{"type":"end","result":"FAIL"}` + "\n")
	if demoRunning("mesh-switch") {
		t.Error("ended: should not be running")
	}
}

func TestFailoverRefusedDuringMeshDemo(t *testing.T) {
	f := newDemoFixture(t)
	f.newRun(demoStart)
	rec := httptest.NewRecorder()
	HandleIstioFailover(rec, httptest.NewRequest("POST", "/api/v1/istio/failover", nil))
	if rec.Code != http.StatusConflict {
		t.Fatalf("got %d, want 409", rec.Code)
	}
}

// The real check must not mistake a reused pid for the demo script.
func TestDemoPidAliveChecksTheScript(t *testing.T) {
	if demoPidAlive(os.Getpid(), "mesh-switch") {
		t.Error("the test process is not the demo script")
	}
}
