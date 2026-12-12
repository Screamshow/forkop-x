import { IS_FORKOP_LITE } from '../constants';
import { ValidationResult } from './types';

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
  return { valid: true, message: _('Valid') };
}
