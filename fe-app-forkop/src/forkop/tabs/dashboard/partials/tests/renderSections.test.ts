import { afterEach, describe, expect, it, vi } from 'vitest';

import { Forkop } from '../../../../types';
import { getOutboundFooterLabel } from '../getOutboundFooterLabel';
import { renderSections } from '../renderSections';

vi.mock('../../../../services/tab.service', () => ({ TabServiceInstance: {} }));
vi.hoisted(() => vi.stubGlobal('__FORKOP_RUSSIAN__', '{}'));

afterEach(() => vi.unstubAllGlobals());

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

it.each([
  ['available', 'Balancer available', 'available', 'lucide-check'],
  ['direct', 'Balancer unavailable', 'unavailable', 'lucide-x'],
  ['fallback', 'Balancer unavailable', 'unavailable', 'lucide-x'],
  ['blocked', 'Balancer unavailable', 'unavailable', 'lucide-x'],
  ['unavailable', 'Balancer unavailable', 'unavailable', 'lucide-x'],
  ['unverified', undefined, undefined, undefined],
  [undefined, undefined, undefined, undefined],
] as const)(
  'renders a selectable provider card for status %s without member details',
  (balancerStatus, label, tone, icon) => {
    const render = vi.fn(
      (tag: string, attrs: Record<string, unknown>, children: unknown) => ({
        tag,
        attrs,
        children,
      }),
    );
    vi.stubGlobal('E', render);
    vi.stubGlobal('document', {
      createElementNS: () => {
        const attrs: Record<string, string> = {};
        return {
          attrs,
          setAttribute: (name: string, value: string) => {
            attrs[name] = value;
          },
          appendChild: vi.fn(),
        };
      },
    });
    const choose = vi.fn();
    const description = balancerStatus
      ? 'Provider host description'
      : undefined;
    const item = outbound({
      code: 'provider-balance',
      displayName: 'Provider group',
      description,
      type: 'LoadBalance',
      providerBalancer: true,
      balancerStatus,
      latency: 223,
      urlTestInfo: {
        code: 'provider-balance',
        displayName: 'Provider group',
        selectedName: 'proxy-5',
        outbounds: [],
      },
    });

    renderSections({
      loading: false,
      failed: false,
      section: {
        code: 'main-out',
        sectionName: 'main',
        displayName: 'Main',
        withTagSelect: true,
        latencyTestCodes: [item.code],
        outbounds: [item],
      },
      onTestLatency: vi.fn(),
      onChooseOutbound: choose,
      onShowUrlTestInfo: vi.fn(),
      onShowPriorityInfo: vi.fn(),
      onUpdateSubscription: vi.fn(),
      latencyFetching: false,
      subscriptionUpdating: false,
      isPriorityMembersExpanded: () => false,
      onPriorityMembersToggle: vi.fn(),
    });

    const card = render.mock.results
      .map(({ value }) => value)
      .find(({ attrs }) =>
        String(attrs.class).includes('outbound-grid__item--selectable'),
      )!;
    const content = JSON.stringify(card);
    expect(content).toContain('Provider group');
    if (label) {
      const descriptionLine = render.mock.results
        .map(({ value }) => value)
        .find(({ attrs }) =>
          String(attrs.class).endsWith('outbound-grid__item__type'),
        );
      const lineContent = JSON.stringify(descriptionLine);
      expect(lineContent).toContain(description);
      expect(lineContent).toContain(`"aria-label":"${label}"`);
      expect(lineContent).toContain(
        `fkp_dashboard-page__balancer-status--${tone}`,
      );
      expect(lineContent).toContain(icon);
    } else {
      expect(content).not.toContain('fkp_dashboard-page__balancer-status');
    }
    expect(content).not.toMatch(/proxy-5|223ms|LoadBalance|"tag":"button"/);
    if (description) {
      expect(content).toContain(description);
    } else {
      expect(content).not.toContain('outbound-grid__item__footer');
    }
    expect(card.attrs.click).toBeTypeOf('function');
    (card.attrs.click as () => void)();
    expect(choose).toHaveBeenCalledWith('main', 'main-out', item.code);
  },
);
