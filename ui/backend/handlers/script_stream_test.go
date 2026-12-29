package handlers

import (
	"strings"
	"testing"
)

// A script that prints one line longer than bufio.Scanner's default 64 KiB
// limit (kubectl's "error when applying patch" dumps a whole CRD) must not
// stop the reader: before, Scan() gave up, the pipe closed, and bash died of
// SIGPIPE ("signal: broken pipe") halfway through the Istio install.
func TestRunScriptWithStreamSurvivesLongLine(t *testing.T) {
	deploy.resetForNewRun()
	err := runScriptWithStream(`head -c 300000 /dev/zero | tr '\0' x; echo; echo after-long-line`)
	if err != nil {
		t.Fatalf("script failed: %v", err)
	}
	deploy.mu.Lock()
	logs := append([]LogEntry(nil), deploy.logs...)
	deploy.mu.Unlock()

	var sawAfter bool
	for _, l := range logs {
		if len(l.Message) > maxStreamLine+len(truncatedSuffix) {
			t.Errorf("log line not truncated: %d bytes", len(l.Message))
		}
		if l.Message == "after-long-line" {
			sawAfter = true
		}
	}
	if !sawAfter {
		t.Errorf("output after the long line was lost; got %d entries", len(logs))
	}
	if !strings.HasSuffix(logs[0].Message, truncatedSuffix) {
		t.Errorf("long line should end with %q", truncatedSuffix)
	}
}
