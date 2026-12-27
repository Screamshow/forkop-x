import { describe, it, expect } from 'vitest';
import { validateVlessUrl } from '../validateVlessUrl';

const validUrls = [
  ['Uppercase WS', 'vless://uuid@127.0.0.1:443?type=WS'],
  ['HTTP alias', 'vless://uuid@127.0.0.1:443?type=h2'],
  ['XHTTP alias', 'vless://uuid@127.0.0.1:443?type=splithttp'],
  [
    'Vision with explicit UDP/443',
    'vless://uuid@127.0.0.1:443?type=tcp&security=tls&flow=xtls-rprx-vision-udp443',
  ],
  // TCP
  [
    'tcp + none',
    'vless://94792286-7bbe-4f33-8b36-18d1bbf70723@127.0.0.1:34520?type=tcp&encryption=none&security=none#vless-tcp-none',
  ],
  [
    'tcp + reality',
    'vless://e95163dc-905e-480a-afe5-20b146288679@127.0.0.1:16399?type=tcp&encryption=none&security=reality&pbk=tqhSkeDR6jsqC-BYCnZWBrdL33g705ba8tV5-ZboWTM&fp=chrome&sni=google.com&sid=f6&spx=%2F#vless-tcp-reality',
  ],
  [
    'tcp implied + Amnezia reality',
    'vless://2b173dc1-e7e7-4824-aadc-d072dcefeaca@127.0.0.1:443?encryption=none&security=reality&flow=xtls-rprx-vision&sni=www.googletagmanager.com&fp=chrome&pbk=R3BKE4AvPMYy_JPKB2mB1cLEL8jX-qXR1hYE3Iarsmk&sid=92ca63541ff03a57#AmneziaVPN',
  ],
  [
    'tcp + tls',
    'vless://2e9e8288-060e-4da2-8b9f-a1c81826feb7@127.0.0.1:19316?type=tcp&encryption=none&security=tls&fp=chrome&alpn=h2%2Chttp%2F1.1&sni=google.com#vless-tcp-tls',
  ],
  [
    'exported TCP without security',
    'vless://94792286-7bbe-4f33-8b36-18d1bbf70723@127.0.0.1:34520?type=tcp',
  ],
  [
    'plain TCP without query parameters',
    'vless://94792286-7bbe-4f33-8b36-18d1bbf70723@127.0.0.1:34520',
  ],
  [
    'REALITY with default fingerprint',
    'vless://e95163dc-905e-480a-afe5-20b146288679@127.0.0.1:16399?security=reality&pbk=tqhSkeDR6jsqC-BYCnZWBrdL33g705ba8tV5-ZboWTM',
  ],
  // WebSocket
  [
    'ws + none',
    'vless://d86daef7-565b-4ecd-a9ee-bac847ad38e6@127.0.0.1:12928?type=ws&encryption=none&path=%2Fwspath&host=google.com&security=none#vless-websocket-none',
  ],
  [
    'ws + tls',
    'vless://fe0f0941-09a9-4e46-bc69-e00190d7bb9c@127.0.0.1:10156?type=ws&encryption=none&path=%2Fwspath&host=google.com&security=tls&fp=chrome&sni=google.com#vless-websocket-tls',
  ],
  // gRPC
  [
    'grpc + none',
    'vless://974b39e3-f7bf-42b9-933c-16699c635e77@127.0.0.1:15633?type=grpc&encryption=none&serviceName=TunService&security=none#vless-gRPC-none',
  ],
  [
    'grpc + reality',
    'vless://651e7eca-5152-46f1-baf2-d502e0af7b27@127.0.0.1:28535?type=grpc&encryption=none&serviceName=TunService&security=reality&pbk=nhZ7NiKfcqESa5ZeBFfsq9o18W-OWOAHLln9UmuVXSk&fp=chrome&sni=google.com&sid=11cbaeaa&spx=%2F#vless-gRPC-reality',
  ],
  // HTTPUpgrade
  [
    'httpupgrade + none',
    'vless://2b98f144-847f-42f7-8798-e1a32d27bdc7@127.0.0.1:47154?type=httpupgrade&encryption=none&path=%2Fhttpupgradepath&host=google.com&security=none#vless-httpupgrade-none',
  ],
  [
    'httpupgrade + tls',
    'vless://76dbd0ff-1a35-4f0c-a9ba-3c5890b7dea6@127.0.0.1:50639?type=httpupgrade&encryption=none&path=%2Fhttpupgradepath&host=google.com&security=tls&sni=google.com#vless-httpupgrade-tls',
  ],
  // XHTTP
  [
    'xhttp + none',
    'vless://c2841505-ec32-4b8d-b6dd-3e19d648c321@127.0.0.1:45507?type=xhttp&encryption=none&path=%2Fxhttppath&host=xhttp&mode=auto&security=none#vless-xhttp',
  ],
  [
    'tcp + ipv6',
    'vless://94792286-7bbe-4f33-8b36-18d1bbf70723@[2001:db8::1]:34520?type=tcp&encryption=none&security=none#vless-ipv6',
  ],
];

const invalidUrls = [
  ['Unsupported UDP', 'vless://uuid@127.0.0.1:443?type=udp'],
  ['Unsupported flow', 'vless://uuid@127.0.0.1:443?flow=other'],
  ['No prefix', 'uuid@host:443?type=tcp&security=tls'],
  ['No uuid', 'vless://@127.0.0.1:443?type=tcp&security=tls'],
  ['No host', 'vless://uuid@:443?type=tcp&security=tls'],
  ['No port', 'vless://uuid@127.0.0.1?type=tcp&security=tls'],
  ['Invalid host', 'vless://uuid@bad_host:443?type=tcp&security=tls'],
  ['Invalid port', 'vless://uuid@127.0.0.1:abc?type=tcp&security=tls'],
  [
    'Unbracketed IPv6 with port',
    'vless://uuid@2001:db8::1:443?type=tcp&security=tls',
  ],
  ['Unsupported type', 'vless://uuid@127.0.0.1:443?type=quic&security=tls'],
  ['Unsupported security', 'vless://uuid@127.0.0.1:443?security=quic'],
  ['Unsupported mKCP', 'vless://uuid@127.0.0.1:443?type=kcp&security=none'],
  [
    'reality without pbk',
    'vless://uuid@127.0.0.1:443?type=tcp&security=reality&fp=chrome',
  ],
  [
    'tcp + reality + unexpected spaces',
    'vless://e95163dc-905e-480a-afe5-20b146288679@127.0.0.1:16399?type=tcp&encryption=none&security=reality&pbk=tqhSkeDR6jsqC-BYCnZWBrdL33g705ba8tV5-ZboWTM&fp=chrome&sni= google.com&sid=f6&spx=%2F#vless-tcp-reality',
  ],
];

function xhttpUrl(extra) {
  return (
    'vless://uuid@127.0.0.1:443?security=tls&type=xhttp&extra=' +
    encodeURIComponent(JSON.stringify(extra))
  );
}

describe('validateVlessUrl', () => {
  describe.each(validUrls)('Valid URL: %s', (_desc, url) => {
    it(`returns valid=true for "${url}"`, () => {
      const res = validateVlessUrl(url);
      expect(res.valid).toBe(true);
    });
  });

  describe.each(invalidUrls)('Invalid URL: %s', (_desc, url) => {
    it(`returns valid=false for "${url}"`, () => {
      const res = validateVlessUrl(url);
      expect(res.valid).toBe(false);
    });
  });

  it('detects invalid port range', () => {
    const res = validateVlessUrl(
      'vless://uuid@127.0.0.1:99999?type=tcp&security=tls',
    );
    expect(res.valid).toBe(false);
  });

  it('validates h2Params in direct and nested upload extra settings', () => {
    expect(
      validateVlessUrl(xhttpUrl({ h2Params: { MaxReadFrameSize: 16383 } })),
    ).toEqual({
      valid: false,
      message: 'XHTTP h2Params value is out of range (MaxReadFrameSize)',
    });
    expect(
      validateVlessUrl(
        xhttpUrl({
          xhttpSettings: {
            extra: { h2Params: { StrictMaxConcurrentRequests: 'true' } },
          },
        }),
      ).valid,
    ).toBe(false);
    expect(
      validateVlessUrl(
        xhttpUrl({
          h2Params: { MaxReadFrameSize: 16383 },
          xhttpSettings: { extra: { h2Params: { MaxReadFrameSize: 16384 } } },
        }),
      ).valid,
    ).toBe(true);
  });

  it('checks the effective h2Params on a separate download connection', () => {
    const downloadSettings = {
      address: 'download.example',
      port: 443,
      network: 'xhttp',
      XHTTPSettings: { H2Params: { MaxReadFrameSize: 16383 } },
    };
    expect(validateVlessUrl(xhttpUrl({ downloadSettings })).valid).toBe(false);
    expect(
      validateVlessUrl(
        xhttpUrl({
          downloadSettings: {
            ...downloadSettings,
            XHTTPSettings: { ...downloadSettings.XHTTPSettings, Extra: {} },
          },
        }),
      ).valid,
    ).toBe(true);
    expect(
      validateVlessUrl(
        xhttpUrl({
          xhttpSettings: {
            extra: {
              downloadSettings: {
                ...downloadSettings,
                XHTTPSettings: {
                  extra: { h2Params: { StrictMaxConcurrentRequests: true } },
                },
              },
            },
          },
        }),
      ).valid,
    ).toBe(true);
  });

  it('requires an endpoint when legacy downloadSettings contains active h2Params', () => {
    expect(
      validateVlessUrl(
        xhttpUrl({
          downloadSettings: {
            xhttpSettings: { h2Params: { MaxReceiveBufferPerStream: 1 } },
          },
        }),
      ).message,
    ).toBe('XHTTP h2Params needs a separate download endpoint');
    expect(
      validateVlessUrl(
        xhttpUrl({
          downloadSettings: {
            xhttpSettings: { h2Params: { MaxReceiveBufferPerStream: 0 } },
          },
        }),
      ).valid,
    ).toBe(true);
  });
});
