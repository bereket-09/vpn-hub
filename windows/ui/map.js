// The dotted world map with your route — a port of the macOS RouteMap.
// Continents are drawn only when the camera moves; route, packets and pulses animate
// on a second canvas at 24 fps (12 when idle), and everything stops while hidden.

let grid = null;
export function loadLand(text) {
  grid = text.trim().split('\n').map(row => {
    const out = new Uint8Array(row.length * 4);
    for (let i = 0; i < row.length; i++) {
      const v = parseInt(row[i], 16) || 0;
      for (let b = 0; b < 4; b++) out[i * 4 + b] = (v >> (3 - b)) & 1;
    }
    return out;
  });
}
function isLand(lat, lon) {
  const r = Math.floor((90 - lat) * 2), c = Math.floor((lon + 180) * 2);
  if (!grid || r < 0 || r >= 360) return false;
  return grid[r][((c % 720) + 720) % 720] === 1;
}

export function arc(a, b, n = 80) {
  const v = c => { const la = c.lat * Math.PI / 180, lo = c.lon * Math.PI / 180; return [Math.cos(la) * Math.cos(lo), Math.cos(la) * Math.sin(lo), Math.sin(la)]; };
  const p = v(a), q = v(b);
  const d = Math.acos(Math.max(-1, Math.min(1, p[0] * q[0] + p[1] * q[1] + p[2] * q[2])));
  if (d < 1e-6) return [a, b];
  const out = [];
  for (let i = 0; i <= n; i++) {
    const t = i / n, s1 = Math.sin((1 - t) * d) / Math.sin(d), s2 = Math.sin(t * d) / Math.sin(d);
    const x = s1 * p[0] + s2 * q[0], y = s1 * p[1] + s2 * q[1], z = s1 * p[2] + s2 * q[2];
    out.push({ lat: Math.atan2(z, Math.hypot(x, y)) * 180 / Math.PI, lon: Math.atan2(y, x) * 180 / Math.PI });
  }
  return out;
}
export function distKm(a, b) {
  const R = 6371, r = Math.PI / 180;
  const dl = (b.lat - a.lat) * r, dn = (b.lon - a.lon) * r;
  const h = Math.sin(dl / 2) ** 2 + Math.cos(a.lat * r) * Math.cos(b.lat * r) * Math.sin(dn / 2) ** 2;
  return 2 * R * Math.asin(Math.sqrt(h));
}

function fit(pts, w, h) {
  if (!pts.length || !w || !h) return { lon: 30, lat: 15, span: 120 };
  const lons = pts.map(p => p.lon), lats = pts.map(p => p.lat), aspect = w / h;
  const span = Math.max((Math.max(...lons) - Math.min(...lons)) * 1.7, (Math.max(...lats) - Math.min(...lats)) * 2.2 * aspect, 115);
  return { lon: (Math.max(...lons) + Math.min(...lons)) / 2, lat: (Math.max(...lats) + Math.min(...lats)) / 2 + span / aspect * 0.05, span };
}
const mix = (a, b, t) => ({ lon: a.lon + (b.lon - a.lon) * t, lat: a.lat + (b.lat - a.lat) * t, span: a.span + (b.span - a.span) * t });
const ease = t => t < .5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2;

export class RouteMap {
  constructor(box) {
    this.box = box;
    this.dots = document.createElement('canvas');
    this.anim = document.createElement('canvas');
    this.pins = document.createElement('div');
    this.pins.style.cssText = 'position:absolute;inset:0;pointer-events:none';
    box.append(this.dots, this.anim, this.pins);
    this.scene = { home: null, target: null, exit: null, phase: 'off', tile: '', homeLabel: '', targetLabel: '', exitLabel: '', exitFlag: '' };
    this.vp = null; this.from = null; this.moveStart = 0; this.key = '';
    this.raf = 0; this.last = 0;
    new ResizeObserver(() => { this.size(); this.drawStatic(); }).observe(box);
    document.addEventListener('visibilitychange', () => this.kick());
    this.size();
  }
  size() {
    const r = this.box.getBoundingClientRect(), d = devicePixelRatio || 1;
    this.w = r.width; this.h = r.height;
    for (const c of [this.dots, this.anim]) { c.width = Math.round(r.width * d); c.height = Math.round(r.height * d); }
  }
  set(scene) {
    this.scene = scene;
    const pts = [scene.home, scene.target, scene.exit].filter(Boolean);
    const key = pts.map(p => `${Math.round(p.lat)},${Math.round(p.lon)}`).join('|') + scene.phase;
    if (key !== this.key) {
      const goal = fit(pts, this.w, this.h);
      this.from = this.vp && this.key ? this.current(performance.now()) : null;
      this.goal = goal; this.moveStart = performance.now(); this.key = key;
      if (!this.from) this.vp = goal;
    }
    this.route = scene.home && scene.target ? arc(scene.home, scene.target) : [];
    this.drawStatic(); this.placePins(); this.kick();
  }
  current(now) {
    if (!this.from) return this.goal || this.vp;
    const t = Math.min(1, (now - this.moveStart) / 1300);
    const v = mix(this.from, this.goal, ease(t));
    if (t >= 1) this.from = null;
    return v;
  }
  proj(vp) {
    const k = this.w / vp.span;
    return { k, pt: (lat, lon) => ({ x: (lon - vp.lon) * k + this.w / 2, y: (vp.lat - lat) * k + this.h / 2 }) };
  }
  drawStatic() {
    const vp = this.vp = this.current(performance.now());
    if (!vp) return;
    const g = this.dots.getContext('2d'), d = devicePixelRatio || 1;
    g.setTransform(d, 0, 0, d, 0, 0); g.clearRect(0, 0, this.w, this.h);
    const P = this.proj(vp);
    const step = [0.5, 1, 1.5, 2, 3, 4, 6].find(s => s * P.k >= 6.5) || 6;
    const r = Math.min(step * P.k * 0.3, 2.3);
    const halfLat = this.h / P.k / 2 + step, halfLon = vp.span / 2 + step;
    const glow = this.scene.phase === 'on' ? this.scene.target : null;
    const land = new Path2D(), lit = new Path2D();
    for (let lat = Math.floor((vp.lat + halfLat) / step) * step; lat > vp.lat - halfLat; lat -= step) {
      for (let lon = Math.floor((vp.lon - halfLon) / step) * step; lon < vp.lon + halfLon; lon += step) {
        if (!isLand(lat, lon)) continue;
        const p = P.pt(lat, lon);
        const path = glow && Math.abs(glow.lat - lat) < 3.5 && Math.abs(glow.lon - lon) < 3.5 ? lit : land;
        path.moveTo(p.x + r, p.y); path.arc(p.x, p.y, r, 0, Math.PI * 2);
      }
    }
    g.fillStyle = 'rgba(236,236,241,.22)'; g.fill(land);
    g.fillStyle = 'rgba(28,184,120,.65)'; g.fill(lit);
  }
  placePins() {
    const s = this.scene, P = this.proj(this.vp || { lon: 30, lat: 15, span: 120 });
    const tag = (c, html, dy) => c ? (() => { const p = P.pt(c.lat, c.lon); return `<div style="position:absolute;left:${p.x}px;top:${p.y + dy}px;transform:translate(-50%,-50%);transition:left 1.3s,top 1.3s">${html}</div>`; })() : '';
    const label = (t, sub) => `<div style="padding:3px 7px;border-radius:6px;background:rgba(29,29,33,.85);border:1px solid var(--hair);text-align:center;white-space:nowrap;backdrop-filter:blur(6px)"><div style="font-size:10.5px;font-weight:600">${t}</div>${sub ? `<div style="font-size:9.5px;color:var(--text2)">${sub}</div>` : ''}</div>`;
    this.pins.innerHTML =
      (s.home ? tag(s.home, label('You', s.homeLabel), 22) : '') +
      (s.target ? tag(s.target, `<div style="padding:4px;border-radius:9px;background:var(--raised);box-shadow:0 2px 6px rgba(0,0,0,.35)">${s.tile}</div>`, 0) + tag(s.target, label(s.targetName, s.targetLabel), 34) : '') +
      (s.exit ? tag(s.exit, s.exitFlag, 0) + tag(s.exit, label('Exit', s.exitLabel), 28) : '');
  }
  kick() {
    if (!this.raf && !document.hidden && !document.body.classList.contains('paused')) this.raf = requestAnimationFrame(t => this.frame(t));
  }
  frame(now) {
    this.raf = 0;
    if (document.hidden || document.body.classList.contains('paused')) return;
    const s = this.scene, busy = s.phase === 'busy' || s.phase === 'input';
    const moving = !!this.from;
    const fps = moving ? 60 : s.phase === 'on' || busy ? 24 : 12;
    if (now - this.last >= 1000 / fps - 2) {
      this.last = now;
      if (moving) { this.drawStatic(); this.placePins(); }
      this.drawAnim(now / 1000);
    }
    this.raf = requestAnimationFrame(t => this.frame(t));
  }
  drawAnim(t) {
    const g = this.anim.getContext('2d'), d = devicePixelRatio || 1, s = this.scene;
    g.setTransform(d, 0, 0, d, 0, 0); g.clearRect(0, 0, this.w, this.h);
    if (!this.vp) return;
    const P = this.proj(this.vp);
    const pts = this.route.map(c => P.pt(c.lat, c.lon));
    const busy = s.phase === 'busy' || s.phase === 'input';
    if (pts.length > 1) {
      g.beginPath(); pts.forEach((p, i) => i ? g.lineTo(p.x, p.y) : g.moveTo(p.x, p.y));
      g.lineCap = 'round';
      if (s.phase === 'on') {
        g.setLineDash([]); g.strokeStyle = 'rgba(28,184,120,.15)'; g.lineWidth = 7; g.stroke();
        const gr = g.createLinearGradient(pts[0].x, pts[0].y, pts.at(-1).x, pts.at(-1).y);
        gr.addColorStop(0, 'rgba(52,120,246,.8)'); gr.addColorStop(1, '#1CB878');
        g.strokeStyle = gr; g.lineWidth = 2.2; g.stroke();
      } else {
        g.setLineDash([5, 6]); g.lineDashOffset = busy ? t * 28 : t * 4;
        g.strokeStyle = busy ? 'rgba(109,74,255,.8)' : 'rgba(236,236,241,.3)'; g.lineWidth = busy ? 2 : 1.5; g.stroke();
        g.setLineDash([]);
      }
      if (s.phase === 'on' || busy) this.packets(g, pts, t, s.phase !== 'on');
    }
    if (s.home) {
      const p = P.pt(s.home.lat, s.home.lon);
      this.pulse(g, p, '52,120,246', t, 5);
      g.fillStyle = '#fff'; g.beginPath(); g.arc(p.x, p.y, 7.5, 0, 7); g.fill();
      g.fillStyle = '#3478F6'; g.beginPath(); g.arc(p.x, p.y, 5.5, 0, 7); g.fill();
    }
    if (s.target && s.phase === 'on') { const p = P.pt(s.target.lat, s.target.lon); this.pulse(g, p, '28,184,120', t, 16); }
  }
  pulse(g, p, rgb, t, base) {
    for (let k = 0; k < 2; k++) {
      const f = ((t / 2) + k * .5) % 1, rr = base + f * base * 2.2;
      g.fillStyle = `rgba(${rgb},${.28 * (1 - f)})`; g.beginPath(); g.arc(p.x, p.y, rr, 0, 7); g.fill();
    }
  }
  packets(g, pts, t, fast) {
    const period = fast ? 1.1 : 2.6, count = fast ? 2 : 3, c = fast ? '109,74,255' : '28,184,120';
    for (let k = 0; k < count; k++) {
      let f = (t / period + k / count) % 1;
      if (!fast && k % 2) f = 1 - f;
      const pos = f * (pts.length - 1), i = Math.min(Math.floor(pos), pts.length - 2), r = pos - i;
      const x = pts[i].x + (pts[i + 1].x - pts[i].x) * r, y = pts[i].y + (pts[i + 1].y - pts[i].y) * r, fade = Math.sin(f * Math.PI);
      g.fillStyle = `rgba(${c},${.22 * fade})`; g.beginPath(); g.arc(x, y, 8, 0, 7); g.fill();
      g.fillStyle = `rgba(${c},${fade})`; g.beginPath(); g.arc(x, y, 3.5, 0, 7); g.fill();
      g.fillStyle = `rgba(255,255,255,${fade})`; g.beginPath(); g.arc(x, y, 1.5, 0, 7); g.fill();
    }
  }
}
