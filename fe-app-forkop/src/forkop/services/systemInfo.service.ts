import { ForkopShellMethods } from '../methods';
import { logger } from './logger.service';
import { store, StoreType } from './store.service';

const UNKNOWN_SYSTEM_INFO: StoreType['diagnosticsSystemInfo'] = {
  loading: false,
  loaded: false,
  providerInfoLoaded: false,
  forkop_version: _('unknown'),
  forkop_latest_version: _('unknown'),
  luci_app_version: _('unknown'),
  xrust_version: _('unknown'),
  xrust_tailscale: 0,
  zapret_manager_installed: 0,
  packet_steering_mode: '',
  packet_steering_optimized: false,
  direct_proxy_enabled: 0,
  direct_proxy_address: '',
  direct_proxy_port: '2080',
  openwrt_version: _('unknown'),
  device_model: _('unknown'),
};

let systemInfoPromise: Promise<StoreType['diagnosticsSystemInfo']> | null =
  null;
let latestSystemInfoRequestId = 0;
let packetSteeringRevision = 0;

function isPacketSteeringPending(actions: StoreType['updatesActions']) {
  return (
    actions.packetSteeringEnable.loading ||
    actions.packetSteeringRestore.loading
  );
}

store.subscribe((next, prev, diff) => {
  if (
    !diff.updatesActions ||
    isPacketSteeringPending(next.updatesActions) ===
      isPacketSteeringPending(prev.updatesActions)
  ) {
    return;
  }

  // An RPC that overlaps a steering mutation cannot confirm the new state.
  packetSteeringRevision += 1;
  const systemInfo = store.get().diagnosticsSystemInfo;
  if (systemInfo.packet_steering_optimized) {
    store.set({
      diagnosticsSystemInfo: {
        ...systemInfo,
        packet_steering_optimized: false,
      },
    });
  }
});

function hasLoadedSystemInfo() {
  const systemInfo = store.get().diagnosticsSystemInfo;

  return Boolean(systemInfo.loaded) && !systemInfo.loading;
}

export async function ensureSystemInfo({
  force = false,
  silent = false,
}: {
  force?: boolean;
  silent?: boolean;
} = {}) {
  if (!force && hasLoadedSystemInfo()) {
    return store.get().diagnosticsSystemInfo;
  }

  if (systemInfoPromise && !force) {
    return systemInfoPromise;
  }

  const requestId = ++latestSystemInfoRequestId;
  const steeringRevision = packetSteeringRevision;
  const steeringPending = isPacketSteeringPending(store.get().updatesActions);
  const currentSystemInfo = store.get().diagnosticsSystemInfo;

  if (!silent || currentSystemInfo.packet_steering_optimized) {
    store.set({
      diagnosticsSystemInfo: {
        ...currentSystemInfo,
        loading: !silent || currentSystemInfo.loading,
        packet_steering_optimized: false,
      },
    });
  }

  const promise = (async () => {
    try {
      const systemInfo = await ForkopShellMethods.getSystemInfo();

      if (requestId !== latestSystemInfoRequestId) {
        return store.get().diagnosticsSystemInfo;
      }

      if (systemInfo.success) {
        const nextSystemInfo: StoreType['diagnosticsSystemInfo'] = {
          ...UNKNOWN_SYSTEM_INFO,
          loading: false,
          loaded: true,
          providerInfoLoaded: true,
          ...systemInfo.data,
          packet_steering_optimized:
            systemInfo.data.packet_steering_mode === '2' &&
            systemInfo.data.packet_steering_optimized === true &&
            !steeringPending &&
            steeringRevision === packetSteeringRevision,
        };

        store.set({
          diagnosticsSystemInfo: nextSystemInfo,
        });

        return nextSystemInfo;
      }
    } catch (error) {
      logger.error('[SYSTEM_INFO]', 'ensureSystemInfo failed', error);
    }

    if (requestId === latestSystemInfoRequestId) {
      const latestSystemInfo = store.get().diagnosticsSystemInfo;
      const nextSystemInfo = silent
        ? {
            ...latestSystemInfo,
            loading: false,
            packet_steering_optimized: false,
          }
        : {
            ...UNKNOWN_SYSTEM_INFO,
            providerInfoLoaded: latestSystemInfo.providerInfoLoaded,
          };

      store.set({
        diagnosticsSystemInfo: nextSystemInfo,
      });

      return nextSystemInfo;
    }

    return store.get().diagnosticsSystemInfo;
  })();

  systemInfoPromise = promise;

  try {
    return await promise;
  } finally {
    if (systemInfoPromise === promise) {
      systemInfoPromise = null;
    }
  }
}
