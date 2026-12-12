import { ValidationResult } from './types';
import { validateVlessUrl } from './validateVlessUrl';
import { validateTrojanUrl } from './validateTrojanUrl';
import { validateSocksUrl } from './validateSocksUrl';
import { validateHysteria2Url } from './validateHysteriaUrl';

export function validateProxyUrl(url: string): ValidationResult {
  const trimmedUrl = url.trim();

  if (/^(?:vmess|ss):\/\//i.test(trimmedUrl)) {
    return {
      valid: false,
      message: _(
        'VMess and Shadowsocks are unavailable with the Forkop Xrust client',
      ),
    };
  }

  if (trimmedUrl.startsWith('vless://')) {
    return validateVlessUrl(trimmedUrl);
  }

  if (trimmedUrl.startsWith('trojan://')) {
    return validateTrojanUrl(trimmedUrl);
  }

  if (/^socks(4|4a|5):\/\//i.test(trimmedUrl)) {
    return validateSocksUrl(trimmedUrl);
  }

  if (
    trimmedUrl.startsWith('hysteria2://') ||
    trimmedUrl.startsWith('hy2://')
  ) {
    return validateHysteria2Url(trimmedUrl);
  }

  return {
    valid: false,
    message: _(
      'URL must start with vless://, trojan://, socks5://, hysteria2://, or hy2://',
    ),
  };
}
