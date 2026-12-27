/// <reference types="vite/client" />
import { afterEach, describe, expect, it, vi } from 'vitest';
import russian from '../../../../../luci-app-forkop/po/ru/forkop.po?raw';
import russianSource from '../../../../locales/forkop.ru.po?raw';
import { readTranslations } from '../../../../scripts/read-translations';
import { subscriptionApplyAlert } from '../subscriptionApplyAlert.service';

afterEach(() => vi.unstubAllGlobals());

describe('subscription apply alert', () => {
  it('shows the generic failure once in Russian if the state is unknown', () => {
    const translations = readTranslations(russianSource);
    vi.stubGlobal('_', (value: string) => translations[value] || value);
    expect(
      subscriptionApplyAlert({
        state: 'unknown',
        reason: 'apply_failed',
        section: '',
      }),
    ).toEqual({
      severity: 'error',
      title: 'Обновление подписки завершилось ошибкой',
      message:
        'Не удалось применить обновлённую конфигурацию. Подробности в системном журнале.',
    });
  });

  it('shows the specific reason in place of a generic message for an unknown state', () => {
    vi.stubGlobal('_', (value: string) => value);
    expect(
      subscriptionApplyAlert({
        state: 'unknown',
        reason: 'stage_failed',
        section: '',
      })?.message,
    ).toBe('Could not prepare the updated configuration.');
  });

  it('localizes a read failure and distinguishes it from an apply failure', () => {
    const translations = readTranslations(russianSource);
    vi.stubGlobal('_', (value: string) => translations[value] || value);
    expect(
      subscriptionApplyAlert({
        state: 'unknown',
        reason: 'config_read_failed',
        section: '',
      })?.message,
    ).toBe('Не удалось прочитать настройки Forkop.');
  });

  it('warns about pending offline persistence in Russian until the error clears', () => {
    const translations = readTranslations(russian);
    vi.stubGlobal('_', (value: string) => translations[value] || value);
    expect(
      subscriptionApplyAlert({
        state: 'applied',
        reason: 'cache_persistence_failed',
        section: 'Proxy',
      }),
    ).toEqual({
      severity: 'warning',
      title: 'Обновление подписки обработано',
      message:
        'Раздел: Proxy. Кэш для работы без интернета пока не сохранён. Forkop повторит попытку сохранения.',
    });
    expect(subscriptionApplyAlert(null)).toBeNull();
  });
  it('distinguishes a working rollback from failed recovery without an intervention instruction', () => {
    vi.stubGlobal('_', (value: string) => value);
    expect(subscriptionApplyAlert(null)).toBeNull();
    const previous = subscriptionApplyAlert({
      state: 'previous',
      section: 'Proxy',
      reason: 'hot_apply_failed',
    });
    expect(previous?.message).toContain(
      'previous working configuration is still active',
    );
    expect(previous?.message).toContain('Proxy');
    const failed = subscriptionApplyAlert({
      state: 'recovery_failed',
      section: 'Proxy',
      reason: 'rollback_failed',
    });
    expect(failed?.title).toContain('recovery failed');
    expect(failed?.message).toBe(
      'Section: Proxy The previous working configuration could not be restored.',
    );
    expect(failed?.message).not.toContain('still active');
    expect(failed?.message).not.toMatch(/intervention|required action/i);
  });
});
