import { ValidationResult } from './types';
import { isValidPort, parseHostPort } from './hostPort';

function validSocks5Options(query: string): boolean {
  for (const [rawKey, rawValue] of new URLSearchParams(query)) {
    const key = rawKey.toLowerCase();
    const value = rawValue.trim().toLowerCase();
    if (!value) continue;

    switch (key) {
      case 'tls':
        if (!['0', 'false', 'no', 'off'].includes(value)) return false;
        break;
      case 'security':
      case 'headertype':
        if (value !== 'none') return false;
        break;
      case 'network':
      case 'type':
      case 'transport':
        if (!['tcp', 'raw', 'none'].includes(value)) return false;
        break;
      case 'detour':
      case 'dialerproxy':
      case 'dialer-proxy':
      case 'proxysettings':
      case 'finalmask':
        return false;
    }
  }
  return true;
}

function credentialBytes(value: string): number {
  // Match Forkop's byte-wise URI decoding and preserve a literal plus.
  const decoded = decodeURIComponent(value.replace(/%(?![\da-f]{2})/gi, '%25'));
  return new TextEncoder().encode(decoded).length;
}

export function validateSocksUrl(url: string): ValidationResult {
  try {
    const scheme = url.match(/^socks(4|4a|5):\/\//i);
    if (!scheme) {
      return {
        valid: false,
        message: _(
          'Invalid SOCKS URL: must start with socks4://, socks4a://, or socks5://',
        ),
      };
    }

    if (!url || /\s/.test(url)) {
      return {
        valid: false,
        message: _('Invalid SOCKS URL: must not contain spaces'),
      };
    }

    const socks5 = scheme[1] === '5';
    const [endpoint] = url.slice(scheme[0].length).split('#', 1);
    const queryStart = endpoint.indexOf('?');
    let authAndHost = endpoint;
    if (socks5 && queryStart >= 0) {
      if (!validSocks5Options(endpoint.slice(queryStart + 1))) {
        return {
          valid: false,
          message: _('Invalid SOCKS5 URL: unsupported transport options'),
        };
      }
      authAndHost = endpoint.slice(0, queryStart);
    }
    if (socks5 && authAndHost.endsWith('/'))
      authAndHost = authAndHost.slice(0, -1);
    if (socks5 && authAndHost.includes('/')) {
      return {
        valid: false,
        message: _('Invalid SOCKS5 URL: unsupported transport options'),
      };
    }
    const at = authAndHost.lastIndexOf('@');
    const [credentials, hostPortPart] =
      at >= 0
        ? [authAndHost.slice(0, at), authAndHost.slice(at + 1)]
        : [null, authAndHost];

    if (credentials !== null) {
      const colon = credentials.indexOf(':');
      const username = colon < 0 ? credentials : credentials.slice(0, colon);
      if (!username) {
        return {
          valid: false,
          message: _('Invalid SOCKS URL: missing username'),
        };
      }
      if (socks5) {
        const password = colon < 0 ? '' : credentials.slice(colon + 1);
        if (
          !password ||
          credentialBytes(username) > 255 ||
          credentialBytes(password) > 255
        ) {
          return {
            valid: false,
            message: _(
              'SOCKS5 requires both a username and password of 1–255 bytes each, or no credentials',
            ),
          };
        }
      }
    }

    if (!hostPortPart) {
      return {
        valid: false,
        message: _('Invalid SOCKS URL: missing host and port'),
      };
    }

    const parsedHostPort = parseHostPort(hostPortPart);
    if (!parsedHostPort) {
      return {
        valid: false,
        message: _('Invalid SOCKS URL: invalid host and port'),
      };
    }
    const { host, port } = parsedHostPort;

    if (!host) {
      return {
        valid: false,
        message: _('Invalid SOCKS URL: missing hostname or IP'),
      };
    }

    if (!port) {
      return { valid: false, message: _('Invalid SOCKS URL: missing port') };
    }

    if (!isValidPort(port)) {
      return {
        valid: false,
        message: _('Invalid SOCKS URL: invalid port number'),
      };
    }
  } catch (_e) {
    return { valid: false, message: _('Invalid SOCKS URL: parsing failed') };
  }

  return { valid: true, message: _('Valid') };
}
