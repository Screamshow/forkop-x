import { pollWhileVisible } from '../../helpers/pollWhileVisible';
import {
  observeConnections,
  closedConnections,
} from '../../services/connectionHistory';
import { isDashboardSnapshot, pollDashboardMetrics } from './metricsPolling';
import { FORKOP_NAME, IS_FORKOP_LITE, XRUST_NAME } from '../../../constants';
import { startDirectConnections } from '../monitoring/connectionsTransport';
import {
  getClashWsUrl,
  canUseDirectClashApi,
  onMount,
  preserveScrollForPage,
} from '../../../helpers';
import { showToast } from '../../../helpers/showToast';
import { prettyBytes } from '../../../helpers/prettyBytes';
import { CustomForkopMethods, ForkopShellMethods } from '../../methods';
import { isReadOnlyForkopView } from '../../methods/shell/readForkopStatus';
import {
  logger,
  markUiActionOwned,
  setLocalLatencyAction,
  setLocalSubscriptionAction,
  shouldNotifyOwnedUiAction,
  socket,
  store,
  StoreType,
} from '../../services';
import {
  getLatencyTestLabel,
  renderFlagEmojis,
  renderSections,
  renderWidget,
} from './partials';
import { fetchServicesInfo } from '../../fetchers/fetchServicesInfo';
import { Forkop } from '../../types';
import { ensureSystemInfo } from '../../services/systemInfo.service';
import {
  getCachedRuntimeUiState,
  refreshRuntimeUiState,
  subscribeRuntimeUiState,
} from '../../services/runtimeUiState.service';
import { isActiveLuciTab } from '../../helpers/isActiveLuciTab';
import { isTransientRpcError } from '../../helpers/isTransientRpcError';
import { shouldShowLoadingForRestoredAction } from '../../helpers/restoredActionLoading';
import { getServiceAvailability } from '../../helpers/serviceAvailability';
import {
  canUpdateDashboardLatenciesInline,
  getDashboardLatencyClass,
} from './latencyUpdate';

const SECTIONS_REFRESH_INTERVAL_MS = 10000;
const LATENCY_TEST_BUTTON_CLASS = 'dashboard-sections-grid-item-test-latency';
const LATENCY_TEST_BUTTON_LABEL_CLASS =
  'dashboard-sections-grid-item-test-latency__label';
let stopSectionsPolling: (() => void) | null = null;
let sectionsRefreshPromise: Promise<boolean> | null = null;
let sectionsRefreshQueued = false;
let sectionsGeneration = 0;
let sectionsReadGeneration = 0;
let actionStateUnsubscribe: (() => void) | null = null;
let dashboardMounted = false;
let dashboardMountId = 0;
let dashboardDataUpdatesStarted = false;
let dashboardDataUpdatesId = 0;
let dashboardSocketSession = 0;
let dashboardSocketUnsubscribes: Array<() => void> = [];
let pageUnloading = false;
let stopMetricsPolling: (() => void) | null = null;
const followedSubscriptionJobs = new Set<string>();
const followedLatencyJobs = new Set<string>();
const handledSubscriptionJobs = new Set<string>();
const handledLatencyJobs = new Set<string>();
// Dashboard data is refreshed periodically. Keep disclosure state outside the
// rendered DOM so replacing cards does not reopen or collapse them.
const expandedPriorityMembers = new Set<string>();

function priorityMembersStateKey(
  section: Forkop.OutboundGroup,
  outbound: Forkop.Outbound,
) {
  return `${section.sectionName}:${outbound.code}`;
}

if (typeof window !== 'undefined') {
  window.addEventListener('pagehide', () => {
    pageUnloading = true;
  });
  window.addEventListener('pageshow', () => {
    pageUnloading = false;
  });
}

// Fetchers

function canReadDashboardSections(generation: number) {
  return (
    dashboardMounted &&
    generation === sectionsGeneration &&
    document.visibilityState !== 'hidden' &&
    getDashboardServiceAvailability() !== 'stopped'
  );
}

function invalidateSectionsRead() {
  sectionsGeneration += 1;
  sectionsRefreshQueued = false;
}

async function fetchDashboardSectionsOnce(generation: number) {
  if (!canReadDashboardSections(generation)) return false;

  const prev = store.get().sectionsWidget;
  const hasRenderedData = prev.data.length > 0;

  store.set({
    sectionsWidget: {
      ...prev,
      failed: false,
      loading: prev.loading && !hasRenderedData,
    },
  });

  try {
    const { data, success } = await CustomForkopMethods.getDashboardSections();

    if (!canReadDashboardSections(generation)) return false;

    if (!success) {
      throw new Error('failed to fetch dashboard sections');
    }

    const current = store.get().sectionsWidget;

    store.set({
      sectionsWidget: {
        ...current,
        loading: false,
        failed: false,
        data,
      },
    });

    return true;
  } catch (error) {
    if (!canReadDashboardSections(generation)) return false;
    logger.error('[DASHBOARD]', 'fetchDashboardSections: failed', error);

    const current = store.get().sectionsWidget;

    store.set({
      sectionsWidget: {
        ...current,
        loading: false,
        failed: current.data.length === 0,
        data: current.data,
      },
    });

    return false;
  }
}

async function fetchDashboardSections(options: { force?: boolean } = {}) {
  if (!canReadDashboardSections(sectionsGeneration)) return false;

  if (sectionsRefreshPromise) {
    // Let a paused read settle before requesting the current generation.
    if (options.force || sectionsReadGeneration !== sectionsGeneration) {
      sectionsRefreshQueued = true;
    }

    return sectionsRefreshPromise;
  }

  sectionsRefreshPromise = (async () => {
    let success = false;

    try {
      do {
        sectionsRefreshQueued = false;
        sectionsReadGeneration = sectionsGeneration;
        success = await fetchDashboardSectionsOnce(sectionsReadGeneration);
      } while (
        sectionsRefreshQueued &&
        canReadDashboardSections(sectionsGeneration)
      );
      return success;
    } finally {
      sectionsRefreshPromise = null;
    }
  })();
  return sectionsRefreshPromise;
}

function setSubscriptionUpdating(
  sectionName: string,
  updating: boolean,
  local = false,
) {
  if (local || !updating) {
    setLocalSubscriptionAction(sectionName, updating && local);
  }

  const sectionsWidget = store.get().sectionsWidget;
  const subscriptionUpdatingSections = {
    ...sectionsWidget.subscriptionUpdatingSections,
  };

  if (updating) {
    subscriptionUpdatingSections[sectionName] = true;
  } else {
    delete subscriptionUpdatingSections[sectionName];
  }

  store.set({
    sectionsWidget: {
      ...sectionsWidget,
      subscriptionUpdatingSections,
    },
  });
}

function subscriptionUpdateErrorMessage(message: string) {
  const detail = `${message || ''}`.trim();
  const fallback = _('Failed to update subscriptions');

  switch (detail) {
    case '':
    case fallback:
    case 'Failed to update subscriptions':
    case 'Subscription update failed':
    case _('Subscription update failed'):
      return fallback;
    case 'Subscription update worker exited unexpectedly':
      return _('Subscription update worker exited unexpectedly');
    case 'Subscription update job was not found':
      return _('Subscription update job was not found');
    case 'Invalid subscription update job id':
      return _('Invalid subscription update job id');
    case 'Failed to create subscription update state directory':
      return _('Failed to create subscription update state directory');
    case 'Failed to prepare subscription update job':
      return _('Failed to prepare subscription update job');
    case 'Failed to write subscription update state':
      return _('Failed to write subscription update state');
    case 'Failed to write subscription update worker pid':
      return _('Failed to write subscription update worker pid');
    case 'Subscription update is already running':
      return _('Subscription update is already running');
    case 'Subscription sources or cache changed during the update; retry the update':
      return _(
        'Subscription sources or cache changed during the update; retry the update',
      );
  }

  return `${fallback}: ${detail}`;
}

function setSelectorSwitching(sectionName: string, tag?: string) {
  const sectionsWidget = store.get().sectionsWidget;
  const selectorSwitchingSections = {
    ...sectionsWidget.selectorSwitchingSections,
  };

  if (tag) {
    selectorSwitchingSections[sectionName] = tag;
  } else {
    delete selectorSwitchingSections[sectionName];
  }

  store.set({
    sectionsWidget: {
      ...sectionsWidget,
      selectorSwitchingSections,
    },
  });
}

function setLatencyFetching(
  sectionName: string,
  fetching: boolean,
  local = false,
  progress?: Forkop.LatencyActionProgress,
) {
  if (local || !fetching) {
    setLocalLatencyAction(sectionName, fetching && local);
  }

  const sectionsWidget = store.get().sectionsWidget;
  const latencyFetchingSections = {
    ...sectionsWidget.latencyFetchingSections,
  };
  const latencyProgressSections = {
    ...sectionsWidget.latencyProgressSections,
  };

  if (fetching) {
    latencyFetchingSections[sectionName] = true;
    if (progress) {
      latencyProgressSections[sectionName] = progress;
    }
  } else {
    delete latencyFetchingSections[sectionName];
    delete latencyProgressSections[sectionName];
  }

  store.set({
    sectionsWidget: {
      ...sectionsWidget,
      latencyFetchingSections,
      latencyProgressSections,
    },
  });
}

async function completeSubscriptionUpdateJob(
  jobId: string,
  sectionName: string,
  response: Forkop.MethodResponse<Forkop.SubscriptionUpdateJobState>,
) {
  if (pageUnloading) {
    setSubscriptionUpdating(sectionName, false);
    return;
  }

  if (jobId && handledSubscriptionJobs.has(jobId)) {
    setSubscriptionUpdating(sectionName, false);
    return;
  }

  const failed = !response.success || response.data.success === false;
  const message = response.success
    ? response.data.message || _('Failed to update subscriptions')
    : response.error || _('Failed to update subscriptions');

  setSubscriptionUpdating(sectionName, false);
  if (!response.success && isTransientRpcError(message)) {
    void refreshRuntimeUiState({ force: true });
    return;
  }

  if (jobId) {
    handledSubscriptionJobs.add(jobId);
  }

  const shouldNotify = shouldNotifyOwnedUiAction('subscription', jobId);

  if (jobId && response.success) {
    void ForkopShellMethods.uiActionAck('subscription', jobId);
  }

  // The manual worker returns 2 after applying a partial update. Its job
  // reports success=false, but the dashboard still needs the accepted data.
  const partial = response.success && response.data.exit_code === 2;
  if (failed && !partial) {
    if (shouldNotify) {
      showToast(subscriptionUpdateErrorMessage(message), 'error');
    }
    return;
  }

  if (shouldNotify) {
    if (partial) {
      showToast(
        _(
          'Subscription update partially completed; some sources failed or were skipped',
        ),
        'warning',
      );
    } else {
      showToast(_('Subscriptions updated'), 'success');
    }
  }
  void fetchDashboardSections({ force: true });
  void fetchServicesInfo();
}

export async function followSubscriptionUpdateState(
  state: Forkop.SubscriptionUpdateJobState,
) {
  const jobId = state.job_id;
  const sectionName = state.section || '*';

  if (!jobId || !sectionName || followedSubscriptionJobs.has(jobId)) {
    return;
  }

  if (handledSubscriptionJobs.has(jobId)) {
    return;
  }

  followedSubscriptionJobs.add(jobId);
  if (shouldShowLoadingForRestoredAction(state)) {
    setSubscriptionUpdating(sectionName, true);
  }

  try {
    const response = state.running
      ? await ForkopShellMethods.waitSubscriptionUpdateJob(jobId)
      : ({
          success: true,
          data: state,
        } as Forkop.MethodSuccessResponse<Forkop.SubscriptionUpdateJobState>);

    await completeSubscriptionUpdateJob(jobId, sectionName, response);
  } catch (error) {
    logger.error('[DASHBOARD]', 'followSubscriptionUpdateState failed', error);
    if (!pageUnloading) {
      const message =
        error instanceof Error
          ? error.message
          : _('Failed to update subscriptions');

      setSubscriptionUpdating(sectionName, false);
      if (!isTransientRpcError(message)) {
        showToast(subscriptionUpdateErrorMessage(message), 'error');
      }
    }
  } finally {
    followedSubscriptionJobs.delete(jobId);
  }
}

export async function followLatencyTestState(state: Forkop.LatencyActionState) {
  const jobId = state.job_id;
  const sectionName = state.section || '';

  if (!jobId || !sectionName || followedLatencyJobs.has(jobId)) {
    return;
  }

  if (handledLatencyJobs.has(jobId)) {
    return;
  }

  followedLatencyJobs.add(jobId);
  if (shouldShowLoadingForRestoredAction(state)) {
    setLatencyFetching(sectionName, true);
  }

  try {
    const response = state.running
      ? await ForkopShellMethods.waitLatencyTestJob(jobId)
      : { success: true as const, data: state };
    if (!response.success) throw new Error(response.error);
    if (pageUnloading) return;
    handledLatencyJobs.add(jobId);
    void ForkopShellMethods.uiActionAck('latency', jobId);
    if (!response.data.success && shouldNotifyOwnedUiAction('latency', jobId))
      showToast(response.data.message || _('Latency test failed'), 'error');
    void fetchDashboardSections({ force: true });
  } catch (error) {
    logger.error('[DASHBOARD]', 'followLatencyTestState failed', error);
    if (!pageUnloading) {
      const message =
        error instanceof Error ? error.message : _('Latency test failed');
      if (
        !isTransientRpcError(message) &&
        shouldNotifyOwnedUiAction('latency', jobId)
      )
        showToast(message, 'error');
      void refreshRuntimeUiState({ force: true });
    }
  } finally {
    setLatencyFetching(sectionName, false);
    followedLatencyJobs.delete(jobId);
  }
}

function followDashboardActionsFromUiState(uiState: Forkop.UiState) {
  for (const state of uiState.actions.subscription || []) {
    void followSubscriptionUpdateState(state);
  }

  for (const state of uiState.actions.latency || []) {
    if (state.running || (state.job_id && state.section)) {
      void followLatencyTestState(state);
    } else if (state.job_id && !handledLatencyJobs.has(state.job_id)) {
      handledLatencyJobs.add(state.job_id);
      void ForkopShellMethods.uiActionAck('latency', state.job_id);
    }
  }
}

function startActionStateWatcher() {
  if (actionStateUnsubscribe) {
    return;
  }

  actionStateUnsubscribe = subscribeRuntimeUiState((uiState) => {
    if (dashboardMounted) {
      followDashboardActionsFromUiState(uiState);
    }
  });
}

function stopActionStateWatcher() {
  if (!actionStateUnsubscribe) {
    return;
  }

  actionStateUnsubscribe();
  actionStateUnsubscribe = null;
}

function canUpdateDashboardMetrics(dataUpdatesId: number) {
  return (
    dashboardMounted &&
    dataUpdatesId === dashboardDataUpdatesId &&
    document.visibilityState !== 'hidden' &&
    getDashboardServiceAvailability() !== 'stopped'
  );
}

function disconnectDashboardSockets() {
  dashboardSocketSession += 1;
  for (const unsubscribe of dashboardSocketUnsubscribes) unsubscribe();
  dashboardSocketUnsubscribes = [];
}

function startMetricsPolling(isCurrent: () => boolean) {
  // subscribe() may fail synchronously: wait for its cleanup handles.
  void Promise.resolve().then(() => {
    if (stopMetricsPolling || !isCurrent()) return;
    disconnectDashboardSockets();
    stopMetricsPolling = pollDashboardMetrics(
      () => ForkopShellMethods.getClashApiConnections(),
      (data) => {
        store.set({
          bandwidthWidget: {
            loading: false,
            failed: false,
            data: { up: data.up, down: data.down },
          },
          trafficTotalWidget: {
            loading: false,
            failed: false,
            data: {
              uploadTotal: data.uploadTotal,
              downloadTotal: data.downloadTotal,
            },
          },
          systemInfoWidget: {
            loading: false,
            failed: false,
            data: {
              connections: data.connections,
              closedConnections: data.closedConnections,
              memory: data.memory,
            },
          },
        });
      },
      () => {
        const state = store.get();
        store.set({
          bandwidthWidget: {
            ...state.bandwidthWidget,
            loading: false,
            failed: true,
          },
          trafficTotalWidget: {
            ...state.trafficTotalWidget,
            loading: false,
            failed: true,
          },
          systemInfoWidget: {
            ...state.systemInfoWidget,
            loading: false,
            failed: true,
          },
        });
      },
    );
  });
}

function connectToClashSockets(dataUpdatesId: number) {
  if (stopMetricsPolling || dashboardSocketUnsubscribes.length > 0) return;
  const canUpdate = () => canUpdateDashboardMetrics(dataUpdatesId);
  if (!canUseDirectClashApi()) {
    startMetricsPolling(canUpdate);
    return;
  }

  const session = ++dashboardSocketSession;
  const isCurrent = () => session === dashboardSocketSession && canUpdate();
  const onFallback = () => startMetricsPolling(isCurrent);
  const subscribe = (path: string, onData: (message: string) => void) =>
    startDirectConnections({
      isCurrent,
      onData,
      onFallback,
      subscribe: (onMessage, onError) =>
        socket.subscribe(getClashWsUrl() + path, onMessage, onError),
    });

  dashboardSocketUnsubscribes.push(
    subscribe('/traffic', (message) => {
      const data = JSON.parse(message);
      if (
        ![data?.up, data?.down].every(
          (value) =>
            typeof value === 'number' && Number.isFinite(value) && value >= 0,
        )
      )
        throw new Error('Invalid traffic statistics');

      store.set({
        bandwidthWidget: {
          loading: false,
          failed: false,
          data: { up: data.up, down: data.down },
        },
      });
    }),
    subscribe('/connections', (message) => {
      const data: unknown = JSON.parse(message);
      if (!isDashboardSnapshot(data))
        throw new Error('Invalid core statistics');

      observeConnections(data.connections);
      store.set({
        trafficTotalWidget: {
          loading: false,
          failed: false,
          data: {
            downloadTotal: data.downloadTotal,
            uploadTotal: data.uploadTotal,
          },
        },
        systemInfoWidget: {
          loading: false,
          failed: false,
          data: {
            connections: data.connections.length,
            closedConnections: closedConnections.size,
            memory: data.memory,
          },
        },
      });
    }),
  );
}

function getDashboardServiceAvailability() {
  const service = store.get().servicesInfoWidget;

  return getServiceAvailability({
    loading: service.loading,
    failed: service.failed,
    running: service.data.forkopRunning,
  });
}

function stopDashboardDataUpdates() {
  dashboardDataUpdatesStarted = false;
  dashboardDataUpdatesId += 1;

  stopSectionsPolling?.();
  stopSectionsPolling = null;

  invalidateSectionsRead();
  stopMetricsPolling?.();
  stopMetricsPolling = null;
  disconnectDashboardSockets();
}

function startDashboardDataUpdates() {
  if (
    dashboardDataUpdatesStarted ||
    !dashboardMounted ||
    getDashboardServiceAvailability() === 'stopped'
  ) {
    return;
  }

  dashboardDataUpdatesStarted = true;
  const dataUpdatesId = ++dashboardDataUpdatesId;
  stopSectionsPolling = pollWhileVisible(
    () => {
      connectToClashSockets(dataUpdatesId);
      void fetchDashboardSections();
    },
    SECTIONS_REFRESH_INTERVAL_MS,
    () => {
      invalidateSectionsRead();
      disconnectDashboardSockets();
    },
  );
}

function syncDashboardServiceAvailability() {
  const availability = getDashboardServiceAvailability();
  const stopped = availability === 'stopped';
  const container = document.getElementById('dashboard-status');

  container?.classList.toggle('fkp_dashboard-page--service-stopped', stopped);

  if (stopped || availability === 'loading') {
    stopDashboardDataUpdates();
    return;
  }

  startDashboardDataUpdates();
}

// Handlers

export async function handleChooseOutbound(
  sectionName: string,
  selector: string,
  tag: string,
) {
  const sectionsWidget = store.get().sectionsWidget;
  const section = sectionsWidget.data.find(
    (item) => item.sectionName === sectionName,
  );

  if (
    !section?.withTagSelect ||
    sectionsWidget.selectorSwitchingSections[sectionName] ||
    section.outbounds.some(
      (outbound) => outbound.code === tag && outbound.selected,
    )
  ) {
    return;
  }

  const mountId = dashboardMountId;
  setSelectorSwitching(sectionName, tag);

  try {
    const result = await ForkopShellMethods.setClashApiGroupProxy(
      selector,
      tag,
    );
    if (!result.success) throw new Error(result.error);
    if (!result.data?.success)
      throw new Error(result.data?.message || 'Core rejected the selection');
  } catch (error) {
    logger.error('[DASHBOARD]', 'handleChooseOutbound: failed', error);
    if (!pageUnloading) showToast(_('Failed to select server'), 'error');
  } finally {
    const refreshed = await fetchDashboardSections({ force: true });
    if (!refreshed && dashboardMounted && mountId === dashboardMountId) {
      // A stale selection would disable the previous server, preventing a switch back.
      const current = store.get().sectionsWidget;
      store.set({
        sectionsWidget: {
          ...current,
          data: current.data.map((item) =>
            item.sectionName === sectionName
              ? {
                  ...item,
                  outbounds: item.outbounds.map((outbound) => ({
                    ...outbound,
                    selected: false,
                  })),
                }
              : item,
          ),
        },
      });
      void fetchDashboardSections();
    }
    setSelectorSwitching(sectionName);
  }
}

function getInitialLatencyProgress(
  latencyType: Forkop.LatencyActionState['latency_type'],
  tag: string,
): Forkop.LatencyActionProgress | undefined {
  if (latencyType !== 'proxy_list') {
    return undefined;
  }

  try {
    const tags = JSON.parse(tag);
    if (!Array.isArray(tags)) {
      return undefined;
    }

    const total = tags.filter(
      (item) => typeof item === 'string' && item.length > 0,
    ).length;

    return total > 0 ? { completed: 0, total, failed: 0 } : undefined;
  } catch {
    return undefined;
  }
}

async function handleTestLatency(
  latencyType: Forkop.LatencyActionState['latency_type'],
  sectionName: string,
  tag: string,
  timeout?: string,
) {
  if (store.get().sectionsWidget.latencyFetchingSections[sectionName]) {
    return;
  }

  setLatencyFetching(
    sectionName,
    true,
    true,
    getInitialLatencyProgress(latencyType, tag),
  );
  try {
    const startResponse = await ForkopShellMethods.latencyTestStart(
      latencyType,
      sectionName,
      tag,
      timeout,
    );

    if (!startResponse.success) {
      throw new Error(startResponse.error);
    }

    const jobId = startResponse.data.job_id;
    markUiActionOwned('latency', jobId);
    await followLatencyTestState({
      kind: 'latency',
      running: true,
      success: true,
      job_id: jobId,
      latency_type: latencyType,
      section: sectionName,
      tag,
    });
  } catch (error) {
    logger.error('[DASHBOARD]', 'handleTestLatency: failed', error);
    if (!pageUnloading) {
      const message = error instanceof Error ? error.message : '';
      showToast(message || _('Latency test failed'), 'error');
    }
    setLatencyFetching(sectionName, false);
  }
}

function formatUrlTestModalValue(value: unknown) {
  if (typeof value === 'boolean') {
    return value ? _('Yes') : _('No');
  }

  const text = `${value ?? ''}`.trim();
  return text || _('No');
}

function formatUrlTestLatency(latency: number) {
  return latency ? `${latency}ms` : 'N/A';
}

function renderDetailsUrl(value: unknown) {
  const url = `${value ?? ''}`.trim();

  if (!/^https?:\/\//i.test(url)) {
    return E('span', {}, formatUrlTestModalValue(value));
  }

  return E(
    'a',
    {
      class: 'fkp_dashboard-page__urltest-details__url',
      href: url,
      target: '_blank',
      rel: 'noopener noreferrer',
    },
    url,
  );
}

function getDetectedCountryFlag(country?: string) {
  const code = `${country || ''}`.trim().toUpperCase();

  if (!/^[A-Z]{2}$/.test(code)) {
    return '';
  }

  return String.fromCodePoint(
    ...code.split('').map((char) => 0x1f1e6 + char.charCodeAt(0) - 65),
  );
}

function renderDetailsMemberName(member: Forkop.UrlTestMember) {
  const countryFlag = getDetectedCountryFlag(member.country);
  if (!countryFlag) {
    return renderFlagEmojis(member.displayName);
  }

  return [
    E(
      'span',
      { class: 'fkp_dashboard-page__urltest-details__country-badge' },
      countryFlag,
    ),
    ...renderFlagEmojis(member.displayName),
  ];
}

function renderUrlTestSelectedValue(info: Forkop.UrlTestInfo) {
  const selectedMember = info.outbounds.find((member) => member.selected);
  const selectedName =
    selectedMember?.displayName || info.selectedName || info.selectedCode || '';
  const name = formatUrlTestModalValue(selectedName);

  if (name === _('No')) {
    return E('span', {}, name);
  }

  return E(
    'span',
    { class: 'fkp_dashboard-page__urltest-details__selected-value' },
    [
      E(
        'span',
        { class: 'fkp_dashboard-page__urltest-details__selected-name' },
        selectedMember ? renderDetailsMemberName(selectedMember) : name,
      ),
      ...(selectedMember?.type
        ? [
            E(
              'span',
              { class: 'fkp_dashboard-page__urltest-details__selected-type' },
              selectedMember.type,
            ),
          ]
        : []),
      ...(selectedMember
        ? [
            E(
              'span',
              { class: getDashboardLatencyClass(selectedMember.latency) },
              formatUrlTestLatency(selectedMember.latency),
            ),
          ]
        : []),
    ],
  );
}

function renderUrlTestInfoModal(outbound: Forkop.Outbound) {
  const info = outbound.urlTestInfo;

  if (!info) {
    return E('div', {}, _('URLTest details are unavailable'));
  }

  const fields: Array<{
    label: string;
    value?: unknown;
    children?: Array<HTMLElement | string>;
  }> = [
    {
      label: _('Selected'),
      children: [renderUrlTestSelectedValue(info)],
    },
    { label: _('Testing URL'), children: [renderDetailsUrl(info.url)] },
    { label: _('Interval'), value: info.interval },
    { label: _('Tolerance'), value: info.tolerance },
    {
      label: _('Interrupt connections'),
      value: info.interruptExistConnections,
    },
  ];

  return E('div', { class: 'fkp_dashboard-page__urltest-details' }, [
    E(
      'dl',
      { class: 'fkp_dashboard-page__urltest-details__params' },
      fields.map(({ label, value, children }) =>
        E('div', { class: 'fkp_dashboard-page__urltest-details__param' }, [
          E('dt', {}, label),
          E(
            'dd',
            {},
            children || [E('span', {}, formatUrlTestModalValue(value))],
          ),
        ]),
      ),
    ),
    E('div', { class: 'fkp_dashboard-page__urltest-details__outbounds' }, [
      E(
        'div',
        { class: 'fkp_dashboard-page__urltest-details__outbounds-title' },
        _('Nodes'),
      ),
      E(
        'div',
        { class: 'fkp_dashboard-page__urltest-details__table' },
        info.outbounds.length
          ? info.outbounds.map((member) =>
              E(
                'div',
                {
                  class: [
                    'fkp_dashboard-page__urltest-details__row',
                    member.selected
                      ? 'fkp_dashboard-page__urltest-details__row--active'
                      : '',
                  ]
                    .filter(Boolean)
                    .join(' '),
                },
                [
                  E(
                    'div',
                    {
                      class: 'fkp_dashboard-page__urltest-details__row-name',
                    },
                    [
                      E('b', {}, renderDetailsMemberName(member)),
                      ...(member.type
                        ? [
                            E(
                              'span',
                              {
                                class:
                                  'fkp_dashboard-page__urltest-details__row-type',
                              },
                              member.type,
                            ),
                          ]
                        : []),
                    ],
                  ),
                  E(
                    'div',
                    {
                      class: 'fkp_dashboard-page__urltest-details__row-meta',
                    },
                    [
                      E(
                        'span',
                        { class: getDashboardLatencyClass(member.latency) },
                        formatUrlTestLatency(member.latency),
                      ),
                    ],
                  ),
                ],
              ),
            )
          : [
              E(
                'div',
                { class: 'fkp_dashboard-page__urltest-details__empty' },
                _('Node list is empty'),
              ),
            ],
      ),
    ]),
    E('div', { class: 'fkp_dashboard-page__urltest-details__footer' }, [
      E(
        'button',
        {
          type: 'button',
          class: 'btn cbi-button cbi-button-action',
          disabled: isReadOnlyForkopView() || undefined,
          click: () => renderUrlTestEditorModal(outbound),
        },
        _('Edit'),
      ),
      E(
        'button',
        {
          type: 'button',
          class: 'btn cbi-button cbi-button-neutral',
          click: () => {
            ui.hideModal();
          },
        },
        _('Close'),
      ),
    ]),
  ]);
}

export function renderUrlTestEditorModal(outbound: Forkop.Outbound) {
  const info = outbound.urlTestInfo;
  if (!info || outbound.providerBalancer) return;

  const input = (value: unknown, type = 'text') =>
    E('input', { type, value: `${value ?? ''}`, class: 'cbi-input-text' });
  const url = input(info.url);
  const interval = input(info.interval);
  const tolerance = input(info.tolerance, 'number');
  const interrupt = E('input', { type: 'checkbox' });
  interrupt.checked = Boolean(info.interruptExistConnections);
  const controls = [url, interval, tolerance, interrupt];
  const progress = E('div', {
    class: 'alert-message notice',
    style: 'display:none; margin-top:1em',
  });
  const actionButtons: HTMLButtonElement[] = [];
  let activeButton: HTMLButtonElement | null = null;
  let activeButtonLabel = '';
  const setBusy = (busy: boolean, message = '') => {
    controls.forEach((control) => {
      control.disabled = busy;
    });
    actionButtons.forEach((button) => {
      button.disabled = busy;
    });
    progress.style.display = message ? '' : 'none';
    progress.textContent = message;
    if (activeButton) {
      activeButton.textContent = busy ? _('Applying…') : activeButtonLabel;
    }
  };
  const row = (label: string, control: HTMLElement) =>
    E('div', { class: 'fkp_dashboard-page__urltest-details__param' }, [
      E('label', {}, label),
      control,
    ]);

  const reload = async () => {
    setBusy(true, _('Applying Forkop configuration…'));
    const response = await ForkopShellMethods.serviceActionStart('reload');
    if (!response.success) throw new Error('reload failed');
    const jobId = response.data.job_id;
    if (!jobId) throw new Error('reload failed');
    const result = await ForkopShellMethods.waitServiceActionJob(jobId);
    if (!result.success) throw new Error(result.error || 'reload failed');
    void ForkopShellMethods.uiActionAck('service', jobId);
    if (!result.data.success)
      throw new Error(result.data.message || _('Service action failed'));
    setBusy(true, _('Refreshing Dashboard…'));
    CustomForkopMethods.invalidateDashboardRuntimeMetadata();
    await refreshRuntimeUiState({ force: true });
    await fetchDashboardSections({ force: true });
  };
  const save = async () => {
    setBusy(true, _('Saving URLTest settings…'));
    const response = await ForkopShellMethods.saveUrlTestOverride(
      info.sectionName || '',
      info.code,
      url.value.trim(),
      interval.value.trim(),
      tolerance.value.trim(),
      interrupt.checked,
    );
    if ((response.code ?? 0) !== 0)
      throw new Error(response.stderr || 'save failed');
    await reload();
    ui.hideModal();
    showToast(_('URLTest settings saved'), 'success');
  };
  const reset = async () => {
    setBusy(true, _('Removing user settings…'));
    const response = await ForkopShellMethods.resetUrlTestOverride(
      info.sectionName || '',
      info.code,
    );
    if ((response.code ?? 0) !== 0)
      throw new Error(response.stderr || 'reset failed');
    await reload();
    ui.hideModal();
    showToast(_('URLTest settings reset'), 'success');
  };
  const action = (fn: () => Promise<void>) => async (event: MouseEvent) => {
    activeButton = event.currentTarget as HTMLButtonElement;
    activeButtonLabel = activeButton.textContent || '';
    try {
      await fn();
    } catch (error) {
      logger.error('[DASHBOARD]', 'URLTest override failed', error);
      setBusy(false);
      showToast(
        error instanceof Error && error.message
          ? error.message
          : _('Failed to save URLTest settings'),
        'error',
      );
    }
  };

  const resetButton = E(
    'button',
    {
      type: 'button',
      class: 'btn cbi-button cbi-button-negative',
      click: action(reset),
    },
    _('Use source values'),
  );
  const saveButton = E(
    'button',
    {
      type: 'button',
      class: 'btn cbi-button cbi-button-positive',
      click: action(save),
    },
    _('Save'),
  );
  const cancelButton = E(
    'button',
    { type: 'button', class: 'btn', click: () => ui.hideModal() },
    _('Cancel'),
  );
  actionButtons.push(resetButton, saveButton, cancelButton);

  ui.showModal(
    `${_('Edit URLTest')}: ${info.displayName}`,
    E('div', {}, [
      E('div', { class: 'fkp_dashboard-page__urltest-details__params' }, [
        row(_('Testing URL'), url),
        row(_('Interval'), interval),
        row(_('Tolerance'), tolerance),
        row(_('Interrupt connections'), interrupt),
      ]),
      progress,
      E('div', { class: 'fkp_dashboard-page__urltest-details__footer' }, [
        resetButton,
        saveButton,
        cancelButton,
      ]),
    ]),
  );
}

function handleShowUrlTestInfo(outbound: Forkop.Outbound) {
  const info = outbound.urlTestInfo;
  if (!info || outbound.providerBalancer) {
    return;
  }

  ui.showModal(
    `${_('URLTest details')}: ${info.displayName || outbound.displayName}`,
    renderUrlTestInfoModal(outbound),
  );
}

function renderPrioritySelectedValue(info: Forkop.PriorityInfo) {
  const selectedMember = info.outbounds.find((member) => member.selected);
  const selectedName =
    selectedMember?.displayName || info.selectedName || info.selectedCode || '';
  const name = formatUrlTestModalValue(selectedName);

  if (name === _('No')) {
    return E('span', {}, name);
  }

  return E(
    'span',
    { class: 'fkp_dashboard-page__urltest-details__selected-value' },
    [
      E(
        'span',
        {
          class: [
            'fkp_dashboard-page__urltest-details__selected-name',
            selectedMember
              ? 'fkp_dashboard-page__urltest-details__priority-name'
              : '',
          ]
            .filter(Boolean)
            .join(' '),
        },
        selectedMember ? renderPriorityMemberName(selectedMember) : name,
      ),
      ...(selectedMember?.type
        ? [
            E(
              'span',
              { class: 'fkp_dashboard-page__urltest-details__selected-type' },
              selectedMember.type,
            ),
          ]
        : []),
      ...(selectedMember
        ? [
            E(
              'span',
              { class: getDashboardLatencyClass(selectedMember.latency) },
              formatUrlTestLatency(selectedMember.latency),
            ),
          ]
        : []),
    ],
  );
}

function renderPriorityMemberName(member: Forkop.PriorityMember) {
  if (member.levelIndex === undefined) {
    return renderDetailsMemberName(member);
  }

  const levelName = member.levelName || _('Level');

  return [
    E(
      'span',
      { class: 'fkp_dashboard-page__urltest-details__priority-number' },
      `#${member.levelIndex + 1}`,
    ),
    E(
      'span',
      { class: 'fkp_dashboard-page__urltest-details__priority-level' },
      levelName,
    ),
    E(
      'span',
      { class: 'fkp_dashboard-page__urltest-details__priority-node' },
      renderDetailsMemberName(member),
    ),
  ];
}

function renderPriorityInfoModal(outbound: Forkop.Outbound) {
  const info = outbound.priorityInfo;

  if (!info) {
    return E('div', {}, _('Priority details are unavailable'));
  }

  const fields: Array<{
    label: string;
    value?: unknown;
    children?: Array<HTMLElement | string>;
  }> = [
    {
      label: _('Selected'),
      children: [renderPrioritySelectedValue(info)],
    },
    { label: _('Check URL'), children: [renderDetailsUrl(info.healthUrl)] },
    {
      label: _('Check interval'),
      value: info.activeCheckInterval,
    },
    { label: _('Unavailability timeout'), value: info.checkTimeout },
    {
      label: _('Higher-level check interval'),
      value: info.recoveryCheckInterval,
    },
    {
      label: _('Select the fastest node'),
      value: info.pickFastest,
    },
    {
      label: _('Automatically select the fastest node in the current level'),
      value: info.switchToFasterSamePriority,
    },
    ...(info.switchToFasterSamePriority
      ? [
          {
            label: _('Faster server search interval'),
            value: info.fastestCheckInterval,
          },
        ]
      : []),
    {
      label: _('Interrupt connections'),
      value: info.interruptExistConnections,
    },
  ];

  return E('div', { class: 'fkp_dashboard-page__urltest-details' }, [
    E(
      'dl',
      { class: 'fkp_dashboard-page__urltest-details__params' },
      fields.map(({ label, value, children }) =>
        E('div', { class: 'fkp_dashboard-page__urltest-details__param' }, [
          E('dt', {}, label),
          E(
            'dd',
            {},
            children || [E('span', {}, formatUrlTestModalValue(value))],
          ),
        ]),
      ),
    ),
    E('div', { class: 'fkp_dashboard-page__urltest-details__outbounds' }, [
      E(
        'div',
        { class: 'fkp_dashboard-page__urltest-details__outbounds-title' },
        _('Nodes'),
      ),
      E(
        'div',
        { class: 'fkp_dashboard-page__urltest-details__table' },
        info.outbounds.length
          ? info.outbounds.map((member) =>
              E(
                'div',
                {
                  class: [
                    'fkp_dashboard-page__urltest-details__row',
                    member.selected
                      ? 'fkp_dashboard-page__urltest-details__row--active'
                      : '',
                  ]
                    .filter(Boolean)
                    .join(' '),
                },
                [
                  E(
                    'div',
                    {
                      class: 'fkp_dashboard-page__urltest-details__row-name',
                    },
                    [
                      E(
                        'b',
                        {
                          class:
                            'fkp_dashboard-page__urltest-details__priority-name',
                        },
                        renderPriorityMemberName(member),
                      ),
                      ...(member.type
                        ? [
                            E(
                              'span',
                              {
                                class:
                                  'fkp_dashboard-page__urltest-details__row-type',
                              },
                              member.type,
                            ),
                          ]
                        : []),
                    ],
                  ),
                  E(
                    'div',
                    {
                      class: 'fkp_dashboard-page__urltest-details__row-meta',
                    },
                    [
                      E(
                        'span',
                        { class: getDashboardLatencyClass(member.latency) },
                        formatUrlTestLatency(member.latency),
                      ),
                    ],
                  ),
                ],
              ),
            )
          : [
              E(
                'div',
                { class: 'fkp_dashboard-page__urltest-details__empty' },
                _('Node list is empty'),
              ),
            ],
      ),
    ]),
    E('div', { class: 'fkp_dashboard-page__urltest-details__footer' }, [
      E(
        'button',
        {
          type: 'button',
          class: 'btn cbi-button cbi-button-neutral',
          click: () => {
            ui.hideModal();
          },
        },
        _('Close'),
      ),
    ]),
  ]);
}

function handleShowPriorityInfo(outbound: Forkop.Outbound) {
  if (!outbound.priorityInfo) {
    return;
  }

  ui.showModal(
    `${_('Priority details')}: ${
      outbound.priorityInfo.displayName || outbound.displayName
    }`,
    renderPriorityInfoModal(outbound),
  );
}

async function handleUpdateSubscription() {
  if (
    Object.values(store.get().sectionsWidget.subscriptionUpdatingSections).some(
      Boolean,
    )
  ) {
    return;
  }

  setSubscriptionUpdating('*', true, true);

  try {
    const startResponse = await ForkopShellMethods.subscriptionUpdateStart();

    if (!startResponse.success) {
      throw new Error(startResponse.error);
    }

    const jobId = startResponse.data.job_id;
    markUiActionOwned('subscription', jobId);
    await followSubscriptionUpdateState({
      job_id: jobId,
      section: '*',
      success: true,
      running: true,
    });
  } catch (error) {
    logger.error('[DASHBOARD]', 'handleUpdateSubscription: failed', error);
    if (!pageUnloading) {
      const message =
        error instanceof Error
          ? error.message
          : _('Failed to update subscriptions');

      setSubscriptionUpdating('*', false);
      if (!isTransientRpcError(message)) {
        showToast(subscriptionUpdateErrorMessage(message), 'error');
      }
    }
  }
}

function shallowRecordEqual<T>(
  left: Record<string, T>,
  right: Record<string, T>,
) {
  const leftKeys = Object.keys(left);
  const rightKeys = Object.keys(right);

  if (leftKeys.length !== rightKeys.length) {
    return false;
  }

  return leftKeys.every((key) => left[key] === right[key]);
}

function canUpdateLatencyProgressInline(
  prev: StoreType['sectionsWidget'],
  next: StoreType['sectionsWidget'],
) {
  return (
    prev.loading === next.loading &&
    prev.failed === next.failed &&
    prev.data === next.data &&
    shallowRecordEqual(
      prev.latencyFetchingSections,
      next.latencyFetchingSections,
    ) &&
    shallowRecordEqual(
      prev.subscriptionUpdatingSections,
      next.subscriptionUpdatingSections,
    ) &&
    shallowRecordEqual(
      prev.selectorSwitchingSections,
      next.selectorSwitchingSections,
    )
  );
}

function findLatencyTestButton(container: HTMLElement, sectionName: string) {
  return Array.from(
    container.querySelectorAll<HTMLButtonElement>(
      `.${LATENCY_TEST_BUTTON_CLASS}`,
    ),
  ).find((button) => button.dataset.latencySection === sectionName);
}

function updateLatencyProgressInline(
  sectionsWidget: StoreType['sectionsWidget'],
) {
  const container = document.getElementById('dashboard-sections-grid');

  if (!container) {
    return false;
  }

  for (const section of sectionsWidget.data) {
    if (!sectionsWidget.latencyFetchingSections[section.sectionName]) {
      continue;
    }

    const button = findLatencyTestButton(container, section.sectionName);
    const label = button?.querySelector<HTMLElement>(
      `.${LATENCY_TEST_BUTTON_LABEL_CLASS}`,
    );

    if (!label) {
      return false;
    }

    const text = getLatencyTestLabel(
      sectionsWidget.latencyProgressSections[section.sectionName],
    );

    if (label.textContent !== text) {
      label.textContent = text;
    }
  }

  return true;
}

// Renderer

async function renderSectionsWidget() {
  logger.debug('[DASHBOARD]', 'renderSectionsWidget');
  const sectionsWidget = store.get().sectionsWidget;
  const container = document.getElementById('dashboard-sections-grid');

  if (!container) {
    return;
  }

  if (sectionsWidget.loading || sectionsWidget.failed) {
    const renderedWidget = renderSections({
      loading: sectionsWidget.loading,
      failed: sectionsWidget.failed,
      section: {
        code: '',
        sectionName: '',
        displayName: '',
        outbounds: [],
        withTagSelect: false,
      },
      onTestLatency: () => {},
      onChooseOutbound: () => {},
      onShowUrlTestInfo: () => {},
      onShowPriorityInfo: () => {},
      onUpdateSubscription: () => {},
      latencyFetching: false,
      latencyProgress: undefined,
      subscriptionUpdating: false,
      selectorSwitchingTag: undefined,
      isPriorityMembersExpanded: () => false,
      onPriorityMembersToggle: () => {},
    });

    return preserveScrollForPage(() => {
      container.replaceChildren(renderedWidget);
    });
  }

  const renderedWidgets = sectionsWidget.data.map((section) =>
    renderSections({
      loading: sectionsWidget.loading,
      failed: sectionsWidget.failed,
      section,
      latencyFetching: Boolean(
        sectionsWidget.latencyFetchingSections[section.sectionName],
      ),
      latencyProgress:
        sectionsWidget.latencyProgressSections[section.sectionName],
      subscriptionUpdating: Boolean(
        sectionsWidget.subscriptionUpdatingSections['*'] ||
          sectionsWidget.subscriptionUpdatingSections[section.sectionName],
      ),
      selectorSwitchingTag:
        sectionsWidget.selectorSwitchingSections[section.sectionName],
      isPriorityMembersExpanded: (outbound) =>
        expandedPriorityMembers.has(priorityMembersStateKey(section, outbound)),
      onPriorityMembersToggle: (outbound, open) => {
        const key = priorityMembersStateKey(section, outbound);
        if (open) {
          expandedPriorityMembers.add(key);
        } else {
          expandedPriorityMembers.delete(key);
        }
      },
      onTestLatency: (tag) => {
        if (section.withTagSelect) {
          if (Array.isArray(tag)) {
            return handleTestLatency(
              'proxy_list',
              section.sectionName,
              JSON.stringify(tag),
            );
          }

          return handleTestLatency('group', section.sectionName, tag);
        }

        return handleTestLatency(
          'proxy',
          section.sectionName,
          Array.isArray(tag) ? JSON.stringify(tag) : tag,
          section.latencyTestTimeout,
        );
      },
      onChooseOutbound: (sectionName, selector, tag) => {
        void handleChooseOutbound(sectionName, selector, tag);
      },
      onShowUrlTestInfo: (outbound) => {
        handleShowUrlTestInfo(outbound);
      },
      onShowPriorityInfo: (outbound) => {
        handleShowPriorityInfo(outbound);
      },
      onUpdateSubscription: () => {
        void handleUpdateSubscription();
      },
    }),
  );

  return preserveScrollForPage(() => {
    container.replaceChildren(...renderedWidgets);
  });
}

async function renderBandwidthWidget() {
  logger.debug('[DASHBOARD]', 'renderBandwidthWidget');
  const traffic = store.get().bandwidthWidget;

  const container = document.getElementById('dashboard-widget-traffic');

  if (!container) {
    return;
  }

  if (traffic.loading || traffic.failed) {
    const renderedWidget = renderWidget({
      loading: traffic.loading,
      failed: traffic.failed,
      title: '',
      items: [],
    });

    return container.replaceChildren(renderedWidget);
  }

  const renderedWidget = renderWidget({
    loading: traffic.loading,
    failed: traffic.failed,
    title: _('Traffic'),
    description: _(
      'Core traffic; excludes traffic forwarded directly by the kernel.',
    ),
    items: [
      { key: _('Uplink'), value: `${prettyBytes(traffic.data.up)}/s` },
      { key: _('Downlink'), value: `${prettyBytes(traffic.data.down)}/s` },
    ],
  });

  container.replaceChildren(renderedWidget);
}

async function renderTrafficTotalWidget() {
  logger.debug('[DASHBOARD]', 'renderTrafficTotalWidget');
  const trafficTotalWidget = store.get().trafficTotalWidget;

  const container = document.getElementById('dashboard-widget-traffic-total');

  if (!container) {
    return;
  }

  if (trafficTotalWidget.loading || trafficTotalWidget.failed) {
    const renderedWidget = renderWidget({
      loading: trafficTotalWidget.loading,
      failed: trafficTotalWidget.failed,
      title: '',
      items: [],
    });

    return container.replaceChildren(renderedWidget);
  }

  const renderedWidget = renderWidget({
    loading: trafficTotalWidget.loading,
    failed: trafficTotalWidget.failed,
    title: _('Traffic Total'),
    description: _('Core traffic since the last core restart.'),
    items: [
      {
        key: _('Uplink'),
        value: String(prettyBytes(trafficTotalWidget.data.uploadTotal)),
      },
      {
        key: _('Downlink'),
        value: String(prettyBytes(trafficTotalWidget.data.downloadTotal)),
      },
    ],
  });

  container.replaceChildren(renderedWidget);
}

async function renderSystemInfoWidget() {
  logger.debug('[DASHBOARD]', 'renderSystemInfoWidget');
  const systemInfoWidget = store.get().systemInfoWidget;

  const container = document.getElementById('dashboard-widget-system-info');

  if (!container) {
    return;
  }

  if (systemInfoWidget.loading || systemInfoWidget.failed) {
    const renderedWidget = renderWidget({
      loading: systemInfoWidget.loading,
      failed: systemInfoWidget.failed,
      title: '',
      items: [],
    });

    return container.replaceChildren(renderedWidget);
  }

  const renderedWidget = renderWidget({
    loading: systemInfoWidget.loading,
    failed: systemInfoWidget.failed,
    title: _('Connections'),
    items: [
      {
        key: _('Active Connections'),
        value: String(systemInfoWidget.data.connections),
      },
      {
        key: _('Closed Connections'),
        value: String(systemInfoWidget.data.closedConnections ?? 0),
      },
    ],
  });

  container.replaceChildren(renderedWidget);
}

function formatServiceMemory(bytes?: number | null) {
  return typeof bytes === 'number' && Number.isFinite(bytes) && bytes >= 0
    ? `${_('✔ Running')} (${prettyBytes(bytes)} RSS)`
    : _('✔ Running');
}

type ServicesInfoRow = {
  key: string;
  value: string;
  attributes?: { class?: string; title?: string };
};

function serviceRow(
  key: string,
  running: boolean,
  memoryBytes: number | null | undefined,
  options: { child?: boolean; title?: string } = {},
): ServicesInfoRow {
  const classes = [
    running
      ? 'fkp_dashboard-page__widgets-section__item__row--success'
      : 'fkp_dashboard-page__widgets-section__item__row--error',
  ];

  if (options.child) {
    classes.push('fkp_dashboard-page__widgets-section__item__row--nested');
  }

  return {
    key: options.child ? `└ ${key}` : key,
    value: running ? formatServiceMemory(memoryBytes) : _('✘ Stopped'),
    attributes: { class: classes.join(' '), title: options.title },
  };
}

// A service procd does not know is a component that is not installed: it gets
// no row at all rather than a zero.
function nestedServiceRow(
  key: string,
  state: { running: number; memoryBytes?: number | null } | null | undefined,
  title: string,
): ServicesInfoRow[] {
  if (!state) {
    return [];
  }

  return [
    serviceRow(key, Boolean(state.running), state.memoryBytes, {
      child: true,
      title,
    }),
  ];
}

async function renderServicesInfoWidget() {
  logger.debug('[DASHBOARD]', 'renderServicesInfoWidget');
  const servicesInfoWidget = store.get().servicesInfoWidget;

  const container = document.getElementById('dashboard-widget-service-info');

  if (!container) {
    return;
  }

  if (servicesInfoWidget.loading || servicesInfoWidget.failed) {
    const renderedWidget = renderWidget({
      loading: servicesInfoWidget.loading,
      failed: servicesInfoWidget.failed,
      title: '',
      items: [],
    });

    return container.replaceChildren(renderedWidget);
  }

  const renderedWidget = renderWidget({
    loading: servicesInfoWidget.loading,
    failed: servicesInfoWidget.failed,
    title: _('Services info'),
    items: [
      serviceRow(
        FORKOP_NAME,
        Boolean(servicesInfoWidget.data.forkopRunning),
        servicesInfoWidget.data.forkopMemoryBytes,
        {
          title: _(
            'Resident memory (RSS) of the Forkop service and its own workers.',
          ),
        },
      ),
      serviceRow(
        XRUST_NAME,
        Boolean(servicesInfoWidget.data.xrust),
        servicesInfoWidget.data.xrustMemoryBytes,
        {
          title: _(
            'Resident memory (RSS) of every service running the core binary.',
          ),
        },
      ),
      ...(IS_FORKOP_LITE
        ? []
        : nestedServiceRow(
            'Tailscale',
            servicesInfoWidget.data.tailscale,
            _('Runs the same core binary; part of the core total above.'),
          )),
    ],
  });

  container.replaceChildren(renderedWidget);
}

function updateDashboardLatenciesInline(widget: StoreType['sectionsWidget']) {
  const container = document.getElementById('dashboard-sections-grid');
  if (!container) return false;
  const elements = new Map(
    Array.from(
      container.querySelectorAll<HTMLElement>('[data-latency-outbound]'),
    ).map(
      (element) =>
        [
          JSON.stringify([
            element.dataset.latencySection,
            element.dataset.latencyOutbound,
          ]),
          element,
        ] as const,
    ),
  );
  const updates: Array<[HTMLElement, number]> = [];
  for (const section of widget.data) {
    for (const outbound of section.outbounds) {
      if (outbound.providerBalancer) continue;
      const element = elements.get(
        JSON.stringify([section.sectionName, outbound.code]),
      );
      if (!element) return false;
      updates.push([element, outbound.latency]);
    }
  }
  for (const [element, latency] of updates) {
    element.textContent = latency ? `${latency}ms` : 'N/A';
    element.className = getDashboardLatencyClass(latency);
  }
  return true;
}

async function onStoreUpdate(
  next: StoreType,
  prev: StoreType,
  diff: Partial<StoreType>,
) {
  if (diff.sectionsWidget) {
    const inlineUpdated =
      (canUpdateLatencyProgressInline(
        prev.sectionsWidget,
        next.sectionsWidget,
      ) &&
        updateLatencyProgressInline(next.sectionsWidget)) ||
      (canUpdateDashboardLatenciesInline(
        prev.sectionsWidget,
        next.sectionsWidget,
      ) &&
        updateDashboardLatenciesInline(next.sectionsWidget));

    if (!inlineUpdated) {
      renderSectionsWidget();
    }
  }

  if (diff.bandwidthWidget) {
    renderBandwidthWidget();
  }

  if (diff.trafficTotalWidget) {
    renderTrafficTotalWidget();
  }

  if (diff.systemInfoWidget) {
    renderSystemInfoWidget();
  }

  if (diff.servicesInfoWidget) {
    syncDashboardServiceAvailability();
    renderServicesInfoWidget();
    renderSystemInfoWidget();
  }
  if (diff.diagnosticsSystemInfo) void renderServicesInfoWidget();
}

async function onPageMount() {
  // Cleanup before mount
  onPageUnmount();

  dashboardMounted = true;
  dashboardMountId += 1;
  const mountId = dashboardMountId;
  void ensureSystemInfo();
  const hasRuntimeSnapshot = Boolean(getCachedRuntimeUiState());

  if (!hasRuntimeSnapshot) {
    const uiState = await refreshRuntimeUiState({ force: true });

    if (!dashboardMounted || mountId !== dashboardMountId) {
      return;
    }

    if (!uiState) {
      void fetchServicesInfo();
    }
  }

  // Add new listener
  store.subscribe(onStoreUpdate);
  startActionStateWatcher();
  void renderSectionsWidget();
  void renderBandwidthWidget();
  void renderTrafficTotalWidget();
  void renderSystemInfoWidget();
  void renderServicesInfoWidget();
  syncDashboardServiceAvailability();

  if (hasRuntimeSnapshot) {
    void refreshRuntimeUiState({ force: true });
  }
}

function onPageUnmount() {
  dashboardMounted = false;
  dashboardMountId += 1;

  stopDashboardDataUpdates();
  stopActionStateWatcher();
  // Remove old listener
  store.unsubscribe(onStoreUpdate);
  // Clear store
  store.reset(['bandwidthWidget', 'trafficTotalWidget', 'systemInfoWidget']);
}

let dashboardLifecycleRegistered = false;
let dashboardControllerInitialized = false;

function registerLifecycleListeners() {
  if (dashboardLifecycleRegistered) {
    return;
  }

  dashboardLifecycleRegistered = true;

  store.subscribe((next, prev, diff) => {
    if (
      diff.tabService &&
      next.tabService.current !== prev.tabService.current
    ) {
      logger.debug(
        '[DASHBOARD]',
        'active tab diff event, active tab:',
        diff.tabService.current,
      );
      const isDashboardVisible = next.tabService.current === 'dashboard';

      if (isDashboardVisible) {
        logger.debug(
          '[DASHBOARD]',
          'registerLifecycleListeners',
          'onPageMount',
        );
        return onPageMount();
      }

      if (!isDashboardVisible) {
        logger.debug(
          '[DASHBOARD]',
          'registerLifecycleListeners',
          'onPageUnmount',
        );
        return onPageUnmount();
      }
    }
  });
}

export async function initController(): Promise<void> {
  if (dashboardControllerInitialized) {
    return;
  }

  dashboardControllerInitialized = true;

  onMount('dashboard-status').then(() => {
    logger.debug('[DASHBOARD]', 'initController', 'onMount');
    registerLifecycleListeners();
    if (
      store.get().tabService.current === 'dashboard' ||
      isActiveLuciTab('dashboard')
    ) {
      onPageMount();
    }
  });
}
