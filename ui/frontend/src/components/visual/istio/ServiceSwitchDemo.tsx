import { ArrowRight } from 'lucide-react';
import { Checks, DemoStage, Panel } from '@/components/demo/DemoStage';
import { useDemoEvents } from '@/hooks/useDemoEvents';
import { cn } from '@/lib/utils';
import type { DemoView } from '@/lib/demoEvents';

const COLOR = { 1: 'var(--hud-cyan)', 2: 'var(--hud-violet)' } as const;
const SHOWN = 90;
const RECENT = 8; // requests that decide which cluster is "answering" now

/** Audience view of 07-istio-advanced/demo-mesh-switch.sh. */
export function ServiceSwitchDemo() {
  const { view, connected } = useDemoEvents('mesh-switch');
  const recent = view.requests.slice(-RECENT);
  const live = view.status === 'running';
  const lastSwitch = view.switches[view.switches.length - 1];
  const step = view.step?.n ?? 0;
  const lost = view.switches.reduce((sum, s) => sum + s.lost, 0);

  return (
    <DemoStage
      title="Service Switch"
      command="bash 07-istio-advanced/demo-mesh-switch.sh run"
      steps={['Both clusters', 'Switch to cluster2', 'Switch to cluster1', 'Back to normal']}
      view={view}
      connected={connected}
      results={{
        PASS: `The service moved between clusters twice. The client was never changed. ${lost} ${lost === 1 ? 'request was' : 'requests were'} lost on the way.`,
        FAIL: 'At least one switch did not complete cleanly',
      }}
    >
      <div className="grid grid-cols-2 gap-5">
        {([1, 2] as const).map((c) => (
          <Cluster key={c} id={c} view={view} answering={live && step < 4 && recent.includes(String(c))} />
        ))}
      </div>

      <Panel title="The client on cluster1 calls http://echo again and again. Each square is one request, newest last.">
        <Requests requests={view.requests} />
        <Legend view={view} />
      </Panel>

      {view.switches.length > 0 && (
        <div className="grid grid-cols-2 gap-5">
          {view.switches.map((s, i) => (
            <div key={i} className={cn('hud-panel flex flex-wrap items-center gap-x-6 gap-y-2 p-5', s !== lastSwitch && 'opacity-70')}>
              <span className="flex items-center gap-2 text-xl">
                cluster{3 - s.to} <ArrowRight className="h-5 w-5" aria-label="to" /> cluster{s.to}
              </span>
              <Figure value={`${s.seconds}s`} label="to switch" />
              <Figure value={s.lost} label={s.lost === 1 ? 'request lost' : 'requests lost'} bad={s.lost > 0} />
              <Figure value={`${s.confirmed}/20`} label={`then answered by cluster${s.to}`} bad={s.confirmed < 20} />
            </div>
          ))}
        </div>
      )}

      {view.checks.some((c) => c.level !== 'ok') && <Checks checks={view.checks.filter((c) => c.level !== 'ok')} />}
    </DemoStage>
  );
}

function Cluster({ id, view, answering }: { id: 1 | 2; view: DemoView; answering: boolean }) {
  const { ready, draining } = view.clusters[id];
  const state = draining ? 'Shutting down' : ready === null ? '' : ready === 0 ? 'Out of service' : 'In service';
  return (
    <section
      className="hud-panel flex items-center justify-between gap-4 p-6 transition-all duration-500"
      style={{
        borderColor: answering ? COLOR[id] : undefined,
        boxShadow: answering ? `0 0 34px -10px ${COLOR[id]}` : undefined,
        opacity: ready === 0 ? 0.6 : 1,
      }}
    >
      <div>
        <h3 className="flex items-center gap-3 text-3xl font-semibold">
          <span className="h-4 w-4 rounded-sm" style={{ background: COLOR[id] }} />
          cluster{id}
        </h3>
        <p className="mt-2 text-lg text-[var(--hud-text-dim)]">
          {state}
          {ready !== null && ready > 0 && !draining && ` · ${ready} copies running`}
        </p>
      </div>
      {answering && <span className="text-2xl font-semibold">Answering</span>}
    </section>
  );
}

function Requests({ requests }: { requests: string[] }) {
  const from = Math.max(0, requests.length - SHOWN);
  return (
    <div className="flex min-h-[4.5rem] flex-wrap content-start gap-[3px]">
      {requests.slice(from).map((r, i) => (
        <span
          key={i}
          title={r === 'x' ? 'failed' : r === '?' ? 'answered, pod not identified' : `answered by cluster${r}`}
          className="hud-mono flex h-7 w-7 items-center justify-center rounded text-base font-bold text-black"
          style={{
            background: r === '1' ? COLOR[1] : r === '2' ? COLOR[2] : r === 'x' ? 'var(--hud-red)' : 'rgba(180,214,245,0.6)',
          }}
        >
          {r}
        </span>
      ))}
    </div>
  );
}

function Legend({ view }: { view: DemoView }) {
  const items = [
    ['1', 'cluster1 answered', COLOR[1]],
    ['2', 'cluster2 answered', COLOR[2]],
    ['x', 'failed', 'var(--hud-red)'],
    ['?', 'answered, pod not identified', 'rgba(180,214,245,0.6)'],
  ] as const;
  return (
    <div className="mt-4 flex flex-wrap gap-x-8 gap-y-1 text-lg">
      {items
        .filter(([k]) => k !== '?' || view.totals['?'])
        .map(([k, label, color]) => (
          <span key={k} className="flex items-center gap-2">
            <span className="h-3 w-3 rounded-sm" style={{ background: color }} />
            {label}: <b className="hud-mono">{view.totals[k] ?? 0}</b>
          </span>
        ))}
    </div>
  );
}

function Figure({ value, label, bad }: { value: string | number; label: string; bad?: boolean }) {
  return (
    <div>
      <div className={cn('text-4xl font-semibold', bad && 'text-[var(--hud-red)]')}>{value}</div>
      <div className="text-base text-[var(--hud-text-dim)]">{label}</div>
    </div>
  );
}
