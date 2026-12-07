// VPN Hub (Windows) — UI logic. Mirrors the macOS app: same data files, phases, prompts,
// map, tiles, tabs, history, editor, setup, ⌘K-style switcher (Ctrl+K here).
import { icon, sym } from './icons.js';
import { RouteMap, loadLand, distKm } from './map.js';

const T = window.__TAURI__;
const call = (cmd, args = {}) => T.core.invoke(cmd, args);
const $ = s => document.querySelector(s);
const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const now = () => Date.now();

// ------------------------------------------------------------------ state
const S = {
  vpns: [], types: [], platform: 'windows', version: '', helper: false, dataDir: '',
  status: {}, tunnels: {}, rates: {}, traffic: {}, latency: {}, latHist: {}, since: {},
  focus: localStorage.getItem('focus'), tab: 'guide',
  jobs: {},            // id -> { running, buf, prompt, echo, timer }
  logs: {},            // id -> [{at, text, kind}]
  transition: {},      // id -> { up, until }
  wanted: {}, retries: {}, suspect: new Set(), loaded: false,
  history: [], prefs: {}, autostart: false,
  geo: JSON.parse(localStorage.getItem('geo') || '{}'), home: JSON.parse(localStorage.getItem('home') || 'null'),
  health: {}, overlay: null, toast: null,
};
const savePrefs = () => call('write_file', { name: 'prefs.json', text: JSON.stringify(S.prefs, null, 2) });
const pref = (k, d = true) => S.prefs[k] ?? d;

// ------------------------------------------------------------------ helpers
const tint = v => (v.tint && v.tint[0]) || '#6D4AFF';
const tile = (v, size = 32) => `<div class="tile" style="width:${size}px;height:${size}px;border-radius:${size * .28}px;background:${tint(v)}29;color:${tint(v)};font-size:${size * .48}px">${icon(sym(v.symbol))}</div>`;
const typeOf = id => S.types.find(t => t.id === id);
const vpn = id => S.vpns.find(v => v.id === id);
const flag = (code, size = 22) => code && code.length === 2
  ? `<span class="flag" style="width:${size}px;height:${size}px;background-image:url(https://flagcdn.com/w40/${code.toLowerCase()}.png)"></span>`
  : `<span class="flag" style="width:${size}px;height:${size}px">${icon('globe')}</span>`;
const countryName = c => { try { return new Intl.DisplayNames(['en'], { type: 'region' }).of(c); } catch { return c; } };
const fmtRate = b => b < 1024 ? `${Math.round(b)} B/s` : b < 1048576 ? `${(b / 1024).toFixed(1)} KB/s` : `${(b / 1048576).toFixed(1)} MB/s`;
const dur = ms => { const s = Math.floor(ms / 1000), h = Math.floor(s / 3600), m = Math.floor(s % 3600 / 60); return h ? `${h}h ${m}m` : m ? `${m}m ${s % 60}s` : `${s}s`; };
const clock = t => new Date(t).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit', second: '2-digit', hour12: false });

function toast(msg) {
  S.toast = msg; let el = $('#toast');
  if (!el) { el = document.createElement('div'); el.id = 'toast'; document.body.append(el); }
  el.textContent = msg; el.classList.remove('hidden');
  clearTimeout(toast.t); toast.t = setTimeout(() => el.classList.add('hidden'), 2200);
}
function copy(text, label) { navigator.clipboard.writeText(text).then(() => toast(`Copied ${label || text}`)); }

// "10.0.0.5 port 22 (user root)" → main, port, note. Same rules as the macOS app.
function Val(raw) {
  let s = String(raw || '').trim(); const notes = [];
  let m = s.match(/\s*\(([^)]*)\)\s*$/); if (m) { notes.push(m[1].trim()); s = s.slice(0, m.index); }
  const dash = s.indexOf(' — '); if (dash >= 0) { notes.unshift(s.slice(dash + 3)); s = s.slice(0, dash); }
  let main = s, port = null;
  m = s.match(/^(\S+)\s+port\s+(\d+)/); if (m) { main = m[1]; port = m[2]; const rest = s.slice(m[0].length).trim(); if (rest) notes.unshift(rest); }
  const tech = x => x && !/\s/.test(x) && (/[.@:/_0-9-]/.test(x) || x[0] === x[0].toLowerCase());
  const pieces = main.split('·').map(x => x.trim()).filter(Boolean);
  return { main, port, note: notes.join(' · ') || null, parts: pieces.length > 1 && pieces.every(tech) ? pieces : [], mono: tech(main), url: /^(https?:|slack:)/.test(main) ? main : null };
}
function endpoint(d) {
  const k = d.k.toLowerCase(); if (/cred|scheme|user/.test(k)) return null;
  const v = Val(d.v); if (v.parts.length) return null;
  if (v.url && /^https?:/.test(v.url)) { try { const u = new URL(v.url); return { host: u.hostname, port: +u.port || (u.protocol === 'https:' ? 443 : 80) }; } catch { return null; } }
  if (!/^\d{1,3}(\.\d{1,3}){3}$/.test(v.main)) return null;
  return { host: v.main, port: v.port ? +v.port : k.includes('ssh') ? 22 : 0 };
}

// ------------------------------------------------------------------ phases
function isOn(id, map = S.status) { const x = (map[id] || '').toLowerCase(); return x.startsWith('connected') || x.startsWith('app open'); }
function phase(id) {
  const j = S.jobs[id];
  if (j?.prompt) return 'input';
  const on = isOn(id), t = S.transition[id];
  if (t && t.up !== on && now() < t.until) return t.up ? 'connecting' : 'disconnecting';
  if (j?.running && !on) return 'connecting';
  if (on) return 'on';
  const s = (S.status[id] || '').toLowerCase();
  if (s.includes('awaiting approval') || s.includes('pending approval')) return 'waiting';
  if (s.includes('connecting')) return 'connecting';
  if (!vpn(id)?.connect?.type) return 'setup';
  if (s.includes('not ') || s.includes('needs')) return 'setup';
  return 'off';
}
const LABEL = { on: 'Connected', off: 'Not connected', setup: 'Setup needed', waiting: 'Awaiting approval', connecting: 'Connecting…', disconnecting: 'Disconnecting…', input: 'Needs your input' };
const busy = p => p === 'connecting' || p === 'disconnecting';
const chipCls = p => busy(p) ? 'busy' : p;
const connected = () => S.vpns.filter(v => isOn(v.id));

// ------------------------------------------------------------------ logs & jobs
function log(id, text, kind = 'info') {
  const l = S.logs[id] ||= [];
  l.push({ at: new Date().toISOString(), text, kind });
  if (l.length > 400) l.splice(0, l.length - 400);
  clearTimeout(log.t?.[id]); (log.t ||= {})[id] = setTimeout(() => call('write_log', { id, lines: S.logs[id] }), 800);
  if (id === S.focus || id.startsWith('install-')) renderLog(id);
}
function classify(t) {
  const l = t.toLowerCase();
  if (t.startsWith('==')) return [t.replace(/^=+\s*|\s*=+$/g, ''), 'info'];
  if (t.startsWith('>>')) return [t.slice(2).trim(), 'warn'];
  if (/error|failed|couldn't|not installed|^unknown/.test(l)) return [t, 'err'];
  if (/established|^connected|status update: connected|already connected|installed\.?$|^done/.test(l)) return [t, 'ok'];
  return [t, 'plain'];
}
function onJob(e) {
  const { job, kind } = e;
  const j = S.jobs[job] ||= { running: true, buf: '' };
  if (kind === 'out') {
    j.running = true;
    j.buf += e.data.replace(/\r\n?/g, '\n');
    let i;
    while ((i = j.buf.indexOf('\n')) >= 0) {
      const t = j.buf.slice(0, i).trim(); j.buf = j.buf.slice(i + 1);
      if (!t || t === '^C') continue;
      if (j.echo && t === j.echo) { j.echo = null; continue; }
      j.echo = null;
      const [text, k] = classify(t); log(job, text, k);
    }
    clearTimeout(j.timer);
    if (j.buf.trim()) j.timer = setTimeout(() => checkPrompt(job), 250);
  } else if (kind === 'exit') {
    if (j.buf.trim()) { const [text, k] = classify(j.buf.trim()); log(job, text, k); }
    j.buf = ''; j.running = false; j.prompt = null;
    if (e.code !== 0 && !job.startsWith('install-')) {
      const t = S.transition[job];
      if (t && isOn(job) !== t.up) {
        delete S.transition[job];
        addHistory(job, now(), now(), j.stopped ? 'cancelled' : 'failed');
      }
    }
    log(job, j.stopped ? 'Stopped' : e.code === 0 ? 'Done' : `Finished with code ${e.code}`, e.code === 0 ? 'ok' : j.stopped ? 'plain' : 'warn');
    j.stopped = false;
    if (job.startsWith('install-')) setupRefresh();
    poke();
  }
  render();
}
function checkPrompt(job) {
  const j = S.jobs[job]; const t = j.buf.trim(); if (!t || !j.running) return;
  const l = t.toLowerCase();
  if (/[:?\]]$|\.\.\.$/.test(t) || l.includes('press enter')) {
    j.buf = '';
    const enterOnly = l.includes('press enter');
    const secret = !enterOnly && ['password', 'passcode', 'token', 'code', 'pin:', 'otp', 'secret'].some(w => l.includes(w));
    log(job, t, 'prompt');
    j.prompt = { text: t, secret, enterOnly };
    if (document.hidden && pref('notifyInput')) call('notify', { title: `${vpn(job)?.name || 'VPN Hub'} needs you`, body: t });
    render();
    setTimeout(() => $('#answer')?.focus(), 30);
  }
}
const answerKey = (job, p) => `${job}.${p.toLowerCase().replace(/\[[^\]]*\]/g, '').replace(/\s+/g, ' ').trim()}`;
async function answer(job, text) {
  const j = S.jobs[job]; if (!j?.prompt) return;
  const p = j.prompt; j.prompt = null;
  if (!p.secret && !p.enterOnly && pref('rememberAnswers') && text) { (S.prefs.answers ||= {})[answerKey(job, p.text)] = text; savePrefs(); }
  if (!p.secret) j.echo = text;
  log(job, p.secret ? '••••••' : (text || '⏎'), 'plain');
  await call('input', { job, data: text + '\r' }).catch(e => log(job, String(e), 'err'));
  render();
}
async function stopJob(job) {
  const j = S.jobs[job]; if (j) { j.stopped = true; j.prompt = null; }
  await call('stop', { job }).catch(() => {});
  delete S.transition[job]; render();
}

// ------------------------------------------------------------------ actions
function conflicts(v) {
  return connected().filter(o => o.id !== v.id && (o.exclusive || v.exclusive || (o.fullTunnel && v.fullTunnel)));
}
async function connect(v, auto = false) {
  if (!v.connect?.type) { openEditor(v); toast('Choose how this VPN connects first'); return; }
  const c = conflicts(v);
  if (c.length && !auto) { S.overlay = { kind: 'conflict', v, others: c }; render(); return; }
  S.wanted[v.id] = true;
  S.transition[v.id] = { up: true, until: now() + 180000 };
  log(v.id, `${auto ? 'Reconnecting' : 'Connecting'} ${v.name}`, 'head');
  render();
  try { await call('start', { job: v.id, action: 'up', vpn: v, fields: {} }); }
  catch (e) { delete S.transition[v.id]; log(v.id, String(e), 'err'); render(); }
  poke();
}
async function disconnect(v) {
  S.wanted[v.id] = false;
  if (S.jobs[v.id]?.running && !isOn(v.id)) return stopJob(v.id);
  S.transition[v.id] = { up: false, until: now() + 30000 };
  log(v.id, `Disconnecting ${v.name}`, 'head');
  render();
  try { await call('start', { job: v.id, action: 'down', vpn: v, fields: {} }); }
  catch (e) { delete S.transition[v.id]; log(v.id, String(e), 'err'); }
  poke();
}
async function connectAfterClearing(v, others) {
  S.overlay = null;
  for (const o of others) await disconnect(o);
  const until = now() + 20000;
  const wait = () => others.some(o => isOn(o.id)) && now() < until ? setTimeout(wait, 1000) : connect(v, true);
  setTimeout(wait, 1500);
}
const toggle = v => isOn(v.id) ? disconnect(v) : connect(v);
const disconnectAll = () => connected().forEach(disconnect);

// ------------------------------------------------------------------ history
function addHistory(id, start, end, result, note = '') {
  S.history.unshift({ id: crypto.randomUUID(), vpn: id, start: new Date(start).toISOString(), end: new Date(end).toISOString(), result, note });
  S.history = S.history.slice(0, 500);
  call('write_file', { name: 'history.json', text: JSON.stringify(S.history) });
}

// ------------------------------------------------------------------ status loop
let tick = 0, refreshing = false;
async function refresh() {
  if (refreshing || !S.vpns.length) return; refreshing = true;
  try {
    const r = await call('status', { vpns: S.vpns });
    S.helper = r.helper;
    apply(r.status || {}, r.tunnels || {});
  } catch (e) { console.warn(e); }
  refreshing = false;
}
function poke() { [1500, 4000, 8000, 14000].forEach(t => setTimeout(refresh, t)); }
function apply(raw, tunnels) {
  const old = S.status, s = { ...raw };
  if (S.loaded) {
    for (const v of S.vpns) {
      if (isOn(v.id, old) && !isOn(v.id, raw) && S.wanted[v.id] !== false && !S.suspect.has(v.id)) {
        S.suspect.add(v.id); s[v.id] = old[v.id]; setTimeout(refresh, 1500);
      }
    }
    for (const id of [...S.suspect]) if (isOn(id, raw) || !isOn(id, s)) S.suspect.delete(id);
  }
  // traffic rates from byte counters
  const t = now();
  for (const [id, x] of Object.entries(tunnels)) {
    const p = S.tunnels[id];
    if (p && p.at && p.iface === x.iface) {
      const dt = (t - p.at) / 1000;
      if (dt > 0) S.rates[id] = { rx: Math.max(0, (x.rx - p.rx) / dt), tx: Math.max(0, (x.tx - p.tx) / dt) };
      const h = S.traffic[id] ||= []; h.push((S.rates[id]?.rx || 0) + (S.rates[id]?.tx || 0)); if (h.length > 60) h.shift();
    }
    x.at = t;
  }
  S.tunnels = tunnels;
  S.status = s;
  if (S.loaded) diff(old, s); else { for (const v of S.vpns) if (isOn(v.id)) S.since[v.id] = now(); S.loaded = true; }
  for (const [id, tr] of Object.entries(S.transition)) if (now() > tr.until || isOn(id) === tr.up) delete S.transition[id];
  for (const id of Object.keys(S.since)) if (!isOn(id)) { delete S.since[id]; delete S.traffic[id]; delete S.rates[id]; }
  learnHome();
  writeStatusFile(); syncTray(); render();
}
function diff(old, s) {
  for (const v of S.vpns) {
    const was = isOn(v.id, old), on = isOn(v.id, s);
    if (!was && on) {
      S.since[v.id] = now();
      if (S.wanted[v.id] || S.retries[v.id]) log(v.id, S.retries[v.id] ? 'Reconnected' : 'Connected', 'ok');
      delete S.wanted[v.id]; S.retries[v.id] = 0;
      if (document.hidden && pref('notifyConnect')) call('notify', { title: `Connected to ${v.name}`, body: v.client || '' });
      fetchGeo(true);
    } else if (was && !on) {
      const start = S.since[v.id] || now();
      if (S.wanted[v.id] === false) { addHistory(v.id, start, now(), 'connected'); delete S.wanted[v.id]; }
      else {
        addHistory(v.id, start, now(), 'dropped', s[v.id] || '');
        log(v.id, 'Connection dropped', 'warn');
        const tries = S.retries[v.id] || 0;
        if (v.autoReconnect && !v.interactive && tries < 2) {
          S.retries[v.id] = tries + 1; log(v.id, `Reconnecting (try ${tries + 1} of 2)…`, 'info');
          setTimeout(() => !isOn(v.id) && connect(v, true), 3000);
          if (pref('notifyDrop')) call('notify', { title: `${v.name} dropped`, body: 'Reconnecting…' });
        } else if (pref('notifyDrop')) call('notify', { title: `${v.name} disconnected`, body: v.interactive ? 'Open VPN Hub to connect again.' : "It wasn't you who turned it off." });
      }
      fetchGeo(true);
    }
  }
}
function writeStatusFile() {
  const out = { updated: new Date().toISOString(), vpns: S.vpns.map(v => ({ id: v.id, name: v.name, client: v.client, connected: isOn(v.id), status: S.status[v.id] || '', ip: S.tunnels[v.id]?.ip || null })) };
  const text = JSON.stringify(out, null, 2);
  if (text.replace(/"updated".*\n/, '') !== writeStatusFile.last) { writeStatusFile.last = text.replace(/"updated".*\n/, ''); call('write_file', { name: 'status.json', text }); }
}
function syncTray() {
  const items = S.vpns.map(v => ({ id: v.id, name: v.name, on: isOn(v.id) }));
  const k = JSON.stringify(items); if (k === syncTray.last) return; syncTray.last = k;
  call('update_tray', { items });
}

// latency probes and server health
async function probeAll() {
  for (const v of connected()) {
    if (!v.probe?.host) continue;
    const ms = await call('probe', { host: v.probe.host, port: v.probe.port || 0 });
    S.latency[v.id] = ms;
    const h = S.latHist[v.id] ||= []; h.push(ms); if (h.length > 40) h.shift();
  }
  for (const id of Object.keys(S.latency)) if (!isOn(id)) { delete S.latency[id]; delete S.latHist[id]; }
  render();
}
async function checkServers(v, force = false) {
  const last = checkServers.at?.[v.id] || 0;
  if (!force && now() - last < 25000) return;
  (checkServers.at ||= {})[v.id] = now();
  const eps = [...new Map((v.servers || []).map(endpoint).filter(Boolean).map(e => [`${e.host}:${e.port}`, e])).values()];
  await Promise.all(eps.map(async e => {
    const k = `${e.host}:${e.port}`; S.health[k] = { ...(S.health[k] || {}), checking: true }; render();
    const ms = await call('probe', { host: e.host, port: e.port });
    S.health[k] = { ok: ms >= 0, ms, at: now() };
  }));
  render();
}
function quality(id) {
  const h = (S.latHist[id] || []).filter(x => x >= 0); if (h.length < 2) return null;
  const avg = h.reduce((a, b) => a + b, 0) / h.length, lost = (S.latHist[id] || []).filter(x => x < 0).length / (S.latHist[id] || []).length;
  if (lost > .3) return ['bad', 'Unstable'];
  if (avg < 80) return ['good', 'Great']; if (avg < 160) return ['ok', 'Good']; if (avg < 400) return ['slow', 'Slow']; return ['bad', 'Poor'];
}

// where you are (and where traffic exits)
async function fetchGeo(force = false) {
  if (fetchGeo.busy) return; fetchGeo.busy = true;
  try {
    const ip = (await (await fetch('https://api.ipify.org?format=json')).json()).ip;
    if (!force && ip === S.geo.ip && S.geo.city) return;
    const cache = JSON.parse(localStorage.getItem('geoCache') || '{}');
    let g = cache[ip];
    if (!g) {
      try { const j = await (await fetch(`https://ipwho.is/${ip}`)).json(); if (j.success !== false) g = { ip, city: j.city, region: j.region, country: j.country_code, provider: j.connection?.isp || j.connection?.org || '', lat: j.latitude, lon: j.longitude }; } catch {}
      if (!g) try { const j = await (await fetch(`https://ipinfo.io/${ip}/json`)).json(); const [la, lo] = (j.loc || ',').split(',').map(Number); g = { ip, city: j.city, region: j.region, country: j.country, provider: (j.org || '').replace(/^AS\d+\s*/, ''), lat: la, lon: lo }; } catch {}
      if (g) { cache[ip] = g; localStorage.setItem('geoCache', JSON.stringify(cache)); }
    }
    S.geo = g || { ip }; localStorage.setItem('geo', JSON.stringify(S.geo));
    learnHome(); render();
  } catch { } finally { fetchGeo.busy = false; }
}
function learnHome() {
  if (!S.geo.lat) return;
  if (connected().every(v => v.splitTunnel || !v.fullTunnel)) {
    const h = { lat: S.geo.lat, lon: S.geo.lon, city: S.geo.city, country: S.geo.country };
    if (JSON.stringify(h) !== JSON.stringify(S.home)) { S.home = h; localStorage.setItem('home', JSON.stringify(h)); }
  }
}

// ------------------------------------------------------------------ render
let map = null;
const mapBox = document.createElement('div'); mapBox.className = 'mapbox';

function render() {
  if (!S.ready) return;
  renderSide(); renderMain(); renderOverlay();
}

function renderSide() {
  const on = connected();
  const g = S.geo;
  const groups = [...new Set(S.vpns.map(v => v.group || 'VPNs'))];
  const sideHtml = `
    <div class="loc">
      <div class="top"><div class="shield ${on.length ? 'on' : ''}">${icon(on.length ? 'shieldCheck' : 'shieldOff')}</div>
        <div><div class="t1">${on.length === 1 ? esc(on[0].name) : on.length ? `${on.length} VPNs connected` : 'No VPN connected'}</div>
        <div class="t2" style="color:${on.length ? 'var(--good)' : ''}">${on.length ? 'Protected' : 'Direct internet'}</div></div></div>
      <div class="place">${flag(g.country)}<div style="min-width:0"><div class="t1">${esc(g.city || (g.ip ? 'Location unavailable' : 'Locating…'))}</div>
        <div class="t2">${esc([g.country && countryName(g.country), g.provider].filter(Boolean).join(' · '))}</div></div></div>
      ${g.ip ? `<div class="ipline">${icon('hash')}<span class="sel">${esc(g.ip)}</span><button class="icon-btn copy" data-copy="${esc(g.ip)}" title="Copy IP">${icon('copy')}</button></div>` : ''}
    </div>
    <div class="list scroll">
      ${groups.map(gr => `<div class="group">${esc(gr)}</div>` + S.vpns.filter(v => (v.group || 'VPNs') === gr).map(v => {
        const p = phase(v.id), t = S.tunnels[v.id], ms = S.latency[v.id];
        return `<div class="row ${v.id === S.focus ? 'sel' : ''}" data-focus="${esc(v.id)}">${tile(v, 30)}
          <div class="nm"><div class="t1">${esc(v.name)}</div><div class="t2">${esc(p === 'on' && t?.ip ? t.ip : p === 'on' || p === 'off' ? v.client : LABEL[p])}</div></div>
          ${p === 'on' && ms != null ? `<span class="ms" style="color:${ms < 0 ? 'var(--bad)' : ms < 160 ? 'var(--text2)' : 'var(--warn)'}">${ms < 0 ? '—' : ms + ' ms'}</span>` : ''}
          <span class="dot ${busy(p) ? 'busy' : p}"></span></div>`;
      }).join('')).join('')}
    </div>
    <div class="side-foot">
      <button class="btn wide" data-act="add">${icon('plus')} Add connection</button>
      <div style="display:flex;gap:6px"><button class="btn" style="flex:1" data-act="setup">${icon('sparkle')} Set up</button>
      <button class="btn" style="flex:1" data-act="settings">${icon('gear')} Settings</button></div>
      <button class="btn wide" data-act="all-off" ${on.length ? '' : 'disabled'}>${icon('power')} Disconnect all</button>
    </div>`;
  const side = $('#side'); if (side._html !== sideHtml) side.innerHTML = side._html = sideHtml;
}

function renderMain() {
  const main = $('#main');
  if (!S.vpns.length) {
    main._html = null;
    main.innerHTML = `<div class="empty-hero"><div class="orb">${icon('shield')}</div><h1>Welcome to VPN Hub</h1>
      <div class="muted">All your VPNs in one window. Set up installs the VPN apps you need, then add your connections or import a profile file from a teammate.</div>
      <div style="display:flex;gap:8px;margin-top:8px"><button class="btn primary big" data-act="setup">${icon('sparkle')} Set up VPN Hub</button>
      <button class="btn big" data-act="import">${icon('download')} Import profile</button></div></div>`;
    return;
  }
  let v = vpn(S.focus); if (!v) { v = S.vpns[0]; S.focus = v.id; }
  const p = phase(v.id), on = p === 'on', t = S.tunnels[v.id];
  const html = `<div class="wrap">
    <div class="head">${tile(v, 38)}<div style="flex:1;min-width:0"><div class="t1">${esc(v.name)}</div><div class="t2">${esc([v.client, v.group].filter(Boolean).join(' · '))}</div></div>
      <button class="icon-btn" data-act="edit" title="Edit (Ctrl+E)">${icon('pencil')}</button>
      <span class="chip ${chipCls(p)}"><span class="dot"></span>${LABEL[p]}</span></div>
    <div class="card">
      <div id="mapslot"></div>
      ${conflictBanner(v, p)}
      <div class="hero">
        <div class="orb ${on ? 'on' : ''} ${busy(p) ? 'busy' : ''}" style="--c:${on ? 'rgba(28,184,120,.12)' : tint(v) + '18'};color:${on ? 'var(--good)' : p === 'off' ? 'var(--text2)' : tint(v)}">${icon(on ? 'shieldCheck' : p === 'off' ? 'shieldOff' : 'shield')}</div>
        <div class="grow"><div class="state">${LABEL[p]}</div><div class="t2">${esc(heroSub(v, p, t))}</div></div>
        ${heroButton(v, p)}
      </div>
      ${on ? tiles(v) : ''}
    </div>
    ${activity(v)}
    ${tabs(v)}
  </div>`;
  if (main._html === html) { map?.set(scene(v, p)); return; }
  const keepScroll = main.scrollTop, typed = keepTyped(main);
  const logAtEnd = (() => { const l = main.querySelector('.log'); return !l || l.scrollTop + l.clientHeight >= l.scrollHeight - 8; })();
  main.innerHTML = main._html = html;
  restoreTyped(main, typed);
  $('#mapslot').replaceWith(mapBox);
  if (!map) { map = new RouteMap(mapBox); }
  map.set(scene(v, p));
  main.scrollTop = keepScroll;
  const lg = $('.log'); if (lg && logAtEnd) lg.scrollTop = lg.scrollHeight;
}
function heroSub(v, p, t) {
  if (p === 'on') return [v.client, t ? `tunnel ${t.ip}` : null].filter(Boolean).join(' · ');
  if (p === 'setup') return S.status[v.id] || (v.connect?.type ? '' : 'Choose how it connects: Edit → Connection');
  if (p === 'waiting' || p === 'input') return S.status[v.id] || '';
  return v.client || '';
}
function heroButton(v, p) {
  if (p === 'input' || p === 'connecting') return `<button class="btn big" data-act="stop">${icon('x')} Cancel</button>`;
  if (p === 'disconnecting') return `<button class="btn big" disabled>Disconnecting…</button>`;
  if (p === 'on') return `<button class="btn big" data-act="toggle">${icon('power')} Disconnect</button>`;
  if (!v.connect?.type) return `<button class="btn big primary" data-act="edit">${icon('pencil')} Set up connection</button>`;
  return `<button class="btn big primary" data-act="toggle">${icon('power')} Connect</button>`;
}
function conflictBanner(v, p) {
  if (p === 'on') return '';
  const c = conflicts(v); if (!c.length) return '';
  return `<div class="banner">${icon('warn')} ${esc(c.map(o => o.name).join(', '))} ${c.length > 1 ? 'are' : 'is'} on and can't run alongside ${esc(v.name)}.
    <button class="btn" data-act="clear-connect">Switch to ${esc(v.name)}</button></div>`;
}
function spark(vals, color, slots = 40) {
  const h = vals.filter(x => x >= 0); if (h.length < 2) return '';
  const max = Math.max(...h, 1), w = 100, H = 26, n = Math.max(slots, vals.length);
  const pts = vals.map((x, i) => `${(i + n - vals.length) / (n - 1) * w},${H - 2 - (Math.max(x, 0) / max) * (H - 4)}`).join(' ');
  return `<svg class="spark" viewBox="0 0 ${w} ${H}" preserveAspectRatio="none"><polyline points="${pts}" fill="none" stroke="${color}" stroke-width="1.6" vector-effect="non-scaling-stroke"/></svg>`;
}
function tiles(v) {
  const t = S.tunnels[v.id], g = S.geo, ms = S.latency[v.id], q = quality(v.id), r = S.rates[v.id];
  return `<div class="tiles">
    <div class="stat"><div class="lbl">${icon('hash')} VPN IP</div><div class="big sel">${esc(t?.ip || '—')}</div><div class="t2">${esc(t ? `interface ${t.iface}` : 'app-managed tunnel')}</div></div>
    <div class="stat"><div class="lbl">${icon('globe')} Traffic exits in</div><div style="display:flex;gap:8px;align-items:center">${flag(g.country, 20)}<div style="min-width:0"><div class="t1">${esc(g.city || '…')}</div><div class="t2 mono sel">${esc(g.ip || '')}</div></div></div>
      <div class="t2">${esc(v.splitTunnel ? `Split tunnel · only ${v.name} traffic uses the VPN` : [g.country && countryName(g.country), g.provider].filter(Boolean).join(' · '))}</div></div>
    <div class="stat"><div class="lbl">${icon('bolt')} Latency ${q ? `<span class="q ${q[0]}">${q[1]}</span>` : ''}</div>
      ${ms != null ? `<div class="big" style="color:${ms < 0 ? 'var(--bad)' : q?.[0] === 'slow' ? 'var(--warn)' : ''}">${ms < 0 ? 'no reply' : ms}<span class="t2"> ${ms < 0 ? '' : 'ms'}</span></div>` : `<div class="t2">${v.probe?.host ? 'measuring…' : 'No probe set (Edit → Latency)'}</div>`}
      ${spark(S.latHist[v.id] || [], q?.[0] === 'slow' ? '#F59E21' : '#1CB878')}<div class="t2">${esc(v.probe?.label || '')}</div></div>
    <div class="stat"><div class="lbl">${icon('clock')} Connected for</div><div class="big">${S.since[v.id] ? dur(now() - S.since[v.id]) : '—'}</div><div class="t2">${S.since[v.id] ? 'since ' + new Date(S.since[v.id]).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' }) : ''}</div></div>
    ${t ? `<div class="stat"><div class="lbl">${icon('arrows')} Traffic</div><div class="mono" style="font-weight:600">↓ ${fmtRate(r?.rx || 0)} &nbsp;↑ ${fmtRate(r?.tx || 0)}</div>${spark(S.traffic[v.id] || [], '#8B6CFF', 60)}</div>` : ''}
  </div>`;
}
function activity(v) {
  return `<div><div class="panel-title">${icon('terminal')} Activity<div class="r">
      <button class="icon-btn" data-act="copy-log" title="Copy log">${icon('copy')}</button>
      <button class="icon-btn" data-act="clear-log" title="Clear">${icon('trash')}</button></div></div>
    <div class="box"><div class="log" id="log-${esc(v.id)}">${logLines(v.id)}</div>${askRow(v.id)}</div></div>`;
}
function logLines(id) {
  const l = S.logs[id] || [];
  if (!l.length) return `<div class="empty">Nothing yet. Connect and the steps show up here: no terminal windows.</div>`;
  const mark = { ok: '✓', warn: '!', err: '✕', prompt: '?', head: '›', info: '·', plain: '' };
  return l.slice(-150).map(x => `<div class="ln"><span class="ts">${clock(x.at)}</span><span class="k ${x.kind}">${mark[x.kind] ?? ''}</span><span class="${x.kind}">${x.kind === 'head' ? `<b>${esc(x.text)}</b>` : esc(x.text)}</span></div>`).join('');
}
function renderLog(id) {
  const el = document.getElementById(`log-${id}`); if (!el) return;
  el.innerHTML = logLines(id); el.scrollTop = el.scrollHeight;
}
function askRow(id) {
  const p = S.jobs[id]?.prompt; if (!p) return '';
  const remembered = !p.secret && !p.enterOnly && S.prefs.answers?.[answerKey(id, p.text)];
  const def = remembered || (p.text.match(/\[([^\]]+)\]\s*:?\s*$/) || [])[1] || '';
  return `<form class="ask" data-ask="${esc(id)}"><span class="q2" title="${esc(p.text)}">${esc(p.text)}</span>
    ${p.enterOnly ? '<span style="flex:1"></span>' : `<input id="answer" ${p.secret ? 'type="password"' : ''} autocomplete="off" value="${esc(def)}" placeholder="${p.secret ? 'Not saved anywhere' : ''}">`}
    <button class="btn primary" type="submit">${p.enterOnly ? 'Continue' : 'Send'}</button>
    <button class="btn" type="button" data-act="stop">Stop</button></form>`;
}
function tabs(v) {
  const list = [['guide', 'Guide', null], ['access', 'Access', v.access?.length], ['servers', 'Servers', v.servers?.length], ['contacts', 'Contacts', v.people?.length], ['history', 'History', null]];
  return `<div style="display:flex;flex-direction:column;gap:12px"><div class="tabs">${list.map(([k, n, c]) => `<button class="tab ${S.tab === k ? 'sel' : ''}" data-tab="${k}">${n}${c ? `<span class="n">${c}</span>` : ''}</button>`).join('')}</div>${tabBody(v)}</div>`;
}
function kvRows(v, rows, servers = false) {
  if (!rows?.length) return `<div class="box"><div class="log"><div class="empty">Nothing here yet. Add it with Edit (Ctrl+E).</div></div></div>`;
  const on = isOn(v.id);
  return `<div class="box">${rows.map(d => {
    const x = Val(d.v), e = servers ? endpoint(d) : null, hk = e ? `${e.host}:${e.port}` : '', h = S.health[hk];
    const value = x.parts.length ? `<span class="pill">${x.parts.map(p => `<span data-copy="${esc(p)}">${esc(p)}</span>`).join('')}</span>`
      : x.url ? `<a data-open="${esc(x.url)}">${esc(x.main)}</a>` : `<span class="${x.mono ? 'mono' : ''}">${esc(x.main)}${x.port ? `<span class="faint"> :${esc(x.port)}</span>` : ''}</span>`;
    const hd = servers && on && e ? (h?.checking && !h.at ? '<span class="health faint">…</span>' : h?.at ? `<span class="health ${h.ok ? 'okk' : 'no'}"><span class="dot"></span>${h.ok ? h.ms + ' ms' : 'no reply'}</span>` : '') : '';
    return `<div class="kv"><div class="k">${esc(d.k)}</div><div class="v">${value}${x.note ? `<span class="note">${esc(x.note)}</span>` : ''}</div>
      <div class="acts ${hd ? 'keep' : ''}">${hd}${x.port ? `<button class="icon-btn" data-copy="ssh -p ${esc(x.port)} ${esc(x.main)}" title="Copy ssh command">${icon('terminal')}</button>` : ''}<button class="icon-btn" data-copy="${esc(x.main)}" title="Copy">${icon('copy')}</button></div></div>`;
  }).join('')}</div>`;
}
function tabBody(v) {
  switch (S.tab) {
    case 'access': return kvRows(v, v.access);
    case 'servers': return `${isOn(v.id) && (v.servers || []).some(endpoint) ? `<div class="panel-title" style="padding-bottom:0">Live checks every 30 s<div class="r"><button class="btn" data-act="check" style="height:26px">${icon('refresh')} Check now</button></div></div>` : ''}${kvRows(v, v.servers, true)}`;
    case 'contacts': return kvRows(v, v.people);
    case 'history': {
      const h = S.history.filter(x => x.vpn === v.id).slice(0, 20);
      const ic = { connected: ['check', 'var(--good)', 'Session'], dropped: ['bolt', 'var(--warn)', 'Dropped'], failed: ['x', 'var(--bad)', 'Failed'], cancelled: ['x', 'var(--text3)', 'Cancelled'] };
      return `<div class="panel-title">Recent connections<div class="r faint" style="font-weight:400">${h.length ? 'Last ' + h.length : ''}</div></div><div class="box">${h.length ? h.map(x => {
        const [i, c, l] = ic[x.result] || ic.connected; const d = new Date(x.end) - new Date(x.start);
        return `<div class="hist"><span style="color:${c}">${icon(i)}</span><div><div class="t1">${l} <span class="faint" style="font-weight:400">${dur(d)}</span></div><div class="t2">${esc(x.note || '')}</div></div><div class="t2">${new Date(x.end).toLocaleString([], { dateStyle: 'medium', timeStyle: 'short' })}</div></div>`;
      }).join('') : '<div class="log"><div class="empty">No connections yet.</div></div>'}</div>`;
    }
    default: return `
      ${v.steps?.length ? `<div><div class="panel-title">How to connect</div><div class="box steps">${v.steps.map(s => `<div class="step"><span>${esc(s)}</span></div>`).join('')}${(v.tips || []).map(t => `<div class="tip">${icon('sparkle')}<span>${esc(t)}</span></div>`).join('')}</div></div>` : ''}
      ${v.links?.length ? `<div class="links">${v.links.map(l => `<a data-open="${esc(l.url)}">${icon(sym(l.icon) === 'shield' ? 'link' : sym(l.icon))} ${esc(l.title)}</a>`).join('')}</div>` : ''}
      ${!v.steps?.length && !v.links?.length ? `<div class="box"><div class="log"><div class="empty">Add steps, tips and links for this VPN with Edit (Ctrl+E).</div></div></div>` : ''}`;
  }
}
function scene(v, p) {
  const home = S.home ? { lat: S.home.lat, lon: S.home.lon } : S.geo.lat ? { lat: S.geo.lat, lon: S.geo.lon } : null;
  const exit = S.geo.lat ? { lat: S.geo.lat, lon: S.geo.lon } : null;
  let target = v.site ? { lat: v.site.lat, lon: v.site.lon } : null, targetLabel = v.site?.name || '';
  if (!target && p === 'on' && exit && home && distKm(exit, home) > 80) { target = exit; targetLabel = S.geo.city || ''; }
  let exitPin = p === 'on' && exit && (!home || distKm(exit, home) >= 80) && (!target || distKm(exit, target) >= 80) ? exit : null;
  return {
    home, target, exit: exitPin, phase: p === 'on' ? 'on' : busy(p) ? 'busy' : p === 'input' ? 'input' : 'off',
    tile: tile(v, 30), targetName: esc(v.name), targetLabel: esc(targetLabel),
    homeLabel: esc(S.home?.city || S.geo.city || ''), exitLabel: esc(S.geo.city || ''), exitFlag: flag(S.geo.country, 20),
  };
}

// ------------------------------------------------------------------ overlays
function renderOverlay() {
  let el = $('#overlay');
  const o = S.overlay;
  if (!o) { el?.remove(); return; }
  if (!el) { el = document.createElement('div'); el.id = 'overlay'; document.body.append(el); }
  const keep = document.activeElement && el.contains(document.activeElement) ? document.activeElement.dataset.k || document.activeElement.id : null;
  if (o.kind === 'editor' && el.dataset.kind === 'editor' && el.dataset.for === o.draft._key) return; // editor manages itself
  el.dataset.kind = o.kind; el.dataset.for = o.draft?._key || '';
  const sig = o.kind + ':' + (o.step ?? ''), still = el._sig === sig; el._sig = sig;
  const html = `<div class="scrim${still ? ' still' : ''}" data-scrim>${({ conflict: conflictSheet, editor: editorSheet, setup: setupSheet, switcher: switcherSheet, settings: settingsSheet })[o.kind]()}</div>`;
  if (el._html === html) return;
  const typed = keepTyped(el);
  el.innerHTML = el._html = html;
  restoreTyped(el, typed);
  if (keep) (el.querySelector(`[data-k="${keep}"]`) || document.getElementById(keep))?.focus();
  if (o.kind === 'switcher') { const i = $('#sw-q'); i.focus(); i.setSelectionRange(i.value.length, i.value.length); }
}
const close = () => { S.overlay = null; render(); };
// Text being typed survives a redraw (status updates arrive every few seconds).
function keepTyped(root) {
  const m = {}; root.querySelectorAll('input[id],input[data-sf],input[data-k],input[data-c]').forEach(i => { if (i.type !== 'checkbox') m[i.id || i.dataset.sf || i.dataset.k || i.dataset.c] = [i.value, i === document.activeElement, i.selectionStart]; });
  return m;
}
function restoreTyped(root, m) {
  root.querySelectorAll('input[id],input[data-sf],input[data-k],input[data-c]').forEach(i => {
    const k = i.id || i.dataset.sf || i.dataset.k || i.dataset.c, x = m[k]; if (!x) return;
    i.value = x[0]; if (x[1]) { i.focus(); try { i.setSelectionRange(x[2], x[2]); } catch {} }
  });
}

function conflictSheet() {
  const { v, others } = S.overlay;
  return `<div class="sheet"><header>${icon('warn')}<h2>Switch to ${esc(v.name)}?</h2></header>
    <div class="body"><div>${esc(others.map(o => o.name).join(', '))} ${others.length > 1 ? 'are' : 'is'} connected. ${esc(v.name)} can't run at the same time${v.exclusive || others.some(o => o.exclusive) ? ' (one of them takes over all network traffic)' : ' (both send all your traffic through themselves)'}.</div></div>
    <footer><button class="btn" data-act="close">Cancel</button><button class="btn" data-act="connect-anyway">Connect anyway</button><button class="btn primary" data-act="switch">Disconnect and switch</button></footer></div>`;
}

// ---- editor
const blankVPN = type => {
  const t = typeOf(type) || {};
  return { id: '', name: '', group: 'VPNs', client: t.name || '', symbol: t.symbol || 'lock.shield.fill', tint: t.tint || ['#6D4AFF', '#8B6CFF'],
    interactive: !!t.interactive, exclusive: type === 'warp', fullTunnel: type === 'warp', splitTunnel: false, autoReconnect: !t.interactive,
    access: [], servers: [], links: [], people: [], steps: [], tips: [], connect: { type } };
};
function openEditor(v, isNew = false) {
  const draft = JSON.parse(JSON.stringify(v || blankVPN('')));
  draft._key = crypto.randomUUID(); draft._new = isNew || !v;
  S.overlay = { kind: 'editor', draft }; render();
}
function editorSheet() {
  const d = S.overlay.draft, c = d.connect ||= { type: '' }, t = typeOf(c.type);
  const f = (k, label, val, hint = '', type = 'text') => `<div class="field"><label>${label}</label><input data-k="${k}" type="${type}" value="${esc(val ?? '')}">${hint ? `<span class="hint">${esc(hint)}</span>` : ''}</div>`;
  const kv = (k, title, rows) => `<div class="section">${title}</div><div data-kvlist="${k}">${(rows || []).map((r, i) => `<div class="kvrow"><input data-kv="${k}.${i}.k" value="${esc(r.k)}" placeholder="Label"><input data-kv="${k}.${i}.v" value="${esc(r.v)}" placeholder="Value (no passwords)"><button class="icon-btn" data-kvdel="${k}.${i}">${icon('x')}</button></div>`).join('')}<button class="btn" data-kvadd="${k}">${icon('plus')} Add</button></div>`;
  return `<div class="sheet wide"><header>${tile(d, 30)}<h2>${d._new ? 'Add connection' : 'Edit ' + esc(d.name)}</h2><span style="flex:1"></span><button class="icon-btn" data-act="close">${icon('x')}</button></header>
  <div class="body" id="ed-body">
    <div class="section">How it connects</div>
    <div class="types">${S.types.map(x => `<button class="type ${x.id === c.type ? 'sel' : ''}" data-type="${x.id}">${x.id === c.type ? `<span class="ck">${icon('check')}</span>` : ''}<div style="display:flex;gap:8px;align-items:center">${tile({ tint: x.tint, symbol: x.symbol }, 26)}<b>${esc(x.name)}</b></div><div class="sum">${esc(x.summary)}</div></button>`).join('')}</div>
    ${t ? `<div class="grid2">${t.fields.map(fl => fl.kind === 'choice'
        ? `<div class="field"><label>${esc(fl.label)}</label><select data-c="${fl.key}">${fl.choices.map(ch => `<option ${(c[fl.key] || fl.default) === ch ? 'selected' : ''}>${ch}</option>`).join('')}</select></div>`
        : fl.kind === 'file' ? `<div class="field"><label>${esc(fl.label)}${fl.optional ? ' <span class="faint">(optional)</span>' : ''}</label><div style="display:flex;gap:6px"><input data-c="${fl.key}" value="${esc(c[fl.key] || '')}" placeholder="${esc(fl.hint || '')}"><button class="btn" data-pick="${fl.key}">Choose…</button></div></div>`
        : `<div class="field"><label>${esc(fl.label)}${fl.optional ? ' <span class="faint">(optional)</span>' : ''}</label><input data-c="${fl.key}" value="${esc(c[fl.key] || '')}" placeholder="${esc(fl.hint || '')}"></div>`).join('')}</div>` : ''}
    <div class="section">Basics</div>
    <div class="grid2">${f('name', 'Name', d.name, 'Shown in the list')}${f('group', 'Group', d.group, 'e.g. Company, Customers')}${f('client', 'Client label', d.client, 'Small text under the name')}
      <div class="field"><label>Colour</label><input data-k="tint0" type="color" value="${esc(tint(d))}" style="height:34px;padding:3px"></div></div>
    <div class="section">Behaviour</div>
    <div class="grid2">${[['interactive', 'Asks for username, password or codes'], ['autoReconnect', 'Reconnect automatically if it drops'], ['exclusive', "Can't run alongside other VPNs"], ['fullTunnel', 'Sends all my traffic through it'], ['splitTunnel', 'Only its own networks go through it']]
      .map(([k, l]) => `<label class="toggle"><input type="checkbox" data-b="${k}" ${d[k] ? 'checked' : ''}>${l}</label>`).join('')}</div>
    <div class="section">Guide</div>
    <div class="field"><label>Steps (one per line)</label><textarea data-lines="steps">${esc((d.steps || []).join('\n'))}</textarea></div>
    <div class="field"><label>Tips (one per line)</label><textarea data-lines="tips">${esc((d.tips || []).join('\n'))}</textarea></div>
    ${kv('access', 'Access (gateway, username, where the password is kept)', d.access)}
    ${kv('servers', 'Servers you reach through it', d.servers)}
    ${kv('people', 'Contacts', d.people)}
    <div class="section">Links</div><div>${(d.links || []).map((l, i) => `<div class="kvrow"><input data-link="${i}.title" value="${esc(l.title)}" placeholder="Title"><input data-link="${i}.url" value="${esc(l.url)}" placeholder="https://…"><button class="icon-btn" data-linkdel="${i}">${icon('x')}</button></div>`).join('')}<button class="btn" data-act="link-add">${icon('plus')} Add link</button></div>
    <div class="section">Map and latency</div>
    <div class="grid2">${f('site.name', 'Network location', d.site?.name, 'City shown on the map')}<div class="grid2">${f('site.lat', 'Latitude', d.site?.lat, '', 'number')}${f('site.lon', 'Longitude', d.site?.lon, '', 'number')}</div>
      ${f('probe.host', 'Latency check: host', d.probe?.host, 'An IP or name reachable over this VPN')}<div class="grid2">${f('probe.port', 'Port', d.probe?.port ?? '', '0 = ping', 'number')}${f('probe.label', 'Label', d.probe?.label)}</div></div>
  </div>
  <footer>${d._new ? '' : `<button class="btn danger l" data-act="delete">${icon('trash')} Delete</button><button class="btn" data-act="export">${icon('upload')} Export profile</button>`}<span style="flex:1"></span>
    <button class="btn" data-act="close">Cancel</button><button class="btn primary" data-act="save">${d._new ? 'Add' : 'Save'}</button></footer></div>`;
}
function readEditor() {
  const d = S.overlay.draft, el = $('#overlay');
  el.querySelectorAll('[data-k]').forEach(i => {
    const k = i.dataset.k, val = i.value;
    if (k === 'tint0') { d.tint = [val, (d.tint || [])[1] || val]; return; }
    if (k.includes('.')) { const [a, b] = k.split('.'); d[a] ||= {}; d[a][b] = i.type === 'number' ? (val === '' ? null : +val) : val; return; }
    d[k] = val;
  });
  el.querySelectorAll('[data-c]').forEach(i => { d.connect[i.dataset.c] = i.value.trim(); });
  el.querySelectorAll('[data-b]').forEach(i => { d[i.dataset.b] = i.checked; });
  el.querySelectorAll('[data-lines]').forEach(i => { d[i.dataset.lines] = i.value.split('\n').map(s => s.trim()).filter(Boolean); });
  el.querySelectorAll('[data-kv]').forEach(i => { const [k, n, f] = i.dataset.kv.split('.'); d[k][+n][f] = i.value; });
  el.querySelectorAll('[data-link]').forEach(i => { const [n, f] = i.dataset.link.split('.'); d.links[+n][f] = i.value; });
  return d;
}
function rerenderEditor() { const el = $('#overlay'); const st = $('#ed-body')?.scrollTop; el.dataset.for = ''; el._html = null; renderOverlay(); const b = $('#ed-body'); if (b) b.scrollTop = st; }
async function saveEditor() {
  const d = readEditor();
  if (!d.name.trim()) return toast('Give it a name');
  if (!d.connect.type) return toast('Choose how it connects');
  for (const k of ['access', 'servers', 'people']) d[k] = (d[k] || []).filter(r => r.k.trim() || r.v.trim());
  d.links = (d.links || []).filter(l => l.title.trim() && l.url.trim()).map(l => ({ icon: l.icon || 'link', ...l }));
  if (!d.site?.name || d.site.lat == null || d.site.lon == null) delete d.site;
  if (!d.probe?.host) delete d.probe; else d.probe.port = +d.probe.port || 0, d.probe.label ||= d.probe.host;
  if (d._new) {
    let base = d.name.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '') || 'vpn', id = base, n = 2;
    while (vpn(id)) id = `${base}-${n++}`;
    d.id = id;
  }
  const isNew = d._new; delete d._key; delete d._new;
  if (isNew) S.vpns.push(d); else S.vpns[S.vpns.findIndex(v => v.id === d.id)] = d;
  await call('save_vpns', { vpns: S.vpns });
  S.focus = d.id; localStorage.setItem('focus', d.id); S.overlay = null;
  toast(isNew ? `Added ${d.name}` : 'Saved'); render(); refresh();
}
async function exportProfile(v) {
  const clean = JSON.parse(JSON.stringify(v)); delete clean._key; delete clean._new;
  const p = await call('save_as', { name: `${v.id}.vpnhub`, text: JSON.stringify(clean, null, 2) }).catch(e => toast(String(e)));
  if (p) toast('Profile saved: share it with teammates (it holds no passwords)');
}
async function importProfile() {
  const path = await call('pick_file', { title: 'Import a VPN Hub profile', exts: ['vpnhub', 'json'] });
  if (!path) return;
  try {
    let data = JSON.parse(await call('read_text', { path }));
    const list = (Array.isArray(data) ? data : [data]).filter(x => x && x.name && x.connect?.type);
    if (!list.length) return toast("That file doesn't contain a VPN Hub connection");
    for (const x of list) {
      const v = { ...blankVPN(x.connect.type), ...x };
      let id = v.id || v.name.toLowerCase().replace(/[^a-z0-9]+/g, '-'), base = id, n = 2;
      while (vpn(id)) id = `${base}-${n++}`; v.id = id;
      S.vpns.push(v);
    }
    await call('save_vpns', { vpns: S.vpns });
    S.focus = S.vpns.at(-1).id; S.overlay = null; toast(`Imported ${list.length} connection${list.length > 1 ? 's' : ''}`); render(); refresh();
  } catch (e) { toast(`Couldn't read it: ${e}`); }
}

// ---- setup
const SETUP = ['welcome', 'pick', 'install', 'add', 'prefs'];
function openSetup() { S.overlay = { kind: 'setup', step: 0, picked: new Set(S.vpns.map(v => v.connect?.type).filter(Boolean)), installed: {}, fields: {} }; setupRefresh(); render(); }
async function setupRefresh() {
  const o = S.overlay; if (o?.kind !== 'setup') return;
  for (const t of S.types) o.installed[t.id] = await call('detect', { kind: t.id });
  render();
}
function setupSheet() {
  const o = S.overlay, step = SETUP[o.step];
  const dots = `<div class="dots">${SETUP.map((_, i) => `<i class="${i <= o.step ? 'on' : ''}"></i>`).join('')}</div>`;
  let body = '', next = 'Continue', nextOk = true;
  if (step === 'welcome') body = `<div style="display:flex;gap:16px;align-items:center"><div class="orb" style="color:#A993FF;--c:var(--accent-soft)">${icon('shield')}</div><div><h2 style="margin:0 0 6px">Set up VPN Hub</h2><div class="muted">Three short steps: choose the VPN types you use, let VPN Hub install their apps, then add a connection (or import a profile someone sent you). Nothing here needs a terminal.</div></div></div>
    <div class="box"><div class="kv"><div class="k">Runs in the background</div><div class="v" style="font-weight:400">${S.platform === 'windows' ? (S.helper ? '<span class="ok-badge">' + icon('check') + ' VPN Hub Helper is running</span>' : '<span style="color:var(--warn)">VPN Hub Helper isn\'t running: reinstall VPN Hub to set it up (OpenConnect and WireGuard need it)</span>') : 'Uses your Mac password when a VPN needs it'}</div><div></div></div>
    <div class="kv"><div class="k">Your data</div><div class="v mono" style="font-weight:400;font-size:12px">${esc(S.dataDir)}</div><div></div></div></div>`;
  if (step === 'pick') { body = `<div class="muted">Which kinds of VPN do you need? Pick all that apply (your admin or the VPN's instructions will say).</div><div class="types">${S.types.map(t => `<button class="type ${o.picked.has(t.id) ? 'sel' : ''}" data-pick-type="${t.id}">${o.picked.has(t.id) ? `<span class="ck">${icon('check')}</span>` : ''}<div style="display:flex;gap:8px;align-items:center">${tile({ tint: t.tint, symbol: t.symbol }, 26)}<b>${esc(t.name)}</b></div><div class="sum">${esc(t.summary)}</div></button>`).join('')}</div>`; nextOk = o.picked.size > 0; }
  if (step === 'install') {
    const list = S.types.filter(t => o.picked.has(t.id));
    body = `<div class="muted">VPN Hub installs each client for you. Windows may ask for permission once per app.</div><div>${list.map(t => {
      const inst = t[S.platform]?.install || {}, ok = o.installed[t.id] && t.id !== 'app', j = S.jobs[`install-${t.id}`];
      return `<div class="inst">${tile({ tint: t.tint, symbol: t.symbol }, 30)}<div><b>${esc(t.name)}</b><div class="t2">${esc(ok ? 'Installed' : inst.note || ({ winget: 'Installs with Windows Package Manager', pkg: 'Downloads and installs the official package', brew: 'Installs with Homebrew', appstore: 'From the App Store', page: 'Opens the download page', portal: 'Downloads it from your portal', file: 'Run the installer from your admin' })[inst.kind] || '')}</div>
        ${inst.kind === 'portal' && !ok ? `<input data-sf="${t.id}.portal" placeholder="Portal, e.g. vpn.example.com" value="${esc(o.fields[t.id]?.portal || '')}" style="margin-top:6px">` : ''}</div>
        <div>${ok ? `<span class="ok-badge">${icon('check')} Ready</span>` : j?.running ? `<button class="btn" disabled>Installing…</button>` : inst.kind === 'file' ? `<button class="btn" data-install-file="${t.id}">Choose installer…</button>` : `<button class="btn primary" data-install="${t.id}">${icon('download')} Install</button>`}</div></div>
        ${S.logs[`install-${t.id}`]?.length ? `<div class="box" style="grid-column:1/-1;margin-bottom:8px"><div class="log" id="log-install-${t.id}" style="max-height:120px">${logLines(`install-${t.id}`)}</div>${askRow(`install-${t.id}`)}</div>` : ''}`;
    }).join('')}</div><div><button class="btn" data-act="recheck">${icon('refresh')} Check again</button></div>`;
  }
  if (step === 'add') body = `<div class="muted">Add your first connection. You'll need what your admin gave you (gateway, portal, tunnel file…). You can add more any time with “Add connection”.</div>
    <div class="types">${S.types.filter(t => o.picked.has(t.id)).map(t => `<button class="type" data-new-type="${t.id}"><div style="display:flex;gap:8px;align-items:center">${tile({ tint: t.tint, symbol: t.symbol }, 26)}<b>Add ${esc(t.name)}</b></div><div class="sum">Fill in the details</div></button>`).join('')}
    <button class="type" data-act="import"><div style="display:flex;gap:8px;align-items:center">${tile({ tint: ['#6E7681'], symbol: 'doc' }, 26)}<b>Import profile</b></div><div class="sum">A .vpnhub file from a teammate</div></button></div>
    ${S.vpns.length ? `<div class="ok-badge">${icon('check')} ${S.vpns.length} connection${S.vpns.length > 1 ? 's' : ''} set up</div>` : ''}`;
  if (step === 'prefs') { body = `<label class="toggle"><input type="checkbox" data-pref="autostart" ${S.autostart ? 'checked' : ''}> Start VPN Hub when I sign in (it waits quietly in the tray)</label>
    <label class="toggle"><input type="checkbox" data-pref="notifyConnect" ${pref('notifyConnect') ? 'checked' : ''}> Notify me when a VPN connects</label>
    <label class="toggle"><input type="checkbox" data-pref="notifyDrop" ${pref('notifyDrop') ? 'checked' : ''}> Notify me when a VPN drops</label>
    <label class="toggle"><input type="checkbox" data-pref="notifyInput" ${pref('notifyInput') ? 'checked' : ''}> Notify me when a VPN needs my input</label>
    <div class="muted">Closing the window keeps VPN Hub in the tray, so it can watch and reconnect your VPNs.</div>`; next = 'Finish'; }
  return `<div class="sheet wide"><header>${dots}<span style="flex:1"></span><button class="icon-btn" data-act="close">${icon('x')}</button></header>
    <div class="body">${body}</div>
    <footer>${o.step ? '<button class="btn l" data-act="setup-back">Back</button>' : ''}<button class="btn primary" data-act="setup-next" ${nextOk ? '' : 'disabled'}>${next}</button></footer></div>`;
}

// ---- switcher (Ctrl+K)
function switcherItems(q) {
  q = q.trim().toLowerCase(); const hit = s => !q || String(s).toLowerCase().includes(q), out = [];
  for (const v of S.vpns) if (hit(`${v.name} ${v.client} ${v.id}`)) out.push({ kind: 'vpn', v, title: v.name, sub: `${v.client} · ${LABEL[phase(v.id)]}` });
  if (q) for (const v of S.vpns) {
    for (const d of [...(v.servers || []), ...(v.access || [])]) if (hit(`${d.k} ${d.v}`)) out.push({ kind: 'server', v, title: d.k, sub: `${v.name} · ${Val(d.v).main}`, value: Val(d.v).main });
    for (const d of v.people || []) if (hit(`${d.k} ${d.v}`)) out.push({ kind: 'person', v, title: d.v, sub: `${v.name} · ${d.k}` });
    for (const l of v.links || []) if (hit(l.title)) out.push({ kind: 'link', v, title: l.title, sub: v.name, value: l.url });
  }
  return out.slice(0, 40);
}
function switcherSheet() {
  const o = S.overlay, items = switcherItems(o.q || '');
  o.idx = Math.min(o.idx || 0, Math.max(items.length - 1, 0));
  const ic = { vpn: 'shield', server: 'server', person: 'person', link: 'link' };
  return `<div class="sheet switcher"><div class="q">${icon('search')}<input id="sw-q" value="${esc(o.q || '')}" placeholder="Search VPNs, servers, people, links" autocomplete="off"></div>
    <div class="res">${items.map((it, i) => `<div class="it ${i === o.idx ? 'sel' : ''}" data-sw="${i}">${it.kind === 'vpn' ? tile(it.v, 24) : icon(ic[it.kind])}<span class="t1">${esc(it.title)}</span><span class="t2">${esc(it.sub)}</span></div>`).join('') || '<div class="empty faint" style="padding:12px">No matches</div>'}</div></div>`;
}
function runSwitch(it) {
  S.overlay = null;
  if (it.kind === 'link') return call('open', { target: it.value }).catch(() => {});
  S.focus = it.v.id; localStorage.setItem('focus', it.v.id);
  if (it.kind === 'server') { S.tab = it.v.servers?.some(d => Val(d.v).main === it.value) ? 'servers' : 'access'; copy(it.value); }
  if (it.kind === 'person') S.tab = 'contacts';
  render();
}

// ---- settings
function settingsSheet() {
  const n = Object.keys(S.prefs.answers || {}).length;
  return `<div class="sheet"><header>${icon('gear')}<h2>Settings</h2><span style="flex:1"></span><button class="icon-btn" data-act="close">${icon('x')}</button></header><div class="body">
    <div class="section">General</div>
    <label class="toggle"><input type="checkbox" data-pref="autostart" ${S.autostart ? 'checked' : ''}> Start VPN Hub when I sign in</label>
    <label class="toggle"><input type="checkbox" data-pref="rememberAnswers" ${pref('rememberAnswers') ? 'checked' : ''}> Remember usernames I type at prompts (never passwords or codes)</label>
    ${n ? `<div><button class="btn" data-act="forget">${icon('trash')} Forget ${n} remembered answer${n > 1 ? 's' : ''}</button></div>` : ''}
    <div class="section">Notifications</div>
    <label class="toggle"><input type="checkbox" data-pref="notifyConnect" ${pref('notifyConnect') ? 'checked' : ''}> When a VPN connects</label>
    <label class="toggle"><input type="checkbox" data-pref="notifyDrop" ${pref('notifyDrop') ? 'checked' : ''}> When a VPN drops</label>
    <label class="toggle"><input type="checkbox" data-pref="notifyInput" ${pref('notifyInput') ? 'checked' : ''}> When a VPN needs my input</label>
    <div class="section">Connections</div>
    <div style="display:flex;gap:8px;flex-wrap:wrap"><button class="btn" data-act="import">${icon('download')} Import profile…</button><button class="btn" data-act="setup">${icon('sparkle')} Run setup again</button></div>
    <div class="section">About</div>
    <div class="box">
      <div class="kv"><div class="k">Version</div><div class="v">${esc(S.version)}</div><div></div></div>
      ${S.platform === 'windows' ? `<div class="kv"><div class="k">Background helper</div><div class="v">${S.helper ? '<span class="ok-badge">' + icon('check') + ' Running</span>' : '<span style="color:var(--warn)">Not running: reinstall VPN Hub</span>'}</div><div></div></div>` : ''}
      <div class="kv"><div class="k">Data folder</div><div class="v mono" style="font-size:12px">${esc(S.dataDir)}</div><div class="acts keep"><button class="icon-btn" data-copy="${esc(S.dataDir)}">${icon('copy')}</button></div></div>
    </div></div></div>`;
}

// ------------------------------------------------------------------ events
document.addEventListener('click', async e => {
  const el = e.target.closest('[data-act],[data-focus],[data-tab],[data-copy],[data-open],[data-type],[data-pick],[data-kvadd],[data-kvdel],[data-linkdel],[data-pick-type],[data-install],[data-install-file],[data-new-type],[data-sw],[data-scrim]');
  if (!el) return;
  if (el.dataset.scrim !== undefined) { if (e.target === el && S.overlay?.kind !== 'setup') close(); return; }
  const d = el.dataset, v = vpn(S.focus);
  if (d.focus) { S.focus = d.focus; localStorage.setItem('focus', d.focus); render(); if (S.tab === 'servers') checkServers(vpn(d.focus)); return; }
  if (d.tab) { S.tab = d.tab; render(); if (d.tab === 'servers' && v && isOn(v.id)) checkServers(v); return; }
  if (d.copy) return copy(d.copy);
  if (d.open) return call('open', { target: d.open }).catch(err => toast(String(err)));
  if (d.sw) return runSwitch(switcherItems(S.overlay.q || '')[+d.sw]);
  if (d.type) { readEditor(); const dr = S.overlay.draft, t = typeOf(d.type); const wasDefault = !dr.client || S.types.some(x => x.name === dr.client);
    dr.connect = { ...dr.connect, type: d.type }; if (dr._new || wasDefault) { dr.client = t.name; dr.symbol = t.symbol; dr.tint = t.tint; dr.interactive = !!t.interactive; } return rerenderEditor(); }
  if (d.pick) { readEditor(); const p = await call('pick_file', { title: 'Choose a file', exts: d.pick === 'config' ? ['conf'] : [] }); if (p) { S.overlay.draft.connect[d.pick] = p; rerenderEditor(); } return; }
  if (d.kvadd) { readEditor(); (S.overlay.draft[d.kvadd] ||= []).push({ k: '', v: '' }); return rerenderEditor(); }
  if (d.kvdel) { readEditor(); const [k, i] = d.kvdel.split('.'); S.overlay.draft[k].splice(+i, 1); return rerenderEditor(); }
  if (d.linkdel) { readEditor(); S.overlay.draft.links.splice(+d.linkdel, 1); return rerenderEditor(); }
  if (d.pickType) { const o = S.overlay; o.picked.has(d.pickType) ? o.picked.delete(d.pickType) : o.picked.add(d.pickType); return render(); }
  if (d.install || d.installFile) {
    const kind = d.install || d.installFile, job = `install-${kind}`, o = S.overlay;
    $('#overlay').querySelectorAll('[data-sf]').forEach(i => { const [t, f] = i.dataset.sf.split('.'); (o.fields[t] ||= {})[f] = i.value.trim(); });
    const fields = { ...(o.fields[kind] || {}) };
    if (d.installFile) { const p = await call('pick_file', { title: 'Choose the installer', exts: [] }); if (!p) return; fields.file = p; }
    S.logs[job] = []; log(job, `Installing ${typeOf(kind).name}`, 'head');
    try { await call('start', { job, action: 'install', vpn: kind, fields }); } catch (err) { log(job, String(err), 'err'); }
    return render();
  }
  if (d.newType) { const nv = blankVPN(d.newType); S.overlay.back = { ...S.overlay }; return openEditor(nv, true); }
  switch (d.act) {
    case 'toggle': return v && toggle(v);
    case 'stop': { const job = el.closest('[data-ask]')?.dataset.ask || v?.id; return job && stopJob(job); }
    case 'edit': return v && openEditor(v);
    case 'add': return openEditor(null, true);
    case 'setup': return openSetup();
    case 'settings': S.overlay = { kind: 'settings' }; return render();
    case 'import': return importProfile();
    case 'all-off': return disconnectAll();
    case 'close': return close();
    case 'check': return v && checkServers(v, true);
    case 'copy-log': return v && copy((S.logs[v.id] || []).map(x => `${clock(x.at)}  ${x.text}`).join('\n'), 'the log');
    case 'clear-log': if (v) { S.logs[v.id] = []; call('write_log', { id: v.id, lines: [] }); render(); } return;
    case 'clear-connect': return v && connectAfterClearing(v, conflicts(v));
    case 'switch': return connectAfterClearing(S.overlay.v, S.overlay.others);
    case 'connect-anyway': { const x = S.overlay.v; S.overlay = null; return connect(x, true); }
    case 'save': return saveEditor();
    case 'delete': { const dr = S.overlay.draft; if (!confirm(`Delete ${dr.name}? This removes it from VPN Hub (the VPN app itself stays installed).`)) return;
      S.vpns = S.vpns.filter(x => x.id !== dr.id); await call('save_vpns', { vpns: S.vpns }); S.overlay = null; S.focus = S.vpns[0]?.id; return render(); }
    case 'export': return exportProfile(readEditor());
    case 'link-add': readEditor(); (S.overlay.draft.links ||= []).push({ title: '', url: '', icon: 'link' }); return rerenderEditor();
    case 'setup-back': S.overlay.step--; return render();
    case 'setup-next': {
      const o = S.overlay;
      if (o.step === SETUP.length - 1) { S.prefs.setupDone = true; savePrefs(); S.overlay = null; return render(); }
      o.step++; if (SETUP[o.step] === 'install') setupRefresh(); return render();
    }
    case 'recheck': return setupRefresh();
    case 'forget': S.prefs.answers = {}; savePrefs(); return render();
  }
});
document.addEventListener('change', async e => {
  const k = e.target.dataset?.pref; if (!k) return;
  if (k === 'autostart') { S.autostart = await call('set_autostart', { on: e.target.checked }).catch(err => { toast(String(err)); return S.autostart; }); }
  else { S.prefs[k] = e.target.checked; savePrefs(); }
});
document.addEventListener('submit', e => {
  const f = e.target.closest('[data-ask]'); if (!f) return;
  e.preventDefault(); answer(f.dataset.ask, $('#answer')?.value ?? '');
});
document.addEventListener('input', e => {
  if (e.target.dataset?.sf && S.overlay?.kind === 'setup') { const [t, f] = e.target.dataset.sf.split('.'); (S.overlay.fields[t] ||= {})[f] = e.target.value; }
  if (e.target.id === 'sw-q') { S.overlay.q = e.target.value; S.overlay.idx = 0; const el = $('#overlay'); el.dataset.kind = ''; el._html = null; renderOverlay(); }
});
// editor closes/opens: return to setup after adding from setup
const _save = saveEditor;
document.addEventListener('keydown', e => {
  const mod = e.ctrlKey || e.metaKey, o = S.overlay;
  if (o?.kind === 'switcher') {
    const items = switcherItems(o.q || '');
    if (e.key === 'ArrowDown') { o.idx = Math.min((o.idx || 0) + 1, items.length - 1); const ov = $('#overlay'); ov.dataset.kind = ''; ov._html = null; renderOverlay(); e.preventDefault(); }
    if (e.key === 'ArrowUp') { o.idx = Math.max((o.idx || 0) - 1, 0); const ov = $('#overlay'); ov.dataset.kind = ''; ov._html = null; renderOverlay(); e.preventDefault(); }
    if (e.key === 'Enter' && items[o.idx || 0]) { runSwitch(items[o.idx || 0]); e.preventDefault(); }
  }
  if (e.key === 'Escape' && o) { if (o.kind === 'editor' && o.draft && S.overlay.back) { S.overlay = S.overlay.back; render(); } else close(); return; }
  if (!mod) return;
  const k = e.key.toLowerCase();
  if (k === 'k') { e.preventDefault(); S.overlay = { kind: 'switcher', q: '', idx: 0 }; render(); }
  else if (k === 'e' && !o) { e.preventDefault(); const v = vpn(S.focus); if (v) openEditor(v); }
  else if (k === 'n' && !o) { e.preventDefault(); openEditor(null, true); }
  else if (k === 'r') { e.preventDefault(); refresh(); fetchGeo(true); toast('Refreshing'); }
  else if (/^[1-9]$/.test(k) && !o) { const v = S.vpns[+k - 1]; if (v) { e.preventDefault(); S.focus = v.id; localStorage.setItem('focus', v.id); render(); } }
});
document.addEventListener('visibilitychange', () => { document.body.classList.toggle('paused', document.hidden); if (!document.hidden) { refresh(); render(); } });

// Any script error shows as a toast instead of failing silently.
window.addEventListener('error', e => toast(`Error: ${e.message}`));
window.addEventListener('unhandledrejection', e => toast(`Error: ${e.reason?.message || e.reason}`));

// ------------------------------------------------------------------ start
async function boot() {
  const b = await call('boot');
  Object.assign(S, { vpns: b.vpns, types: b.templates?.types || [], platform: b.platform, version: b.version, dataDir: b.dataDir, helper: b.helper, prefs: b.prefs || {}, history: b.history || [], autostart: b.autostart });
  loadLand(b.landmask);
  for (const v of S.vpns) { const l = await call('read_log', { id: v.id }); if (l?.length) S.logs[v.id] = l; }
  S.ready = true;
  await T.event.listen('job', e => onJob(e.payload));
  await T.event.listen('tray', e => {
    const a = e.payload;
    if (a === 'disconnect-all') disconnectAll();
    else if (a.startsWith('toggle:')) { const v = vpn(a.slice(7)); if (v) toggle(v); }
  });
  render();
  if (!S.vpns.length && !S.prefs.setupDone) openSetup();
  refresh(); fetchGeo();
  setInterval(() => {
    tick++;
    const vis = !document.hidden, anyBusy = Object.keys(S.transition).length || Object.values(S.jobs).some(j => j.running);
    if (tick % (vis || anyBusy ? 2 : 8) === 0) refresh();
    if (tick % (vis ? 3 : 15) === 1) probeAll();
    if (vis && tick % 15 === 0) { const v = vpn(S.focus); if (v && isOn(v.id) && S.tab === 'servers') checkServers(v); }
    if (tick % 450 === 0) fetchGeo();
    if (vis && tick % 2 === 0 && connected().length) renderMain(); // tick the clocks
  }, 2000);
}
boot().catch(e => { document.body.innerHTML = `<pre style="padding:20px;color:#ED4D54">${esc(e?.stack || e)}</pre>`; });
