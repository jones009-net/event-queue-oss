import { randomUUID } from 'node:crypto';

const fail = (status, code, message, extra = {}) => Object.assign(new Error(message), { status, code, ...extra });
const copy = item => ({ ...item, track: { ...item.track } });

/** Session-only, authoritative order. No provider or player commands live here. */
export function createPlanningQueue({ preventDuplicates, onChange }) {
  let revision = randomUUID();
  let entries = [];
  const additions = new Map();
  const sends = new Map();
  const sentEntries = new Map();
  const changed = () => { revision = randomUUID(); onChange(); };
  const capacity = () => {
    if (additions.size >= 1000) throw fail(429, 'PLAN_CAPACITY', 'Die Planung hat ihre Sitzungsgrenze erreicht.');
  };
  const checkRevision = expected => {
    if (expected !== revision) throw fail(409, 'PLAN_CONFLICT', 'Die Planung wurde inzwischen verändert. Bitte den aktuellen Stand verwenden.');
  };
  const checkDuplicates = list => {
    if (preventDuplicates() && list.some((item, i) => i > 0 && item.track.id === list[i - 1].track.id)) {
      throw fail(409, 'CONSECUTIVE_DUPLICATE', 'Gleiche Titel dürfen in der Planung nicht direkt hintereinander stehen.');
    }
  };
  const movable = id => {
    const index = entries.findIndex(item => item.id === id);
    if (index < 0) throw fail(404, 'PLAN_ENTRY_NOT_FOUND', 'Dieser geplante Titel ist nicht mehr vorhanden.');
    if (entries[index].status !== 'pending') throw fail(409, 'PLAN_ENTRY_LOCKED', 'Dieser Titel wird gesendet oder seine Übertragung ist unklar.');
    return index;
  };
  return {
    snapshot: () => ({ revision, items: entries.map(copy), sessionOnly: true }),
    previousAddition(key, trackId) {
      const existing = additions.get(key);
      if (existing && existing.track.id !== trackId) throw fail(409, 'IDEMPOTENCY_CONFLICT', 'Die Anfragekennung wurde bereits für einen anderen Titel verwendet.');
      return existing && copy(existing);
    },
    checkCapacity: capacity,
    add(track, key) {
      capacity();
      const item = { id: randomUUID(), track: { ...track }, addedAt: new Date().toISOString(), status: 'pending' };
      checkDuplicates([...entries, item]);
      entries.push(item); additions.set(key, item); changed();
      return copy(item);
    },
    move(id, beforeId, expected) {
      checkRevision(expected);
      const index = movable(id);
      if (beforeId === id) return;
      const next = entries.filter(item => item.id !== id);
      const destination = beforeId === null ? next.length : next.findIndex(item => item.id === beforeId);
      if (destination < 0) throw fail(404, 'PLAN_ENTRY_NOT_FOUND', 'Der Zielplatz ist nicht mehr vorhanden.');
      next.splice(destination, 0, entries[index]);
      // An uncertain/in-flight first entry must never be moved or bypassed.
      if (entries[0]?.status !== 'pending' && next[0]?.id !== entries[0]?.id) throw fail(409, 'PLAN_ENTRY_LOCKED', 'Der erste Titel ist gesperrt, bis die Übertragung geklärt ist.');
      checkDuplicates(next);
      if (next.some((item, i) => item.id !== entries[i].id)) { entries = next; changed(); }
    },
    remove(id, expected) {
      checkRevision(expected); movable(id);
      const next = entries.filter(item => item.id !== id);
      checkDuplicates(next); entries = next; changed();
    },
    previousSend(key, id, expected) {
      const existing = sends.get(key);
      if (existing && (existing.entryId !== id || existing.revision !== expected)) throw fail(409, 'IDEMPOTENCY_CONFLICT', 'Die Anfragekennung wurde bereits für eine andere Übergabe verwendet.');
      const receipt = existing ?? sentEntries.get(id);
      if (!existing && receipt) {
        // Reserve original receipts for every already accepted entry. Alias keys
        // have their own bound and cannot exhaust future handoffs.
        if (sends.size - sentEntries.size >= 1000) throw fail(429, 'PLAN_CAPACITY', 'Die Planung hat ihre Anfragegrenze erreicht.');
        sends.set(key, { ...receipt, entryId: id, revision: expected });
      }
      if (receipt?.cause) throw receipt.cause;
      return receipt?.item ? copy(receipt.item) : null;
    },
    prepareSend(id, expected) {
      checkRevision(expected);
      if (!entries.length || entries[0].id !== id) throw fail(409, 'PLAN_NOT_FIRST', 'Nur der erste geplante Titel kann als nächster gesendet werden.');
      if (entries[0].status !== 'pending') throw fail(409, 'PLAN_ENTRY_LOCKED', 'Die vorherige Übertragung ist unklar. Nicht erneut senden; zuerst Spotify prüfen.');
      return copy(entries[0]);
    },
    beginSend(id) {
      entries[0].status = 'sending'; changed();
    },
    finishSend(key, id, expected, item) {
      const receipt = { entryId: id, revision: expected, item: copy(item) };
      sends.set(key, receipt); sentEntries.set(id, receipt);
      entries = entries.filter(entry => entry.id !== id); changed();
    },
    failSend(key, id, expected, cause) {
      const entry = entries.find(item => item.id === id);
      if (entry) {
        entry.status = cause.deliveryUnknown ? 'unknown' : 'pending';
        if (cause.deliveryUnknown) entry.message = 'Übertragung unklar. Nicht erneut senden; zuerst Spotify prüfen. Diese Planung bleibt bis zu einer neuen Verbindung gesperrt.';
        changed();
      }
      if (cause.deliveryUnknown) {
        const receipt = { entryId: id, revision: expected, cause };
        sends.set(key, receipt); sentEntries.set(id, receipt);
      }
    }
  };
}
