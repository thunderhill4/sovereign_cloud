import { useState } from 'react';
import { AgentConsole } from '@/components/ai/AgentConsole';
import { OnCallDemo } from '@/components/ai/OnCallDemo';
import { AgentStudio } from '@/components/ai/AgentStudio';
import { cn } from '@/lib/utils';

// AI mode: the embedded agent console (chat + side panes come from the console
// itself), and the Agent Studio, where users create their own agents and chat
// with them. Both stay mounted so switching tabs keeps the console session and
// the studio's chats. The On-call Demo follows 06-sympozium/demo-gpu-sre.sh; the
// server replays it on every visit, so it need not stay mounted.
type Tab = 'studio' | 'console' | 'oncall';

export function AIChat() {
  const [tab, setTab] = useState<Tab>('studio');
  return (
    <div className="flex h-full flex-col bg-background text-foreground">
      <div className="flex shrink-0 gap-1 border-b border-border px-3 py-1.5">
        {(
          [
            ['studio', 'Agent Studio'],
            ['console', 'Console'],
            ['oncall', 'On-call Demo'],
          ] as const
        ).map(([value, label]) => (
          <button
            key={value}
            onClick={() => setTab(value)}
            className={cn(
              'rounded-md px-3 py-1 text-xs font-medium',
              tab === value ? 'bg-primary text-primary-foreground' : 'text-muted-foreground hover:bg-muted',
            )}
          >
            {label}
          </button>
        ))}
      </div>
      <div className={cn('min-h-0 flex-1', tab !== 'studio' && 'hidden')}>
        <AgentStudio />
      </div>
      <div className={cn('min-h-0 flex-1', tab !== 'console' && 'hidden')}>
        <AgentConsole />
      </div>
      {tab === 'oncall' && (
        <div className="min-h-0 flex-1">
          <OnCallDemo />
        </div>
      )}
    </div>
  );
}
