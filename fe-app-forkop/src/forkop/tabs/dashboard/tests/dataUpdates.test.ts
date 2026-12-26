import {
  afterAll,
  afterEach,
  beforeAll,
  beforeEach,
  expect,
  it,
  vi,
} from 'vitest';
import { store } from '../../../services/store.service';
import { initController } from '../initController';

const mocks = vi.hoisted(() => ({
  sections: vi.fn(),
  stats: vi.fn(),
  canUseDirect: vi.fn(),
}));
vi.hoisted(() => vi.stubGlobal('__FORKOP_RUSSIAN__', '{}'));

vi.mock('../../../methods', () => ({
  CustomForkopMethods: { getDashboardSections: mocks.sections },
  ForkopShellMethods: { getClashApiConnections: mocks.stats },
}));
vi.mock('../../../../helpers/onMount', () => ({
  onMount: async () => {},
}));
vi.mock('../../../../helpers/getClashApiUrl', () => ({
  canUseDirectClashApi: mocks.canUseDirect,
  getClashWsUrl: () => 'ws://router.example',
}));
vi.mock('../../../services/systemInfo.service', () => ({
  ensureSystemInfo: vi.fn(),
}));
vi.mock('../../../services/tab.service', () => ({ TabServiceInstance: {} }));
vi.mock('../../../services/runtimeUiState.service', () => ({
  getCachedRuntimeUiState: () => ({}),
  refreshRuntimeUiState: vi.fn(),
  subscribeRuntimeUiState: () => () => {},
}));

const doc = Object.assign(new EventTarget(), {
  getElementById: () => null,
  querySelector: () => null,
  visibilityState: 'visible',
});

const sockets: TestSocket[] = [];
class TestSocket extends EventTarget {
  readonly close = vi.fn();

  constructor(readonly url: string) {
    super();
    sockets.push(this);
  }

  sendMessage(data: object) {
    this.dispatchEvent(
      new MessageEvent('message', { data: JSON.stringify(data) }),
    );
  }
}

const snapshot = {
  uploadTotal: 100,
  downloadTotal: 200,
  connections: [],
  memory: 4096,
};

function showTab(current: string) {
  store.set({ tabService: { ...store.get().tabService, current } });
}

function setVisibility(visibility: 'visible' | 'hidden') {
  doc.visibilityState = visibility;
  doc.dispatchEvent(new Event('visibilitychange'));
}

function setServiceRunning(running: boolean) {
  store.set({
    servicesInfoWidget: {
      loading: false,
      failed: false,
      data: {
        ...store.get().servicesInfoWidget.data,
        forkopRunning: Number(running),
      },
    },
  });
}

beforeAll(async () => {
  vi.stubGlobal('document', doc);
  await initController();
});

beforeEach(() => {
  vi.useFakeTimers();
  vi.stubGlobal('document', doc);
  vi.stubGlobal('WebSocket', TestSocket);
  doc.visibilityState = 'visible';
  sockets.length = 0;
  mocks.stats.mockReset().mockResolvedValue({ success: true, data: snapshot });
  mocks.sections.mockReset().mockResolvedValue({ success: true, data: [] });
  mocks.canUseDirect.mockReset().mockReturnValue(true);
  setServiceRunning(true);
});

afterEach(() => {
  showTab('monitoring');
  vi.restoreAllMocks();
  vi.useRealTimers();
});
afterAll(() => vi.unstubAllGlobals());

it('subscribes only while visible and ignores delayed messages after hide or unmount', async () => {
  const addListener = vi.spyOn(doc, 'addEventListener');
  const removeListener = vi.spyOn(doc, 'removeEventListener');
  setVisibility('hidden');
  showTab('dashboard');
  expect(sockets).toHaveLength(0);
  expect(mocks.sections).not.toHaveBeenCalled();

  setVisibility('visible');
  const [traffic, connections] = sockets;
  expect(sockets.map(({ url }) => url)).toEqual([
    'ws://router.example/traffic',
    'ws://router.example/connections',
  ]);
  traffic.sendMessage({ up: 11, down: 22 });
  connections.sendMessage(snapshot);
  expect(store.get().bandwidthWidget.data.up).toBe(11);
  expect(store.get().trafficTotalWidget.data.uploadTotal).toBe(100);

  setVisibility('hidden');
  traffic.sendMessage({ up: 99, down: 99 });
  connections.sendMessage({ ...snapshot, uploadTotal: 999 });
  await vi.advanceTimersByTimeAsync(15000);
  expect(traffic.close).toHaveBeenCalledOnce();
  expect(connections.close).toHaveBeenCalledOnce();
  expect(store.get().bandwidthWidget.data.up).toBe(11);
  expect(store.get().trafficTotalWidget.data.uploadTotal).toBe(100);
  expect(mocks.stats).not.toHaveBeenCalled();

  setVisibility('visible');
  const resumedSockets = sockets.slice(2);
  expect(resumedSockets).toHaveLength(2);
  resumedSockets[0].sendMessage({ up: 33, down: 44 });
  expect(store.get().bandwidthWidget.data.up).toBe(33);
  showTab('monitoring');
  for (const socket of resumedSockets)
    expect(socket.close).toHaveBeenCalledOnce();
  expect(removeListener).toHaveBeenCalledWith(
    'visibilitychange',
    addListener.mock.calls[0][1],
  );
  setVisibility('hidden');
  setVisibility('visible');
  await vi.advanceTimersByTimeAsync(15000);
  expect(sockets).toHaveLength(4);
  expect(mocks.stats).not.toHaveBeenCalled();
});

it('does not replace a resumed socket with fallback scheduled before hiding', async () => {
  showTab('dashboard');
  sockets[0].sendMessage({});
  setVisibility('hidden');
  setVisibility('visible');
  await vi.advanceTimersByTimeAsync(0);
  expect(sockets).toHaveLength(4);
  expect(mocks.stats).not.toHaveBeenCalled();
  for (const socket of sockets.slice(2))
    expect(socket.close).not.toHaveBeenCalled();
});

it('closes both sockets on fallback and stops RPC updates on hide and unmount', async () => {
  showTab('dashboard');
  sockets[1].sendMessage({});
  await vi.advanceTimersByTimeAsync(0);
  for (const socket of sockets) expect(socket.close).toHaveBeenCalledOnce();
  expect(mocks.stats).toHaveBeenCalledOnce();
  expect(store.get().systemInfoWidget.data.memory).toBe(4096);

  setVisibility('hidden');
  await vi.advanceTimersByTimeAsync(9000);
  expect(mocks.stats).toHaveBeenCalledOnce();
  setVisibility('visible');
  await vi.advanceTimersByTimeAsync(3000);
  expect(mocks.stats).toHaveBeenCalledTimes(2);
  expect(sockets).toHaveLength(2);
  showTab('monitoring');
  await vi.advanceTimersByTimeAsync(15000);
  expect(mocks.stats).toHaveBeenCalledTimes(2);
});

it.each([
  {
    after: 'a service restart',
    suspend: () => setServiceRunning(false),
    resume: () => setServiceRunning(true),
  },
  {
    after: 'hiding and showing the browser tab',
    suspend: () => setVisibility('hidden'),
    resume: () => setVisibility('visible'),
  },
  {
    after: 'leaving and returning to the dashboard',
    suspend: () => showTab('monitoring'),
    resume: () => showTab('dashboard'),
  },
])(
  'discards an old sections response after $after',
  async ({ suspend, resume }) => {
    const sections = (name: string) => [
      {
        code: name,
        sectionName: name,
        displayName: name,
        outbounds: [],
        withTagSelect: false,
      },
    ];
    const initial = sections('initial');
    const readResult = (name: string) => ({
      success: true,
      data: sections(name),
    });
    type ResolveRead = (result: ReturnType<typeof readResult>) => void;
    let resolveFirst!: ResolveRead;
    let resolveNext!: ResolveRead;
    mocks.sections
      .mockReturnValueOnce(
        new Promise((resolve) => {
          resolveFirst = resolve;
        }),
      )
      .mockReturnValueOnce(
        new Promise((resolve) => {
          resolveNext = resolve;
        }),
      );
    store.set({
      sectionsWidget: { ...store.get().sectionsWidget, data: initial },
    });

    showTab('dashboard');
    expect(mocks.sections).toHaveBeenCalledOnce();
    suspend();
    resume();
    suspend();
    resume();
    await vi.advanceTimersByTimeAsync(0);
    expect(mocks.sections).toHaveBeenCalledOnce();

    resolveFirst(readResult('old'));
    await vi.advanceTimersByTimeAsync(0);
    expect(store.get().sectionsWidget.data).toEqual(initial);
    expect(mocks.sections).toHaveBeenCalledTimes(2);

    resolveNext(readResult('current'));
    await vi.advanceTimersByTimeAsync(0);
    expect(store.get().sectionsWidget.data).toEqual(sections('current'));
    expect(mocks.sections).toHaveBeenCalledTimes(2);
  },
);
