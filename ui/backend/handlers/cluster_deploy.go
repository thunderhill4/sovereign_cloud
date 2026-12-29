package handlers

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	k8sclient "kubeui/backend/k8s"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime/schema"
)

const targetClusterName = "target-cluster"
const targetLBIP = "172.18.255.215"

// imageVariant describes a golden image the user can pick.
// Image is the full containerDisk ref used as the {{IMAGE}} placeholder.
type imageVariant struct {
	Image string
	Label string
}

// The "warm" variant is the default fast-path: a golden image baked with fixed
// CAs + token so first boot skips --cluster-reset/cert-purge, combined with a
// parallel worker boot. Targets time-to-ready <40s. Selecting it switches the
// deploy to the warm template + secret-seed step (see runDeployment).
var imageVariants = map[string]imageVariant{
	// Hosted control plane (default, TARGET_CP_MODE=hosted): two agent VMs join
	// the resident k3s server pod. See hosted.go.
	hostedImageKey: {Image: "172.18.0.2:5000/ubuntu-noble-k3s:agent", Label: "Hosted control plane + 2 agent VMs (~9s)"},
	"warm":         {Image: "172.18.0.2:5000/ubuntu-noble-k3s:warm", Label: "Warm fast-path (~18s, VM control plane)"},
	"noble":        {Image: "172.18.0.2:5000/ubuntu-noble-k3s:preinit", Label: "Ubuntu Noble (pre-init)"},
	"minimal":      {Image: "172.18.0.2:5000/ubuntu-minimal-k3s:preinit", Label: "Ubuntu Minimal (pre-init)"},
}

// warmImageKey is the imageVariants key that triggers the warm fast-path.
const warmImageKey = "warm"

// profileSpec holds the CP/worker resource sizing for a named profile.
type profileSpec struct {
	CPCPU     string
	CPMem     string
	WorkerCPU string
	WorkerMem string
	Label     string
}

var profileSpecs = map[string]profileSpec{
	"lite": {CPCPU: "2", CPMem: "4Gi", WorkerCPU: "2", WorkerMem: "4Gi", Label: "Lite — CP: 2 CPU · 4Gi | Worker: 2 CPU · 4Gi"},
	"full": {CPCPU: "4", CPMem: "8Gi", WorkerCPU: "4", WorkerMem: "6Gi", Label: "Full — CP: 4 CPU · 8Gi | Worker: 4 CPU · 6Gi"},
}

var (
	capiClusterGVR = schema.GroupVersionResource{
		Group: "cluster.x-k8s.io", Version: "v1beta1", Resource: "clusters",
	}
	capiMachineGVR = schema.GroupVersionResource{
		Group: "cluster.x-k8s.io", Version: "v1beta1", Resource: "machines",
	}
)

// ── Operation tracking ────────────────────────────────────────────
// Tracks whether the current run is a "deploy" or "delete" operation.

var (
	opMu      sync.Mutex
	currentOp string // "deploy" | "delete" | ""
)

func setCurrentOp(op string) {
	opMu.Lock()
	defer opMu.Unlock()
	currentOp = op
}

func getCurrentOp() string {
	opMu.Lock()
	defer opMu.Unlock()
	return currentOp
}

// ── Log entry ────────────────────────────────────────────────────

type LogEntry struct {
	Type    string `json:"type"` // step | info | success | error | warn | done
	Message string `json:"message"`
	Time    string `json:"time"`
	// Elapsed is seconds since the run started (Deploy clicked), to the
	// millisecond, so the log reads as a timeline instead of wall-clock seconds.
	Elapsed float64 `json:"elapsed"`
}

// ── Deployment state ─────────────────────────────────────────────

type deployManager struct {
	mu        sync.Mutex
	state     string // idle | running | done | failed
	logs      []LogEntry
	subs      []chan LogEntry
	startTime time.Time
	// marks holds when each build milestone was reached (see mark), so finish
	// can report the build alone: apply → nodes Ready, apart from the
	// pre-flight checks that run before it.
	marks map[string]time.Time
}

// Build milestones recorded with deploy.mark.
const (
	markApplied = "applied" // cluster manifests applied: the build starts here
	markVMs     = "vms"     // every VMI Running
	markAPI     = "api"     // target API server answered `get nodes`
	markNodes   = "nodes"   // every expected Node Ready
)

var deploy = &deployManager{state: "idle"}

func (d *deployManager) getState() string {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.state
}

func (d *deployManager) resetForNewRun() {
	d.mu.Lock()
	defer d.mu.Unlock()
	// Signal stale subscribers to exit
	term := LogEntry{Type: "done", Message: "restarted"}
	for _, ch := range d.subs {
		select {
		case ch <- term:
		default:
		}
	}
	d.subs = nil
	d.logs = nil
	d.state = "running"
	d.startTime = time.Now()
	d.marks = map[string]time.Time{}
}

// mark records that a build milestone was reached now. The first call wins.
func (d *deployManager) mark(name string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.marks == nil {
		d.marks = map[string]time.Time{}
	}
	if _, ok := d.marks[name]; !ok {
		d.marks[name] = time.Now()
	}
}

func (d *deployManager) addLog(t, msg string) {
	now := time.Now()
	entry := LogEntry{Type: t, Message: msg, Time: now.Format("15:04:05")}
	d.mu.Lock()
	if !d.startTime.IsZero() {
		entry.Elapsed = roundSeconds(now.Sub(d.startTime))
	}
	d.logs = append(d.logs, entry)
	subs := make([]chan LogEntry, len(d.subs))
	copy(subs, d.subs)
	d.mu.Unlock()
	for _, ch := range subs {
		select {
		case ch <- entry:
		default:
		}
	}
}

func (d *deployManager) finish(state string) {
	if state == "done" {
		d.mu.Lock()
		lines := timingSummary(d.startTime, time.Now(), d.marks)
		d.mu.Unlock()
		for _, l := range lines {
			d.addLog("success", l)
		}
	}

	d.mu.Lock()
	d.state = state
	subs := make([]chan LogEntry, len(d.subs))
	copy(subs, d.subs)
	d.subs = nil
	d.mu.Unlock()

	term := LogEntry{Type: "done", Message: state, Time: time.Now().Format("15:04:05")}
	for _, ch := range subs {
		select {
		case ch <- term:
		default:
		}
	}
}

// roundSeconds returns d in seconds, rounded to the millisecond.
func roundSeconds(d time.Duration) float64 {
	return float64(d.Round(time.Millisecond)) / float64(time.Second)
}

// fmtSecs formats a duration as seconds with one decimal ("8.4s"), or as
// milliseconds under a second ("467ms"), where one decimal would hide it.
func fmtSecs(d time.Duration) string {
	if d < time.Second {
		return fmt.Sprintf("%dms", d.Milliseconds())
	}
	return fmt.Sprintf("%.1fs", d.Seconds())
}

// timingSummary is the closing ⏱ block of a finished run. When the build
// milestones exist it leads with the build alone (manifests applied → nodes
// Ready) and lists the pre-flight checks separately, so the headline is the
// cluster's time, not the dashboard's. Otherwise (e.g. a standby claim) it
// reports the total since the run started.
func timingSummary(start, end time.Time, marks map[string]time.Time) []string {
	total := end.Sub(start)
	applied, okA := marks[markApplied]
	nodes, okN := marks[markNodes]
	if !okA || !okN {
		return []string{"⏱ Total time: " + fmtSecs(total)}
	}
	lines := []string{fmt.Sprintf("⏱ Cluster ready in %s (manifests applied → all nodes Ready)", fmtSecs(nodes.Sub(applied)))}
	var parts []string
	for _, m := range []struct{ key, label string }{
		{markVMs, "VMs running"}, {markAPI, "API answering"}, {markNodes, "nodes Ready"},
	} {
		if t, ok := marks[m.key]; ok {
			parts = append(parts, fmt.Sprintf("%s +%s", m.label, fmtSecs(t.Sub(applied))))
		}
	}
	lines = append(lines, "   "+strings.Join(parts, " · ")+" (from apply)")
	lines = append(lines, fmt.Sprintf("   Pre-flight checks %s · total since Deploy clicked %s",
		fmtSecs(applied.Sub(start)), fmtSecs(total)))
	return lines
}

// logNodeReadyTimes logs, per target Node, when the cluster itself recorded it
// Ready (the Node's Ready condition lastTransitionTime), relative to apply.
// It is independent of this backend's 1s polling, at the API's 1s resolution.
func logNodeReadyTimes(kubeconfig string) {
	deploy.mu.Lock()
	applied, ok := deploy.marks[markApplied]
	deploy.mu.Unlock()
	if !ok {
		return
	}
	out := kubectlGet("--kubeconfig="+kubeconfig, "get", "nodes",
		"-o", "jsonpath={range .items[*]}{.metadata.name}={.status.conditions[?(@.type==\"Ready\")].lastTransitionTime}{\"\\n\"}{end}")
	for _, line := range strings.Split(out, "\n") {
		name, ts, found := strings.Cut(strings.TrimSpace(line), "=")
		if !found || name == "" {
			continue
		}
		t, err := time.Parse(time.RFC3339, ts)
		if err != nil {
			continue
		}
		// lastTransitionTime has whole seconds; apply is truncated to match so
		// the difference is not skewed by a fraction.
		deploy.addLog("info", fmt.Sprintf("  %s Ready at +%ds after apply (cluster's own record, 1s resolution)",
			name, int(t.Sub(applied.Truncate(time.Second)).Seconds())))
	}
}

// subscribe returns a channel pre-loaded with existing logs.
// If already done/failed, also sends the terminal entry so the reader exits.
func (d *deployManager) subscribe() chan LogEntry {
	ch := make(chan LogEntry, 512)
	d.mu.Lock()
	for _, l := range d.logs {
		ch <- l
	}
	if d.state == "done" || d.state == "failed" {
		ch <- LogEntry{Type: "done", Message: d.state}
	} else {
		d.subs = append(d.subs, ch)
	}
	d.mu.Unlock()
	return ch
}

func (d *deployManager) unsubscribe(ch chan LogEntry) {
	d.mu.Lock()
	defer d.mu.Unlock()
	for i, s := range d.subs {
		if s == ch {
			d.subs = append(d.subs[:i], d.subs[i+1:]...)
			break
		}
	}
}

// ── Shell helpers ────────────────────────────────────────────────

// claudeDir returns the root of the /home/mahipal/claude project.
func claudeDir() string {
	if dir := os.Getenv("CLAUDE_DIR"); dir != "" {
		return dir
	}
	// Infer: backend runs from ui/backend/ → go up two levels
	wd, _ := os.Getwd()
	return filepath.Join(wd, "..", "..")
}

// lineWriter feeds each non-empty line as a log entry.
type lineWriter struct{ logType string }

func (w lineWriter) Write(p []byte) (int, error) {
	for _, line := range strings.Split(string(p), "\n") {
		line = strings.TrimRight(line, "\r")
		if strings.TrimSpace(line) != "" {
			deploy.addLog(w.logType, line)
		}
	}
	return len(p), nil
}

// stderrTail streams stderr into the deploy log like lineWriter{"warn"} and
// remembers the last line worth reporting, so a failed command's error says
// why (e.g. a webhook timeout) instead of only "exit status 1". kubectl's
// "Warning:" deprecation notices are skipped unless they are all there is.
type stderrTail struct{ lastLine, lastWarning string }

func (w *stderrTail) Write(p []byte) (int, error) {
	lineWriter{"warn"}.Write(p)
	for _, line := range strings.Split(string(p), "\n") {
		line = strings.TrimSpace(line)
		switch {
		case line == "":
		case strings.HasPrefix(line, "Warning:"):
			w.lastWarning = line
		default:
			w.lastLine = line
		}
	}
	return len(p), nil
}

func (w *stderrTail) last() string {
	if w.lastLine != "" {
		return w.lastLine
	}
	return w.lastWarning
}

// runWithStderr runs cmd with stderr streamed to the deploy log and, on
// failure, appends the last meaningful stderr line to the error.
func runWithStderr(cmd *exec.Cmd) error {
	var tail stderrTail
	cmd.Stderr = &tail
	if err := cmd.Run(); err != nil {
		if msg := tail.last(); msg != "" {
			return fmt.Errorf("%w: %s", err, msg)
		}
		return err
	}
	return nil
}

func runShell(script string) error {
	cmd := exec.Command("bash", "-c", script)
	cmd.Env = os.Environ()
	cmd.Stdout = lineWriter{"info"}
	return runWithStderr(cmd)
}

// renderTemplate loads the template at path and substitutes the map values
// for {{KEY}} placeholders. Uses strings.ReplaceAll so we don't depend on
// text/template (no helper functions needed; placeholders are plain scalars).
func renderTemplate(path string, subs map[string]string) (string, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	out := string(raw)
	for k, v := range subs {
		out = strings.ReplaceAll(out, "{{"+k+"}}", v)
	}
	if i := strings.Index(out, "{{"); i >= 0 {
		end := i + 80
		if end > len(out) {
			end = len(out)
		}
		return "", fmt.Errorf("unresolved placeholder in rendered manifest near %q", out[i:end])
	}
	return out, nil
}

// runShellQuiet is runShell without the deploy log: for background work that
// may run while no deploy is in flight. The error carries the output's last line.
func runShellQuiet(script string) error {
	cmd := exec.Command("bash", "-c", script)
	cmd.Env = os.Environ()
	out, err := cmd.CombinedOutput()
	if err != nil {
		lines := strings.Split(strings.TrimSpace(string(out)), "\n")
		if last := strings.TrimSpace(lines[len(lines)-1]); last != "" {
			return fmt.Errorf("%w: %s", err, last)
		}
	}
	return err
}

// applyStdin pipes the given YAML to `kubectl apply -f -` and streams
// stdout/stderr through the deploy log.
func applyStdin(yaml string) error {
	cmd := exec.Command("kubectl", "apply", "-f", "-")
	cmd.Env = os.Environ()
	cmd.Stdin = strings.NewReader(yaml)
	cmd.Stdout = lineWriter{"info"}
	return runWithStderr(cmd)
}

func shellCheck(script string) bool {
	cmd := exec.Command("bash", "-c", script)
	cmd.Env = os.Environ()
	return cmd.Run() == nil
}

func kubectlGet(args ...string) string {
	cmd := exec.Command("kubectl", args...)
	out, _ := cmd.Output()
	return strings.TrimSpace(string(out))
}

// runScriptWithStream runs a bash script and streams stdout+stderr line-by-line.
func runScriptWithStream(script string) error {
	cmd := exec.Command("bash", "-c", script)
	cmd.Env = os.Environ()

	pr, pw, err := os.Pipe()
	if err != nil {
		return err
	}
	cmd.Stdout = pw
	cmd.Stderr = pw

	if err := cmd.Start(); err != nil {
		pw.Close()
		pr.Close()
		return err
	}
	pw.Close()

	// kubectl can print one enormous line (a failed apply dumps the whole
	// object), longer than bufio.Scanner's default 64 KiB. Scan() then stops,
	// and closing the pipe kills the script with SIGPIPE mid-run. Allow long
	// lines, show only the start of them, and drain whatever is left if a line
	// is longer still.
	scanner := bufio.NewScanner(pr)
	scanner.Buffer(make([]byte, 0, 64*1024), 4*1024*1024)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if len(line) > maxStreamLine {
			line = line[:maxStreamLine] + truncatedSuffix
		}
		if line != "" {
			deploy.addLog("info", line)
		}
	}
	if err := scanner.Err(); err != nil {
		deploy.addLog("warn", "output not shown past here: "+err.Error())
		_, _ = io.Copy(io.Discard, pr)
	}
	pr.Close()
	return cmd.Wait()
}

// maxStreamLine caps one script output line in the deploy log.
const maxStreamLine = 2000

const truncatedSuffix = " … [truncated]"

// frontDoorKubeconfig points a kubeconfig at the front door (activator.go).
// tls-server-name keeps certificate verification against the address the API
// server's cert actually carries.
func frontDoorKubeconfig(kubeconfig string) string {
	return kubeconfigServerRE.ReplaceAllString(kubeconfig,
		"${1}server: https://"+targetFrontDoorIP+":6443\n${1}tls-server-name: "+targetLBIP)
}

var kubeconfigServerRE = regexp.MustCompile(`(?m)^(\s*)server: https://\S+$`)

// publishTargetKubeconfig writes the kubeconfig users and agents get — the
// repo-root file and the Secret target-cluster-agent mounts — from the direct
// one at kubeconfigPath. In on-demand mode the published copy goes through the
// front door, so using it wakes the cluster and counts as use; the /tmp copy
// stays direct, so the backend's own polling does not.
func publishTargetKubeconfig(kubeconfigPath string) {
	dir := claudeDir()
	kubeconfigLocal := filepath.Join(dir, targetClusterName+"-kubeconfig")
	raw, err := os.ReadFile(kubeconfigPath)
	if err != nil || len(raw) == 0 {
		return
	}
	out := string(raw)
	if poolMode() == poolModeOnDemand {
		out = frontDoorKubeconfig(out)
	}
	if err := os.WriteFile(kubeconfigLocal, []byte(out), 0o600); err != nil {
		log.Printf("could not write %s: %v", kubeconfigLocal, err)
		return
	}
	// No-op if Sympozium isn't installed.
	runShell(fmt.Sprintf("bash %s/06-sympozium/refresh-target-kubeconfig.sh %s 2>/dev/null || true", dir, kubeconfigLocal))
}

// waitForTargetReady waits for VMs to boot, fetches the kubeconfig, and waits
// for the API server + nodes to be Ready. Streams progress to the deploy log.
// Returns an error (so callers decide how to fail) instead of finishing.
func waitForTargetReady(expectedVMs int) error {

	deploy.addLog("step", "━━ Wait for VMs to Boot ━━")
	// Polls are 1s (they were 10-15s): a warm build is Ready in under 20s, so
	// coarser polling reported it tens of seconds late. Progress lines are
	// logged only when they change.
	vmTimeout := time.Now().Add(20 * time.Minute)
	lastProgress := ""
	for {
		if time.Now().After(vmTimeout) {
			return fmt.Errorf("timed out waiting for VMs after 20 minutes")
		}
		vmiLines := kubectlGet("get", "vmi",
			"-l", "cluster.x-k8s.io/cluster-name="+targetClusterName,
			"-o", "jsonpath={range .items[*]}{.metadata.name}={.status.phase}{\"\\n\"}{end}")
		running, total := 0, 0
		for _, line := range strings.Split(vmiLines, "\n") {
			if strings.TrimSpace(line) == "" {
				continue
			}
			total++
			if strings.HasSuffix(line, "=Running") {
				running++
			}
		}
		dvOut := kubectlGet("get", "dv",
			"-l", "cluster.x-k8s.io/cluster-name="+targetClusterName,
			"--no-headers", "--ignore-not-found")
		dvCount := countNonEmpty(dvOut)
		progress := fmt.Sprintf("  VMIs: %d/%d Running", running, total)
		if dvCount > 0 || total == 0 {
			progress = fmt.Sprintf("  DataVolumes cloning: %d | VMIs: %d/%d Running", dvCount, running, total)
		}
		if progress != lastProgress {
			deploy.addLog("info", progress)
			lastProgress = progress
		}
		if running >= expectedVMs {
			deploy.mark(markVMs)
			break
		}
		time.Sleep(time.Second)
	}
	deploy.addLog("success", "✓ VMs are running")

	deploy.addLog("step", "━━ Wait for Target API Server ━━")
	kubeconfigPath := "/tmp/" + targetClusterName + "-kubeconfig"
	kcTimeout := time.Now().Add(3 * time.Minute)
	gotKC := false
	for time.Now().Before(kcTimeout) {
		if err := runShell(fmt.Sprintf("clusterctl get kubeconfig %s > %s 2>/dev/null", targetClusterName, kubeconfigPath)); err == nil {
			publishTargetKubeconfig(kubeconfigPath)
			deploy.addLog("success", "✓ Kubeconfig retrieved → "+kubeconfigPath)
			gotKC = true
			break
		}
		time.Sleep(time.Second)
	}
	if !gotKC {
		return fmt.Errorf("could not retrieve kubeconfig after 3 minutes")
	}

	apiTimeout := time.Now().Add(5 * time.Minute)
	for {
		if shellCheck(fmt.Sprintf("kubectl --kubeconfig=%s get nodes --request-timeout=5s 2>/dev/null", kubeconfigPath)) {
			deploy.mark(markAPI)
			deploy.addLog("success", "✓ API server is responding")
			break
		}
		if time.Now().After(apiTimeout) {
			return fmt.Errorf("API server not reachable after 5 minutes")
		}
		time.Sleep(time.Second)
	}

	nodesTimeout := time.Now().Add(3 * time.Minute)
	for {
		if targetNodesReady(expectedVMs) {
			deploy.mark(markNodes)
			deploy.addLog("success", "✓ All nodes are Ready")
			logNodeReadyTimes(kubeconfigPath)
			break
		}
		if time.Now().After(nodesTimeout) {
			deploy.addLog("warn", "Nodes not all Ready yet — continuing")
			break
		}
		time.Sleep(time.Second)
	}
	return nil
}

// ── Deployment flow ──────────────────────────────────────────────

func runDeployment(profile, image string) {
	defer setCurrentOp("")
	dir := claudeDir()

	profSpec, profOK := profileSpecs[profile]
	imgSpec, imgOK := imageVariants[image]

	defer func() {
		if r := recover(); r != nil {
			deploy.addLog("error", fmt.Sprintf("Unexpected error: %v", r))
			deploy.finish("failed")
		}
	}()

	fail := func(msg string) {
		deploy.addLog("error", msg)
		deploy.finish("failed")
	}

	if !profOK {
		fail(fmt.Sprintf("Unknown profile %q. Valid: lite, full.", profile))
		return
	}
	if !imgOK {
		fail(fmt.Sprintf("Unknown image %q. Valid: hosted, warm, noble, minimal.", image))
		return
	}
	if !imageAllowed(cpMode(), image) {
		if hostedCP() {
			fail(fmt.Sprintf("Image %q boots a VM control plane, but this backend runs the hosted control plane (TARGET_CP_MODE=hosted), which owns %s. Use the hosted image, or restart with TARGET_CP_MODE=vm after `kubectl delete ns %s`.", image, targetLBIP, hostedCPNamespace))
		} else {
			fail("The hosted image needs TARGET_CP_MODE=hosted.")
		}
		return
	}

	// ── Step 1: Prerequisites ──────────────────────────────────────
	deploy.addLog("step", "━━ Step 1/6: Check Prerequisites ━━")
	deploy.addLog("info", "Verifying KubeVirt, CDI, and CLI tools.")

	checks := []struct {
		label string
		cmd   string
	}{
		{"KubeVirt installed", `kubectl get kubevirt -A -o jsonpath='{.items[0].status.phase}' 2>/dev/null | grep -q Deployed`},
		{"CDI installed", `kubectl get cdi -A -o jsonpath='{.items[0].status.phase}' 2>/dev/null | grep -q Deployed`},
		{"kubectl", `kubectl version --client=true 2>/dev/null`},
		{"clusterctl", `clusterctl version 2>/dev/null`},
	}

	allOK := true
	for _, c := range checks {
		if shellCheck(c.cmd) {
			deploy.addLog("success", "✓ "+c.label)
		} else {
			deploy.addLog("error", "✗ "+c.label)
			allOK = false
		}
	}
	if !allOK {
		fail("Prerequisites not met. Ensure KubeVirt and CDI are ready.")
		return
	}

	// ── Step 2: MetalLB ────────────────────────────────────────────
	deploy.addLog("step", "━━ Step 2/6: Ensure MetalLB is Ready ━━")
	deploy.addLog("info", "MetalLB assigns the LoadBalancer IP ("+targetLBIP+") for the API server.")

	if shellCheck(`kubectl get pods -n metallb-system -l app=metallb,component=controller -o jsonpath='{.items[0].status.phase}' 2>/dev/null | grep -q Running`) {
		pool := kubectlGet("get", "ipaddresspool", "-n", "metallb-system", "-o", "jsonpath={.items[0].spec.addresses[0]}")
		deploy.addLog("success", "✓ MetalLB controller is running (pool: "+pool+")")
	} else {
		deploy.addLog("info", "MetalLB not running — installing...")
		if err := runScriptWithStream("bash " + filepath.Join(dir, "01-metallb/install-metallb.sh")); err != nil {
			fail("Failed to install MetalLB: " + err.Error())
			return
		}
		deploy.addLog("success", "✓ MetalLB installed")
	}

	// ── Step 3: CAPI providers ─────────────────────────────────────
	deploy.addLog("step", "━━ Step 3/6: Ensure CAPI Providers are Ready ━━")
	deploy.addLog("info", "CAPI orchestrates VM creation (CAPK) and k3s bootstrap.")

	ensureRegistryPulls(deploy.addLog)
	capiReady := shellCheck(`kubectl get deployment capi-controller-manager -n capi-system 2>/dev/null`) &&
		shellCheck(`kubectl get deployment capk-controller-manager -n capk-system 2>/dev/null`)

	if capiReady {
		deploy.addLog("success", "✓ CAPI core controller ready")
		deploy.addLog("success", "✓ CAPK infrastructure controller ready")
		deploy.addLog("success", "✓ k3s bootstrap + control plane controllers ready")
	} else {
		deploy.addLog("info", "CAPI not initialized — running clusterctl init (this takes ~2 min)...")
		if err := runScriptWithStream("bash " + filepath.Join(dir, "02-capi-init/init-management-cluster.sh")); err != nil {
			fail("Failed to initialize CAPI: " + err.Error())
			return
		}
		deploy.addLog("success", "✓ CAPI providers initialized")
	}

	// ── Step 4: Apply cluster manifests ───────────────────────────
	warm := image == warmImageKey
	hosted := image == hostedImageKey
	deploy.addLog("step", "━━ Step 4/6: Deploy Target Cluster ━━")
	if hosted {
		deploy.addLog("info", "Applying CAPI resources (Cluster, KubevirtCluster, MachineDeployment of 2 agent VMs); the control plane is the resident k3s server.")
	} else {
		deploy.addLog("info", "Applying CAPI resources (Cluster, KubevirtCluster, KThreesControlPlane, MachineDeployment).")
	}
	deploy.addLog("info", "Profile: "+profSpec.Label)
	deploy.addLog("info", "Image:   "+imgSpec.Label+" ("+imgSpec.Image+")")
	deploy.addLog("info", "API server will be exposed at "+targetLBIP+":6443 via MetalLB")

	// Warm fast-path: pre-seed the CA/token secrets so KThrees adopts the same
	// material baked into the :warm image (no CA conflict → no --cluster-reset),
	// then apply the warm template (parallel worker boot). Targets <40s.
	tmplName := "03-target-cluster/target-cluster.tmpl.yaml"
	if hosted {
		tmplName = "03-target-cluster/target-cluster-hosted.tmpl.yaml"
		if err := ensureHostedCP(deploy.addLog); err != nil {
			fail(err.Error())
			return
		}
		clearStaleTargetNodes(deploy.addLog)
	} else if warm {
		tmplName = "03-target-cluster/target-cluster-warm.tmpl.yaml"
		deploy.addLog("info", "Warm fast-path — seeding fixed CA + token secrets so KThrees adopts the baked material...")
		if err := runScriptWithStream("bash " + filepath.Join(dir, "scripts/seed-cluster-secrets.sh")); err != nil {
			fail("Failed to seed warm-path secrets: " + err.Error())
			return
		}
		deploy.addLog("success", "✓ Warm CA + token secrets seeded")
	}

	tmplPath := filepath.Join(dir, tmplName)
	subs := map[string]string{
		"CLUSTER_NAME": targetClusterName,
		"IMAGE":        imgSpec.Image,
		"API_LB_IP":    targetLBIP,
		"CP_CPU":       profSpec.CPCPU,
		"CP_MEM":       profSpec.CPMem,
		"WORKER_CPU":   profSpec.WorkerCPU,
		"WORKER_MEM":   profSpec.WorkerMem,
	}
	rendered, err := renderTemplate(tmplPath, subs)
	if err != nil {
		fail("Failed to render cluster template: " + err.Error())
		return
	}
	if err := applyStdin(rendered); err != nil {
		fail("Failed to apply cluster manifests: " + err.Error())
		return
	}
	deploy.mark(markApplied)
	deploy.addLog("success", "✓ Cluster resources applied — CAPI controllers are provisioning VMs")

	const expectedVMs = 2
	if err := waitForTargetReady(expectedVMs); err != nil {
		fail(err.Error())
		return
	}
	kubeconfigPath := "/tmp/" + targetClusterName + "-kubeconfig"
	_ = labelTargetCluster(poolStateClaimed)
	deploy.addLog("step", "━━ Done! ━━")
	deploy.addLog("success", "✓ Target cluster is up and running")
	deploy.addLog("info", "KUBECONFIG="+kubeconfigPath)
	deploy.addLog("info", "Run ./show-cluster.sh to explore components and deploy an example app")
	deploy.finish("done")
}

// ── HTTP Handlers ─────────────────────────────────────────────────

// POST /api/v1/cluster/deploy?profile=lite|full — start (or attach to running) deployment, stream SSE
func HandleDeployCluster(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}

	touchTarget()
	if targetStoppedByUser() {
		setTargetStopped(false) // Deploy is the one thing that brings it back
	}
	if pool.isBuilding() {
		claimPending.Store(true) // a standby build is in flight — claim it when it finishes
	}
	if deploy.getState() != "running" && !pool.isBuilding() {
		profile := r.URL.Query().Get("profile")
		if _, ok := profileSpecs[profile]; !ok {
			profile = "full"
		}
		image := r.URL.Query().Get("image")
		if _, ok := imageVariants[image]; !ok {
			image = defaultImageKey()
		}

		// Fast path: claim a hot standby if one exists and is Ready.
		exists, plState, ready := observeCluster(r.Context())
		warm := exists && plState == poolStateWarm

		deploy.resetForNewRun()
		setCurrentOp("deploy")
		if claimDecision(warm, ready) == ClaimStandby {
			go runClaim()
		} else {
			go runDeployment(profile, image)
		}
	}

	streamDeployLogs(w, r)
}

// GET /api/v1/cluster/deploy/logs — stream SSE log (attach to running or replay done)
func HandleDeployLogs(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	streamDeployLogs(w, r)
}

func streamDeployLogs(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("X-Accel-Buffering", "no")

	flusher, ok := w.(http.Flusher)
	if !ok {
		writeError(w, http.StatusInternalServerError, "streaming unsupported")
		return
	}

	ch := deploy.subscribe()
	defer deploy.unsubscribe(ch)

	for {
		select {
		case <-r.Context().Done():
			return
		case entry := <-ch:
			data, _ := json.Marshal(entry)
			fmt.Fprintf(w, "data: %s\n\n", data)
			flusher.Flush()
			if entry.Type == "done" {
				return
			}
		case <-time.After(25 * time.Second):
			fmt.Fprintf(w, ": keepalive\n\n")
			flusher.Flush()
		}
	}
}

// ── Status ────────────────────────────────────────────────────────

type MachineInfo struct {
	Name  string `json:"name"`
	Phase string `json:"phase"`
	Role  string `json:"role"`
}

type VMIInfo struct {
	Name  string `json:"name"`
	Phase string `json:"phase"`
	IP    string `json:"ip"`
}

type TargetClusterStatus struct {
	State        string        `json:"state"`
	Operation    string        `json:"operation"` // "deploy" | "delete" | "istio" | ""
	ClusterPhase string        `json:"clusterPhase"`
	Machines     []MachineInfo `json:"machines"`
	VMIs         []VMIInfo     `json:"vmis"`
	APIReady     bool          `json:"apiReady"`
	IstioReady   bool          `json:"istioReady"`
}

// GET /api/v1/cluster/target-status
func HandleTargetClusterStatus(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), 10*time.Second)
	defer cancel()

	status := TargetClusterStatus{State: deploy.getState(), Operation: getCurrentOp()}

	// CAPI Cluster phase
	clusterObj, err := k8sclient.DynamicClient.Resource(capiClusterGVR).Namespace("default").Get(ctx, targetClusterName, metav1.GetOptions{})
	if err == nil {
		if st, ok := clusterObj.Object["status"].(map[string]interface{}); ok {
			if phase, ok := st["phase"].(string); ok {
				status.ClusterPhase = phase
			}
		}
	}

	// Machines
	machineList, err := k8sclient.DynamicClient.Resource(capiMachineGVR).Namespace("default").List(ctx, metav1.ListOptions{
		LabelSelector: "cluster.x-k8s.io/cluster-name=" + targetClusterName,
	})
	if err == nil {
		for _, m := range machineList.Items {
			phase := ""
			role := ""
			if st, ok := m.Object["status"].(map[string]interface{}); ok {
				if p, ok := st["phase"].(string); ok {
					phase = p
				}
			}
			if labels := m.GetLabels(); labels != nil {
				role = labels["cluster.x-k8s.io/role"]
			}
			status.Machines = append(status.Machines, MachineInfo{Name: m.GetName(), Phase: phase, Role: role})
		}
	}

	// VMIs
	vmiList, err := k8sclient.DynamicClient.Resource(vmiGVR).Namespace("default").List(ctx, metav1.ListOptions{
		LabelSelector: "cluster.x-k8s.io/cluster-name=" + targetClusterName,
	})
	if err == nil {
		for _, vmi := range vmiList.Items {
			phase, ip := "", ""
			if st, ok := vmi.Object["status"].(map[string]interface{}); ok {
				if p, ok := st["phase"].(string); ok {
					phase = p
				}
				if ifaces, ok := st["interfaces"].([]interface{}); ok && len(ifaces) > 0 {
					if iface, ok := ifaces[0].(map[string]interface{}); ok {
						if a, ok := iface["ipAddress"].(string); ok {
							ip = a
						}
					}
				}
			}
			status.VMIs = append(status.VMIs, VMIInfo{Name: vmi.GetName(), Phase: phase, IP: ip})
		}
	}

	// API server + Istio reachability, only while a Cluster exists. Deploy
	// writes the kubeconfig to /tmp and the repo root; /tmp does not survive a
	// host reboot, so backendTargetKubeconfig falls back to the repo copy, but
	// never to a front-door one: this endpoint is polled by the UI and sovctl,
	// and probing through 172.18.255.223 right after an idle delete woke the
	// cluster straight back up.
	kubeconfigPath := backendTargetKubeconfig()
	if status.ClusterPhase != "" && kubeconfigPath == "" && hostedCP() {
		// Hosted: the <cluster>-kubeconfig Secret outlives reboots; refetch it.
		kubeconfigPath, _ = directTargetKubeconfig()
	}
	if status.ClusterPhase != "" && kubeconfigPath != "" {
		status.APIReady = shellCheck(fmt.Sprintf(
			"kubectl --kubeconfig=%s get nodes --request-timeout=3s 2>/dev/null", kubeconfigPath))
		status.IstioReady = shellCheck(fmt.Sprintf(
			"kubectl --kubeconfig=%s get deployment istiod -n istio-system --no-headers --ignore-not-found 2>/dev/null | grep -q istiod",
			kubeconfigPath))
	}

	writeJSON(w, status)
}

// ── Deletion flow ─────────────────────────────────────────────────

func countNonEmpty(s string) int {
	n := 0
	for _, line := range strings.Split(s, "\n") {
		if strings.TrimSpace(line) != "" {
			n++
		}
	}
	return n
}

// runDeletion tears the target cluster down. byUser is a Delete from the UI:
// the caller has already marked the target stopped, so nothing rebuilds it
// until the next Deploy. An idle delete (byUser=false) stays wakeable.
func runDeletion(byUser bool) {
	defer setCurrentOp("")
	defer func() {
		if r := recover(); r != nil {
			deploy.addLog("error", fmt.Sprintf("Unexpected error: %v", r))
			deploy.finish("idle")
		}
	}()

	dir := claudeDir()

	fail := func(msg string) {
		deploy.addLog("error", msg)
		deploy.finish("idle")
	}

	// ── Step 1: Delete CAPI Cluster ────────────────────────────────
	deploy.addLog("step", "━━ Step 1/3: Send Delete to CAPI ━━")
	deploy.addLog("info", "Deleting CAPI Cluster '"+targetClusterName+"' — triggers cascading deletion of Machines, VMs, and DataVolumes")

	if err := runShell("kubectl delete cluster " + targetClusterName + " --ignore-not-found --timeout=60s"); err != nil {
		fail("Failed to initiate cluster deletion: " + err.Error())
		return
	}
	deploy.addLog("success", "✓ Delete sent — CAPI is tearing down the cluster")

	// ── Step 2: Watch VMs, DVs, Machines being removed ─────────────
	deploy.addLog("step", "━━ Step 2/3: Wait for VMs and DataVolumes to be Removed ━━")
	deploy.addLog("info", "KubeVirt deletes VMs, CDI removes cloned DataVolumes, CAPI removes Machines…")

	vmTimeout := time.Now().Add(12 * time.Minute)
	lastProgress := ""
	for {
		if time.Now().After(vmTimeout) {
			deploy.addLog("warn", "Timed out waiting for cleanup — resources may still be deleting")
			break
		}
		vmiOut := kubectlGet("get", "vmi", "-l", "cluster.x-k8s.io/cluster-name="+targetClusterName, "--no-headers", "--ignore-not-found")
		dvOut := kubectlGet("get", "dv", "-l", "cluster.x-k8s.io/cluster-name="+targetClusterName, "--no-headers", "--ignore-not-found")
		machineOut := kubectlGet("get", "machine", "-l", "cluster.x-k8s.io/cluster-name="+targetClusterName, "--no-headers", "--ignore-not-found")

		vmis := countNonEmpty(vmiOut)
		dvs := countNonEmpty(dvOut)
		machines := countNonEmpty(machineOut)

		if progress := fmt.Sprintf("  VMIs: %d | DataVolumes: %d | Machines: %d", vmis, dvs, machines); progress != lastProgress {
			deploy.addLog("info", progress)
			lastProgress = progress
		}

		if vmis == 0 && dvs == 0 && machines == 0 {
			deploy.addLog("success", "✓ All VMs, DataVolumes, and Machines removed!")
			break
		}
		time.Sleep(2 * time.Second)
	}

	// ── Step 3: Confirm cluster resource is gone ───────────────────
	deploy.addLog("step", "━━ Step 3/3: Confirm Cluster is Removed ━━")

	clusterTimeout := time.Now().Add(3 * time.Minute)
	for time.Now().Before(clusterTimeout) {
		out := kubectlGet("get", "cluster", targetClusterName, "--ignore-not-found", "--no-headers")
		if out == "" {
			deploy.addLog("success", "✓ CAPI Cluster resource is gone")
			break
		}
		if time.Now().After(clusterTimeout) {
			deploy.addLog("warn", "Cluster resource still present — may still be finalizing")
			break
		}
		time.Sleep(5 * time.Second)
	}

	// Hosted path: the resident server keeps the agents' Node objects (CAPI does
	// not delete them for this cluster shape), still marked Ready. Remove them,
	// or the next build's "2 Nodes Ready" and the front door would see ghosts.
	if hostedCP() {
		if err := deleteTargetNodes(); err != nil {
			deploy.addLog("warn", "Could not delete the old Node objects: "+err.Error())
		} else {
			deploy.addLog("success", "✓ Old Node objects removed from the hosted control plane")
		}
	}

	// Clean up kubeconfig files. On-demand mode keeps the published one: it is
	// what the next access wakes the cluster with, and the warm path's fixed
	// CAs keep it valid across rebuilds.
	kubeconfigPath := "/tmp/" + targetClusterName + "-kubeconfig"
	_ = os.Remove(kubeconfigPath)
	switch {
	case poolMode() != poolModeOnDemand:
		_ = os.Remove(filepath.Join(dir, targetClusterName+"-kubeconfig"))
		deploy.addLog("info", "Kubeconfig files cleaned up")
	case byUser:
		deploy.addLog("info", "Kubeconfig kept — access through it is refused until the next Deploy")
	default:
		deploy.addLog("info", "Kubeconfig kept — the next access rebuilds the cluster")
	}
	if byUser {
		deploy.addLog("info", "Deleted from the UI — it stays down until you Deploy again")
	}

	deploy.addLog("step", "━━ Done! ━━")
	deploy.addLog("success", "✓ Target cluster deleted successfully")
	deploy.finish("idle")
}

// POST /api/v1/cluster/delete — start deletion and stream SSE progress
func HandleDeleteClusterStream(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}

	if deploy.getState() == "running" {
		writeError(w, http.StatusConflict, "another operation is in progress")
		return
	}

	setTargetStopped(true)
	deploy.resetForNewRun()
	setCurrentOp("delete")
	go runDeletion(true)

	streamDeployLogs(w, r)
}

// ── Istio install flow ────────────────────────────────────────────

func runIstioInstall() {
	defer setCurrentOp("")
	defer func() {
		if r := recover(); r != nil {
			deploy.addLog("error", fmt.Sprintf("Unexpected error: %v", r))
			deploy.finish("failed")
		}
	}()

	dir := claudeDir()
	kubeconfigPath := "/tmp/" + targetClusterName + "-kubeconfig"

	fail := func(msg string) {
		deploy.addLog("error", msg)
		deploy.finish("failed")
	}

	// ── Step 1: Verify cluster access ─────────────────────────────
	deploy.addLog("step", "━━ Step 1/3: Verify Target Cluster Access ━━")
	if _, err := os.Stat(kubeconfigPath); err != nil {
		fail("Kubeconfig not found at " + kubeconfigPath + " — deploy the cluster first.")
		return
	}
	if !shellCheck(fmt.Sprintf("kubectl --kubeconfig=%s get nodes --request-timeout=5s 2>/dev/null", kubeconfigPath)) {
		fail("Target cluster API server is not reachable. Ensure the cluster is deployed and running.")
		return
	}
	deploy.addLog("success", "✓ Target cluster reachable at "+targetLBIP+":6443")

	// ── Step 2: Install Istio ambient + sample ─────────────────────
	deploy.addLog("step", "━━ Step 2/3: Install Istio Ambient + nginx sample ━━")
	deploy.addLog("info", "Profile: ambient  |  Platform: k3s  |  Istio v1.28.0 (05-istio/install-istio-ambient.sh)")
	deploy.addLog("info", "Components: istiod · istio-cni-node (DaemonSet) · ztunnel (DaemonSet)")
	deploy.addLog("info", "Sample: nginx + sleep in namespace 'sample' (ambient mesh enrolled)")

	script := fmt.Sprintf("bash %s %s",
		filepath.Join(dir, "05-istio/install-istio-ambient.sh"),
		kubeconfigPath,
	)
	if err := runScriptWithStream(script); err != nil {
		fail("Istio installation failed: " + err.Error())
		return
	}

	// ── Done ──────────────────────────────────────────────────────
	deploy.addLog("step", "━━ Step 3/3: Done! ━━")
	deploy.addLog("success", "✓ Istio ambient installed — istiod · istio-cni-node · ztunnel ready")
	deploy.addLog("success", "✓ nginx + sleep running in namespace 'sample' (no sidecars — ambient mTLS)")
	deploy.addLog("info", "Test:  kubectl --kubeconfig="+kubeconfigPath+" exec -n sample deploy/sleep -- curl -s nginx.sample")
	deploy.addLog("info", "Logs:  kubectl --kubeconfig="+kubeconfigPath+" -n istio-system logs -l app=ztunnel --tail=10")
	deploy.finish("done")
}

// POST /api/v1/cluster/istio — install Istio ambient + nginx sample on the target cluster
func HandleIstioInstall(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	if deploy.getState() == "running" {
		writeError(w, http.StatusConflict, "another operation is in progress")
		return
	}
	deploy.resetForNewRun()
	setCurrentOp("istio")
	go runIstioInstall()
	streamDeployLogs(w, r)
}

// DELETE /api/v1/cluster/target-delete — delete the target cluster
func HandleDeleteCluster(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodDelete {
		writeError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}

	if deploy.getState() == "running" {
		writeError(w, http.StatusConflict, "deployment is in progress, cannot delete now")
		return
	}

	setTargetStopped(true)
	log.Println("Deleting target cluster...")
	go func() {
		out, err := exec.Command("kubectl", "delete", "cluster", targetClusterName, "--ignore-not-found").CombinedOutput()
		if err != nil {
			log.Printf("Error deleting cluster: %v: %s", err, out)
			return
		}
		log.Printf("Cluster deletion initiated: %s", out)
		if hostedCP() {
			// The Nodes outlive the Cluster on the hosted path (see hosted.go).
			_ = exec.Command("kubectl", "wait", "--for=delete", "cluster/"+targetClusterName, "--timeout=180s").Run()
			if err := deleteTargetNodes(); err != nil {
				log.Printf("Could not delete target Nodes: %v", err)
			}
		}
	}()

	deploy.resetForNewRun()
	deploy.finish("idle")

	writeJSON(w, map[string]string{"status": "deleting", "message": "Cluster deletion initiated"})
}
