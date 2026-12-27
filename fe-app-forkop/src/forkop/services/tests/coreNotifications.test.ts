import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { coreService } from '../core.service';

let log: (line: string) => void;
let state: (value: object) => void;
vi.mock('../forkopLogWatcher.service', () => ({
  ForkopLogWatcher: {
    getInstance: () => ({
      init: (_fetch: unknown, options: { onNewLog: typeof log }) => {
        log = options.onNewLog;
      },
      start: vi.fn(),
    }),
  },
}));
vi.mock('../runtimeUiState.service', () => ({
  subscribeRuntimeUiState: (listener: typeof state) => {
    state = listener;
  },
  registerRuntimeStateResumeRefresh: vi.fn(),
  startRuntimeUiStatePolling: vi.fn(),
}));
vi.mock('../tab.service', () => ({
  TabServiceInstance: { onChange: vi.fn() },
}));
vi.mock('../../methods', () => ({ ForkopShellMethods: {} }));
vi.mock('../../methods/shell/readForkopStatus', () => ({
  isReadOnlyForkopView: () => false,
}));

interface ElementStub {
  isConnected: boolean;
  textContent: string;
  children: ElementStub[];
}
const cards = new Map<string, ElementStub>();
const notify = vi.fn(
  (_title: string, body: ElementStub, _severity: string, cls: string) => {
    cards.set('.' + cls, body);
    return {
      remove: () => {
        cards.delete('.' + cls);
        const detach = (node: ElementStub) => {
          node.isConnected = false;
          node.children.forEach(detach);
        };
        detach(body);
      },
    };
  },
);
beforeEach(() => {
  cards.clear();
  notify.mockClear();
  vi.stubGlobal('_', (text: string) => text);
  vi.stubGlobal('ui', { addNotification: notify });
  vi.stubGlobal('document', {
    querySelector: (key: string) =>
      cards.has(key) ? { remove: () => cards.delete(key) } : null,
  });
  vi.stubGlobal('E', (_tag: string, _attrs: object, content: unknown) => ({
    isConnected: true,
    textContent: typeof content === 'string' ? content : '',
    children: Array.isArray(content) ? content : [],
  }));
  coreService();
});
afterEach(() => vi.unstubAllGlobals());

it('groups two failed generations, including their follow-up lines, without hiding other rules', () => {
  const failure = (time: string, rule = 'Main') => {
    const prefix = 'Sun Dec 27 ' + time + ' 2026 user.notice forkop: ';
    log(
      prefix +
        "[fatal] Failed to generate Xrust configuration: URLTest group 'My_Choice' in rule '" +
        rule +
        "' has no usable proxy outbounds after filtering",
    );
    log(
      prefix +
        '[error] Cannot compare the updated subscription configuration; preserving the running runtime',
    );
  };
  failure('19:23:51');
  failure('19:24:17');
  failure('19:24:17');
  expect(notify).toHaveBeenCalledOnce();
  const body = notify.mock.calls[0][1];
  expect(body.children[1].textContent).toBe('Occurrences: 2');
  expect(body.children[2].children[1].textContent.split('\n')).toHaveLength(4);
  notify.mock.results[0].value.remove();
  failure('19:25:00');
  failure('19:25:02', 'Other');
  expect(notify).toHaveBeenCalledTimes(3);
});

it('shows recovery status, replaces the warning and rejects replay', () => {
  const retry =
    'forkop: [warn] Forkop start failed; scheduled an automatic retry';
  const recovered =
    'forkop: [info] Forkop recovered automatically after a failed start';
  log(retry);
  log(recovered);
  log(retry);
  log(recovered);
  expect(notify.mock.calls.map((call) => call[2])).toEqual([
    'warning',
    'success',
  ]);
  log('forkop: [error] Forkop automatic recovery attempt failed');
  expect(cards.has('.fkp-start-recovery-notification')).toBe(false);
  expect(cards.has('.fkp-log-error-notification')).toBe(true);
});

it.each([true, false])(
  'keeps only the durable subscription card (log first: %s)',
  (first) => {
    const marker =
      'forkop: [error] [subscription-apply-failed] previous: config_read_failed';
    if (first) log(marker);
    state({
      subscription_error: {
        state: 'previous',
        reason: 'config_read_failed',
        section: 'Main',
      },
    });
    if (!first) log(marker);
    expect([...cards.keys()]).toEqual(['.fkp-subscription-apply-error']);
    state({ subscription_error: null });
    expect(cards.size).toBe(0);
  },
);
