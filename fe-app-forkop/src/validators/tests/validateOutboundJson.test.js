import { describe, expect, it } from 'vitest';
import { readFileSync } from 'node:fs';
import { validateOutboundJson } from '../validateOutboundJson';

const vless = {
  type: 'vless',
  tag: 'proxy',
  server: 'proxy.example',
  server_port: 443,
};

function validateNative(options) {
  return validateOutboundJson(JSON.stringify({ ...vless, ...options }));
}

function splitXhttp(downloadOptions) {
  return {
    type: 'xhttp',
    mode: 'stream-up',
    download_settings: {
      server: 'download.example',
      server_port: 443,
      transport: { type: 'xhttp' },
      ...downloadOptions,
    },
  };
}

describe('validateOutboundJson', () => {
  it('shows the multiline JSON outbound editor for Connection sections', () => {
    const section = readFileSync(
      new URL(
        '../../../../luci-app-forkop/htdocs/luci-static/resources/view/forkop/section.js',
        import.meta.url,
      ),
      'utf8',
    );
    expect(section).toMatch(
      /"outbound_jsons",\s*_\("JSON outbound"\)[\s\S]*?o\.depends\("action", "connection"\)/,
    );
    expect(section).toContain('jsonOption.rows = 12');
    expect(section).toContain('jsonOption.textarea = true');
  });

  it('accepts a direct outbound with type and tag', () => {
    expect(validateOutboundJson('{"type":"direct","tag":"direct"}').valid).toBe(
      true,
    );
  });

  it('accepts a server outbound with server and numeric server_port', () => {
    const result = validateOutboundJson(
      '{"type":"socks","tag":"proxy","server":"127.0.0.1","server_port":1080}',
    );

    expect(result.valid).toBe(true);
  });

  it('accepts HTTP only as a JSON outbound', () => {
    const result = validateOutboundJson(
      '{"type":"http","tag":"http","server":"127.0.0.1","server_port":8080}',
    );

    expect(result.valid).toBe(true);
  });

  it('accepts a URLTest outbound with referenced outbounds', () => {
    const result = validateOutboundJson(
      '{"type":"urltest","tag":"auto","outbounds":["proxy-1"],"url":"https://www.gstatic.com/generate_204"}',
    );

    expect(result.valid).toBe(true);
  });

  it('rejects empty input', () => {
    const result = validateOutboundJson('');

    expect(result.valid).toBe(false);
    expect(result.message).toBe('JSON outbound cannot be empty');
  });

  it('rejects arrays', () => {
    const result = validateOutboundJson('[{"type":"direct","tag":"direct"}]');

    expect(result.valid).toBe(false);
    expect(result.message).toBe('JSON outbound must be a JSON object');
  });

  it('requires a non-empty type field', () => {
    const result = validateOutboundJson('{"tag":"proxy"}');

    expect(result.valid).toBe(false);
    expect(result.message).toBe(
      'JSON outbound must contain a non-empty type field',
    );
  });

  it('requires a non-empty tag field', () => {
    const result = validateOutboundJson('{"type":"direct"}');

    expect(result.valid).toBe(false);
    expect(result.message).toBe(
      'JSON outbound must contain a non-empty tag field',
    );
  });

  it('rejects a tag already used by another JSON outbound', () => {
    const result = validateOutboundJson('{"type":"direct","tag":"duplicate"}', [
      'first',
      'duplicate',
    ]);

    expect(result.valid).toBe(false);
    expect(result.message).toBe('Duplicate JSON outbound tag');
  });

  it('requires server fields for common server outbound types', () => {
    const result = validateOutboundJson(
      '{"type":"socks","tag":"proxy","server":"127.0.0.1"}',
    );

    expect(result.valid).toBe(false);
    expect(result.message).toBe(
      'Server outbound must contain a numeric server_port from 1 to 65535',
    );
  });

  it('requires group outbounds for selector-like types', () => {
    const result = validateOutboundJson('{"type":"selector","tag":"select"}');

    expect(result.valid).toBe(false);
    expect(result.message).toBe(
      'Selector and URLTest outbounds must contain a non-empty outbounds array',
    );
  });

  it('accepts native Multiplex limits, defaults and an XUDP-only Vision pool', () => {
    for (const options of [
      { xray_multiplex: null },
      {
        type: 'direct',
        xray_multiplex: { maxInnerConns: 0, xudpMaxInnerConns: null },
      },
      {
        xray_multiplex: {
          maxInnerConns: 32768,
          maxReuseTimes: 2147483647,
          xudpProxyUDP443: '',
        },
      },
      {
        flow: 'xtls-rprx-vision-udp443',
        packet_encoding: 'xudp',
        multiplex: { enabled: false },
        xray_multiplex: { xudpMaxInnerConns: 4, xudpProxyUDP443: 'skip' },
      },
    ]) {
      expect(validateNative(options).valid).toBe(true);
    }
  });

  it.each([
    { xray_multiplex: [] },
    { xray_multiplex: { maxInnerConns: -1 } },
    { xray_multiplex: { maxInnerConns: 1.5 } },
    { xray_multiplex: { maxReuseTimes: 2147483648 } },
    { xray_multiplex: { xudpMaxInnerConns: '2' } },
    { xray_multiplex: { unknown: null } },
    { xray_multiplex: { xudpProxyUDP443: 'direct' } },
    { type: 'socks', xray_multiplex: { xudpMaxInnerConns: 1 } },
    {
      packet_encoding: 'packetaddr',
      xray_multiplex: { xudpMaxInnerConns: 1 },
    },
    { multiplex: { enabled: true }, xray_multiplex: { maxInnerConns: 1 } },
    { flow: 'xtls-rprx-vision', xray_multiplex: { maxInnerConns: 1 } },
  ])('rejects invalid native Xray Multiplex options %#', (options) => {
    expect(validateNative(options).valid).toBe(false);
  });

  it('accepts a pinned resolver, neutral strategies and independent XHTTP download DNS', () => {
    expect(
      validateNative({
        xray_domain_strategy: 'fOrCeIPv4v6',
        domain_strategy: 'as_is',
        domain_resolver: { server: 'bootstrap', strategy: 'as_is' },
        transport: splitXhttp({ xray_domain_strategy: 'UseIPv6' }),
      }).valid,
    ).toBe(true);
    expect(
      validateNative({
        type: 'http',
        xray_domain_strategy: 'AsIs',
        detour: 'proxy',
      }).valid,
    ).toBe(true);
    expect(
      validateNative({
        transport: splitXhttp({ xray_domain_strategy: 'ForceIPv4' }),
      }).valid,
    ).toBe(true);
  });

  it.each([
    { xray_domain_strategy: 'ipv4_only' },
    { xray_domain_strategy: [] },
    { type: 'http', xray_domain_strategy: 'ForceIPv4' },
    { detour: 'hop', xray_domain_strategy: 'UseIP' },
    { inet6_bind_address: '::1', xray_domain_strategy: 'UseIP' },
    { domain_strategy: 'ipv6_only', xray_domain_strategy: 'UseIP' },
    {
      domain_resolver: { strategy: 'ipv6_only' },
      xray_domain_strategy: 'UseIP',
    },
    { transport: { type: 'quic' }, xray_domain_strategy: 'UseIP' },
    { xray_freedom: { forceIP: true }, xray_domain_strategy: 'UseIP' },
    { transport: splitXhttp({ xray_domain_strategy: 'invalid' }) },
    {
      transport: splitXhttp({
        transport: { type: 'http' },
        xray_domain_strategy: 'UseIP',
      }),
    },
    {
      transport: splitXhttp({ xray_domain_strategy: 'UseIP' }),
      domain_strategy: 'ipv4_only',
    },
  ])('rejects invalid or conflicting DNS strategies %#', (options) => {
    expect(validateNative(options).valid).toBe(false);
  });

  it('accepts case-insensitive scalar and array TLS groups on either XHTTP endpoint', () => {
    expect(
      validateNative({
        tls: { enabled: true, curve_preferences: 'P256' },
        transport: splitXhttp({
          tls: {
            enabled: true,
            stack: 'rustls',
            max_version: '1.2',
            curve_preferences: ['P384', 'X25519MLKEM768'],
          },
        }),
      }).valid,
    ).toBe(true);
    expect(
      validateNative({
        tls: { enabled: false, curve_preferences: null },
        transport: splitXhttp({
          tls: {
            enabled: true,
            utls: { enabled: true },
            curve_preferences: [],
          },
        }),
      }).valid,
    ).toBe(true);
  });

  it.each([
    { curve_preferences: 'p521' },
    { curve_preferences: ['p256', false] },
    { curve_preferences: 'p256,x25519' },
    { curve_preferences: 'x25519mlkem768', max_version: '1.2' },
    { curve_preferences: 'p256', enabled: false },
    { curve_preferences: 'p256', stack: 'own' },
    { curve_preferences: 'p256', stack: 'core' },
    { curve_preferences: 'p256', utls: { enabled: true } },
    { curve_preferences: 'p256', reality: { enabled: true } },
    { curve_preferences: 'p256', fragment: true },
    { curve_preferences: 'p256', record_fragment: true },
  ])('rejects invalid TLS group settings on both endpoints %#', (options) => {
    const tls = { enabled: true, ...options };
    expect(validateNative({ tls }).valid).toBe(false);
    expect(validateNative({ transport: splitXhttp({ tls }) }).valid).toBe(
      false,
    );
  });

  it('accepts supported h2_params, defaults and independent XHTTP download options', () => {
    expect(
      validateNative({
        transport: {
          ...splitXhttp({
            transport: {
              type: 'xhttp',
              h2_params: { MaxReadFrameSize: 16384 },
            },
          }),
          h2_params: {
            maxreceivebufferperconnection: 65535,
            MaxReceiveBufferPerStream: 67108864,
            MaxDecoderHeaderTableSize: 1048576,
            MaxEncoderHeaderTableSize: 0,
            MaxConcurrentStreams: -2147483648,
            WriteByteTimeout: null,
            StrictMaxConcurrentRequests: true,
            PermitProhibitedCipherSuites: false,
          },
        },
      }).valid,
    ).toBe(true);
    expect(
      validateNative({
        transport: {
          ...splitXhttp({ transport: { type: 'xhttp', h2_params: {} } }),
          h2_params: null,
        },
      }).valid,
    ).toBe(true);
    expect(
      validateOutboundJson(
        '{"type":"vless","tag":"proxy","server":"proxy.example","server_port":443,"transport":{"type":"xhttp","h2_params":{"PingTimeout":9223372036854775807}}}',
      ).valid,
    ).toBe(true);
  });

  it.each(
    [
      [],
      '',
      { MaxReadFrameSize: 16383 },
      { MaxReadFrameSize: 16777216 },
      { MaxReceiveBufferPerConnection: 65534 },
      { MaxReceiveBufferPerStream: 67108865 },
      { MaxDecoderHeaderTableSize: 1048577 },
      { MaxConcurrentStreams: -2147483649 },
      { MaxConcurrentStreams: 2147483648 },
      { MaxEncoderHeaderTableSize: 1.5 },
      { SendPingTimeout: -1 },
      { PingTimeout: 9223372036854778000 },
      { StrictMaxConcurrentRequests: 'true' },
      { PermitProhibitedCipherSuites: 1 },
      { ReadFrames: null },
      { MaxReadFrameSize: 16384, maxreadframesize: 0 },
    ].map((value) => [value]),
  )('rejects invalid h2_params on either XHTTP endpoint %#', (h2_params) => {
    expect(
      validateNative({ transport: { type: 'xhttp', h2_params } }).valid,
    ).toBe(false);
    expect(
      validateNative({
        transport: splitXhttp({ transport: { type: 'xhttp', h2_params } }),
      }).valid,
    ).toBe(false);
  });
});
