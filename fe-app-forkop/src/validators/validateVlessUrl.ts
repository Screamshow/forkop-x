import { ValidationResult } from './types';
import { validateProxyTransport } from './validateProxyTransport';
import { parseQueryString } from '../helpers/parseQueryString';
import { isValidPort, parseHostPort } from './hostPort';

export function validateVlessUrl(url: string): ValidationResult {
  try {
    if (!url.startsWith('vless://'))
      return {
        valid: false,
        message: 'Invalid VLESS URL: must start with vless://',
      };

    if (/\s/.test(url))
      return {
        valid: false,
        message: 'Invalid VLESS URL: must not contain spaces',
      };

    const body = url.slice('vless://'.length);

    const [mainPart] = body.split('#');

    const [userHostPort, queryString = ''] = mainPart.split('?');

    if (!userHostPort)
      return {
        valid: false,
        message: 'Invalid VLESS URL: missing host and UUID',
      };

    const [userPart, hostPortPart] = userHostPort.split('@');

    if (!userPart)
      return { valid: false, message: 'Invalid VLESS URL: missing UUID' };

    if (!hostPortPart)
      return { valid: false, message: 'Invalid VLESS URL: missing server' };

    const parsedHostPort = parseHostPort(hostPortPart);
    if (!parsedHostPort)
      return {
        valid: false,
        message: 'Invalid VLESS URL: invalid host and port',
      };
    const { host, port } = parsedHostPort;

    if (!host)
      return { valid: false, message: 'Invalid VLESS URL: missing hostname' };

    if (!port)
      return { valid: false, message: 'Invalid VLESS URL: missing port' };

    const cleanedPort = port.replace('/', '');
    if (!isValidPort(cleanedPort))
      return {
        valid: false,
        message: 'Invalid VLESS URL: invalid port number',
      };

    const params = parseQueryString(queryString);

    if (
      params.flow &&
      !['xtls-rprx-vision', 'xtls-rprx-vision-udp443'].includes(params.flow)
    ) {
      return { valid: false, message: _('Unsupported VLESS flow') };
    }
    return validateProxyTransport(params, 'vless');
  } catch (_e) {
    return { valid: false, message: _('Invalid VLESS URL: parsing failed') };
  }
}
