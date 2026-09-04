import { describe, expect, it } from 'vitest';

import { Forkop } from '../../../../types';
import { getOutboundFooterLabel } from '../getOutboundFooterLabel';

function outbound(options: Partial<Forkop.Outbound>): Forkop.Outbound {
  return {
    code: 'proxy',
    displayName: 'proxy',
    latency: 0,
    type: 'VLESS',
    selected: false,
    ...options,
  };
}

describe('getOutboundFooterLabel', () => {
  it('shows the active URLTest member instead of the group type', () => {
    expect(
      getOutboundFooterLabel(
        outbound({
          urlTestInfo: {
            code: 'auto',
            displayName: 'Automatic',
            selectedName: 'edge.example',
            outbounds: [],
          },
        }),
      ),
    ).toBe('edge.example');
  });

  it('shows the active Priority member instead of the group type', () => {
    expect(
      getOutboundFooterLabel(
        outbound({
          type: 'Priority',
          priorityInfo: {
            code: 'priority',
            displayName: 'Priority',
            selectedName: 'Latvia primary',
            outbounds: [],
          },
        }),
      ),
    ).toBe('Latvia primary');
  });

  it('shows Server Description for a regular host and falls back to protocol', () => {
    expect(
      getOutboundFooterLabel(outbound({ description: 'Upstream Tube' })),
    ).toBe('Upstream Tube');
    expect(getOutboundFooterLabel(outbound({}))).toBe('VLESS');
  });
});
