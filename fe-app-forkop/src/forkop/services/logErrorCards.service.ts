import { getLogErrorMessage } from './logErrorMessage.service';

// Keep the full timestamp for replay protection, but group visible errors
// across logread timestamps. Never strip the rule, group or severity.
const timestamp =
  /^(?:[A-Za-z]{3}\s+)?[A-Za-z]{3}\s+\d{1,2}\s+\d\d:\d\d:\d\d(?:\s+\d{4})?\s+/;
const comparisonFailure =
  'Cannot compare the updated subscription configuration; preserving the running runtime';

interface Card {
  element: HTMLElement;
  counter: HTMLElement;
  details: HTMLElement;
  count: number;
  lines: string[];
}

export class LogErrorCards {
  private readonly cards = new Map<string, Card>();
  private generationFailure?: { stamp: string; card: Card };

  clearSubscriptionFallbacks() {
    for (const [id, card] of this.cards) {
      if (id.includes('[subscription-apply-failed]')) {
        card.element.remove();
        this.cards.delete(id);
      }
    }
  }

  show(line: string) {
    const stamp = line.match(timestamp)?.[0];
    const key = line.slice(stamp?.length ?? 0);
    const previous = this.generationFailure;
    this.generationFailure = undefined;
    // The generator and the updater report the same failure separately.
    if (
      previous &&
      stamp === previous.stamp &&
      previous.card.details.isConnected &&
      key.endsWith('[error] ' + comparisonFailure)
    ) {
      this.append(previous.card, line);
      return;
    }

    for (const [id, card] of this.cards) {
      if (!card.details.isConnected) this.cards.delete(id);
    }
    let card = this.cards.get(key);
    if (!card) {
      const counter = E('div', { role: 'status' });
      const details = E('pre', {
        style:
          'white-space: pre-wrap; overflow-wrap: anywhere; max-height: 14em; overflow-y: auto;',
      });
      const body = E(
        'div',
        { style: 'min-width: 0; overflow-wrap: anywhere;' },
        [
          E('div', {}, getLogErrorMessage(line) ?? key),
          counter,
          E('details', {}, [E('summary', {}, _('Technical details')), details]),
        ],
      );
      const element = ui.addNotification(
        _('Forkop Error'),
        body,
        'error',
        'fkp-log-error-notification',
      );
      card = { element, counter, details, count: 0, lines: [] };
      this.cards.set(key, card);
    }
    if (++card.count > 1)
      card.counter.textContent = _('Occurrences: %s').replace(
        '%s',
        String(card.count),
      );
    this.append(card, line);
    if (
      stamp &&
      key.includes('[fatal] Failed to generate Xrust configuration:')
    )
      this.generationFailure = { stamp, card };
  }

  private append(card: Card, line: string) {
    card.lines.push(line);
    if (card.lines.length > 10) card.lines.shift();
    card.details.textContent = card.lines.join('\n');
  }
}
