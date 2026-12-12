import { renderButton } from '../../../partials';
import { showToast } from '../../../helpers/showToast';

const maxFileSize = 8 * 1024 * 1024;
const importDeadline = 5 * 60 * 1000;

interface BackupResult {
  ok: boolean;
  status: string;
  reason?: string;
  job?: string;
  source_version?: string;
}

function request(operation: string, job?: string, signal?: AbortSignal) {
  const body = new URLSearchParams({ operation, token: L.env.token });
  if (job) body.set('job', job);
  return fetch(L.url('admin', 'services', 'forkop', 'config-backup'), {
    method: 'POST',
    credentials: 'same-origin',
    cache: 'no-store',
    body,
    signal,
  });
}

export async function uploadBackup(file: File) {
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), importDeadline);
  try {
    const result = await readResult(
      await request('prepare', undefined, controller.signal),
    );
    if (!result.ok || !result.job) return result;
    const route = L.url('admin', 'services', 'forkop', 'config-backup-upload');
    const query = new URLSearchParams({ job: result.job });
    return await readResult(
      await fetch(`${route}?${query}`, {
        method: 'POST',
        credentials: 'same-origin',
        cache: 'no-store',
        headers: { 'Content-Type': 'application/octet-stream' },
        body: file,
        signal: controller.signal,
      }),
    );
  } finally {
    clearTimeout(timeout);
  }
}

async function readResult(response: Response): Promise<BackupResult> {
  const value = await response.json();
  if (typeof value?.ok !== 'boolean' || typeof value.status !== 'string')
    throw new Error(_('Backup operation failed.'));
  return value;
}

function errorMessage(result: BackupResult) {
  if (result.status === 'rolled_back')
    return _('Import failed. The previous configuration was restored.');
  if (result.status === 'recovery_required')
    return _('Import requires recovery. Check the Forkop log.');
  switch (result.reason) {
    case 'forkop_busy':
      return _('Another service action is already running');
    case 'uncommitted_configuration':
      return _('Save or discard pending Forkop changes before importing.');
    case 'job_unavailable':
      return _('The backup upload expired. Select the file again.');
    case 'interface_unavailable':
      return _(
        'The backup references a network interface unavailable on this router.',
      );
    case 'external_asset':
      return _(
        'The configuration references a file outside Forkop’s backup directories.',
      );
    case 'invalid_upload':
    case 'unreadable_backup':
    case 'unsupported_backup':
    case 'invalid_config':
    case 'invalid_configuration':
    case 'unsafe_runtime_path':
      return _('This backup file is invalid or incompatible with this router.');
    default:
      return _('Backup operation failed.');
  }
}

function exportBackup() {
  const target = 'fkp-backup-download';
  if (!document.querySelector(`iframe[name="${target}"]`)) {
    const frame = E('iframe', { name: target, hidden: true });
    frame.addEventListener('load', () => {
      try {
        const page = frame.contentDocument;
        const content = page?.body?.textContent?.trim();
        if (page?.URL === 'about:blank' || !content) return;
        showToast(errorMessage(JSON.parse(content)), 'error');
      } catch {
        showToast(_('Backup operation failed.'), 'error');
      }
    });
    document.body.appendChild(frame);
  }

  const form = E(
    'form',
    {
      method: 'post',
      action: L.url('admin', 'services', 'forkop', 'config-backup'),
      target,
      hidden: true,
    },
    [
      E('input', { type: 'hidden', name: 'operation', value: 'export' }),
      E('input', { type: 'hidden', name: 'token', value: L.env.token }),
    ],
  );
  document.body.appendChild(form);
  form.submit();
  form.remove();
}

export async function importBackup(job: string): Promise<BackupResult | null> {
  const deadline = Date.now() + importDeadline;
  let operation = 'import';
  while (Date.now() < deadline) {
    const controller = new AbortController();
    const timeout = setTimeout(
      () => controller.abort(),
      Math.min(15000, deadline - Date.now()),
    );
    try {
      const result = await readResult(
        await request(operation, job, controller.signal),
      );
      if (Date.now() >= deadline) break;
      if (!result.ok || result.status !== 'running') return result;
    } catch {
      // A lost import reply is ambiguous. Only query the original job.
    } finally {
      clearTimeout(timeout);
    }
    operation = 'status';
    const remaining = deadline - Date.now();
    if (remaining <= 0) break;
    await new Promise((resolve) =>
      setTimeout(resolve, Math.min(1000, remaining)),
    );
  }
  return null;
}

function confirmBackupImport(job: string, version?: string) {
  const status = E('div', {
    class: 'fkp-backup-dialog__status',
    role: 'status',
  });
  const cancel = renderButton({
    text: _('Cancel'),
    onClick: () => {
      void request('cancel', job).catch(() => undefined);
      ui.hideModal();
    },
  });
  const confirm = renderButton({
    text: _('Import'),
    classNames: ['cbi-button-save'],
    onClick: () => {
      cancel.disabled = true;
      confirm.disabled = true;
      status.textContent = _('Importing configuration…');
      void (async () => {
        try {
          const result = await importBackup(job);
          if (
            result?.ok &&
            (result.status === 'applied' || result.status === 'saved')
          ) {
            window.location.reload();
            return;
          }
          status.textContent =
            !result || result.ok
              ? _('Could not confirm the import result. Check Forkop status.')
              : errorMessage(result);
        } catch {
          status.textContent = _(
            'Could not confirm the import result. Check Forkop status.',
          );
        }
        cancel.textContent = _('Close');
        cancel.disabled = false;
      })();
    },
  });

  ui.showModal(
    _('Import configuration'),
    E('div', { class: 'fkp-backup-dialog' }, [
      ...(version ? [E('p', {}, `Forkop X ${version}`)] : []),
      E(
        'p',
        {},
        _(
          'Import replaces all saved Forkop X settings with the settings from this file.',
        ),
      ),
      status,
      E('div', { class: 'fkp-backup-dialog__actions' }, [cancel, confirm]),
    ]),
  );
}

function chooseBackup() {
  const input = E('input', {
    type: 'file',
    accept: '.forkop-backup,application/json',
    hidden: true,
  });
  const filename = E(
    'span',
    { class: 'fkp-backup-dialog__filename', role: 'status' },
    _('No file selected'),
  );
  const choose = renderButton({
    text: _('Choose file'),
    onClick: () => input.click(),
  });
  const status = E('div', {
    class: 'fkp-backup-dialog__status',
    role: 'status',
  });
  const cancel = renderButton({
    text: _('Cancel'),
    onClick: () => ui.hideModal(),
  });
  const inspect = renderButton({
    text: _('Continue'),
    disabled: true,
    onClick: () => {
      const file = input.files?.[0];
      if (!file) return;
      if (!file.size || file.size > maxFileSize) {
        status.textContent = _('Select a backup file up to 8 MB.');
        return;
      }

      cancel.disabled = true;
      inspect.disabled = true;
      input.disabled = true;
      choose.disabled = true;
      status.textContent = _('Checking backup…');
      void (async () => {
        try {
          const result = await uploadBackup(file);
          if (result.ok && result.status === 'valid' && result.job) {
            confirmBackupImport(result.job, result.source_version);
            return;
          }
          status.textContent = errorMessage(result);
        } catch {
          status.textContent = _('Backup operation failed.');
        }
        cancel.disabled = false;
        input.disabled = false;
        choose.disabled = false;
        inspect.disabled = false;
      })();
    },
  });
  input.addEventListener('change', () => {
    const file = input.files?.[0];
    filename.textContent = file?.name || _('No file selected');
    inspect.disabled = !file;
    status.textContent = '';
  });
  ui.showModal(
    _('Import configuration'),
    E('div', { class: 'fkp-backup-dialog' }, [
      E('div', { class: 'fkp-backup-dialog__file' }, [input, choose, filename]),
      status,
      E('div', { class: 'fkp-backup-dialog__actions' }, [cancel, inspect]),
    ]),
  );
}

export function renderConfigurationBackup(disabled: boolean) {
  return E('div', { class: 'fkp_updates-page__component' }, [
    E('div', { class: 'fkp_updates-page__component__header' }, [
      E(
        'b',
        { class: 'fkp_updates-page__component__title' },
        _('Configuration backup'),
      ),
    ]),
    E('div', { class: 'fkp_updates-page__component__actions' }, [
      E('div', { class: 'fkp_updates-page__component__actions-main' }, [
        renderButton({ text: _('Export'), disabled, onClick: exportBackup }),
        renderButton({ text: _('Import'), disabled, onClick: chooseBackup }),
      ]),
    ]),
  ]);
}
