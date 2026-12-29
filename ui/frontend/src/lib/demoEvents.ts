/**
 * State of a terminal-run demo, folded from the events its script writes
 * (scripts/lib/demo-events.sh, served by handlers/demo_events.go).
 *
 * Only the script decides what happened. Nothing here infers a pass, and an
 * event this page does not know is ignored.
 */
export type DemoName = 'mesh-switch' | 'gpu-sre';
export type DemoStatus = 'idle' | 'running' | 'PASS' | 'FAIL' | 'interrupted';

export interface DemoCheck {
  level: 'ok' | 'warn' | 'fail';
  text: string;
}
export interface DemoPod {
  name: string;
  ready: string;
  status: string;
}
export interface GpuSample {
  util: number | null;
  mem: number | null;
  watt: number | null;
  phase: string;
  elapsed: number;
}
export interface SwitchResult {
  to: 1 | 2;
  seconds: number;
  lost: number;
  unknown: number;
  confirmed: number;
}
export interface AgentAnswer {
  text: string;
  tools: number | null;
  tokensIn: number | null;
  tokensOut: number | null;
  seconds: number;
}

export type DemoEvent =
  | { type: 'idle' }
  | { type: 'start' }
  | { type: 'step'; n: number; title: string; caption: string }
  | { type: 'waiting'; prompt: string }
  | { type: 'resumed' }
  | { type: 'end'; result: 'PASS' | 'FAIL' | 'interrupted' }
  | ({ type: 'check' } & DemoCheck)
  | { type: 'request'; from: string }
  | { type: 'replicas'; cluster: 1 | 2; ready: number }
  | { type: 'draining'; cluster: 1 | 2 }
  | ({ type: 'switched' } & SwitchResult)
  | { type: 'model'; name: string; tps: number; util: number }
  | { type: 'pods'; pods: DemoPod[] }
  | { type: 'attempt'; n: number; of: number }
  | ({ type: 'gpu' } & GpuSample)
  | ({ type: 'answer' } & AgentAnswer)
  | { type: 'verdict'; accepted: boolean }
  | { type: 'decision'; rolledBack: boolean };

export interface DemoView {
  status: DemoStatus;
  step: { n: number; title: string; caption: string } | null;
  /** null = not waiting; '' = waiting for the presenter to continue */
  waiting: string | null;
  /** Checks of the current step (of the current attempt, in the GPU demo). */
  checks: DemoCheck[];
  /** Steps in which something failed. */
  failedSteps: number[];
  // Service Switch
  requests: string[];
  totals: Record<string, number>;
  clusters: Record<1 | 2, { ready: number | null; draining: boolean }>;
  switches: SwitchResult[];
  // On-call Demo
  model: { name: string; tps: number; util: number } | null;
  pods: DemoPod[];
  attempt: { n: number; of: number } | null;
  gpu: GpuSample[];
  answer: AgentAnswer | null;
  accepted: boolean | null;
  rolledBack: boolean | null;
}

const KEEP_REQUESTS = 400;

export const emptyDemo: DemoView = {
  status: 'idle',
  step: null,
  waiting: null,
  checks: [],
  failedSteps: [],
  requests: [],
  totals: {},
  clusters: { 1: { ready: null, draining: false }, 2: { ready: null, draining: false } },
  switches: [],
  model: null,
  pods: [],
  attempt: null,
  gpu: [],
  answer: null,
  accepted: null,
  rolledBack: null,
};

export function foldDemo(v: DemoView, e: DemoEvent): DemoView {
  const n = v.step?.n ?? 0;
  switch (e.type) {
    case 'idle':
      return emptyDemo;
    case 'start':
      return { ...emptyDemo, status: 'running' };
    case 'step':
      return { ...v, step: { n: e.n, title: e.title, caption: e.caption }, checks: [], waiting: null };
    case 'waiting':
      return { ...v, waiting: e.prompt };
    case 'resumed':
      return { ...v, waiting: null };
    case 'end':
      return { ...v, status: e.result, waiting: null };
    case 'check':
      return {
        ...v,
        checks: [...v.checks, { level: e.level, text: e.text }],
        failedSteps: e.level === 'fail' && !v.failedSteps.includes(n) ? [...v.failedSteps, n] : v.failedSteps,
      };
    case 'request':
      return {
        ...v,
        requests: [...v.requests, e.from].slice(-KEEP_REQUESTS),
        totals: { ...v.totals, [e.from]: (v.totals[e.from] ?? 0) + 1 },
      };
    case 'replicas':
      return { ...v, clusters: { ...v.clusters, [e.cluster]: { ready: e.ready, draining: false } } };
    case 'draining':
      return { ...v, clusters: { ...v.clusters, [e.cluster]: { ...v.clusters[e.cluster], draining: true } } };
    case 'switched':
      return { ...v, switches: [...v.switches, e] };
    case 'model':
      return { ...v, model: e };
    case 'pods':
      return { ...v, pods: e.pods };
    case 'attempt':
      // A new attempt is judged on its own.
      return {
        ...v,
        attempt: { n: e.n, of: e.of },
        gpu: [],
        answer: null,
        checks: [],
        failedSteps: v.failedSteps.filter((s) => s !== n),
      };
    case 'gpu':
      return { ...v, gpu: [...v.gpu, e] };
    case 'answer':
      return { ...v, answer: e };
    case 'verdict':
      return { ...v, accepted: e.accepted };
    case 'decision':
      return { ...v, rolledBack: e.rolledBack };
    default:
      return v;
  }
}
