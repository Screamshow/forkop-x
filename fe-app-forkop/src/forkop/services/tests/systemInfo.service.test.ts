import { beforeEach, describe, expect, it, vi } from 'vitest';
import { store } from '../store.service';
import { ensureSystemInfo } from '../systemInfo.service';

const getSystemInfo = vi.hoisted(() => vi.fn());

vi.mock('../../methods', () => ({ ForkopShellMethods: { getSystemInfo } }));

const optimizedState = {
  success: true,
  data: { packet_steering_mode: '2', packet_steering_optimized: true },
};

function setRestorePending(loading: boolean) {
  store.set({
    updatesActions: {
      ...store.get().updatesActions,
      packetSteeringRestore: { loading },
    },
  });
}

describe('Packet Steering diagnostics', () => {
  beforeEach(() => {
    store.reset();
    getSystemInfo.mockReset();
  });

  it('rechecks cached mode and optimization with a forced refresh', async () => {
    getSystemInfo.mockResolvedValueOnce(optimizedState);
    await expect(ensureSystemInfo()).resolves.toMatchObject({
      packet_steering_mode: '2',
      packet_steering_optimized: true,
    });

    getSystemInfo.mockResolvedValueOnce({
      success: true,
      data: { packet_steering_mode: '1' },
    });
    const refreshed = ensureSystemInfo({ force: true });
    expect(store.get().diagnosticsSystemInfo.packet_steering_optimized).toBe(
      false,
    );
    await expect(refreshed).resolves.toMatchObject({
      packet_steering_mode: '1',
      packet_steering_optimized: false,
    });
    expect(getSystemInfo).toHaveBeenCalledTimes(2);
  });

  it.each([true, false])(
    'clears an older verification when a refresh fails (silent=%s)',
    async (silent) => {
      getSystemInfo.mockResolvedValueOnce(optimizedState);
      await ensureSystemInfo();

      getSystemInfo.mockResolvedValueOnce({ success: false });
      await expect(
        ensureSystemInfo({ force: true, silent }),
      ).resolves.toMatchObject({
        loading: false,
        loaded: silent,
        packet_steering_mode: silent ? '2' : '',
        packet_steering_optimized: false,
      });
    },
  );

  it('discards verification from a request that overlaps a pending action', async () => {
    getSystemInfo.mockResolvedValueOnce(optimizedState);
    await ensureSystemInfo();
    setRestorePending(true);
    expect(store.get().diagnosticsSystemInfo.packet_steering_optimized).toBe(
      false,
    );

    getSystemInfo.mockResolvedValueOnce(optimizedState);
    const overlapping = ensureSystemInfo({ force: true, silent: true });
    setRestorePending(false);
    await expect(overlapping).resolves.toMatchObject({
      packet_steering_optimized: false,
    });

    getSystemInfo.mockResolvedValueOnce(optimizedState);
    await expect(
      ensureSystemInfo({ force: true, silent: true }),
    ).resolves.toMatchObject({ packet_steering_optimized: true });
  });
});
