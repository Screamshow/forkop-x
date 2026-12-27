/// <reference types="vite/client" />
import { afterEach, describe, expect, it, vi } from 'vitest';
import russian from '../../../locales/forkop.ru.po?raw';
import { readTranslations } from '../../../scripts/read-translations';
import { getLogErrorMessage } from './logErrorMessage.service';

afterEach(() => vi.unstubAllGlobals());

describe('log error messages', () => {
  it.each(['URLTest', 'Priority'])(
    'explains an empty %s group and keeps its labels unchanged',
    (kind) => {
      expect(
        getLogErrorMessage(
          `user.notice forkop: [fatal] Failed to generate Xrust configuration: ${kind} group 'My_Choice $& %s' in rule 'Main' has no usable proxy outbounds after filtering`,
        ),
      ).toBe(
        `No servers match the filters in ${kind} group “My_Choice $& %s” in rule “Main”. Check the filters and update the subscription again.`,
      );
    },
  );
  it('explains why the previous subscription configuration stays active', () => {
    expect(
      getLogErrorMessage(
        'user.notice forkop: [error] Cannot compare the updated subscription configuration; preserving the running runtime',
      ),
    ).toBe(
      'Could not compare the updated subscription configuration. The previous working configuration is still active.',
    );
  });
  it('uses the specific subscription failure and runtime state from the log', () => {
    expect(
      getLogErrorMessage(
        'user.notice forkop: [error] [subscription-apply-failed] previous: config_read_failed',
      ),
    ).toBe(
      'The previous working configuration is still active. Could not read the Forkop settings.',
    );
    expect(
      getLogErrorMessage(
        'user.notice forkop: [error] [subscription-apply-failed] recovery_failed: rollback_failed',
      ),
    ).toBe('The previous working configuration could not be restored.');
  });
  it('localizes a subscription generation failure and its comparison summary', () => {
    const translations = readTranslations(russian);
    vi.stubGlobal('_', (value: string) => translations[value] || value);
    expect(
      getLogErrorMessage(
        "URLTest group 'My_Choice' in rule 'Main' has no usable proxy outbounds after filtering",
      ),
    ).toBe(
      'В группе URLTest «My_Choice» правила «Main» нет серверов, подходящих под фильтры. Проверьте фильтры и повторите обновление подписки.',
    );
    expect(
      getLogErrorMessage(
        'Cannot compare the updated subscription configuration; preserving the running runtime',
      ),
    ).toBe(
      'Не удалось сравнить обновлённую конфигурацию подписки с текущей. Продолжает действовать прежняя рабочая конфигурация.',
    );
  });
  it('formats storage amounts from a syslog line', () => {
    expect(
      getLogErrorMessage(
        'Wed Oct 7 user.notice forkop: [error] Updates: Not enough flash space for Forkop update and rollback: need 11609 KiB free, have 5344 KiB',
      ),
    ).toBe(
      'Not enough storage for Forkop update and rollback. Required reserve: 11609 KiB; available: 5344 KiB.',
    );
  });
  it('accepts the conservative reserve wording', () => {
    expect(
      getLogErrorMessage(
        'Not enough flash space for Forkop update and rollback: conservative installation reserve needs 10000 KiB free, have 8000 KiB',
      ),
    ).toContain('10000 KiB; available: 8000 KiB');
  });
  it('keeps phase names and exit codes', () => {
    expect(
      getLogErrorMessage(
        "[fatal] Startup phase 'xrust-config' failed with exit status 1",
      ),
    ).toBe('Startup phase xrust-config failed (exit code 1).');
  });
  it('recognizes validation and suppressed retry messages', () => {
    expect(
      getLogErrorMessage(
        'Generated Xrust configuration is invalid: FATAL secret technical output',
      ),
    ).toContain('configuration is invalid');
    expect(
      getLogErrorMessage(
        'Forkop startup retry suppressed because the failure requires configuration or operator action; see the fatal startup error in LuCI logs',
      ),
    ).toContain('Automatic restart is paused');
  });
  it('leaves unknown errors untouched', () => {
    expect(getLogErrorMessage('Unknown backend error')).toBeNull();
  });
  it('explains both WhatsApp prerequisite failures before generic validation errors', () => {
    expect(
      getLogErrorMessage(
        'WhatsApp real DNS requires the Meta community list in an enabled routing section without source or port filters.',
      ),
    ).toContain('Restore Meta or turn off real IPs');
    expect(
      getLogErrorMessage(
        "Generated Xrust configuration is invalid: WhatsApp real DNS requires downloaded Meta subnet rules for 'vpn'",
      ),
    ).toContain('Download the Meta lists');
  });
});
