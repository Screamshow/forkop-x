import { afterEach, expect, it, vi } from 'vitest';
import { showToast } from '../../../../helpers/showToast';
import { ForkopShellMethods } from '../../../methods';
import { store } from '../../../services/store.service';
import type { Forkop } from '../../../types';
import { initController } from '../initController';

vi.hoisted(() => vi.stubGlobal('__FORKOP_RUSSIAN__', '{}'));
vi.mock('../../../../helpers/showToast', () => ({ showToast: vi.fn() }));
vi.mock('../../../services/tab.service', () => ({ TabServiceInstance: {} }));
vi.mock('../../../services/runtimeUiState.service', () => ({
  getCachedRuntimeUiState: () => null,
  refreshRuntimeUiState: async () => null,
  subscribeRuntimeUiState: () => () => {},
}));

interface Element {
  tag: string;
  attributes: { click?: () => void; disabled?: boolean };
  children: Child[];
  appendChild: (node: Child) => void;
  setAttribute: () => void;
}

type Child = Element | string;

function element(
  tag: string,
  attributes: Element['attributes'],
  content: Child | Child[] = [],
): Element {
  const children = Array.isArray(content) ? content : [content];
  return {
    tag,
    attributes,
    children,
    appendChild: (node) => children.push(node),
    setAttribute: () => {},
  };
}

function flatten(children: Child[]): Child[] {
  return children.flatMap((child) =>
    typeof child === 'string' ? [child] : [child, ...flatten(child.children)],
  );
}

afterEach(() => {
  store.reset();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

it('enables and restores Packet Steering through the Updates buttons', async () => {
  let visible: Child[] = [];
  vi.stubGlobal('document', {
    documentElement: { lang: 'en' },
    createElementNS: (_namespace: string, tag: string) => element(tag, {}),
    getElementById: (id: string) => {
      if (id === 'updates-status') {
        return { isConnected: true, offsetParent: {} };
      }
      if (id === 'fkp_updates-components') {
        return {
          replaceChildren: (...columns: Child[]) => {
            visible = flatten(columns);
          },
        };
      }
      return null;
    },
  });
  vi.stubGlobal('window', { scrollY: 0 });
  vi.stubGlobal('requestAnimationFrame', vi.fn());
  vi.stubGlobal('E', element);
  const findButton = (text: string) =>
    visible
      .filter((child): child is Element => typeof child !== 'string')
      .find(
        (child) =>
          child.tag === 'button' && flatten(child.children).includes(text),
      )?.attributes;
  const clickButton = (text: string) => {
    const handler = findButton(text)?.click;
    if (!handler) throw new Error(`Missing button "${text}"`);
    handler();
  };

  vi.spyOn(ForkopShellMethods, 'componentUpdateCheckCache').mockResolvedValue({
    success: true,
    data: { enabled: false, results: [] },
  });
  const systemInfo = vi.spyOn(ForkopShellMethods, 'getSystemInfo');
  const info = (
    mode: string,
    optimized: boolean,
  ): Forkop.MethodResponse<Forkop.GetSystemInfo> => ({
    success: true,
    data: {
      forkop_version: '3.4.2',
      forkop_latest_version: '3.4.2',
      luci_app_version: '3.4.2',
      xrust_version: '0.0.76',
      xrust_bittorrent_direct: 0,
      xrust_tailscale: 0,
      zapret_manager_installed: 0,
      direct_proxy_enabled: 0,
      direct_proxy_address: '',
      direct_proxy_port: '2080',
      openwrt_version: '25.12.6',
      device_model: 'Test router',
      packet_steering_mode: mode,
      packet_steering_optimized: optimized,
    },
  });
  systemInfo.mockResolvedValue(info('1', false));

  let actionId = 0;
  const start = vi
    .spyOn(ForkopShellMethods, 'componentActionStart')
    .mockImplementation(async (_component, action) => ({
      success: true,
      data: {
        success: true,
        message: '',
        job_id: `packet-steering-${action}-${++actionId}`,
      },
    }));
  vi.spyOn(ForkopShellMethods, 'uiActionAck').mockResolvedValue({
    success: true,
    data: { success: true, job_id: '', message: '' },
  });
  const wait = vi.spyOn(ForkopShellMethods, 'waitComponentActionJob');
  const result = (
    action: 'enable' | 'restore',
    mode: '1' | '2',
    message: string,
    success = true,
  ): Forkop.MethodResponse<Forkop.ComponentActionResult> => ({
    success: true,
    data: {
      component: 'packet_steering',
      action,
      running: false,
      success,
      changed: success,
      current_version: mode,
      latest_version: mode,
      message,
    },
  });

  store.set({ tabService: { current: 'updates', all: [] } });
  await initController();
  await vi.waitFor(() => {
    expect(findButton('Enable mode 2')).toBeDefined();
    expect(findButton('Enable mode 2')?.disabled).toBeFalsy();
  });
  expect(visible).toContain('Normal mode');
  expect(findButton('Restore normal mode')).toBeUndefined();

  wait.mockResolvedValueOnce(result('enable', '2', 'Packet Steering enabled'));
  systemInfo.mockResolvedValueOnce(info('2', true));
  clickButton('Enable mode 2');
  expect(start).toHaveBeenLastCalledWith(
    'packet_steering',
    'enable',
    undefined,
  );
  expect(findButton('Enable mode 2')?.disabled).toBe(true);
  await vi.waitFor(() =>
    expect(visible).toContain('Mode 2 enabled · Optimized'),
  );
  expect(wait).toHaveBeenLastCalledWith('packet-steering-enable-1');
  expect(findButton('Enable mode 2')).toBeUndefined();
  expect(showToast).toHaveBeenCalledWith('Packet Steering enabled', 'success');

  wait.mockResolvedValueOnce(result('restore', '2', 'Restore failed', false));
  systemInfo.mockResolvedValueOnce({
    success: false,
    error: 'System info unavailable',
  });
  clickButton('Restore normal mode');
  expect(start).toHaveBeenLastCalledWith(
    'packet_steering',
    'restore',
    undefined,
  );
  await vi.waitFor(() =>
    expect(showToast).toHaveBeenCalledWith('Restore failed', 'error'),
  );
  expect(visible).toContain('Mode 2 enabled');
  expect(visible).not.toContain('Mode 2 enabled · Optimized');
  expect(findButton('Restore normal mode')?.disabled).toBeFalsy();

  wait.mockResolvedValueOnce(result('restore', '1', 'Normal mode restored'));
  systemInfo.mockResolvedValueOnce({
    success: false,
    error: 'System info unavailable',
  });
  clickButton('Restore normal mode');
  await vi.waitFor(() => expect(visible).toContain('Normal mode'));
  expect(wait).toHaveBeenLastCalledWith('packet-steering-restore-3');
  expect(findButton('Restore normal mode')).toBeUndefined();
  expect(findButton('Enable mode 2')).toBeDefined();
  expect(showToast).toHaveBeenCalledWith('Normal mode restored', 'success');

  wait.mockResolvedValueOnce(result('enable', '2', 'Packet Steering enabled'));
  systemInfo.mockResolvedValueOnce(info('2', true));
  clickButton('Enable mode 2');
  await vi.waitFor(() =>
    expect(visible).toContain('Mode 2 enabled · Optimized'),
  );

  wait.mockResolvedValueOnce(
    result('restore', '1', 'NAPI affinity restoration failed', false),
  );
  systemInfo.mockResolvedValueOnce({
    success: false,
    error: 'System info unavailable',
  });
  clickButton('Restore normal mode');
  await vi.waitFor(() => {
    expect(showToast).toHaveBeenCalledWith(
      'NAPI affinity restoration failed',
      'error',
    );
    expect(visible).toContain('NAPI restore incomplete');
  });
  expect(findButton('Enable mode 2')).toBeUndefined();
  expect(systemInfo).toHaveBeenCalledTimes(6);
  wait.mockResolvedValueOnce(result('restore', '1', 'Normal mode restored'));
  systemInfo.mockResolvedValueOnce(info('1', false));
  clickButton('Restore normal mode');
  await vi.waitFor(() => expect(visible).toContain('Normal mode'));
  expect(findButton('Restore normal mode')).toBeUndefined();
  expect(findButton('Enable mode 2')).toBeDefined();
  expect(systemInfo).toHaveBeenCalledTimes(7);
});
