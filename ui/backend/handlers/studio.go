package handlers

// Agent Studio: an end user describes agents in plain English, the backend
// creates them as Sympozium Agent CRs, and chat with one of them runs each
// message as an AgentRun (the same spec 06-sympozium/golden/run.sh uses).
//
// Studio agents have no web-endpoint skill, so they get no serving Deployment
// and no MetalLB IP. The LLM only proposes name/description/instructions/target;
// skills, policy, model and RBAC are decided here and cannot be chosen by it.

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"os"
	"regexp"
	"strings"
	"time"
	"unicode"

	k8sclient "kubeui/backend/k8s"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
)

var agentGVR = schema.GroupVersionResource{Group: "sympozium.ai", Version: "v1alpha1", Resource: "agents"}
var agentRunGVR = schema.GroupVersionResource{Group: "sympozium.ai", Version: "v1alpha1", Resource: "agentruns"}

const (
	studioLabel        = "kubeui.local/studio"     // on Agent CRs the studio created
	studioRunLabel     = "kubeui.local/studio-run" // on AgentRuns; value = agent name
	studioDescAnnot    = "sympozium.ai/description"
	studioTargetAnnot  = "kubeui.local/studio-target"
	studioNamePrefix   = "studio-"
	studioMaxPerCreate = 3
	studioMaxTotal     = 10
	studioMaxDescIn    = 2000 // chars of the user's description
	studioMaxInstr     = 1500 // chars of generated instructions kept
	studioMaxNameLen   = 48   // leaves room for "-<6 hex>" in run names (63 max)
	studioTranscript   = 6000 // chars of folded history (4k-token model)
	studioPollInterval = 2 * time.Second
	studioResultGrace  = 15 * time.Second // see HandleStudioChat
	studioPolicy       = "sandbox-restricted"
)

// studioTargets maps the only targets the LLM may pick to the SkillPack that
// gives an agent tools there. Anything else becomes "none" (no tools).
var studioTargets = map[string]string{
	"cluster2":       "k8s-ops",
	"target-cluster": "target-k8s-ops",
	"none":           "",
}

var studioTargetContext = map[string]string{
	"cluster2": "Your kubectl/virtctl tools reach cluster2, the management cluster: KubeVirt VMs " +
		"(virtualmachines, virtualmachineinstances), CDI datavolumes, Cluster API clusters/machines, nodes and pods.",
	"target-cluster": "Your kubectl tool reaches target-cluster, a k3s workload cluster whose nodes are " +
		"KubeVirt VMs. You see its nodes, pods and namespaces, not cluster2's VMs.",
	// A no-skill run has no sidecar, so any tool call it makes waits for a
	// timeout (~40s observed) and then fails: say so in plain words.
	"none": "You have NO tools: never call a tool or command, it cannot run and only wastes time. " +
		"Answer from your own knowledge, and say so when a question needs live cluster data.",
}

// StudioAgent is what the UI shows for one studio-created agent.
type StudioAgent struct {
	Name         string `json:"name"`
	Description  string `json:"description"`
	Target       string `json:"target"`
	Instructions string `json:"instructions,omitempty"`
	CreatedAt    string `json:"createdAt,omitempty"`
}

// RunStats is the evidence shown under each studio answer.
type RunStats struct {
	Run          string `json:"run"`
	Phase        string `json:"phase"`
	ToolCalls    int64  `json:"toolCalls"`
	InputTokens  int64  `json:"inputTokens"`
	OutputTokens int64  `json:"outputTokens"`
	DurationMs   int64  `json:"durationMs"`
}

type studioSpec struct {
	Name         string `json:"name"`
	Description  string `json:"description"`
	Instructions string `json:"instructions"`
	Target       string `json:"target"`
}

// ── Pure helpers (unit-tested) ────────────────────────────────────

var nonDNS = regexp.MustCompile(`[^a-z0-9]+`)

// sanitizeAgentName turns any LLM-proposed name into a DNS-1123 label with the
// studio prefix: "VMHealthAgent" -> "studio-vm-health-agent".
func sanitizeAgentName(raw string) string {
	var b strings.Builder
	rs := []rune(strings.TrimSpace(raw))
	for i, r := range rs {
		// split camelCase / PascalCase / acronym boundaries
		if i > 0 && unicode.IsUpper(r) && (unicode.IsLower(rs[i-1]) ||
			(i+1 < len(rs) && unicode.IsLower(rs[i+1]) && unicode.IsUpper(rs[i-1]))) {
			b.WriteRune('-')
		}
		b.WriteRune(unicode.ToLower(r))
	}
	s := nonDNS.ReplaceAllString(b.String(), "-")
	s = strings.Trim(s, "-")
	s = strings.TrimPrefix(s, "studio-")
	if s == "" || s == "studio" {
		s = "agent"
	}
	s = studioNamePrefix + s
	if len(s) > studioMaxNameLen {
		s = strings.TrimRight(s[:studioMaxNameLen], "-")
	}
	return s
}

func normalizeTarget(t string) string {
	t = strings.ToLower(strings.TrimSpace(t))
	if _, ok := studioTargets[t]; ok {
		return t
	}
	return "none"
}

func truncateRunes(s string, n int) string {
	rs := []rune(strings.TrimSpace(s))
	if len(rs) <= n {
		return string(rs)
	}
	return string(rs[:n])
}

// clampSpecs applies every server-side limit to what the LLM proposed:
// per-request and total caps, name sanitising + de-duplication, target
// allow-list, text length caps. taken holds names that already exist.
func clampSpecs(specs []studioSpec, taken map[string]bool, existing int) ([]studioSpec, error) {
	room := studioMaxTotal - existing
	if room <= 0 {
		return nil, fmt.Errorf("the studio already has %d agents (limit %d); delete one first", existing, studioMaxTotal)
	}
	limit := studioMaxPerCreate
	if room < limit {
		limit = room
	}
	out := make([]studioSpec, 0, limit)
	for _, s := range specs {
		if len(out) == limit {
			break
		}
		name := sanitizeAgentName(s.Name)
		base := name
		for i := 2; taken[name]; i++ {
			suffix := fmt.Sprintf("-%d", i)
			if len(base)+len(suffix) > studioMaxNameLen {
				base = strings.TrimRight(base[:studioMaxNameLen-len(suffix)], "-")
			}
			name = base + suffix
		}
		taken[name] = true
		instr := truncateRunes(s.Instructions, studioMaxInstr)
		desc := truncateRunes(s.Description, 200)
		if instr == "" {
			instr = desc
		}
		out = append(out, studioSpec{Name: name, Description: desc, Instructions: instr, Target: normalizeTarget(s.Target)})
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("could not derive any agent from that description")
	}
	return out, nil
}

// studioSystemPrompt wraps the user's instructions under a fixed preamble the
// user cannot remove. It is advisory (prompt-level), not an enforcement point;
// enforcement is the SkillPack RBAC and the sandbox-restricted policy.
func studioSystemPrompt(s studioSpec) string {
	return "You are " + s.Name + ", an agent created in the KubeUI Agent Studio.\n" +
		studioTargetContext[s.Target] + "\n" +
		"Rules: read-only (get, describe, logs) unless the user explicitly approves a change. " +
		"Run a tool before stating any cluster fact; never invent command output. " +
		"Answer in English, concisely, and show the command you ran.\n\n" +
		"Your role, as described by the user:\n" + s.Instructions
}

// foldTranscript turns chat history into one AgentRun task. The newest user
// message is the request; earlier turns are kept newest-first until the
// character budget runs out.
func foldTranscript(msgs []oaiMessage, budget int) string {
	last := -1
	for i := len(msgs) - 1; i >= 0; i-- {
		if msgs[i].Role == "user" && strings.TrimSpace(msgs[i].Content) != "" {
			last = i
			break
		}
	}
	if last < 0 {
		return ""
	}
	req := strings.TrimSpace(msgs[last].Content)
	if len(req) > budget {
		return req[:budget]
	}
	budget -= len(req)
	var turns []string
	for i := last - 1; i >= 0; i-- {
		role := "User"
		if msgs[i].Role == "assistant" {
			role = "Assistant"
		} else if msgs[i].Role != "user" {
			continue
		}
		line := role + ": " + strings.TrimSpace(msgs[i].Content)
		if len(line)+1 > budget {
			break
		}
		budget -= len(line) + 1
		turns = append([]string{line}, turns...)
	}
	if len(turns) == 0 {
		return req
	}
	return "Conversation so far:\n" + strings.Join(turns, "\n") + "\n\nCurrent request:\n" + req
}

// ── Cluster-facing helpers ────────────────────────────────────────

// studioModel is the model block every studio agent and run uses, copied from
// the default agent so the studio follows set-agent-model.sh with no new knob.
type studioModel struct {
	Model, BaseURL, Provider, Secret string
}

func loadStudioModel(ctx context.Context) studioModel {
	m := studioModel{
		Model:    envOr("AGENT_MODEL", "qwen2.5:7b"),
		BaseURL:  fmt.Sprintf("http://host-ollama.%s.svc.cluster.local:11434/v1", sympoziumNamespace()),
		Provider: "ollama",
		Secret:   "llm-credentials",
	}
	if k8sclient.DynamicClient == nil {
		return m
	}
	a, err := k8sclient.DynamicClient.Resource(agentGVR).Namespace(sympoziumNamespace()).Get(ctx, getDefaultAgent(), metav1.GetOptions{})
	if err != nil {
		log.Printf("studio: default agent %s not readable (%v); using built-in model defaults", getDefaultAgent(), err)
		return m
	}
	if v, _, _ := unstructured.NestedString(a.Object, "spec", "agents", "default", "model"); v != "" {
		m.Model = v
	}
	if v, _, _ := unstructured.NestedString(a.Object, "spec", "agents", "default", "baseURL"); v != "" {
		m.BaseURL = v
	}
	if refs, _, _ := unstructured.NestedSlice(a.Object, "spec", "authRefs"); len(refs) > 0 {
		if r, ok := refs[0].(map[string]interface{}); ok {
			if p, _ := r["provider"].(string); p != "" {
				m.Provider = p
			}
			if s, _ := r["secret"].(string); s != "" {
				m.Secret = s
			}
		}
	}
	return m
}

func envOr(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}

func buildStudioAgent(s studioSpec, m studioModel) *unstructured.Unstructured {
	spec := map[string]interface{}{
		"agents": map[string]interface{}{
			"default": map[string]interface{}{
				"model":   m.Model,
				"baseURL": m.BaseURL,
				"sandbox": map[string]interface{}{"enabled": false},
			},
		},
		"authRefs":      []interface{}{map[string]interface{}{"provider": m.Provider, "secret": studioKeySecret(s.Name)}},
		"policyRef":     studioPolicy,
		"observability": map[string]interface{}{"enabled": false},
		"memory": map[string]interface{}{
			"enabled":      false,
			"maxSizeKB":    int64(256),
			"systemPrompt": studioSystemPrompt(s),
		},
	}
	if sp := studioTargets[s.Target]; sp != "" {
		spec["skills"] = []interface{}{map[string]interface{}{"skillPackRef": sp}}
	}
	return &unstructured.Unstructured{Object: map[string]interface{}{
		"apiVersion": "sympozium.ai/v1alpha1",
		"kind":       "Agent",
		"metadata": map[string]interface{}{
			"name":      s.Name,
			"namespace": sympoziumNamespace(),
			"labels":    map[string]interface{}{studioLabel: "true"},
			"annotations": map[string]interface{}{
				studioDescAnnot:   s.Description,
				studioTargetAnnot: s.Target,
			},
		},
		"spec": spec,
	}}
}

// studioKeySecret names an agent's own model-key Secret. Since Sympozium 0.11
// the admission webhook refuses a run whose key Secret belongs to another
// Agent (sympozium.ai/model-key-owner, claimed on first use), so every studio
// agent gets a copy of the default agent's key, as install-sympozium.sh does
// for its SEPARATE_KEY_AGENTS.
func studioKeySecret(agent string) string { return agent + "-llm-credentials" }

// createStudioKey copies the default key into the agent's own Secret, owned by
// the Agent so that deleting the agent garbage-collects its key.
func createStudioKey(ctx context.Context, agent *unstructured.Unstructured, sourceSecret string) error {
	ns := sympoziumNamespace()
	src, err := k8sclient.Clientset.CoreV1().Secrets(ns).Get(ctx, sourceSecret, metav1.GetOptions{})
	if err != nil {
		return fmt.Errorf("read model key %s: %w", sourceSecret, err)
	}
	controller := true
	sec := &corev1.Secret{
		ObjectMeta: metav1.ObjectMeta{
			Name:      studioKeySecret(agent.GetName()),
			Namespace: ns,
			Labels:    map[string]string{studioLabel: "true"},
			OwnerReferences: []metav1.OwnerReference{{
				APIVersion: "sympozium.ai/v1alpha1", Kind: "Agent",
				Name: agent.GetName(), UID: agent.GetUID(), Controller: &controller,
			}},
		},
		Type: src.Type,
		Data: src.Data,
	}
	_, err = k8sclient.Clientset.CoreV1().Secrets(ns).Create(ctx, sec, metav1.CreateOptions{})
	return err
}

func studioAgentFrom(u *unstructured.Unstructured) StudioAgent {
	ann := u.GetAnnotations()
	instr, _, _ := unstructured.NestedString(u.Object, "spec", "memory", "systemPrompt")
	if i := strings.Index(instr, "Your role, as described by the user:\n"); i >= 0 {
		instr = instr[i+len("Your role, as described by the user:\n"):]
	}
	return StudioAgent{
		Name:         u.GetName(),
		Description:  ann[studioDescAnnot],
		Target:       normalizeTarget(ann[studioTargetAnnot]),
		Instructions: instr,
		CreatedAt:    u.GetCreationTimestamp().UTC().Format(time.RFC3339),
	}
}

func listStudioAgents(ctx context.Context) ([]*unstructured.Unstructured, error) {
	l, err := k8sclient.DynamicClient.Resource(agentGVR).Namespace(sympoziumNamespace()).List(ctx,
		metav1.ListOptions{LabelSelector: studioLabel + "=true"})
	if err != nil {
		return nil, err
	}
	out := make([]*unstructured.Unstructured, 0, len(l.Items))
	for i := range l.Items {
		// An Agent lingers a few seconds behind its finalizer after delete.
		if l.Items[i].GetDeletionTimestamp() != nil {
			continue
		}
		out = append(out, &l.Items[i])
	}
	return out, nil
}

// proposeStudioSpecs asks host Ollama to turn a description into agent specs,
// constrained by a JSON schema. Its output is only a proposal: clampSpecs
// decides what is actually created.
func proposeStudioSpecs(ctx context.Context, description string) ([]studioSpec, error) {
	schemaDef := map[string]interface{}{
		"type": "object",
		"properties": map[string]interface{}{
			"agents": map[string]interface{}{
				"type": "array",
				"items": map[string]interface{}{
					"type": "object",
					"properties": map[string]interface{}{
						"name":         map[string]interface{}{"type": "string"},
						"description":  map[string]interface{}{"type": "string"},
						"instructions": map[string]interface{}{"type": "string"},
						"target":       map[string]interface{}{"type": "string", "enum": []string{"cluster2", "target-cluster", "none"}},
					},
					"required": []string{"name", "description", "instructions", "target"},
				},
			},
		},
		"required": []string{"agents"},
	}
	sys := "Turn the user's request into at most 3 agent definitions for a Kubernetes platform.\n" +
		"name: 2-4 words, kebab-case. description: one sentence. instructions: the agent's role and " +
		"what it should check or explain, written to the agent in the second person.\n" +
		"target: cluster2 = the management cluster (KubeVirt VMs, CDI, Cluster API, its nodes and pods); " +
		"target-cluster = the k3s workload cluster (its nodes, pods, namespaces); none = no cluster access.\n" +
		"Create only what the user asked for. Respond in English."
	body, _ := json.Marshal(map[string]interface{}{
		"model":    envOr("AGENT_MODEL", "qwen2.5:7b"),
		"stream":   false,
		"format":   schemaDef,
		"options":  map[string]interface{}{"temperature": 0.2},
		"messages": []oaiMessage{{Role: "system", Content: sys}, {Role: "user", Content: description}},
	})
	url := strings.TrimRight(envOr("STUDIO_OLLAMA_URL", envOr("OLLAMA_URL", "http://localhost:11434")), "/") + "/api/chat"
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil, fmt.Errorf("model not reachable at %s: %w", url, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("model returned status %d", resp.StatusCode)
	}
	var out struct {
		Message struct {
			Content string `json:"content"`
		} `json:"message"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		return nil, fmt.Errorf("unreadable model response: %w", err)
	}
	var parsed struct {
		Agents []studioSpec `json:"agents"`
	}
	if err := json.Unmarshal([]byte(out.Message.Content), &parsed); err != nil {
		return nil, fmt.Errorf("model did not return agent definitions: %w", err)
	}
	return parsed.Agents, nil
}

// ── HTTP handlers ─────────────────────────────────────────────────

func studioStep(w http.ResponseWriter, f http.Flusher, typ, msg string) {
	emitEnvelope(w, f, Envelope{Type: "tool_step", Step: &LogEntry{Type: typ, Message: msg, Time: time.Now().Format("15:04:05")}})
}

func startSSE(w http.ResponseWriter) (http.Flusher, bool) {
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("Connection", "keep-alive")
	w.Header().Set("X-Accel-Buffering", "no")
	f, ok := w.(http.Flusher)
	return f, ok
}

// HandleStudioAgents: GET lists studio agents; POST {description} creates them (SSE).
// /api/ai/studio/agents
func HandleStudioAgents(w http.ResponseWriter, r *http.Request) {
	if k8sclient.DynamicClient == nil || k8sclient.Clientset == nil {
		writeError(w, http.StatusServiceUnavailable, "kubernetes client not initialised")
		return
	}
	switch r.Method {
	case http.MethodGet:
		items, err := listStudioAgents(r.Context())
		if err != nil {
			writeError(w, http.StatusBadGateway, "list agents: "+err.Error())
			return
		}
		agents := make([]StudioAgent, 0, len(items))
		for _, u := range items {
			agents = append(agents, studioAgentFrom(u))
		}
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(map[string]interface{}{"agents": agents, "limit": studioMaxTotal})
	case http.MethodPost:
		handleStudioCreate(w, r)
	default:
		writeError(w, http.StatusMethodNotAllowed, "method not allowed")
	}
}

func handleStudioCreate(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Description string `json:"description"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil || strings.TrimSpace(req.Description) == "" {
		writeError(w, http.StatusBadRequest, "description is required")
		return
	}
	desc := truncateRunes(req.Description, studioMaxDescIn)
	f, ok := startSSE(w)
	if !ok {
		writeError(w, http.StatusInternalServerError, "streaming not supported")
		return
	}
	fail := func(msg string) {
		emitEnvelope(w, f, Envelope{Type: "error", Error: msg})
		emitDone(w, f)
	}
	if refusal := guardMessage(r.Context(), "agent-studio", desc); refusal != "" {
		fail(refusal)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), aiChatTimeout())
	defer cancel()

	existing, err := listStudioAgents(ctx)
	if err != nil {
		fail("Could not list existing agents: " + err.Error())
		return
	}
	if len(existing) >= studioMaxTotal {
		fail(fmt.Sprintf("The studio already has %d agents (limit %d); delete one first.", len(existing), studioMaxTotal))
		return
	}
	studioStep(w, f, "step", "Interpreting your description with "+envOr("AGENT_MODEL", "qwen2.5:7b")+" (a cold model takes ~30s)")
	proposed, err := proposeStudioSpecs(ctx, desc)
	if err != nil {
		fail("Could not interpret the description: " + err.Error())
		return
	}
	taken := map[string]bool{}
	all, err := k8sclient.DynamicClient.Resource(agentGVR).Namespace(sympoziumNamespace()).List(ctx, metav1.ListOptions{})
	if err == nil {
		for _, a := range all.Items {
			taken[a.GetName()] = true
		}
	}
	specs, err := clampSpecs(proposed, taken, len(existing))
	if err != nil {
		fail(err.Error())
		return
	}
	if len(proposed) > len(specs) {
		studioStep(w, f, "warn", fmt.Sprintf("The model proposed %d agents; creating %d (limits: %d per request, %d total).",
			len(proposed), len(specs), studioMaxPerCreate, studioMaxTotal))
	}
	m := loadStudioModel(ctx)
	created := 0
	for _, s := range specs {
		studioStep(w, f, "step", fmt.Sprintf("Creating %s (target: %s)", s.Name, s.Target))
		res := k8sclient.DynamicClient.Resource(agentGVR).Namespace(sympoziumNamespace())
		u, err := res.Create(ctx, buildStudioAgent(s, m), metav1.CreateOptions{})
		if err != nil {
			studioStep(w, f, "error", fmt.Sprintf("%s: %v", s.Name, err))
			continue
		}
		if err := createStudioKey(ctx, u, m.Secret); err != nil {
			_ = res.Delete(context.Background(), s.Name, metav1.DeleteOptions{})
			studioStep(w, f, "error", fmt.Sprintf("%s: model key: %v (agent not created)", s.Name, err))
			continue
		}
		created++
		a := studioAgentFrom(u)
		emitEnvelope(w, f, Envelope{Type: "agent_created", Agent: &a})
		log.Printf("studio: created agent %s target=%s", s.Name, s.Target)
	}
	if created == 0 {
		fail("No agent was created.")
		return
	}
	studioStep(w, f, "success", fmt.Sprintf("Created %d agent(s). Pick one to chat with it.", created))
	emitDone(w, f)
}

// HandleStudioAgent deletes one studio agent. DELETE /api/ai/studio/agents/{name}
func HandleStudioAgent(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodDelete {
		writeError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	if k8sclient.DynamicClient == nil {
		writeError(w, http.StatusServiceUnavailable, "kubernetes client not initialised")
		return
	}
	name := strings.TrimPrefix(r.URL.Path, "/api/ai/studio/agents/")
	if name == "" || strings.Contains(name, "/") {
		writeError(w, http.StatusBadRequest, "agent name required")
		return
	}
	res := k8sclient.DynamicClient.Resource(agentGVR).Namespace(sympoziumNamespace())
	u, err := res.Get(r.Context(), name, metav1.GetOptions{})
	if err != nil {
		writeError(w, http.StatusNotFound, "agent not found")
		return
	}
	if u.GetLabels()[studioLabel] != "true" {
		writeError(w, http.StatusForbidden, "only agents created in the studio can be deleted here")
		return
	}
	if err := res.Delete(r.Context(), name, metav1.DeleteOptions{}); err != nil {
		writeError(w, http.StatusBadGateway, "delete: "+err.Error())
		return
	}
	// Runs are deleted after each answer; this catches any left by an aborted chat.
	runs := k8sclient.DynamicClient.Resource(agentRunGVR).Namespace(sympoziumNamespace())
	_ = runs.DeleteCollection(r.Context(), metav1.DeleteOptions{}, metav1.ListOptions{LabelSelector: studioRunLabel + "=" + name})
	log.Printf("studio: deleted agent %s", name)
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"deleted": name})
}

func buildStudioRun(agent *unstructured.Unstructured, runName, task string, m studioModel, timeout time.Duration) *unstructured.Unstructured {
	sysPrompt, _, _ := unstructured.NestedString(agent.Object, "spec", "memory", "systemPrompt")
	skills, _, _ := unstructured.NestedSlice(agent.Object, "spec", "skills")
	model, _, _ := unstructured.NestedString(agent.Object, "spec", "agents", "default", "model")
	baseURL, _, _ := unstructured.NestedString(agent.Object, "spec", "agents", "default", "baseURL")
	if model == "" {
		model = m.Model
	}
	if baseURL == "" {
		baseURL = m.BaseURL
	}
	keySecret, provider := m.Secret, m.Provider
	if refs, _, _ := unstructured.NestedSlice(agent.Object, "spec", "authRefs"); len(refs) > 0 {
		if r, ok := refs[0].(map[string]interface{}); ok {
			if v, _ := r["secret"].(string); v != "" {
				keySecret = v
			}
			if v, _ := r["provider"].(string); v != "" {
				provider = v
			}
		}
	}
	spec := map[string]interface{}{
		"agentRef":     agent.GetName(),
		"agentId":      "primary",
		"sessionKey":   runName,
		"mode":         "task",
		"cleanup":      "delete",
		"timeout":      timeout.String(),
		"systemPrompt": sysPrompt,
		"task":         task,
		"model": map[string]interface{}{
			"provider":      provider,
			"model":         model,
			"baseURL":       baseURL,
			"authSecretRef": keySecret,
		},
	}
	if len(skills) > 0 {
		spec["skills"] = skills
	}
	return &unstructured.Unstructured{Object: map[string]interface{}{
		"apiVersion": "sympozium.ai/v1alpha1",
		"kind":       "AgentRun",
		"metadata": map[string]interface{}{
			"name":      runName,
			"namespace": sympoziumNamespace(),
			"labels":    map[string]interface{}{studioRunLabel: agent.GetName()},
		},
		"spec": spec,
	}}
}

func usesTargetCluster(agent *unstructured.Unstructured) bool {
	skills, _, _ := unstructured.NestedSlice(agent.Object, "spec", "skills")
	for _, s := range skills {
		if m, ok := s.(map[string]interface{}); ok && m["skillPackRef"] == "target-k8s-ops" {
			return true
		}
	}
	return false
}

// HandleStudioChat runs one chat message as an AgentRun and streams progress,
// the answer and run evidence. POST /api/ai/studio/chat {agent, messages}
func HandleStudioChat(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	if k8sclient.DynamicClient == nil {
		writeError(w, http.StatusServiceUnavailable, "kubernetes client not initialised")
		return
	}
	var req ChatRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.Agent == "" {
		writeError(w, http.StatusBadRequest, "agent and messages are required")
		return
	}
	msgs := req.Messages
	if len(msgs) == 0 && req.Message != "" {
		msgs = []oaiMessage{{Role: "user", Content: req.Message}}
	}
	task := foldTranscript(msgs, studioTranscript)
	if task == "" {
		writeError(w, http.StatusBadRequest, "a user message is required")
		return
	}
	f, ok := startSSE(w)
	if !ok {
		writeError(w, http.StatusInternalServerError, "streaming not supported")
		return
	}
	fail := func(msg string) {
		emitEnvelope(w, f, Envelope{Type: "error", Error: msg})
		emitDone(w, f)
	}
	if refusal := guardMessage(r.Context(), req.Agent, lastUserMessage(msgs)); refusal != "" {
		fail(refusal)
		return
	}
	timeout := aiChatTimeout()
	ctx, cancel := context.WithTimeout(r.Context(), timeout)
	defer cancel()

	ns := sympoziumNamespace()
	agent, err := k8sclient.DynamicClient.Resource(agentGVR).Namespace(ns).Get(ctx, req.Agent, metav1.GetOptions{})
	if err != nil {
		fail("Agent " + req.Agent + " not found.")
		return
	}
	if agent.GetLabels()[studioLabel] != "true" {
		fail("Studio chat only runs agents created in the studio; use the Console tab for " + req.Agent + ".")
		return
	}
	if usesTargetCluster(agent) {
		wakeTarget()
	}

	runName := req.Agent + "-" + randomID()[:6]
	runs := k8sclient.DynamicClient.Resource(agentRunGVR).Namespace(ns)
	if _, err := runs.Create(ctx, buildStudioRun(agent, runName, task, loadStudioModel(ctx), timeout), metav1.CreateOptions{}); err != nil {
		fail("Could not start the run: " + err.Error())
		return
	}
	// Delete the run whatever happens; a fresh context so a client disconnect still cleans up.
	defer func() {
		dctx, dcancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer dcancel()
		if err := runs.Delete(dctx, runName, metav1.DeleteOptions{}); err != nil {
			log.Printf("studio: delete run %s: %v", runName, err)
		}
	}()
	studioStep(w, f, "step", "Started run "+runName)

	lastPhase := ""
	var run *unstructured.Unstructured
	tick := time.NewTicker(studioPollInterval)
	defer tick.Stop()
	for {
		run, err = runs.Get(ctx, runName, metav1.GetOptions{})
		if err == nil {
			phase, _, _ := unstructured.NestedString(run.Object, "status", "phase")
			if phase != lastPhase && phase != "" {
				lastPhase = phase
				studioStep(w, f, "info", "Run "+strings.ToLower(phase))
			}
			if phase == "Succeeded" || phase == "Failed" {
				break
			}
		}
		select {
		case <-ctx.Done():
			fail(fmt.Sprintf("No answer within %v (last phase: %s). Raise AI_CHAT_TIMEOUT or retry; a cold model is slow.", timeout, orDash(lastPhase)))
			return
		case <-tick.C:
		}
	}

	// Guard against the controller writing phase=Succeeded before status.result
	// (an empty result was seen right at the phase change, then the run was
	// deleted). Not proven to be the cause of every empty answer: see below.
	result, _, _ := unstructured.NestedString(run.Object, "status", "result")
	for grace := time.Now().Add(studioResultGrace); lastPhase == "Succeeded" && result == "" && time.Now().Before(grace); {
		select {
		case <-ctx.Done():
		case <-time.After(time.Second):
		}
		if ctx.Err() != nil {
			break
		}
		if u, err := runs.Get(ctx, runName, metav1.GetOptions{}); err == nil {
			run = u
			result, _, _ = unstructured.NestedString(run.Object, "status", "result")
		}
	}
	runErr, _, _ := unstructured.NestedString(run.Object, "status", "error")
	stats := &RunStats{Run: runName, Phase: lastPhase}
	stats.ToolCalls, _, _ = unstructured.NestedInt64(run.Object, "status", "tokenUsage", "toolCalls")
	stats.InputTokens, _, _ = unstructured.NestedInt64(run.Object, "status", "tokenUsage", "inputTokens")
	stats.OutputTokens, _, _ = unstructured.NestedInt64(run.Object, "status", "tokenUsage", "outputTokens")
	stats.DurationMs, _, _ = unstructured.NestedInt64(run.Object, "status", "tokenUsage", "durationMs")

	switch {
	case lastPhase == "Failed":
		emitEnvelope(w, f, Envelope{Type: "error", Error: "The run failed: " + orDash(runErr)})
	case strings.TrimSpace(result) == "":
		// Seen live with toolCalls == 0 and ~30-40 output tokens: the 7B model
		// emitted something the runner did not keep as an answer. A retry
		// usually answers.
		emitEnvelope(w, f, Envelope{Type: "error", Error: "The agent returned no answer (the local model sometimes emits a malformed tool call). Send the message again."})
	default:
		emitEnvelope(w, f, Envelope{Type: "text", Text: result})
	}
	emitEnvelope(w, f, Envelope{Type: "run_stats", Stats: stats})
	log.Printf("studio: run %s phase=%s toolCalls=%d durationMs=%d", runName, lastPhase, stats.ToolCalls, stats.DurationMs)
	emitDone(w, f)
}

func orDash(s string) string {
	if s == "" {
		return "-"
	}
	return s
}
