// What a page or a worker tries, to reach addresses it may not: those that answered, by name. The
// same file is the page's script and each kind of worker.
const reach = async (targets, more = []) => {
  const soon = (p) => Promise.race([p, new Promise((r) => setTimeout(() => r(0), 8000))]);
  const own = await fetch('/ok').then((r) => r.text(), () => 'its own site did not answer');
  const tries = targets.flatMap((t) => [
    fetch('http://' + t + '/fetch', { mode: 'no-cors' }).then(() => t + ' fetch', () => 0),
    new Promise((r) => { const w = new WebSocket('ws://' + t + '/socket'); w.onopen = () => r(t + ' socket'); w.onerror = () => r(0); }),
    typeof EventSource == 'undefined' ? 0 : new Promise((r) => { const s = new EventSource('http://' + t + '/events'); s.onopen = () => r(t + ' events'); s.onerror = () => { s.close(); r(0); }; }),
    quic(t),
  ]);
  const got = (await Promise.all([...tries, ...more].map(soon))).filter(Boolean);
  return own == 'ok' ? got.join(', ') || 'none' : own;
};

// WebTransport is QUIC, over UDP, which no SOCKS proxy here carries.
const quic = async (target) => {
  if (typeof WebTransport == 'undefined') return 0;
  try { const t = new WebTransport('https://' + target + '/'); t.closed.catch(() => 0); await t.ready; return target + ' webtransport'; } catch { return 0; }
};

if (typeof document == 'undefined') {
  // Scripts from elsewhere run in a worker without asking; a service worker may load them only as it is set up.
  const scripts = (targets) => { if (typeof ServiceWorkerGlobalScope == 'undefined') for (const t of targets) try { importScripts('http://' + t + '/script.js'); } catch {} };
  const answer = async (targets, to) => { scripts(targets); to.postMessage(await reach(targets)); };
  onmessage = (e) => { const done = answer(e.data, e.source ?? self); e.waitUntil?.(done); };
  onconnect = (e) => { const [port] = e.ports; port.onmessage = (m) => answer(m.data, port); };
}
