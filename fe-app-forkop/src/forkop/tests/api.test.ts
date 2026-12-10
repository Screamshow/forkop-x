import { afterEach, expect, it, vi } from 'vitest';
import { createBaseApiRequest } from '../api';

afterEach(() => {
  vi.useRealTimers();
});

it('times out while reading a stalled response body', async () => {
  vi.useFakeTimers();
  const json = vi.fn(() => new Promise<never>(() => {}));
  const response = { ok: true, json } as unknown as Response;
  const pending = createBaseApiRequest(() => Promise.resolve(response), {
    timeoutMs: 100,
    operationName: 'diagnostic check',
    timeoutMessage: 'Request timed out',
  });

  await vi.advanceTimersByTimeAsync(100);

  expect(json).toHaveBeenCalledOnce();
  await expect(pending).resolves.toEqual({
    success: false,
    message: 'Request timed out',
  });
});
