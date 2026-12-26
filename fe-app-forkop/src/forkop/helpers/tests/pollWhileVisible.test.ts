import { afterEach, expect, it, vi } from 'vitest';
import { pollWhileVisible } from '../pollWhileVisible';

afterEach(() => {
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

it('stops polling when hidden, refreshes once on resume, and detaches on cleanup', () => {
  vi.useFakeTimers();
  const doc = Object.assign(new EventTarget(), { visibilityState: 'hidden' });
  vi.stubGlobal('document', doc);
  const poll = vi.fn();
  const pause = vi.fn();
  const stop = pollWhileVisible(poll, 1000, pause);
  vi.advanceTimersByTime(2000);
  expect(poll).not.toHaveBeenCalled();
  expect(pause).toHaveBeenCalledTimes(1);
  doc.visibilityState = 'visible';
  doc.dispatchEvent(new Event('visibilitychange'));
  expect(poll).toHaveBeenCalledOnce();
  vi.advanceTimersByTime(1000);
  expect(poll).toHaveBeenCalledTimes(2);
  doc.visibilityState = 'hidden';
  doc.dispatchEvent(new Event('visibilitychange'));
  vi.advanceTimersByTime(2000);
  expect(pause).toHaveBeenCalledTimes(2);
  stop();
  doc.visibilityState = 'visible';
  doc.dispatchEvent(new Event('visibilitychange'));
  vi.advanceTimersByTime(1000);
  expect(poll).toHaveBeenCalledTimes(2);
  expect(pause).toHaveBeenCalledTimes(2);
});
