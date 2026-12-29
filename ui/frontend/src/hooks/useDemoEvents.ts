import { useEffect, useReducer, useState } from 'react';
import { emptyDemo, foldDemo, type DemoEvent, type DemoName, type DemoView } from '@/lib/demoEvents';

const reduceBatch = (v: DemoView, batch: DemoEvent[]) => batch.reduce(foldDemo, v);

/**
 * Follow a demo's latest run. The server replays the run from its start on
 * every connection, and `start` resets the state, so a page reload or a backend
 * restart in the middle of a demo loses nothing.
 */
export function useDemoEvents(demo: DemoName) {
  const [view, dispatch] = useReducer(reduceBatch, emptyDemo);
  const [connected, setConnected] = useState(true);

  useEffect(() => {
    let source: EventSource;
    let retry: ReturnType<typeof setTimeout> | undefined;
    let flush: ReturnType<typeof setTimeout> | undefined;
    let pending: DemoEvent[] = [];

    const connect = () => {
      source = new EventSource(`/api/v1/demos/${demo}/events`);
      source.onopen = () => setConnected(true);
      source.onmessage = (m) => {
        try {
          pending.push(JSON.parse(m.data) as DemoEvent);
        } catch {
          return;
        }
        // A replay is hundreds of events: render them together.
        flush ??= setTimeout(() => {
          dispatch(pending);
          pending = [];
          flush = undefined;
        }, 60);
      };
      source.onerror = () => {
        setConnected(false);
        // EventSource gives up for good when the dev proxy answers 5xx.
        source.close();
        clearTimeout(retry);
        retry = setTimeout(connect, 1500);
      };
    };
    connect();
    return () => {
      source.close();
      clearTimeout(retry);
      clearTimeout(flush);
    };
  }, [demo]);

  return { view, connected };
}
