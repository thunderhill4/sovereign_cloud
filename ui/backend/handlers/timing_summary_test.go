package handlers

import (
	"strings"
	"testing"
	"time"
)

func TestTimingSummaryBuildBreakdown(t *testing.T) {
	start := time.Date(2026, 12, 19, 7, 0, 0, 0, time.UTC)
	at := func(s float64) time.Time { return start.Add(time.Duration(s * float64(time.Second))) }
	marks := map[string]time.Time{
		markApplied: at(1.57),
		markVMs:     at(5.01),
		markAPI:     at(5.34),
		markNodes:   at(9.99),
	}
	got := timingSummary(start, at(10.08), marks)
	want := []string{
		"⏱ Cluster ready in 8.4s (manifests applied → all nodes Ready)",
		"   VMs running +3.4s · API answering +3.8s · nodes Ready +8.4s (from apply)",
		"   Pre-flight checks 1.6s · total since Deploy clicked 10.1s",
	}
	if strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Fatalf("got:\n%s\nwant:\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
}

func TestTimingSummaryWithoutBuildFallsBackToTotal(t *testing.T) {
	// A standby claim never applies manifests, so there is no build to report.
	start := time.Now()
	got := timingSummary(start, start.Add(467*time.Millisecond), map[string]time.Time{})
	if len(got) != 1 || got[0] != "⏱ Total time: 467ms" {
		t.Fatalf("got %q", got)
	}
}

func TestAddLogElapsed(t *testing.T) {
	d := &deployManager{state: "idle"}
	d.resetForNewRun()
	d.startTime = time.Now().Add(-1500 * time.Millisecond)
	d.addLog("info", "x")
	if e := d.logs[0].Elapsed; e < 1.5 || e > 2 {
		t.Fatalf("elapsed = %v, want ~1.5", e)
	}
}
