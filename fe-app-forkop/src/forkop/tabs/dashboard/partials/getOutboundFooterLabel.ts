import { Forkop } from '../../../types';

export function getOutboundFooterLabel(outbound: Forkop.Outbound) {
  if (outbound.providerBalancer) return outbound.description || '';

  return (
    outbound.urlTestInfo?.selectedName ||
    outbound.priorityInfo?.selectedName ||
    outbound.description ||
    outbound.type
  );
}
