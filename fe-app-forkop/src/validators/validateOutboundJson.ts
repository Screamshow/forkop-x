import { IS_FORKOP_LITE } from '../constants';
import { ValidationResult } from './types';
import { validateXhttpH2Params } from './validateProxyTransport';

const SERVER_OUTBOUND_TYPES = new Set([
  'vless',
  'vmess',
  'trojan',
  'shadowsocks',
  'socks',
  'http',
  'hysteria2',
  'hysteria',
]);
const XRAY_MUX_LIMITS = new Set([
  'maxInnerConns',
  'maxReuseTimes',
  'xudpMaxInnerConns',
  'xudpMaxReuseTimes',
]);
const XRAY_DOMAIN_STRATEGIES = new Set([
  '',
  'asis',
  'useip',
  'forceip',
  'useipv4',
  'forceipv4',
  'useipv6',
  'forceipv6',
  'useipv4v6',
  'useipv6v4',
  'forceipv4v6',
  'forceipv6v4',
]);
const XRAY_DOMAIN_OUTBOUND_TYPES = new Set([
  'direct',
  'vless',
  'trojan',
  'socks',
]);
const TLS_CURVES = new Set(['p256', 'p384', 'x25519', 'x25519mlkem768']);

function invalid(message: string): ValidationResult {
  return { valid: false, message };
}

function isPlainObject(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === 'object' && !Array.isArray(value);
}

function nonEmptyString(value: unknown): value is string {
  return typeof value === 'string' && value.trim().length > 0;
}

function validateServerPort(value: unknown): boolean {
  return (
    typeof value === 'number' &&
    Number.isInteger(value) &&
    value >= 1 &&
    value <= 65535
  );
}

function validateOutbounds(value: unknown): boolean {
  return (
    Array.isArray(value) &&
    value.length > 0 &&
    value.every((item) => nonEmptyString(item))
  );
}

function usesXhttpHttp3(transport: Record<string, unknown>, tls: unknown) {
  const params = transport.quic_params;
  if (isPlainObject(params) && Object.keys(params).length > 0) return true;
  if (!isPlainObject(tls) || tls.enabled !== true) return false;
  if (isPlainObject(tls.reality) && tls.reality.enabled === true) return false;
  return (
    tls.alpn === 'h3' ||
    (Array.isArray(tls.alpn) && tls.alpn.length === 1 && tls.alpn[0] === 'h3')
  );
}

function validateXrayMultiplex(
  outbound: Record<string, unknown>,
  type: string,
): string | null {
  const mux = outbound.xray_multiplex;
  if (mux == null) return null;
  if (!isPlainObject(mux)) return _('xray_multiplex must be an object');

  for (const [key, value] of Object.entries(mux)) {
    if (XRAY_MUX_LIMITS.has(key)) {
      if (
        value != null &&
        (typeof value !== 'number' ||
          !Number.isInteger(value) ||
          value < 0 ||
          value > 2147483647)
      ) {
        return _('xray_multiplex limits must be non-negative 32-bit integers');
      }
    } else if (key === 'xudpProxyUDP443') {
      if (
        value != null &&
        !['', 'reject', 'allow', 'skip'].some((mode) => mode === value)
      ) {
        return _('xudpProxyUDP443 must be reject, allow or skip');
      }
    } else {
      return _('xray_multiplex contains an unknown field');
    }
  }

  const tcpPool =
    typeof mux.maxInnerConns === 'number' && mux.maxInnerConns > 0;
  const xudpPool =
    typeof mux.xudpMaxInnerConns === 'number' && mux.xudpMaxInnerConns > 0;
  if (!tcpPool && !xudpPool) return null;

  if (type !== 'vless') return _('Active xray_multiplex requires VLESS');
  if (
    isPlainObject(outbound.multiplex) &&
    outbound.multiplex.enabled === true
  ) {
    return _('xray_multiplex cannot be combined with native multiplex');
  }
  if (outbound.packet_encoding != null && outbound.packet_encoding !== 'xudp') {
    return _('xray_multiplex requires XUDP when packet_encoding is set');
  }
  if (tcpPool && typeof outbound.flow === 'string' && outbound.flow !== '') {
    return _('The xray_multiplex TCP pool is incompatible with Vision');
  }
  return null;
}

function validateXrayDomainStrategy(
  outbound: Record<string, unknown>,
  type: string,
  transport: Record<string, unknown> | null,
  download: Record<string, unknown> | null,
): string | null {
  for (const [strategy, separateDownload] of [
    [outbound.xray_domain_strategy, false],
    [download?.xray_domain_strategy, true],
  ] as const) {
    if (strategy == null) continue;
    if (
      typeof strategy !== 'string' ||
      !XRAY_DOMAIN_STRATEGIES.has(strategy.toLowerCase())
    ) {
      return _('Invalid xray_domain_strategy');
    }
    if (strategy === '' || strategy.toLowerCase() === 'asis') continue;

    if (separateDownload) {
      if (
        (type !== 'vless' && type !== 'trojan') ||
        transport?.type !== 'xhttp' ||
        !isPlainObject(download?.transport) ||
        download.transport.type !== 'xhttp'
      ) {
        return _(
          'The download xray_domain_strategy requires VLESS or Trojan XHTTP',
        );
      }
    } else if (!XRAY_DOMAIN_OUTBOUND_TYPES.has(type)) {
      return _('This outbound type does not support xray_domain_strategy');
    }

    const nativeStrategy = outbound.domain_strategy;
    const resolver = outbound.domain_resolver;
    const resolverStrategy = isPlainObject(resolver) ? resolver.strategy : null;
    const freedom = outbound.xray_freedom;
    if (
      nonEmptyString(outbound.detour) ||
      outbound.inet4_bind_address != null ||
      outbound.inet6_bind_address != null ||
      (nativeStrategy != null &&
        nativeStrategy !== '' &&
        nativeStrategy !== 'as_is') ||
      (resolverStrategy != null &&
        resolverStrategy !== '' &&
        resolverStrategy !== 'as_is') ||
      transport?.type === 'quic' ||
      (isPlainObject(freedom) &&
        (freedom.forceIP === true || freedom.useIPv4 === true))
    ) {
      return _(
        'xray_domain_strategy conflicts with dialer or resolver options',
      );
    }
  }
  return null;
}

function validateTlsCurves(tls: unknown): string | null {
  if (!isPlainObject(tls) || tls.curve_preferences == null) return null;
  const value = tls.curve_preferences;
  const curves = Array.isArray(value) ? value : [value];
  if (curves.length === 0) return null;
  if (
    !curves.every(
      (curve): curve is string =>
        typeof curve === 'string' && TLS_CURVES.has(curve.toLowerCase()),
    )
  ) {
    return _(
      'curve_preferences supports p256, p384, x25519 and x25519mlkem768',
    );
  }
  if (
    tls.max_version === '1.2' &&
    curves.every((curve) => curve.toLowerCase() === 'x25519mlkem768')
  ) {
    return _('TLS 1.2 requires a non-hybrid curve');
  }
  if (
    tls.enabled !== true ||
    (isPlainObject(tls.utls) && tls.utls.enabled === true) ||
    (isPlainObject(tls.reality) && tls.reality.enabled === true) ||
    tls.stack === 'core' ||
    tls.stack === 'own' ||
    tls.fragment === true ||
    tls.record_fragment === true
  ) {
    return _('curve_preferences requires plain rustls without fragmentation');
  }
  return null;
}

export function validateOutboundJson(
  value: string,
  usedTags: string[] = [],
): ValidationResult {
  const normalized = `${value || ''}`.trim();

  if (!normalized.length) {
    return invalid(_('JSON outbound cannot be empty'));
  }

  let parsed: unknown;

  try {
    parsed = JSON.parse(normalized);
  } catch {
    return { valid: false, message: _('Invalid JSON format') };
  }

  if (!isPlainObject(parsed)) {
    return invalid(_('JSON outbound must be a JSON object'));
  }

  if (!nonEmptyString(parsed.type)) {
    return invalid(_('JSON outbound must contain a non-empty type field'));
  }

  if (!nonEmptyString(parsed.tag)) {
    return invalid(_('JSON outbound must contain a non-empty tag field'));
  }

  const tag = parsed.tag.trim();
  if (usedTags.some((usedTag) => `${usedTag || ''}`.trim() === tag)) {
    return invalid(_('Duplicate JSON outbound tag'));
  }

  const type = parsed.type.trim().toLowerCase();

  if (IS_FORKOP_LITE) {
    if (type === 'masque' || type === 'tailscale') {
      return invalid(_('Unsupported outbound type'));
    }
    const transport = parsed.transport;
    if (isPlainObject(transport) && transport.type === 'xhttp') {
      const download = transport.download_settings;
      if (
        usesXhttpHttp3(transport, parsed.tls) ||
        (isPlainObject(download) &&
          isPlainObject(download.transport) &&
          usesXhttpHttp3(download.transport, download.tls))
      ) {
        return invalid(_('XHTTP over HTTP/3 is unavailable in Xrust Lite'));
      }
    }
  }

  if (
    (type === 'selector' || type === 'urltest') &&
    !validateOutbounds(parsed.outbounds)
  ) {
    return invalid(
      _(
        'Selector and URLTest outbounds must contain a non-empty outbounds array',
      ),
    );
  }

  if (SERVER_OUTBOUND_TYPES.has(type)) {
    if (!nonEmptyString(parsed.server)) {
      return invalid(
        _('Server outbound must contain a non-empty server field'),
      );
    }

    if (!validateServerPort(parsed.server_port)) {
      return invalid(
        _('Server outbound must contain a numeric server_port from 1 to 65535'),
      );
    }
  } else if (
    parsed.server_port !== undefined &&
    !validateServerPort(parsed.server_port)
  ) {
    return invalid(_('server_port must be a number from 1 to 65535'));
  }

  if (parsed.outbounds !== undefined && !validateOutbounds(parsed.outbounds)) {
    return invalid(_('outbounds must be a non-empty array of strings'));
  }

  if (parsed.detour !== undefined && !nonEmptyString(parsed.detour)) {
    return invalid(_('detour must be a non-empty string'));
  }

  if (!IS_FORKOP_LITE) {
    const transport = isPlainObject(parsed.transport) ? parsed.transport : null;
    const download = isPlainObject(transport?.download_settings)
      ? transport.download_settings
      : null;
    const downloadTransport = isPlainObject(download?.transport)
      ? download.transport
      : null;
    const advancedError =
      validateXrayMultiplex(parsed, type) ??
      validateXrayDomainStrategy(parsed, type, transport, download) ??
      validateTlsCurves(parsed.tls) ??
      validateTlsCurves(download?.tls) ??
      validateXhttpH2Params(transport?.h2_params) ??
      validateXhttpH2Params(downloadTransport?.h2_params);
    if (advancedError !== null) return invalid(advancedError);
  }

  return { valid: true, message: _('Valid') };
}
