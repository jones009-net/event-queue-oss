import { randomUUID } from 'node:crypto';

const unavailable = (status, code, message) => Object.assign(new Error(message), { status, code });

/** Small invalidations only; this hub never polls Spotify or retains queue data. */
export function createQueueEvents({ heartbeatMs = 25000, maxClients = 64 } = {}) {
  if (!Number.isInteger(heartbeatMs) || heartbeatMs < 1 ||
      !Number.isInteger(maxClients) || maxClients < 1) throw new TypeError('Invalid queue event limits.');
  const epoch = randomUUID();
  let revision = 0;
  let heartbeat;
  let closed = false;
  const clients = new Set();
  const frame = () => `id: ${epoch}:${revision}\nevent: queue-changed\ndata: {}\n\n`;

  function remove(res) {
    clients.delete(res);
    if (clients.size === 0 && heartbeat) {
      clearInterval(heartbeat);
      heartbeat = undefined;
    }
  }

  function write(res, value) {
    try {
      if (res.destroyed || res.writableEnded || !res.write(value)) {
        remove(res);
        res.destroy();
      }
    } catch {
      remove(res);
      res.destroy();
    }
  }

  function subscribe(req, res) {
    if (closed) throw unavailable(503, 'QUEUE_EVENTS_CLOSED', 'Die Aktualisierungsverbindung wird beendet.');
    if (clients.size >= maxClients) throw unavailable(503, 'QUEUE_EVENTS_CAPACITY', 'Zu viele Aktualisierungsverbindungen.');
    res.writeHead(200, {
      'Content-Type': 'text/event-stream; charset=utf-8',
      'Cache-Control': 'no-store',
      Connection: 'keep-alive',
      'X-Content-Type-Options': 'nosniff',
      'Referrer-Policy': 'no-referrer',
      'X-Accel-Buffering': 'no'
    });
    res.setTimeout(0);
    res.flushHeaders();
    clients.add(res);
    res.once('close', () => remove(res));
    res.once('error', () => remove(res));
    req.once('aborted', () => { remove(res); res.destroy(); });
    // Always signal on reconnect: the process may have restarted or events may
    // have been missed. Last-Event-ID does not imply a durable replay log.
    write(res, frame());
    if (clients.size && !heartbeat) {
      heartbeat = setInterval(() => {
        for (const client of clients) write(client, ': keepalive\n\n');
      }, heartbeatMs);
      heartbeat.unref();
    }
  }

  function invalidate() {
    revision++;
    for (const res of clients) write(res, frame());
  }

  function close() {
    closed = true;
    if (heartbeat) clearInterval(heartbeat);
    heartbeat = undefined;
    for (const res of clients) res.end();
    clients.clear();
  }

  return Object.freeze({ subscribe, invalidate, close });
}
