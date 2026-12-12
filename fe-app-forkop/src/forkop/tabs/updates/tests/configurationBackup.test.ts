import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { importBackup, uploadBackup } from '../configurationBackup';

vi.mock('../../../../partials', () => ({ renderButton: vi.fn() }));

beforeEach(() => {
  vi.useFakeTimers();
  vi.stubGlobal('L', { env: { token: 'test' }, url: () => '/test' });
});
afterEach(() => {
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

it.each(['headers', 'body'])(
  'bounds a stalled import %s and only retries status',
  async (phase) => {
    const calls: string[] = [];
    vi.stubGlobal(
      'fetch',
      vi.fn(async (_url, { body, signal }) => {
        calls.push(body.get('operation') + '/' + body.get('job'));
        const stall = () =>
          new Promise((_, reject) =>
            signal.addEventListener('abort', () => reject(signal.reason)),
          );
        return phase === 'headers' ? stall() : { json: stall };
      }),
    );
    const result = importBackup('test-job');
    await vi.advanceTimersByTimeAsync(300000);
    await expect(result).resolves.toBeNull();
    expect(calls.shift()).toBe('import/test-job');
    expect([...new Set(calls)]).toEqual(['status/test-job']);
    expect(vi.getTimerCount()).toBe(0);
  },
);

it.each(['prepare', 'upload', 'body'])(
  'bounds preflight stalled at %s',
  async (phase) => {
    vi.stubGlobal(
      'fetch',
      vi.fn(async (_url, { body, signal }) => {
        const stall = () =>
          new Promise((_, reject) =>
            signal.addEventListener('abort', () => reject(signal.reason)),
          );
        if (phase === 'prepare') return stall();
        if (body instanceof URLSearchParams)
          return {
            json: async () => ({
              ok: true,
              status: 'waiting_upload',
              job: 'test-job',
            }),
          };
        return phase === 'upload' ? stall() : { json: stall };
      }),
    );
    const result = expect(uploadBackup({} as File)).rejects.toMatchObject({
      name: 'AbortError',
    });
    await vi.advanceTimersByTimeAsync(300000);
    await result;
    expect(vi.getTimerCount()).toBe(0);
  },
);
