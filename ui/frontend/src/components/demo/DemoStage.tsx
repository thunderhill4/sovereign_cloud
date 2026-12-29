import type { ReactNode } from 'react';
import { AlertTriangle, Check, CheckCircle2, Hand, Unplug, X, XCircle } from 'lucide-react';
import { cn } from '@/lib/utils';
import type { DemoCheck, DemoView } from '@/lib/demoEvents';

/**
 * Frame shared by the live demo pages. The presenter drives the script from a
 * terminal and this is what the audience sees, so type is large, there is one
 * current step, and there are no controls.
 */
export function DemoStage({
  title,
  command,
  steps,
  view,
  connected,
  results,
  children,
}: {
  title: string;
  command: string;
  /** Short names of steps 1..n */
  steps: string[];
  view: DemoView;
  connected: boolean;
  results: { PASS: string; FAIL: string };
  children: ReactNode;
}) {
  const current = view.step?.n ?? 0;
  return (
    <div className="hud flex h-full flex-col overflow-auto">
      <div className="relative flex min-h-full flex-col gap-5 px-8 py-6">
        <div className="flex flex-wrap items-center gap-x-8 gap-y-3">
          <h1 className="text-xl font-semibold text-[var(--hud-text-dim)]">{title}</h1>
          <ol className="flex flex-1 flex-wrap items-center gap-2">
            {steps.map((label, i) => {
              const n = i + 1;
              const failed = view.failedSteps.includes(n);
              const done = view.status === 'PASS' || n < current;
              const active = n === current && view.status !== 'PASS';
              return (
                <li
                  key={label}
                  aria-current={active ? 'step' : undefined}
                  className={cn(
                    'flex items-center gap-2 rounded-full border px-4 py-1.5 text-base',
                    active
                      ? 'border-white/70 bg-white/10 font-semibold text-white'
                      : 'border-[var(--hud-line)] text-[var(--hud-text-dim)]',
                  )}
                >
                  {failed ? (
                    <X className="h-4 w-4 text-[var(--hud-red)]" aria-label="failed" />
                  ) : done ? (
                    <Check className="h-4 w-4 text-[var(--hud-teal)]" aria-label="done" />
                  ) : (
                    <span className="hud-mono text-sm">{n}</span>
                  )}
                  {label}
                </li>
              );
            })}
          </ol>
        </div>

        {!connected && (
          <Banner tone="amber" icon={<Unplug className="h-6 w-6" />}>
            Lost the dashboard backend. The demo is not affected. Reconnecting…
          </Banner>
        )}

        {view.status === 'idle' ? (
          <div className="flex flex-1 flex-col items-center justify-center gap-4 text-center">
            <p className="text-3xl font-semibold">Ready when the presenter is</p>
            <p className="text-lg text-[var(--hud-text-dim)]">This page follows the demo live. Start it in a terminal:</p>
            <code className="hud-mono rounded-lg border border-[var(--hud-line-strong)] bg-black/40 px-5 py-3 text-lg">
              {command}
            </code>
          </div>
        ) : (
          <>
            {view.step && (
              <div>
                <h2 className="text-4xl font-semibold leading-tight">{view.step.title}</h2>
                <p className="mt-2 text-xl opacity-85">{view.step.caption}</p>
              </div>
            )}
            <div className="flex flex-1 flex-col gap-5">{current === 0 ? <Checks checks={view.checks} /> : children}</div>
            {/* Stays in view however long the page is: this is the line the room reads. */}
            <div className="sticky bottom-4 z-10 rounded-lg bg-[var(--hud-void)] empty:hidden">
            {view.waiting !== null && (
              <Banner tone="amber" icon={<Hand className="h-6 w-6" />}>
                {view.waiting ? `Presenter decides: ${view.waiting}` : 'Waiting for the presenter'}
              </Banner>
            )}
            {view.status === 'PASS' && (
              <Banner tone="teal" icon={<CheckCircle2 className="h-7 w-7" />}>
                {results.PASS}
              </Banner>
            )}
            {view.status === 'FAIL' && (
              <Banner tone="red" icon={<XCircle className="h-7 w-7" />}>
                {results.FAIL}
              </Banner>
            )}
            {view.status === 'interrupted' && (
              <Banner tone="red" icon={<XCircle className="h-7 w-7" />}>
                The demo was stopped before it finished
              </Banner>
            )}
            </div>
          </>
        )}
      </div>
    </div>
  );
}

const TONES = {
  amber: 'border-[var(--hud-amber)] text-[var(--hud-amber)] bg-[var(--hud-amber)]/10',
  teal: 'border-[var(--hud-teal)] text-[var(--hud-teal)] bg-[var(--hud-teal)]/10',
  red: 'border-[var(--hud-red)] text-[var(--hud-red)] bg-[var(--hud-red)]/10',
};

function Banner({ tone, icon, children }: { tone: keyof typeof TONES; icon: ReactNode; children: ReactNode }) {
  return (
    <div role="status" className={cn('flex items-center gap-3 rounded-lg border-2 px-5 py-3 text-xl font-semibold', TONES[tone])}>
      <span className="shrink-0">{icon}</span>
      <span>{children}</span>
    </div>
  );
}

export function Checks({ checks }: { checks: DemoCheck[] }) {
  return (
    <ul className="grid gap-x-8 gap-y-2 text-lg lg:grid-cols-2">
      {checks.map((c, i) => (
        <li key={i} className="flex items-start gap-3">
          {c.level === 'ok' ? (
            <CheckCircle2 className="mt-1 h-5 w-5 shrink-0 text-[var(--hud-teal)]" aria-label="ok" />
          ) : c.level === 'warn' ? (
            <AlertTriangle className="mt-1 h-5 w-5 shrink-0 text-[var(--hud-amber)]" aria-label="warning" />
          ) : (
            <XCircle className="mt-1 h-5 w-5 shrink-0 text-[var(--hud-red)]" aria-label="failed" />
          )}
          <span>{c.text}</span>
        </li>
      ))}
    </ul>
  );
}

export function Panel({ title, children, className }: { title: string; children: ReactNode; className?: string }) {
  return (
    <section className={cn('hud-panel p-5', className)}>
      <h3 className="mb-3 text-base opacity-80">{title}</h3>
      {children}
    </section>
  );
}
