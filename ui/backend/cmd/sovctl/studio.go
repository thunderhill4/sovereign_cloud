package main

// sovctl ai studio: the dashboard's Agent Studio (ui/backend/handlers/studio.go).

import (
	"bufio"
	"encoding/json"
	"flag"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"strings"
)

type studioAgent struct {
	Name         string `json:"name"`
	Description  string `json:"description"`
	Target       string `json:"target"`
	Instructions string `json:"instructions"`
	CreatedAt    string `json:"createdAt"`
}

type runStats struct {
	Run          string `json:"run"`
	Phase        string `json:"phase"`
	ToolCalls    int64  `json:"toolCalls"`
	InputTokens  int64  `json:"inputTokens"`
	OutputTokens int64  `json:"outputTokens"`
	DurationMs   int64  `json:"durationMs"`
}

type studioEnvelope struct {
	Type  string       `json:"type"`
	Text  string       `json:"text"`
	Step  *logEntry    `json:"step"`
	Agent *studioAgent `json:"agent"`
	Stats *runStats    `json:"stats"`
	Error string       `json:"error"`
}

// studioStream runs one studio SSE call, printing steps/answers as they come.
// It returns the answer text and the first error envelope, if any.
func studioStream(path string, body any) (string, error) {
	var reply strings.Builder
	var envErr string
	err := stream(http.MethodPost, path, body, func(data []byte) error {
		if outputMode == "json" {
			fmt.Println(string(data))
		}
		var e studioEnvelope
		if err := json.Unmarshal(data, &e); err != nil {
			return nil
		}
		if e.Type == "error" && envErr == "" {
			envErr = e.Error
		}
		if e.Type == "text" {
			reply.WriteString(e.Text)
		}
		if outputMode == "json" {
			return nil
		}
		switch e.Type {
		case "tool_step":
			if e.Step != nil {
				printLogEntry(*e.Step)
			}
		case "agent_created":
			fmt.Printf("%s %s %s — %s\n", green("+"), bold(e.Agent.Name), dim("("+e.Agent.Target+")"), e.Agent.Description)
		case "text":
			fmt.Println(e.Text)
		case "run_stats":
			s := e.Stats
			tools := fmt.Sprintf("%d tool call(s)", s.ToolCalls)
			if s.Phase == "Succeeded" && s.ToolCalls == 0 {
				tools = yellow("answered without running a tool")
			}
			fmt.Println(dim(fmt.Sprintf("%s · %d tokens · %.1fs · %s", tools, s.InputTokens+s.OutputTokens, float64(s.DurationMs)/1000, s.Run)))
		case "error":
			fmt.Println(red("✗ " + e.Error))
		}
		return nil
	})
	if err != nil {
		return "", err
	}
	if envErr != "" {
		return reply.String(), fmt.Errorf("%s", envErr)
	}
	return reply.String(), nil
}

var studioCmd = &command{name: "studio", summary: "Agent Studio: create agents from a description, chat with them (one AgentRun per message)"}

func init() {
	studioCmd.sub = []*command{
		{name: "ls", summary: "list agents created in the studio",
			run: func(args []string) error {
				var r struct {
					Agents []studioAgent `json:"agents"`
					Limit  int           `json:"limit"`
				}
				return show("/api/ai/studio/agents", &r, func() {
					t := newTable("AGENT", "TARGET", "CREATED", "DESCRIPTION")
					for _, a := range r.Agents {
						t.add(a.Name, a.Target, dim(orDash(a.CreatedAt)), a.Description)
					}
					t.print()
					fmt.Println(dim(fmt.Sprintf("%d/%d agents", len(r.Agents), r.Limit)))
				})
			}},
		{name: "create", summary: "create up to 3 agents from a plain-English description", usage: "<description...>",
			run: func(args []string) error {
				if len(args) == 0 {
					return usageErr("describe the agents, e.g.: sovctl ai studio create one agent that reports VM health on cluster2")
				}
				_, err := studioStream("/api/ai/studio/agents", map[string]string{"description": strings.Join(args, " ")})
				return err
			}},
		{name: "rm", summary: "delete a studio agent (and its key and runs)", usage: "<agent> [-y]",
			run: func(args []string) error {
				fs := flag.NewFlagSet("rm", flag.ContinueOnError)
				yes := fs.Bool("y", false, "do not ask for confirmation")
				pos, err := parseFlags(fs, args)
				if err != nil {
					return err
				}
				if len(pos) != 1 {
					return usageErr("give one agent name (see 'sovctl ai studio ls')")
				}
				if !confirm("Delete studio agent "+pos[0]+"?", *yes) {
					return fmt.Errorf("aborted")
				}
				if _, err := call(http.MethodDelete, "/api/ai/studio/agents/"+url.PathEscape(pos[0]), nil); err != nil {
					return err
				}
				fmt.Println(green("deleted ") + pos[0])
				return nil
			}},
		{name: "chat", summary: "chat with a studio agent: one message, or an interactive session with none", usage: "<agent> [message...]",
			run: func(args []string) error {
				if len(args) == 0 {
					return usageErr("give the agent name (see 'sovctl ai studio ls')")
				}
				agent := args[0]
				if len(args) > 1 {
					_, err := studioStream("/api/ai/studio/chat", map[string]any{"agent": agent,
						"messages": []chatMessage{{Role: "user", Content: strings.Join(args[1:], " ")}}})
					return err
				}
				fmt.Println(dim("chatting with " + agent + " (each message is one AgentRun, ~10-60s) — /new clears the history, /exit or Ctrl+D quits"))
				var history []chatMessage
				in := bufio.NewScanner(os.Stdin)
				in.Buffer(make([]byte, 0, 64<<10), 1<<20)
				for {
					fmt.Print(bold("you> "))
					if !in.Scan() {
						fmt.Println()
						return nil
					}
					line := strings.TrimSpace(in.Text())
					switch line {
					case "":
						continue
					case "/exit", "/quit":
						return nil
					case "/new":
						history = nil
						fmt.Println(dim("history cleared"))
						continue
					}
					history = append(history, chatMessage{Role: "user", Content: line})
					reply, err := studioStream("/api/ai/studio/chat", map[string]any{"agent": agent, "messages": history})
					if err != nil && reply == "" {
						history = history[:len(history)-1]
						continue
					}
					history = append(history, chatMessage{Role: "assistant", Content: reply})
				}
			}},
	}
}
