/** Keep one timer and refresh immediately on return to a visible tab. */
export function pollWhileVisible(
  refresh: () => void,
  interval: number,
  pause?: () => void,
) {
  let timer: ReturnType<typeof setInterval> | undefined;
  function sync() {
    clearInterval(timer);
    if (document.visibilityState === 'hidden') {
      pause?.();
      return;
    }
    timer = setInterval(refresh, interval);
    refresh();
  }
  document.addEventListener('visibilitychange', sync);
  sync();
  return () => {
    document.removeEventListener('visibilitychange', sync);
    clearInterval(timer);
  };
}
