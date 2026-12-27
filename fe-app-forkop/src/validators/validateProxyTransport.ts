import { IS_FORKOP_LITE } from '../constants';
import { ValidationResult } from './types';

// JSON.parse rounds i64::MAX up to 2**63. The backend checks the exact
// integer, while this bound keeps the maximum valid duration usable in LuCI.
const H2_TIMEOUT_MAX = 2 ** 63;
const H2_LIMITS = new Map([
  ['maxreceivebufferperconnection', [65535, 268435456]],
  ['maxreceivebufferperstream', [1, 67108864]],
  ['maxreadframesize', [16384, 16777215]],
  ['maxdecoderheadertablesize', [1, 1048576]],
  ['maxencoderheadertablesize', [1, 1048576]],
  ['maxconcurrentstreams', [-2147483648, 2147483647]],
  ['sendpingtimeout', [1, H2_TIMEOUT_MAX]],
  ['pingtimeout', [1, H2_TIMEOUT_MAX]],
  ['writebytetimeout', [1, H2_TIMEOUT_MAX]],
]);
const H2_FLAGS = new Set([
  'strictmaxconcurrentrequests',
  'permitprohibitedciphersuites',
]);

function asRecord(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === 'object' && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : null;
}

function readJsonRecord(value: unknown): Record<string, unknown> | null {
  if (typeof value !== 'string') return asRecord(value);
  try {
    return asRecord(JSON.parse(value));
  } catch {
    return null;
  }
}

export function validateXhttpH2Params(value: unknown): string | null {
  if (value == null) return null;
  const options = asRecord(value);
  if (!options) return _('XHTTP h2Params must be an object');
  const seen = new Set<string>();
  for (const [key, item] of Object.entries(options)) {
    const name = key.toLowerCase();
    const flag = H2_FLAGS.has(name);
    const range = H2_LIMITS.get(name);
    if (!flag && !range) return _('XHTTP h2Params has an unsupported field');
    if (seen.has(name)) return _('XHTTP h2Params has a duplicate field');
    seen.add(name);
    if (item == null) continue;
    if (flag) {
      if (typeof item !== 'boolean') {
        return _('XHTTP h2Params requires a boolean') + ' (' + key + ')';
      }
    } else if (range) {
      if (typeof item !== 'number' || !Number.isInteger(item)) {
        return _('XHTTP h2Params requires an integer') + ' (' + key + ')';
      }
      if (item !== 0 && (item < range[0] || item > range[1])) {
        return _('XHTTP h2Params value is out of range') + ' (' + key + ')';
      }
    }
  }
  return null;
}

function xrayField(value: unknown, name: string): unknown {
  let result: unknown;
  for (const [key, field] of Object.entries(readJsonRecord(value) ?? {})) {
    if (key.toLowerCase() === name) result = field;
  }
  return result;
}

function validateXhttpLinkH2(params: Record<string, string>): string | null {
  const extra = readJsonRecord(params.extra);
  const settings = readJsonRecord(extra?.xhttpSettings);
  const nestedExtra = readJsonRecord(settings?.extra);
  const legacyDownload = readJsonRecord(extra?.downloadSettings);
  const legacySettings =
    legacyDownload && Object.keys(legacyDownload).length === 1
      ? asRecord(legacyDownload.xhttpSettings)
      : null;
  // Old links can place upload options in several extra envelopes. Later
  // nonempty values override earlier ones, as in the subscription parser.
  const upload =
    params.h2Params ??
    [
      extra?.h2Params,
      settings?.h2Params,
      nestedExtra?.h2Params,
      legacySettings?.h2Params,
      readJsonRecord(legacySettings?.extra)?.h2Params,
    ].reduce((selected, value) =>
      value == null || value === '' ? selected : value,
    );
  const uploadError = validateXhttpH2Params(upload);
  if (uploadError) return uploadError;

  const download = asRecord(
    params.downloadSettings ??
      extra?.downloadSettings ??
      settings?.downloadSettings ??
      nestedExtra?.downloadSettings,
  );
  if (!download) return null;
  const legacy = asRecord(download.xhttpSettings);
  if (Object.keys(download).length === 1 && legacy) {
    const value =
      legacy.extra == null
        ? legacy.h2Params
        : readJsonRecord(legacy.extra)?.h2Params;
    const error = validateXhttpH2Params(value);
    if (error) return error;
    if (
      Object.values(asRecord(value) ?? {}).some(
        (item) => item === true || (typeof item === 'number' && item !== 0),
      )
    ) {
      return _('XHTTP h2Params needs a separate download endpoint');
    }
    return null;
  }

  const downSettings =
    xrayField(download, 'xhttpsettings') ??
    xrayField(download, 'splithttpsettings');
  const downExtra = xrayField(downSettings, 'extra');
  const downH2 =
    downExtra == null
      ? xrayField(downSettings, 'h2params')
      : xrayField(downExtra, 'h2params');
  return validateXhttpH2Params(downH2);
}

export function validateProxyTransport(
  params: Record<string, string>,
  protocol: 'vless' | 'trojan',
): ValidationResult {
  const type = (params.type || 'tcp').toLowerCase();
  if (
    ![
      'tcp',
      'raw',
      'grpc',
      'http',
      'h2',
      'httpupgrade',
      'xhttp',
      'splithttp',
      'ws',
    ].includes(type)
  ) {
    return { valid: false, message: _('Unsupported proxy transport') };
  }
  if (
    params.security &&
    !['tls', 'xtls', 'reality', 'none'].includes(params.security)
  ) {
    return { valid: false, message: _('Unsupported proxy security mode') };
  }
  if (protocol === 'trojan' && params.security === 'none') {
    return { valid: false, message: _('Trojan requires TLS') };
  }
  if (params.security === 'reality' && !params.pbk) {
    return { valid: false, message: _('REALITY requires a public key') };
  }
  if (
    IS_FORKOP_LITE &&
    ['xhttp', 'splithttp'].includes(type) &&
    params.security !== 'none' &&
    !params.pbk &&
    params.alpn?.trim() === 'h3'
  ) {
    return {
      valid: false,
      message: _('XHTTP over HTTP/3 is unavailable in Xrust Lite'),
    };
  }
  if (!IS_FORKOP_LITE && ['xhttp', 'splithttp'].includes(type)) {
    const error = validateXhttpLinkH2(params);
    if (error) return { valid: false, message: error };
  }
  return { valid: true, message: _('Valid') };
}
