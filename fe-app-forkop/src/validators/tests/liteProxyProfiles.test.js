import { describe, expect, it, vi } from 'vitest';
import { validateOutboundJson } from '../validateOutboundJson';
import { validateProxyUrl } from '../validateProxyUrl';

vi.mock('../../constants', () => ({ IS_FORKOP_LITE: true }));

const outbound = {
  type: 'vless',
  tag: 'proxy',
  server: '127.0.0.1',
  server_port: 443,
};

describe('Lite proxy profile validation', () => {
  it.each(['masque', 'tailscale'])('rejects a %s outbound', (type) => {
    expect(
      validateOutboundJson(JSON.stringify({ ...outbound, type })).valid,
    ).toBe(false);
  });

  it.each([
    ['h2', true],
    ['http/1.1', true],
    ['h3', false],
  ])('checks XHTTP with ALPN %s in links and JSON', (alpn, valid) => {
    const link = 'vless://94792286-7bbe-4f33-8b36-18d1bbf70723@127.0.0.1:443';
    const tls = { enabled: true, alpn: [alpn] };
    const transport = { type: 'xhttp' };
    expect(
      validateProxyUrl(`${link}?type=xhttp&security=tls&alpn=${alpn}`).valid,
    ).toBe(valid);
    expect(
      validateOutboundJson(JSON.stringify({ ...outbound, tls, transport }))
        .valid,
    ).toBe(valid);
  });

  it('rejects HTTP/3 in a separate XHTTP download', () => {
    const transport = {
      type: 'xhttp',
      download_settings: {
        transport: { type: 'xhttp' },
        tls: { enabled: true, alpn: 'h3' },
      },
    };
    expect(
      validateOutboundJson(JSON.stringify({ ...outbound, transport })).valid,
    ).toBe(false);
  });

  it('accepts Hysteria2 with HTTP/3', () => {
    const tls = { enabled: true, alpn: ['h3'] };
    const profile = { ...outbound, type: 'hysteria2', tls };
    expect(validateOutboundJson(JSON.stringify(profile)).valid).toBe(true);
  });
});
