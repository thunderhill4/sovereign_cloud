// Agent Studio: describe agents in plain English, the backend creates them as
// Sympozium Agent CRs, then chat with one. Each message runs as an AgentRun
// (ui/backend/handlers/studio.go), so an answer takes one pod start plus the
// model's time: expect ~10-60s on the local 7B model.
import { useCallback, useEffect, useState } from 'react';
import { Bot, Loader2, Plus, Sparkles, Trash2, Server, Boxes, CircleOff } from 'lucide-react';
import { api } from '@/lib/api';
import { cn } from '@/lib/utils';
import type { ChatMessage, DeployLogEntry, StudioAgent, StudioTarget } from '@/lib/types';
import { MessageList } from './MessageList';
import { ChatInput } from './ChatInput';

const EXAMPLES = [
  'One agent that reports the health of the KubeVirt VMs on cluster2.',
  'An agent that explains what the target cluster nodes and pods are doing, and one that summarises recent warning events on cluster2.',
  'A Kubernetes tutor with no cluster access that explains concepts simply.',
];

const TARGETS: Record<StudioTarget, { label: string; icon: typeof Server; className: string }> = {
  cluster2: { label: 'cluster2', icon: Server, className: 'bg-primary/15 text-primary' },
  'target-cluster': { label: 'target-cluster', icon: Boxes, className: 'bg-emerald-500/15 text-emerald-400' },
  none: { label: 'no tools', icon: CircleOff, className: 'bg-muted text-muted-foreground' },
};

function now() {
  return new Date().toLocaleTimeString([], { hour12: false });
}

export function AgentStudio() {
  const [agents, setAgents] = useState<StudioAgent[]>([]);
  const [limit, setLimit] = useState(10);
  const [selected, setSelected] = useState('');
  const [listError, setListError] = useState('');

  const [description, setDescription] = useState('');
  const [creating, setCreating] = useState(false);
  const [createLog, setCreateLog] = useState<DeployLogEntry[]>([]);

  // Chat history per agent, so switching agents keeps each conversation.
  const [chats, setChats] = useState<Record<string, ChatMessage[]>>({});
  const [busy, setBusy] = useState(false);

  const applyList = useCallback((data: { agents: StudioAgent[]; limit: number }) => {
    setAgents(data.agents);
    setLimit(data.limit);
    setListError('');
    setSelected((cur) => (cur && data.agents.some((a) => a.name === cur) ? cur : data.agents[0]?.name ?? ''));
  }, []);

  const refresh = useCallback(
    () =>
      api
        .listStudioAgents()
        .then(applyList)
        .catch((e: Error) => setListError(e.message)),
    [applyList],
  );

  useEffect(() => {
    api
      .listStudioAgents()
      .then(applyList)
      .catch((e: Error) => setListError(e.message));
  }, [applyList]);

  const create = useCallback(async () => {
    const text = description.trim();
    if (!text) return;
    setCreating(true);
    setCreateLog([]);
    const log = (entry: DeployLogEntry) => setCreateLog((prev) => [...prev, entry]);
    let firstNew = '';
    try {
      for await (const env of api.createStudioAgents(text)) {
        if (env.type === 'tool_step') log(env.step);
        else if (env.type === 'agent_created') {
          firstNew ||= env.agent.name;
          setAgents((prev) => [...prev.filter((a) => a.name !== env.agent.name), env.agent]);
        } else if (env.type === 'error') log({ type: 'error', message: env.error, time: now() });
      }
      if (firstNew) {
        setSelected(firstNew);
        setDescription('');
      }
    } catch (e) {
      log({ type: 'error', message: (e as Error).message, time: now() });
    } finally {
      setCreating(false);
      refresh();
    }
  }, [description, refresh]);

  const remove = useCallback(
    async (name: string) => {
      if (!window.confirm(`Delete agent ${name}?`)) return;
      try {
        await api.deleteStudioAgent(name);
        setChats((prev) => {
          const next = { ...prev };
          delete next[name];
          return next;
        });
      } catch (e) {
        setListError((e as Error).message);
      }
      refresh();
    },
    [refresh],
  );

  const send = useCallback(
    async (text: string) => {
      const agent = selected;
      if (!agent) return;
      const prior = chats[agent] ?? [];
      const history = prior
        .filter((m) => m.role === 'user' || (m.role === 'assistant' && m.content))
        .map((m) => ({ role: m.role, content: m.content }));
      history.push({ role: 'user', content: text });

      const assistantId = crypto.randomUUID();
      const update = (fn: (m: ChatMessage) => ChatMessage) =>
        setChats((prev) => ({
          ...prev,
          [agent]: (prev[agent] ?? []).map((m) => (m.id === assistantId ? fn(m) : m)),
        }));
      setChats((prev) => ({
        ...prev,
        [agent]: [
          ...(prev[agent] ?? []),
          { id: crypto.randomUUID(), role: 'user', content: text, timestamp: new Date() },
          { id: assistantId, role: 'assistant', content: '', toolSteps: [], toolStepsLabel: 'agent run', timestamp: new Date() },
        ],
      }));
      setBusy(true);
      let failed = false;
      try {
        for await (const env of api.studioChat(agent, history)) {
          if (env.type === 'tool_step') update((m) => ({ ...m, toolSteps: [...(m.toolSteps ?? []), env.step] }));
          else if (env.type === 'text') update((m) => ({ ...m, content: m.content + env.text }));
          else if (env.type === 'run_stats') update((m) => ({ ...m, runStats: env.stats }));
          else if (env.type === 'error') {
            failed = true;
            update((m) => ({ ...m, content: m.content + (m.content ? '\n\n' : '') + `_${env.error}_` }));
          }
        }
      } catch (e) {
        failed = true;
        update((m) => ({ ...m, content: `_${(e as Error).message}_` }));
      } finally {
        update((m) => ({
          ...m,
          toolSteps: [...(m.toolSteps ?? []), { type: 'done', message: failed ? 'failed' : 'finished', time: now() }],
        }));
        setBusy(false);
      }
    },
    [selected, chats],
  );

  const current = agents.find((a) => a.name === selected);
  const messages = chats[selected] ?? [];

  return (
    <div className="flex h-full min-h-0">
      {/* Left: describe + agent list */}
      <aside className="flex w-80 shrink-0 flex-col border-r border-border">
        <div className="space-y-2 border-b border-border p-4">
          <div className="flex items-center gap-2 text-sm font-semibold text-foreground">
            <Sparkles className="h-4 w-4 text-primary" /> Describe the agents you need
          </div>
          <textarea
            value={description}
            onChange={(e) => setDescription(e.target.value)}
            disabled={creating}
            rows={4}
            maxLength={2000}
            placeholder="e.g. One agent that watches VM health on cluster2…"
            className="w-full resize-none rounded-lg border border-input bg-background px-3 py-2 text-sm text-foreground placeholder:text-muted-foreground focus:outline-none focus:ring-2 focus:ring-ring"
          />
          <div className="flex flex-wrap gap-1">
            {EXAMPLES.map((ex) => (
              <button
                key={ex}
                onClick={() => setDescription(ex)}
                disabled={creating}
                title={ex}
                className="max-w-full truncate rounded-full border border-border px-2 py-0.5 text-[11px] text-muted-foreground hover:bg-muted"
              >
                {ex}
              </button>
            ))}
          </div>
          <button
            onClick={create}
            disabled={creating || !description.trim() || agents.length >= limit}
            className="inline-flex w-full items-center justify-center gap-2 rounded-lg bg-primary px-3 py-2 text-sm font-medium text-primary-foreground hover:bg-primary/90 disabled:opacity-50"
          >
            {creating ? <Loader2 className="h-4 w-4 animate-spin" /> : <Plus className="h-4 w-4" />}
            {creating ? 'Creating…' : 'Create agents'}
          </button>
          {createLog.length > 0 && (
            <div className="max-h-32 overflow-auto rounded-md bg-muted/30 p-2 font-mono text-[11px] leading-relaxed">
              {createLog.map((s, i) => (
                <div
                  key={i}
                  className={cn(
                    'whitespace-pre-wrap',
                    s.type === 'error' && 'text-destructive',
                    s.type === 'warn' && 'text-yellow-500',
                    s.type === 'success' && 'text-primary',
                  )}
                >
                  <span className="text-muted-foreground">{s.time}</span> {s.message}
                </div>
              ))}
            </div>
          )}
        </div>

        <div className="flex items-center justify-between px-4 pt-3 text-xs font-medium text-muted-foreground">
          <span>Your agents</span>
          <span>
            {agents.length}/{limit}
          </span>
        </div>
        {listError && <div className="px-4 pt-2 text-xs text-destructive">{listError}</div>}
        <div className="flex-1 space-y-1 overflow-auto p-2">
          {agents.length === 0 && !listError && (
            <p className="px-2 py-4 text-xs text-muted-foreground">No agents yet. Describe one above.</p>
          )}
          {agents.map((a) => {
            const t = TARGETS[a.target] ?? TARGETS.none;
            const Icon = t.icon;
            return (
              <div
                key={a.name}
                onClick={() => !busy && setSelected(a.name)}
                className={cn(
                  'group cursor-pointer rounded-lg border p-2 text-sm',
                  a.name === selected ? 'border-primary/50 bg-primary/5' : 'border-transparent hover:bg-muted/50',
                  busy && a.name !== selected && 'cursor-not-allowed opacity-60',
                )}
              >
                <div className="flex items-center gap-2">
                  <span className="flex-1 truncate font-medium text-foreground">{a.name.replace(/^studio-/, '')}</span>
                  <span className={cn('inline-flex items-center gap-1 rounded px-1.5 py-0.5 text-[10px]', t.className)}>
                    <Icon className="h-3 w-3" />
                    {t.label}
                  </span>
                  <button
                    onClick={(e) => {
                      e.stopPropagation();
                      remove(a.name);
                    }}
                    disabled={busy}
                    title="Delete agent"
                    className="text-muted-foreground opacity-0 hover:text-destructive group-hover:opacity-100"
                  >
                    <Trash2 className="h-3.5 w-3.5" />
                  </button>
                </div>
                {a.description && <p className="mt-0.5 line-clamp-2 text-xs text-muted-foreground">{a.description}</p>}
              </div>
            );
          })}
        </div>
      </aside>

      {/* Right: chat with the selected agent */}
      <section className="flex min-w-0 flex-1 flex-col">
        {current ? (
          <>
            <div className="border-b border-border px-4 py-2">
              <div className="text-sm font-semibold text-foreground">{current.name}</div>
              <div className="text-xs text-muted-foreground">
                {current.description} · each message runs as one AgentRun (~10-60s)
              </div>
            </div>
            {messages.length === 0 ? (
              <div className="flex flex-1 flex-col items-center justify-center gap-3 p-8 text-center">
                <div className="flex h-14 w-14 items-center justify-center rounded-full bg-primary">
                  <Bot className="h-7 w-7 text-primary-foreground" />
                </div>
                <p className="max-w-md text-sm text-muted-foreground">
                  {current.instructions || current.description}
                </p>
              </div>
            ) : (
              <MessageList messages={messages} />
            )}
            <ChatInput onSend={send} disabled={busy} placeholder={`Ask ${current.name.replace(/^studio-/, '')}…`} />
          </>
        ) : (
          <div className="flex flex-1 flex-col items-center justify-center gap-2 p-8 text-center text-sm text-muted-foreground">
            <Sparkles className="h-8 w-8 text-primary" />
            Describe agents on the left, then pick one to chat with it.
          </div>
        )}
      </section>
    </div>
  );
}
