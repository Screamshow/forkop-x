import { getConfigSections } from './getConfigSections';
import { ClashAPI, Forkop } from '../../types';
import {
  canUseDirectClashApi,
  getClashHttpUrl,
  getProxyUrlName,
} from '../../../helpers';
import { getOutboundTagBySection } from '../../runtimeTags';
import { ForkopShellMethods } from '../shell';
import { getCachedRuntimeUiState } from '../../services/runtimeUiState.service';
import {
  isReadOnlyForkopView,
  readForkopRuntimeConfig,
  readForkopStatus,
} from '../shell/readForkopStatus';

interface IGetDashboardSectionsResponse {
  success: boolean;
  data: Forkop.OutboundGroup[];
}

type ClashProxyEntry = {
  code: string;
  value: ClashAPI.ProxyBase;
};

type PriorityLatencies = {
  groups?: Record<string, Record<string, number>>;
  latest?: Record<
    string,
    { delay?: number; start?: number; end?: number; pending?: number }
  >;
};

async function readPriorityLatencies(): Promise<PriorityLatencies> {
  try {
    const response = await readForkopStatus(
      'priority_latencies',
      undefined,
      5000,
    );
    return response.code === 0 ? JSON.parse(response.stdout) || {} : {};
  } catch {
    return {};
  }
}

function priorityMemberLatency(
  code: string,
  group: string,
  entry: ClashProxyEntry | undefined,
  measurements: PriorityLatencies,
) {
  if (!entry) return 0;
  const last = entry.value.history?.[0];
  const saved = measurements.groups?.[group]?.[code] || 0;
  const background = measurements.latest?.[code];
  const at = Date.parse(last?.time || '');
  // A shared tag can change in Clash before the worker gets its HTTP
  // response. Bound the guard in case the worker exits during the GET.
  if (
    background?.pending &&
    at >= background.pending &&
    at <= background.pending + 4000
  )
    return saved;
  // A newer sweep may already have superseded the Clash snapshot.
  if (
    background?.start != null &&
    background.end != null &&
    (at < background.start ||
      (last?.delay === background.delay && at <= background.end))
  )
    return saved;
  return last?.delay || saved;
}

type DashboardSectionCache = {
  version?: number;
  section?: string;
  skippedSubscriptionOutbounds?: { tag: string; reason: string }[];
  outboundMetadata?: Forkop.GetOutboundMetadata;
  urltestGroups?: Record<string, UrlTestCacheGroup>;
  priorityGroups?: Record<string, PriorityCacheGroup>;
  subscriptionMetadata?:
    | Forkop.SubscriptionMetadata
    | Forkop.SubscriptionMetadata[];
};

type UrlTestCacheGroup = {
  displayName?: string;
  outbounds?: string[];
  url?: string;
  interval?: string;
  tolerance?: string | number;
  interrupt_exist_connections?: boolean;
};

type XrustRuntimeConfig = {
  outbounds?: Array<
    UrlTestCacheGroup & {
      type?: string;
      tag?: string;
    }
  >;
};

type XrustRuntimeMetadata = {
  urltestGroups: Record<string, UrlTestCacheGroup>;
};

const EMPTY_RUNTIME_METADATA: XrustRuntimeMetadata = { urltestGroups: {} };
let cachedRuntimeMetadata:
  | {
      reference: Forkop.RuntimeConfigReference;
      result: Promise<XrustRuntimeMetadata>;
    }
  | undefined;

type PriorityCacheLevel = {
  id?: string;
  displayName?: string;
  order?: number;
  direct?: boolean;
  filter_mode?: string;
  detect_server_country?: string;
  outbounds?: string[];
};

type PriorityCacheGroup = {
  id?: string;
  tag?: string;
  section?: string;
  displayName?: string;
  health_url?: string;
  active_check_interval?: string;
  check_timeout?: string;
  recovery_check_interval?: string;
  pick_fastest?: boolean;
  switch_to_faster_same_priority?: boolean;
  fastest_check_interval?: string;
  interrupt_exist_connections?: boolean;
  pin_dashboard?: boolean;
  outbounds?: string[];
  levels?: PriorityCacheLevel[];
};

type PriorityLevelConfig = {
  id: string;
  displayName: string;
  order: number;
  direct: boolean;
  filterMode: string;
  detectServerCountry: string;
  country: string[];
  serverName: string[];
  regex: string[];
  excludeCountries: string[];
  excludeOutbounds: string[];
  excludeRegex: string[];
  outbounds?: string[];
};

type ItemSettingsValue = string | string[] | PriorityLevelConfig[] | undefined;
type ItemSettings = Record<string, ItemSettingsValue>;

type UrlTestConfig = {
  id: string;
  code: string;
  displayName: string;
  settings: ItemSettings;
  pinDashboard: boolean;
  showDetectedCountries: boolean;
};

type PriorityConfig = {
  id: string;
  code: string;
  displayName: string;
  settings: ItemSettings;
  pinDashboard: boolean;
  healthUrl: string;
  activeCheckInterval: string;
  checkTimeout: string;
  recoveryCheckInterval: string;
  pickFastest: boolean;
  switchToFasterSamePriority: boolean;
  fastestCheckInterval: string;
  interruptExistConnections: boolean;
  showDetectedCountries: boolean;
  levels: PriorityLevelConfig[];
};

type ChildType =
  | 'subscription_url'
  | 'section_interface'
  | 'urltest'
  | 'priority_group'
  | 'priority_level';

const DASHBOARD_SECTION_CACHE_DIR = '/var/run/forkop/section-cache';
const CLASH_API_FETCH_TIMEOUT_MS = 5000;

function getDisplayName(section: Forkop.ConfigSection) {
  return section.label || section['.name'];
}

function canFetchClashApiDirectly() {
  return canUseDirectClashApi() && typeof fetch === 'function';
}

function hasClashProxyMap(data: unknown): data is ClashAPI.Proxies {
  const proxies = (data as Partial<ClashAPI.Proxies> | null)?.proxies;
  return Boolean(
    proxies &&
      typeof proxies === 'object' &&
      !Array.isArray(proxies) &&
      Object.values(proxies).every(
        (proxy) =>
          typeof proxy?.type === 'string' &&
          (proxy.all == null ||
            (Array.isArray(proxy.all) &&
              proxy.all.every((tag) => typeof tag === 'string'))),
      ),
  );
}

async function getClashApiProxies(): Promise<
  Forkop.MethodResponse<ClashAPI.Proxies>
> {
  if (canFetchClashApiDirectly()) {
    const controller = new AbortController();
    const timeoutId = setTimeout(
      () => controller.abort(),
      CLASH_API_FETCH_TIMEOUT_MS,
    );

    try {
      const response = await fetch(`${getClashHttpUrl()}/proxies`, {
        signal: controller.signal,
      });

      if (response.ok) {
        const data: unknown = await response.json();
        if (hasClashProxyMap(data)) return { success: true, data };
      }
    } catch (_error) {
      // Fall back to rpcd below for controllers unavailable from the browser.
    } finally {
      clearTimeout(timeoutId);
    }
  }

  return ForkopShellMethods.getClashApiProxies();
}

function getListValues(value?: string[] | string) {
  if (!value) {
    return [];
  }

  if (Array.isArray(value)) {
    return value.map((item) => `${item}`.trim()).filter(Boolean);
  }

  return `${value}`
    .split(/\s+/)
    .map((item) => item.trim())
    .filter(Boolean);
}

type SettingsMap = Record<string, ItemSettings>;
type DashboardSection = Forkop.ConfigSection & {
  dashboardSubscriptionSettings: SettingsMap;
  dashboardUrlTestSettings: SettingsMap;
  dashboardPrioritySettings: SettingsMap;
};

function indexChildSections(configSections: Forkop.ConfigSection[]) {
  const children = new Map<ChildType, Map<string, Forkop.ConfigSection[]>>([
    ['subscription_url', new Map()],
    ['section_interface', new Map()],
    ['urltest', new Map()],
    ['priority_group', new Map()],
    ['priority_level', new Map()],
  ]);
  for (const section of configSections) {
    const type = section['.type'] as ChildType;
    const byOwner = children.get(type);
    if (!byOwner) continue;
    const owner = type === 'priority_level' ? section.group : section.section;
    if (!owner) continue;
    const items = byOwner.get(owner);
    if (items) items.push(section);
    else byOwner.set(owner, [section]);
  }
  return (type: ChildType, owner: string) =>
    children.get(type)?.get(owner) || [];
}

export function hydrateConfigSections(
  configSections: Forkop.ConfigSection[],
): DashboardSection[] {
  const children = indexChildSections(configSections);
  return configSections
    .filter(
      (section) =>
        section.enabled !== '0' && isConnectionAction(section.action),
    )
    .map((section) => {
      const name = section['.name'];
      const subscriptionUrlItems = children('subscription_url', name);
      const interfaceItems = children('section_interface', name);
      const urltestItems = children('urltest', name);
      const priorityGroupItems = children('priority_group', name);
      const next: DashboardSection = {
        ...section,
        dashboardSubscriptionSettings: subscriptionUrlItems.length
          ? Object.create(null)
          : itemSettingsMap(section.subscription_url_settings),
        dashboardUrlTestSettings: urltestItems.length
          ? Object.create(null)
          : itemSettingsMap(section.urltest_settings),
        dashboardPrioritySettings: priorityGroupItems.length
          ? Object.create(null)
          : itemSettingsMap(section.priority_group_settings),
      };

      if (subscriptionUrlItems.length) {
        const settings = next.dashboardSubscriptionSettings;
        next.subscription_urls = subscriptionUrlItems
          .map((item) => item.url || '')
          .filter(Boolean);
        subscriptionUrlItems.forEach((item) => {
          if (!item.url) {
            return;
          }
          settings[item.url] = {
            subscription_update_enabled: item.subscription_update_enabled,
            subscription_update_interval: item.subscription_update_interval,
            download_via_proxy_enabled: item.download_via_proxy_enabled,
            download_via_proxy_section: item.download_via_proxy_section,
            auto_user_agent: item.auto_user_agent,
            user_agent: item.user_agent,
            auto_hwid: item.auto_hwid,
            hwid: item.hwid,
            show_dashboard_metadata: item.show_dashboard_metadata,
            prefix_nodes: item.prefix_nodes,
            node_prefix: item.node_prefix,
            include_urltest_groups: item.include_urltest_groups,
            hide_urltest_group_outbounds: item.hide_urltest_group_outbounds,
            hide_detour_outbounds: item.hide_detour_outbounds,
            exclude_regex: item.exclude_regex,
          };
        });
      }

      if (interfaceItems.length) {
        next.interfaces = interfaceItems
          .map((item) => item.name || '')
          .filter(Boolean);
      }

      if (urltestItems.length) {
        const settings = next.dashboardUrlTestSettings;
        next.urltests = urltestItems.map((item) => item['.name']);
        urltestItems.forEach((item) => {
          settings[item['.name']] = {
            display_name: item.name || item.display_name,
            urltest_check_interval: item.check_interval,
            urltest_tolerance: item.tolerance,
            urltest_testing_url: item.testing_url,
            interrupt_exist_connections: item.interrupt_exist_connections,
            pin_dashboard: item.pin_dashboard,
            urltest_filter_mode: item.filter_mode,
            detect_server_country: item.detect_server_country,
            urltest_include_countries: item.include_countries,
            urltest_include_outbounds: item.include_outbounds,
            urltest_include_regex: item.include_regex,
            urltest_exclude_countries: item.exclude_countries,
            urltest_exclude_outbounds: item.exclude_outbounds,
            urltest_exclude_regex: item.exclude_regex,
          };
        });
      }

      if (priorityGroupItems.length) {
        const settings = next.dashboardPrioritySettings;
        next.priority_groups = priorityGroupItems.map((item) => item['.name']);
        priorityGroupItems.forEach((item) => {
          const groupId = item['.name'];
          const levels = children('priority_level', groupId).map(
            (level, index): PriorityLevelConfig => ({
              id: level['.name'],
              displayName: level.name || level['.name'],
              order: Number.parseInt(level.order || `${index}`, 10) || 0,
              direct: level.direct === '1',
              filterMode: level.filter_mode || 'include',
              detectServerCountry: level.detect_server_country || 'flag_emoji',
              country: getListValues(level.country),
              serverName: getListValues(level.server_name),
              regex: getListValues(level.regex),
              excludeCountries: getListValues(level.exclude_countries),
              excludeOutbounds: getListValues(level.exclude_outbounds),
              excludeRegex: getListValues(level.exclude_regex),
            }),
          );

          settings[groupId] = {
            name: item.name,
            health_url: item.health_url,
            active_check_interval: item.active_check_interval,
            check_timeout: item.check_timeout,
            recovery_check_interval: item.recovery_check_interval,
            pick_fastest: item.pick_fastest,
            switch_to_faster_same_priority: item.switch_to_faster_same_priority,
            fastest_check_interval: item.fastest_check_interval,
            interrupt_exist_connections: item.interrupt_exist_connections,
            pin_dashboard: item.pin_dashboard,
            levels,
          };
        });
      }

      return next;
    });
}

function getManualProxyLinks(section: Forkop.ConfigSection) {
  return getListValues(section.selector_proxy_links);
}

function getConnectionInterfaces(section: Forkop.ConfigSection) {
  const values = getListValues(section.interfaces);
  return values.length ? values : getListValues(section.interface);
}

function getJsonOutbounds(section: Forkop.ConfigSection) {
  const values = getListValues(section.outbound_jsons);
  return values.length ? values : getListValues(section.outbound_json);
}

function isConnectionAction(action?: string) {
  return Boolean(
    action && ['connection', 'proxy', 'outbound', 'vpn'].includes(action),
  );
}

function hasSubscriptionSources(section: Forkop.ConfigSection) {
  return getSubscriptionSourceCount(section) > 0;
}

function getSubscriptionSourceCount(section: Forkop.ConfigSection) {
  return getListValues(section.subscription_urls).length;
}

function shouldSortByLatency(section: Forkop.ConfigSection) {
  return section.sort_by_latency === '1';
}

function hasConfiguredUrlTestList(section: Forkop.ConfigSection) {
  return getListValues(section.urltests).length > 0;
}

function hasConfiguredPriorityList(section: Forkop.ConfigSection) {
  return getListValues(section.priority_groups).length > 0;
}

function getUrlTestIds(section: Forkop.ConfigSection) {
  const values = getListValues(section.urltests);
  return values.length
    ? values
    : section.urltest_enabled === '1'
      ? ['urltest']
      : [];
}

function isUrlTestEnabled(section: Forkop.ConfigSection) {
  return getUrlTestIds(section).length > 0;
}

function shouldUseProxyGroup(section: Forkop.ConfigSection) {
  return (
    hasNativeTunnel(section) ||
    getManualProxyLinks(section).length > 0 ||
    hasSubscriptionSources(section) ||
    getConnectionInterfaces(section).length > 0 ||
    getJsonOutbounds(section).length > 0 ||
    isUrlTestEnabled(section) ||
    hasConfiguredPriorityList(section)
  );
}

function hasNativeTunnel(section: Forkop.ConfigSection) {
  return (
    section.native_tunnel === 'warp' || section.native_tunnel === 'amneziawg'
  );
}

function getSectionProxyConfigType(section: Forkop.ConfigSection) {
  if (hasNativeTunnel(section)) {
    return 'outbound' as const;
  }
  if (hasSubscriptionSources(section)) {
    return 'subscription' as const;
  }

  if (isUrlTestEnabled(section) && shouldUseProxyGroup(section)) {
    return 'urltest' as const;
  }

  if (getManualProxyLinks(section).length > 0) {
    return 'selector' as const;
  }

  if (getJsonOutbounds(section).length > 0) {
    return 'outbound' as const;
  }

  if (getConnectionInterfaces(section).length > 0) {
    return 'interface' as const;
  }

  if (hasConfiguredPriorityList(section)) {
    return 'selector' as const;
  }

  return undefined;
}

function getJsonOutboundDisplayName(section: Forkop.ConfigSection) {
  try {
    const parsedOutbound = JSON.parse(section.outbound_json || '{}');
    return parsedOutbound?.tag ? decodeURIComponent(parsedOutbound.tag) : '';
  } catch (_error) {
    return '';
  }
}

function buildManualLinkByCode(section: Forkop.ConfigSection) {
  const sectionName = section['.name'];

  return new Map(
    getManualProxyLinks(section).map((link, index) => [
      getOutboundTagBySection(`${sectionName}-${index + 1}`),
      link,
    ]),
  );
}

function uniqueCodes(codes: string[]) {
  return Array.from(new Set(codes.filter(Boolean)));
}

function isSelectorOutbound(outbound: Forkop.Outbound) {
  return outbound.type?.toLowerCase() === 'selector';
}

function isUrlTestProxyEntry(entry?: ClashProxyEntry) {
  return entry?.value?.type?.toLowerCase() === 'urltest';
}

function getLatencySortValue(outbound: { latency: number }) {
  const latency = Number(outbound.latency);

  return Number.isFinite(latency) && latency > 0
    ? latency
    : Number.POSITIVE_INFINITY;
}

function sortOutboundsForDashboard(
  outbounds: Forkop.Outbound[],
  options: {
    pinnedCode?: string;
    pinnedCodes?: string[];
    sortByLatency?: boolean;
  } = {},
) {
  const pinnedCodes = [
    ...(options.pinnedCode ? [options.pinnedCode] : []),
    ...(options.pinnedCodes || []),
  ].filter(Boolean);
  const pinnedRank = new Map(
    pinnedCodes.map((code, index) => [code, index] as const),
  );
  const sortByLatency = options.sortByLatency === true;

  return outbounds
    .map((outbound, index) => ({ outbound, index }))
    .sort((left, right) => {
      const leftPinned = pinnedRank.has(left.outbound.code);
      const rightPinned = pinnedRank.has(right.outbound.code);

      if (leftPinned !== rightPinned) {
        return leftPinned ? -1 : 1;
      }

      if (leftPinned && rightPinned) {
        const rankDiff =
          (pinnedRank.get(left.outbound.code) ?? 0) -
          (pinnedRank.get(right.outbound.code) ?? 0);

        if (rankDiff !== 0) {
          return rankDiff;
        }
      }

      if (sortByLatency) {
        const latencyDiff =
          getLatencySortValue(left.outbound) -
          getLatencySortValue(right.outbound);

        if (latencyDiff !== 0) {
          return latencyDiff;
        }
      }

      return left.index - right.index;
    })
    .map((item) => item.outbound);
}

function sortUrlTestMembers(outbounds: Forkop.UrlTestMember[]) {
  return outbounds
    .map((outbound, index) => ({ outbound, index }))
    .sort((left, right) => {
      if (left.outbound.selected !== right.outbound.selected) {
        return left.outbound.selected ? -1 : 1;
      }

      const latencyDiff =
        getLatencySortValue(left.outbound) -
        getLatencySortValue(right.outbound);

      if (latencyDiff !== 0) {
        return latencyDiff;
      }

      return left.index - right.index;
    })
    .map((item) => item.outbound);
}

function isSafeSectionName(sectionName: string) {
  return /^[A-Za-z0-9_-]+$/.test(sectionName);
}

function objectMap(value: unknown): Record<string, string> {
  if (!value || typeof value !== 'object' || Array.isArray(value)) {
    return {};
  }

  return Object.fromEntries(
    Object.entries(value as Record<string, unknown>)
      .filter(([, item]) => typeof item === 'string')
      .map(([key, item]) => [key, item as string]),
  );
}

function itemSettingsMap(value?: string): Record<string, ItemSettings> {
  if (!value) {
    return {};
  }

  try {
    const parsed = JSON.parse(value) as unknown;

    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
      return {};
    }

    return Object.fromEntries(
      Object.entries(parsed as Record<string, unknown>).filter(
        ([, item]) => item && typeof item === 'object' && !Array.isArray(item),
      ),
    ) as Record<string, ItemSettings>;
  } catch (_error) {
    return {};
  }
}

function itemSettingString(
  settings: ItemSettings | undefined,
  key: string,
  fallback = '',
) {
  const value = settings?.[key];
  return typeof value === 'string' ? value : fallback;
}

function itemSettingBoolean(
  settings: ItemSettings | undefined,
  key: string,
  fallback: boolean,
) {
  const value = settings?.[key];
  if (value === undefined || value === null || value === '') {
    return fallback;
  }

  return value === '1' || value === 'true';
}

function isUrlTestFilteringEnabled(settings: ItemSettings | undefined) {
  return ['exclude', 'include', 'mixed'].includes(
    itemSettingString(settings, 'urltest_filter_mode', 'disabled'),
  );
}

function getUrlTestTag(sectionName: string, id: string) {
  return getOutboundTagBySection(
    id === 'urltest'
      ? `${sectionName}-urltest`
      : `${sectionName}-urltest-${id}`,
  );
}

function getPriorityTag(sectionName: string, id: string) {
  return getOutboundTagBySection(`${sectionName}-priority-${id}`);
}

function getUrlTestDisplayName(
  section: Forkop.ConfigSection,
  id: string,
  settings: ItemSettings | undefined,
) {
  return itemSettingString(
    settings,
    'display_name',
    id === 'urltest' && !hasConfiguredUrlTestList(section) ? _('Fastest') : id,
  );
}

function getUrlTestConfigs(section: DashboardSection): UrlTestConfig[] {
  const settingsMap = section.dashboardUrlTestSettings;
  const sectionName = section['.name'];

  return getUrlTestIds(section).map((id) => {
    const settings = settingsMap[id] || {};
    const filteringEnabled = isUrlTestFilteringEnabled(settings);

    return {
      id,
      code: getUrlTestTag(sectionName, id),
      displayName: getUrlTestDisplayName(section, id, settings),
      settings,
      pinDashboard: itemSettingBoolean(settings, 'pin_dashboard', true),
      showDetectedCountries:
        filteringEnabled &&
        itemSettingString(settings, 'detect_server_country', 'flag_emoji') ===
          'country_is',
    };
  });
}

function priorityLevelConfigsFromSettings(
  settings: ItemSettings | undefined,
): PriorityLevelConfig[] {
  const value = settings?.levels;

  if (!Array.isArray(value)) {
    return [];
  }

  return value
    .flatMap((item, index) => {
      if (!item || typeof item !== 'object' || Array.isArray(item)) {
        return [];
      }

      const level = item as Partial<PriorityLevelConfig> &
        Record<string, unknown>;
      const id = `${level.id || ''}`.trim();

      if (!id) {
        return [];
      }

      return [
        {
          id,
          displayName: `${level.displayName || id}`,
          order:
            typeof level.order === 'number' && Number.isFinite(level.order)
              ? level.order
              : index,
          direct: Boolean(level.direct),
          filterMode: `${level.filterMode || 'include'}` || 'include',
          detectServerCountry:
            `${level.detectServerCountry || 'flag_emoji'}` || 'flag_emoji',
          country: getListValues(level.country as string[] | string),
          serverName: getListValues(level.serverName as string[] | string),
          regex: getListValues(level.regex as string[] | string),
          excludeCountries: getListValues(
            level.excludeCountries as string[] | string,
          ),
          excludeOutbounds: getListValues(
            level.excludeOutbounds as string[] | string,
          ),
          excludeRegex: getListValues(level.excludeRegex as string[] | string),
          outbounds: getListValues(level.outbounds as string[] | string),
        },
      ];
    })
    .sort((left, right) =>
      left.order === right.order
        ? left.id.localeCompare(right.id)
        : left.order - right.order,
    );
}

function getPriorityGroupIds(section: Forkop.ConfigSection) {
  return getListValues(section.priority_groups);
}

function getPriorityConfigs(section: DashboardSection): PriorityConfig[] {
  const settingsMap = section.dashboardPrioritySettings;
  const sectionName = section['.name'];

  return getPriorityGroupIds(section).map((id) => {
    const settings = settingsMap[id] || {};
    const levels = priorityLevelConfigsFromSettings(settings);

    return {
      id,
      code: getPriorityTag(sectionName, id),
      displayName: itemSettingString(settings, 'name', id),
      settings,
      pinDashboard: itemSettingBoolean(settings, 'pin_dashboard', true),
      healthUrl: itemSettingString(
        settings,
        'health_url',
        'https://www.gstatic.com/generate_204',
      ),
      activeCheckInterval: itemSettingString(
        settings,
        'active_check_interval',
        '5s',
      ),
      checkTimeout: itemSettingString(settings, 'check_timeout', '2s'),
      recoveryCheckInterval: itemSettingString(
        settings,
        'recovery_check_interval',
        '15s',
      ),
      pickFastest: itemSettingBoolean(settings, 'pick_fastest', false),
      switchToFasterSamePriority: itemSettingBoolean(
        settings,
        'switch_to_faster_same_priority',
        false,
      ),
      fastestCheckInterval: itemSettingString(
        settings,
        'fastest_check_interval',
        '3m',
      ),
      interruptExistConnections: itemSettingBoolean(
        settings,
        'interrupt_exist_connections',
        true,
      ),
      showDetectedCountries: levels.some(
        (level) => level.detectServerCountry === 'country_is',
      ),
      levels,
    };
  });
}

async function readDashboardSectionCache(
  sectionName: string,
): Promise<DashboardSectionCache | undefined> {
  if (!isSafeSectionName(sectionName)) {
    return undefined;
  }

  try {
    let raw: string;
    if (isReadOnlyForkopView()) {
      const response = await readForkopStatus('section_cache', sectionName);
      if (response.code !== 0) return undefined;
      raw = response.stdout;
    } else {
      raw = await fs.read(`${DASHBOARD_SECTION_CACHE_DIR}/${sectionName}.json`);
    }
    const parsed = JSON.parse(raw) as DashboardSectionCache;

    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
      return undefined;
    }

    return parsed;
  } catch (_error) {
    return undefined;
  }
}

function getUrlTestGroups(dashboardCache?: DashboardSectionCache) {
  const groups = dashboardCache?.urltestGroups;

  if (!groups || typeof groups !== 'object' || Array.isArray(groups)) {
    return {};
  }

  return groups;
}

async function loadRuntimeMetadata(
  reference: Forkop.RuntimeConfigReference,
): Promise<XrustRuntimeMetadata> {
  const parsed = JSON.parse(
    await readForkopRuntimeConfig(reference.revision),
  ) as XrustRuntimeConfig;
  const groups: Record<string, UrlTestCacheGroup> = {};
  for (const outbound of Array.isArray(parsed?.outbounds)
    ? parsed.outbounds
    : []) {
    const tag = outbound?.tag;
    if (!tag || outbound.type !== 'urltest') continue;
    groups[tag] = {
      displayName: tag,
      outbounds: Array.isArray(outbound.outbounds) ? outbound.outbounds : [],
      url: outbound.url,
      interval: outbound.interval,
      tolerance: outbound.tolerance,
      interrupt_exist_connections: outbound.interrupt_exist_connections,
    };
  }
  return { urltestGroups: groups };
}

function sameRuntimeConfig(
  current: Forkop.RuntimeConfigReference | null | undefined,
  requested: Forkop.RuntimeConfigReference,
) {
  return (
    current?.path === requested.path && current.revision === requested.revision
  );
}

export function invalidateDashboardRuntimeMetadata() {
  cachedRuntimeMetadata = undefined;
}

async function readRuntimeMetadata(): Promise<XrustRuntimeMetadata> {
  const reference = getCachedRuntimeUiState()?.runtime_config;
  if (!reference) {
    invalidateDashboardRuntimeMetadata();
    return EMPTY_RUNTIME_METADATA;
  }

  if (
    !cachedRuntimeMetadata ||
    !sameRuntimeConfig(cachedRuntimeMetadata.reference, reference)
  ) {
    const result = loadRuntimeMetadata(reference).catch(() => {
      if (cachedRuntimeMetadata?.result === result)
        cachedRuntimeMetadata = undefined;
      return EMPTY_RUNTIME_METADATA;
    });
    cachedRuntimeMetadata = { reference, result };
  }

  const entry = cachedRuntimeMetadata;
  const metadata = await entry.result;
  return cachedRuntimeMetadata === entry &&
    sameRuntimeConfig(getCachedRuntimeUiState()?.runtime_config, reference)
    ? metadata
    : EMPTY_RUNTIME_METADATA;
}

function mergeUrlTestGroups(
  cachedGroups: Record<string, UrlTestCacheGroup>,
  runtimeGroups: Record<string, UrlTestCacheGroup>,
) {
  const merged = { ...cachedGroups };
  for (const [tag, runtimeGroup] of Object.entries(runtimeGroups)) {
    merged[tag] = {
      ...cachedGroups[tag],
      ...runtimeGroup,
      displayName: cachedGroups[tag]?.displayName || runtimeGroup.displayName,
    };
  }
  return merged;
}

function getPriorityGroups(dashboardCache?: DashboardSectionCache) {
  const groups = dashboardCache?.priorityGroups;

  if (!groups || typeof groups !== 'object' || Array.isArray(groups)) {
    return {};
  }

  return groups;
}

function getOutboundDisplayName(
  code: string,
  entry: ClashProxyEntry | undefined,
  link: string,
  outboundMetadata?: Forkop.GetOutboundMetadata,
) {
  const metadataName = outboundMetadata?.names?.[code];
  const linkName = getProxyUrlName(link);
  const descriptiveMetadataName = metadataName === code ? '' : metadataName;
  const descriptiveLinkName = linkName === code ? '' : linkName;

  return (
    descriptiveLinkName ||
    descriptiveMetadataName ||
    metadataName ||
    linkName ||
    entry?.value?.name ||
    code
  );
}

function buildUrlTestInfo({
  code,
  sectionName,
  displayName,
  entry,
  groupCache,
  proxyByCode,
  manualLinkByCode,
  outboundMetadata,
  showDetectedCountries,
}: {
  code: string;
  sectionName: string;
  displayName: string;
  entry?: ClashProxyEntry;
  groupCache?: UrlTestCacheGroup;
  proxyByCode: Map<string, ClashProxyEntry>;
  manualLinkByCode: Map<string, string>;
  outboundMetadata?: Forkop.GetOutboundMetadata;
  showDetectedCountries: boolean;
}): Forkop.UrlTestInfo {
  const childCodes = uniqueCodes(
    groupCache?.outbounds?.length
      ? groupCache.outbounds
      : entry?.value.all || [],
  );
  const selectedCode = entry?.value.now || '';
  const outbounds = sortUrlTestMembers(
    childCodes.flatMap((childCode) => {
      const childEntry = proxyByCode.get(childCode);
      const link = manualLinkByCode.get(childCode) || '';
      return [
        {
          code: childCode,
          displayName: getOutboundDisplayName(
            childCode,
            childEntry,
            link,
            outboundMetadata,
          ),
          latency: childEntry?.value?.history?.[0]?.delay || 0,
          type: childEntry?.value?.type || '',
          selected: selectedCode === childCode,
          country: showDetectedCountries
            ? outboundMetadata?.countries?.[childCode]
            : undefined,
        },
      ];
    }),
  );
  const selectedName =
    outbounds.find((outbound) => outbound.code === selectedCode)?.displayName ||
    selectedCode;

  return {
    code,
    sectionName,
    displayName: groupCache?.displayName || displayName,
    selectedCode: selectedCode || undefined,
    selectedName: selectedName || undefined,
    url: groupCache?.url,
    interval: groupCache?.interval,
    tolerance: groupCache?.tolerance,
    interruptExistConnections: groupCache?.interrupt_exist_connections,
    outbounds,
  };
}

function buildPriorityInfo({
  config,
  entry,
  groupCache,
  measurements,
  proxyByCode,
  manualLinkByCode,
  outboundMetadata,
  showDetectedCountries,
}: {
  config: PriorityConfig;
  entry?: ClashProxyEntry;
  groupCache?: PriorityCacheGroup;
  measurements: PriorityLatencies;
  proxyByCode: Map<string, ClashProxyEntry>;
  manualLinkByCode: Map<string, string>;
  outboundMetadata?: Forkop.GetOutboundMetadata;
  showDetectedCountries: boolean;
}): Forkop.PriorityInfo {
  const selectedCode = entry?.value.now || '';
  const cacheLevels = Array.isArray(groupCache?.levels)
    ? groupCache.levels
    : [];
  const configLevelById = new Map(
    config.levels.map((level) => [level.id, level]),
  );
  const levels = (
    cacheLevels.length
      ? cacheLevels.map((level, index): PriorityLevelConfig => {
          const id = `${level.id || ''}`;
          const configLevel = id ? configLevelById.get(id) : undefined;

          return {
            id: id || configLevel?.id || `level-${index + 1}`,
            displayName:
              level.displayName || configLevel?.displayName || `${index + 1}`,
            order:
              typeof level.order === 'number' && Number.isFinite(level.order)
                ? level.order
                : (configLevel?.order ?? index),
            direct: level.direct ?? configLevel?.direct ?? false,
            filterMode:
              level.filter_mode || configLevel?.filterMode || 'include',
            detectServerCountry:
              level.detect_server_country ||
              configLevel?.detectServerCountry ||
              'flag_emoji',
            country: configLevel?.country || [],
            serverName: configLevel?.serverName || [],
            regex: configLevel?.regex || [],
            excludeCountries: configLevel?.excludeCountries || [],
            excludeOutbounds: configLevel?.excludeOutbounds || [],
            excludeRegex: configLevel?.excludeRegex || [],
            outbounds: uniqueCodes(level.outbounds || []),
          };
        })
      : config.levels.map((level) => ({
          ...level,
          outbounds: uniqueCodes(level.outbounds || []),
        }))
  ).sort((left, right) =>
    left.order === right.order
      ? left.id.localeCompare(right.id)
      : left.order - right.order,
  );
  function buildMember(code: string): Forkop.PriorityMember {
    const childEntry = proxyByCode.get(code);
    const link = manualLinkByCode.get(code) || '';
    return {
      code,
      displayName: getOutboundDisplayName(
        code,
        childEntry,
        link,
        outboundMetadata,
      ),
      latency: priorityMemberLatency(
        code,
        config.code,
        childEntry,
        measurements,
      ),
      type: childEntry?.value?.type || '',
      selected: selectedCode === code,
      country: showDetectedCountries
        ? outboundMetadata?.countries?.[code]
        : undefined,
    };
  }
  // Clash owns live membership; cache levels only annotate known members.
  const liveMembers = entry?.value.all;
  const liveCodes = liveMembers ? new Set(liveMembers) : undefined;
  const outbounds: Forkop.PriorityMember[] = levels.flatMap(
    (level, levelIndex) => {
      const members = uniqueCodes(level.outbounds || [])
        .filter((code) => !liveCodes || liveCodes.has(code))
        .map((childCode) => {
          return {
            ...buildMember(childCode),
            levelIndex,
            levelName: level.displayName,
            levelId: level.id,
          };
        });

      if (!config.pickFastest) {
        return members;
      }

      return members
        .map((outbound, index) => ({ outbound, index }))
        .sort((left, right) => {
          const latencyDiff =
            getLatencySortValue(left.outbound) -
            getLatencySortValue(right.outbound);

          return latencyDiff !== 0 ? latencyDiff : left.index - right.index;
        })
        .map((item) => item.outbound);
    },
  );
  const groupedCodes = new Set(outbounds.map((member) => member.code));
  for (const code of uniqueCodes(liveMembers ?? groupCache?.outbounds ?? [])) {
    if (!groupedCodes.has(code)) outbounds.push(buildMember(code));
  }
  const selectedName =
    outbounds.find((outbound) => outbound.code === selectedCode)?.displayName ||
    selectedCode;

  return {
    code: config.code,
    displayName: groupCache?.displayName || config.displayName,
    selectedCode: selectedCode || undefined,
    selectedName: selectedName || undefined,
    healthUrl: groupCache?.health_url || config.healthUrl,
    activeCheckInterval:
      groupCache?.active_check_interval || config.activeCheckInterval,
    checkTimeout: groupCache?.check_timeout || config.checkTimeout,
    recoveryCheckInterval:
      groupCache?.recovery_check_interval || config.recoveryCheckInterval,
    pickFastest: groupCache?.pick_fastest ?? config.pickFastest,
    switchToFasterSamePriority:
      groupCache?.switch_to_faster_same_priority ??
      config.switchToFasterSamePriority,
    fastestCheckInterval:
      groupCache?.fastest_check_interval || config.fastestCheckInterval,
    interruptExistConnections:
      groupCache?.interrupt_exist_connections ??
      config.interruptExistConnections,
    outbounds,
  };
}

function buildProxyGroupOutbounds(
  section: DashboardSection,
  proxyByCode: Map<string, ClashProxyEntry>,
  outboundMetadata?: Forkop.GetOutboundMetadata,
  urltestGroups: Record<string, UrlTestCacheGroup> = {},
  priorityGroups: Record<string, PriorityCacheGroup> = {},
  measurements: PriorityLatencies = {},
) {
  const sectionName = section['.name'];
  const selectorTag = getOutboundTagBySection(sectionName);
  const selector = proxyByCode.get(selectorTag);
  const nativeTunnel = hasNativeTunnel(section);
  const urlTestConfigs = nativeTunnel ? [] : getUrlTestConfigs(section);
  const urlTestConfigByCode = new Map(
    urlTestConfigs.map((config) => [config.code, config]),
  );
  const priorityConfigs = nativeTunnel ? [] : getPriorityConfigs(section);
  const priorityConfigByCode = new Map(
    priorityConfigs.map((config) => [config.code, config]),
  );
  const urlTestEntries = urlTestConfigs.map((config) => ({
    config,
    entry: proxyByCode.get(config.code),
  }));
  const priorityEntries = priorityConfigs.map((config) => ({
    config,
    entry: proxyByCode.get(config.code),
  }));
  const priorityMemberCodes = new Set(
    priorityEntries.flatMap(({ entry }) => entry?.value.all || []),
  );
  const manualLinkByCode = buildManualLinkByCode(section);
  const selectorCodes = selector?.value?.all ?? [];
  const urlTestCodes = urlTestConfigs.map((config) => config.code);
  const priorityCodes = priorityConfigs.map((config) => config.code);
  const showDetectedCountries =
    urlTestConfigs.some((config) => config.showDetectedCountries) ||
    priorityConfigs.some((config) => config.showDetectedCountries);
  const builtInUrltestCode = urlTestCodes[0] || '';
  const fallbackCodes = uniqueCodes([
    ...urlTestCodes,
    ...priorityCodes,
    ...urlTestEntries.flatMap(({ entry }) => entry?.value.all || []),
    ...priorityEntries.flatMap(({ entry }) => entry?.value.all || []),
  ]);
  const groupCodes = uniqueCodes([
    ...(selectorCodes.length ? selectorCodes : fallbackCodes),
    ...urlTestCodes,
    ...priorityCodes,
  ]);

  const outbounds = uniqueCodes(groupCodes).flatMap((code) => {
    const item = proxyByCode.get(code);
    const urlTestConfig = urlTestConfigByCode.get(code);
    const priorityConfig = priorityConfigByCode.get(code);

    // A member is controlled by Priority and is rendered inside its card.
    // Keeping a second top-level card would offer a manual route around it.
    if (!priorityConfig && priorityMemberCodes.has(code)) {
      return [];
    }

    if (!item && !urlTestConfig && !priorityConfig) {
      return [];
    }

    const link = manualLinkByCode.get(code) || '';
    const displayName =
      priorityConfig?.displayName ||
      urlTestConfig?.displayName ||
      getOutboundDisplayName(code, item, link, outboundMetadata);
    const isRuntimeUrlTest = isUrlTestProxyEntry(item);
    const isProviderBalancer =
      item?.value.type?.toLowerCase() === 'loadbalance';

    return [
      {
        code,
        displayName,
        latency: item?.value.history?.[0]?.delay || 0,
        type: priorityConfig ? 'Priority' : item?.value.type || 'URLTest',
        selected: selector?.value?.now === code,
        description: outboundMetadata?.descriptions?.[code],
        country: showDetectedCountries
          ? outboundMetadata?.countries?.[code]
          : undefined,
        runtimeAvailable: item ? undefined : false,
        providerBalancer: isProviderBalancer || undefined,
        balancerStatus: isProviderBalancer
          ? item?.value.balancerStatus
          : undefined,
        urlTestInfo:
          !isProviderBalancer && (urlTestConfig || isRuntimeUrlTest)
            ? buildUrlTestInfo({
                code,
                sectionName,
                displayName,
                entry: item,
                groupCache: urltestGroups[code],
                proxyByCode,
                manualLinkByCode,
                outboundMetadata,
                showDetectedCountries:
                  urlTestConfig?.showDetectedCountries || showDetectedCountries,
              })
            : undefined,
        priorityInfo: priorityConfig
          ? buildPriorityInfo({
              config: priorityConfig,
              entry: item,
              groupCache: priorityGroups[code],
              measurements,
              proxyByCode,
              manualLinkByCode,
              outboundMetadata,
              showDetectedCountries: priorityConfig.showDetectedCountries,
            })
          : undefined,
      },
    ];
  });

  const sortedOutbounds = sortOutboundsForDashboard(outbounds, {
    pinnedCodes: [
      ...urlTestEntries
        .filter(({ config }) => config.pinDashboard)
        .map(({ config }) => config.code),
      ...priorityEntries
        .filter(({ config }) => config.pinDashboard)
        .map(({ config }) => config.code),
    ],
    sortByLatency: shouldSortByLatency(section),
  });
  const latencyTestCodes = uniqueCodes(
    sortedOutbounds.flatMap((outbound) => {
      if (outbound.runtimeAvailable === false) return [];
      if (outbound.priorityInfo) {
        // Probe members directly: a selector delay only measures its current node.
        return outbound.priorityInfo.outbounds
          .filter((member) => proxyByCode.has(member.code))
          .map((member) => member.code);
      }
      return isSelectorOutbound(outbound) ? [] : [outbound.code];
    }),
  );

  return {
    selector,
    latencyTestCode: selector?.code || builtInUrltestCode,
    latencyTestCodes:
      latencyTestCodes.length > 0 ? latencyTestCodes : undefined,
    outbounds: sortedOutbounds,
  };
}

function metadataMatchesCurrentSource(
  sectionName: string,
  sourceCount: number,
  metadata: Forkop.SubscriptionMetadata,
) {
  const legacyMetadata = metadata as Forkop.SubscriptionMetadata & {
    source_index?: number;
    source_section?: string;
  };
  const sourceIndex = metadata.sourceIndex ?? legacyMetadata.source_index;
  const sourceSection =
    metadata.sourceSection || legacyMetadata.source_section || '';
  const hasSourceIndex = typeof sourceIndex === 'number';
  const hasSourceSection = sourceSection !== '';

  if (!hasSourceIndex && !hasSourceSection) {
    return sourceCount <= 1;
  }

  if (sourceCount > 1 && !hasSourceSection) {
    return false;
  }

  if (hasSourceIndex && (sourceIndex < 1 || sourceIndex > sourceCount)) {
    return false;
  }

  if (hasSourceSection) {
    const expectedSourcePrefix = `${sectionName}-subscription-`;

    if (!sourceSection.startsWith(expectedSourcePrefix)) {
      return false;
    }

    const sourceSectionIndex = Number(
      sourceSection.slice(expectedSourcePrefix.length),
    );

    if (
      !Number.isInteger(sourceSectionIndex) ||
      sourceSectionIndex < 1 ||
      sourceSectionIndex > sourceCount
    ) {
      return false;
    }

    if (hasSourceIndex && sourceIndex !== sourceSectionIndex) {
      return false;
    }
  }

  return true;
}

function getSubscriptionMetadataSourceIndex(
  sectionName: string,
  sourceCount: number,
  metadata: Forkop.SubscriptionMetadata,
) {
  const legacyMetadata = metadata as Forkop.SubscriptionMetadata & {
    source_index?: number;
    source_section?: string;
  };
  const sourceIndex = metadata.sourceIndex ?? legacyMetadata.source_index;

  if (typeof sourceIndex === 'number') {
    return sourceIndex;
  }

  const sourceSection =
    metadata.sourceSection || legacyMetadata.source_section || '';
  const expectedSourcePrefix = `${sectionName}-subscription-`;

  if (sourceSection.startsWith(expectedSourcePrefix)) {
    const parsed = Number(sourceSection.slice(expectedSourcePrefix.length));
    return Number.isInteger(parsed) ? parsed : undefined;
  }

  return sourceCount <= 1 ? 1 : undefined;
}

function isSubscriptionMetadataVisible(
  section: DashboardSection,
  sourceCount: number,
  metadata: Forkop.SubscriptionMetadata,
) {
  const sourceIndex = getSubscriptionMetadataSourceIndex(
    section['.name'],
    sourceCount,
    metadata,
  );

  if (!sourceIndex || sourceIndex < 1 || sourceIndex > sourceCount) {
    return true;
  }

  const sourceEntry = getListValues(section.subscription_urls)[sourceIndex - 1];
  const settings = section.dashboardSubscriptionSettings[sourceEntry];

  return settings?.show_dashboard_metadata !== '0';
}

function getSubscriptionMetadata(
  section: DashboardSection,
  sourceCount: number,
  dashboardCache?: DashboardSectionCache,
) {
  if (!dashboardCache?.subscriptionMetadata) {
    return undefined;
  }

  const metadataItems = Array.isArray(dashboardCache.subscriptionMetadata)
    ? dashboardCache.subscriptionMetadata
    : [dashboardCache.subscriptionMetadata];
  const visibleMetadataItems = metadataItems.filter(
    (metadata) =>
      metadata &&
      Object.keys(metadata).length > 1 &&
      metadataMatchesCurrentSource(section['.name'], sourceCount, metadata) &&
      isSubscriptionMetadataVisible(section, sourceCount, metadata),
  );

  if (visibleMetadataItems.length > 0) {
    return visibleMetadataItems;
  }

  return undefined;
}

function getOutboundMetadata(dashboardCache?: DashboardSectionCache) {
  const metadata = dashboardCache?.outboundMetadata;
  const names = objectMap(metadata?.names);
  const countries = objectMap(metadata?.countries);
  const descriptions = objectMap(metadata?.descriptions);

  if (!metadata || typeof metadata !== 'object') {
    return undefined;
  }

  return {
    names,
    countries,
    descriptions,
  };
}

export async function getDashboardSections(): Promise<IGetDashboardSectionsResponse> {
  const configSections = hydrateConfigSections(await getConfigSections());
  // Read the guard after Clash so an in-flight sample cannot overtake it.
  const proxies = getClashApiProxies();
  const [clashProxies, runtimeMetadata, measurements] = await Promise.all([
    proxies,
    readRuntimeMetadata(),
    configSections.some(hasConfiguredPriorityList)
      ? proxies.then(() => readPriorityLatencies())
      : {},
  ]);

  if (!clashProxies.success || !clashProxies.data?.proxies) {
    return {
      success: false,
      data: [],
    };
  }

  const proxyByCode = new Map(
    Object.entries(clashProxies.data.proxies).map(([code, value]) => [
      code,
      { code, value },
    ]),
  );
  const data = await Promise.all(
    configSections.map(async (section) => {
      const displayName = getDisplayName(section);
      const sectionName = section['.name'];
      const sectionAction = section.action;
      const proxyConfigType = getSectionProxyConfigType(section);

      if (isConnectionAction(sectionAction) && shouldUseProxyGroup(section)) {
        const subscriptionSourceCount = hasNativeTunnel(section)
          ? 0
          : getSubscriptionSourceCount(section);
        const subscriptionEnabled = subscriptionSourceCount > 0;
        const dashboardCache = await readDashboardSectionCache(sectionName);
        const outboundMetadata = getOutboundMetadata(dashboardCache);
        const subscriptionMetadata = subscriptionEnabled
          ? getSubscriptionMetadata(
              section,
              subscriptionSourceCount,
              dashboardCache,
            )
          : undefined;
        const urltestGroups = mergeUrlTestGroups(
          getUrlTestGroups(dashboardCache),
          runtimeMetadata.urltestGroups,
        );
        const priorityGroups = getPriorityGroups(dashboardCache);
        const { selector, latencyTestCode, latencyTestCodes, outbounds } =
          buildProxyGroupOutbounds(
            section,
            proxyByCode,
            outboundMetadata,
            urltestGroups,
            priorityGroups,
            measurements,
          );

        return {
          withTagSelect: true,
          code: selector?.code || sectionName,
          sectionName,
          displayName,
          action: sectionAction,
          latencyTestCode,
          latencyTestCodes,
          proxyConfigType,
          subscriptionSourceCount,
          subscriptionMetadata,
          skippedSubscriptionOutbounds: Array.isArray(
            dashboardCache?.skippedSubscriptionOutbounds,
          )
            ? dashboardCache.skippedSubscriptionOutbounds.filter(
                (item) =>
                  item &&
                  typeof item.tag === 'string' &&
                  typeof item.reason === 'string',
              )
            : [],
          outbounds,
        };
      }

      if (sectionAction === 'vpn') {
        const outboundTag = getOutboundTagBySection(sectionName);
        const outbound = proxyByCode.get(outboundTag);

        return {
          withTagSelect: false,
          code: outbound?.code || sectionName,
          sectionName,
          displayName,
          action: sectionAction,
          latencyTestTimeout: '10000',
          outbounds: [
            {
              code: outbound?.code || sectionName,
              displayName: section.interface || outbound?.value?.name || '',
              latency: outbound?.value?.history?.[0]?.delay || 0,
              type: outbound?.value?.type || '',
              selected: true,
              runtimeAvailable: Boolean(outbound),
            },
          ],
        };
      }

      if (sectionAction === 'outbound') {
        const outboundTag = getOutboundTagBySection(sectionName);
        const outbound = proxyByCode.get(outboundTag);

        return {
          withTagSelect: false,
          code: outbound?.code || sectionName,
          sectionName,
          displayName,
          action: sectionAction,
          outbounds: [
            {
              code: outbound?.code || sectionName,
              displayName:
                getJsonOutboundDisplayName(section) ||
                outbound?.value?.name ||
                '',
              latency: outbound?.value?.history?.[0]?.delay || 0,
              type: outbound?.value?.type || '',
              selected: true,
            },
          ],
        };
      }

      return {
        withTagSelect: false,
        code: sectionName,
        sectionName,
        displayName,
        action: sectionAction,
        outbounds: [],
      };
    }),
  );

  return {
    success: true,
    data,
  };
}
