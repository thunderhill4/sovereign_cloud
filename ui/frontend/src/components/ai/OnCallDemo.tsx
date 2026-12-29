import { useState } from 'react';
import { Loader2 } from 'lucide-react';
import { Checks, DemoStage, Panel } from '@/components/demo/DemoStage';
import { useDemoEvents } from '@/hooks/useDemoEvents';
import { cn } from '@/lib/utils';
import type { DemoPod, DemoView, GpuSample } from '@/lib/demoEvents';

/** Audience view of 06-sympozium/demo-gpu-sre.sh. */
export function OnCallDemo() {
  const { view, connected } = useDemoEvents('gpu-sre');
  const step = view.step?.n ?? 0;
  return (
    <DemoStage
      title="AI On-call Engineer"
      command="bash 06-sympozium/demo-gpu-sre.sh run"
      steps={['Healthy', 'Bad release', 'Agent investigates', 'Human decides']}
      view={view}
      connected={connected}
      results={{
        PASS: 'The diagnosis passed its checks. A human made the decision.',
        FAIL: view.accepted === false ? 'The diagnosis was rejected. A human takes over.' : 'The demo did not complete',
      }}
    >
      {view.rolledBack !== null && (
        <p className="text-2xl font-semibold">
          {view.rolledBack ? 'Decision: roll back the release' : 'Decision: change nothing'}
        </p>
      )}
      <Pods pods={view.pods} />
      {step >= 3 && (
        <div className="grid flex-1 gap-5 lg:grid-cols-5">
          <Panel title={`GPU work, ${view.model?.name ?? 'local model'}`} className="lg:col-span-2">
            <Gpu samples={view.gpu} />
          </Panel>
          <Diagnosis view={view} />
        </div>
      )}
      {step < 3 && <Checks checks={view.checks.filter((c) => c.level !== 'ok')} />}
    </DemoStage>
  );
}

function Pods({ pods }: { pods: DemoPod[] }) {
  if (!pods.length) return null;
  return (
    <div className="grid gap-5 md:grid-cols-2">
      {pods.map((p) => {
        const [up, want] = p.ready.split('/');
        const ok = p.status === 'Running' && up === want;
        const bad = /err|backoff|fail/i.test(p.status);
        return (
          <section
            key={p.name}
            className="hud-panel p-5"
            style={{ borderColor: bad ? 'var(--hud-red)' : ok ? 'var(--hud-teal)' : undefined }}
          >
            <p className={cn('text-2xl font-semibold', bad && 'text-[var(--hud-red)]', ok && 'text-[var(--hud-teal)]')}>
              {ok ? 'Running' : p.status}
            </p>
            <p className="hud-mono mt-1 text-base text-[var(--hud-text-dim)]">{p.name}</p>
          </section>
        );
      })}
    </div>
  );
}

function Diagnosis({ view }: { view: DemoView }) {
  const { answer, attempt, accepted, gpu } = view;
  const again = attempt && attempt.n > 1 ? ` (attempt ${attempt.n} of ${attempt.of})` : '';
  return (
    <Panel title={`What the agent found${again}`} className="lg:col-span-3">
      {!answer ? (
        <p className="flex items-center gap-3 text-2xl">
          <Loader2 className="h-6 w-6 animate-spin" />
          Investigating with kubectl… {gpu.length > 0 && `${gpu[gpu.length - 1].elapsed}s`}
        </p>
      ) : (
        <>
          {accepted !== null && (
            <p className={cn('mb-3 text-3xl font-semibold', accepted ? 'text-[var(--hud-teal)]' : 'text-[var(--hud-red)]')}>
              {accepted ? 'Diagnosis accepted' : 'Diagnosis rejected'}
            </p>
          )}
          <p className="max-h-56 overflow-auto whitespace-pre-wrap break-words text-xl leading-relaxed">
            {answer.text.trim() || '(the agent gave no answer)'}
          </p>
          <p className="my-4 text-base text-[var(--hud-text-dim)]">
            {answer.tools ?? 0} tool {answer.tools === 1 ? 'call' : 'calls'} · {answer.seconds}s · {answer.tokensIn ?? '?'} tokens in,{' '}
            {answer.tokensOut ?? '?'} out
          </p>
          {view.step?.n === 3 && <Checks checks={view.checks} />}
        </>
      )}
    </Panel>
  );
}

const W = 400;
const H = 130;

/** GPU utilisation over the run: one series on a fixed 0-100% scale. */
function Gpu({ samples }: { samples: GpuSample[] }) {
  const [hover, setHover] = useState<number | null>(null);
  const last = samples[samples.length - 1];
  const pts = samples.filter((s) => s.util !== null);
  const span = Math.max(30, last?.elapsed ?? 0);
  const x = (s: GpuSample) => (s.elapsed / span) * W;
  const y = (s: GpuSample) => H - ((s.util ?? 0) / 100) * H;
  const line = pts.map((s, i) => `${i ? 'L' : 'M'}${x(s).toFixed(1)},${y(s).toFixed(1)}`).join('');
  const peak = pts.reduce((m, s) => Math.max(m, s.util ?? 0), 0);
  const h = hover !== null ? pts[hover] : undefined;

  if (!last) return <p className="text-xl text-[var(--hud-text-dim)]">Waiting for the first reading…</p>;
  return (
    <>
      <div className="flex items-baseline gap-3">
        <span className="text-5xl font-semibold">{last.util ?? '–'}%</span>
        <span className="text-base text-[var(--hud-text-dim)]">
          peak {peak}% · {last.mem === null ? '–' : (last.mem / 1024).toFixed(1)} GiB · {last.watt === null ? '–' : Math.round(last.watt)} W
        </span>
      </div>
      <div className="mt-4 pl-11">
        <div className="relative">
        <span className="absolute -left-11 top-0 -translate-y-1/2 text-sm text-[var(--hud-text-dim)]">100%</span>
        <span className="absolute -left-11 bottom-0 translate-y-1/2 text-sm text-[var(--hud-text-dim)]">0%</span>
        <svg
          viewBox={`0 0 ${W} ${H}`}
          preserveAspectRatio="none"
          className="block h-32 w-full overflow-visible"
          role="img"
          aria-label={`GPU use over ${last.elapsed} seconds, peak ${peak}%`}
          onPointerLeave={() => setHover(null)}
          onPointerMove={(e) => {
            const box = e.currentTarget.getBoundingClientRect();
            const at = ((e.clientX - box.left) / box.width) * W;
            let best = 0;
            pts.forEach((s, i) => {
              if (Math.abs(x(s) - at) < Math.abs(x(pts[best]) - at)) best = i;
            });
            setHover(pts.length ? best : null);
          }}
        >
          <rect width={W} height={H} fill="transparent" />
          {[0, H / 2, H].map((g) => (
            <line key={g} x1={0} x2={W} y1={g} y2={g} stroke="var(--hud-line)" vectorEffect="non-scaling-stroke" />
          ))}
          {pts.length > 1 && (
            <path d={`${line}L${x(pts[pts.length - 1])},${H}L${x(pts[0])},${H}Z`} fill="var(--hud-cyan)" opacity={0.14} />
          )}
          <path d={line} fill="none" stroke="var(--hud-cyan)" strokeWidth={2} vectorEffect="non-scaling-stroke" />
          {h && <line x1={x(h)} x2={x(h)} y1={0} y2={H} stroke="var(--hud-text-dim)" vectorEffect="non-scaling-stroke" />}
        </svg>
        </div>
        <p className="mt-2 text-sm text-[var(--hud-text-dim)]">
          {h ? `${h.elapsed}s: ${h.util}%, ${h.watt ?? '–'} W` : `Last ${last.elapsed} seconds`}
        </p>
      </div>
    </>
  );
}
