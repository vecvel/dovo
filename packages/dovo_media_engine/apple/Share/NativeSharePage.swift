// OWNER: SHR-05, SHR-06
//
// The browser page of Share on Wi-Fi (docs/v1.2/BUILD_PLAN.md §1C), for people without Dovo: it
// opens a session with the viewer's name, plays the share's HLS stream (the browser's own HLS
// where it has one, else our small media-source player for fragmented-MP4 HLS) and follows the
// host's playback when "Watch together" is on (server-sent events and the host's clock).
// One self-contained page: no external scripts, fonts or requests beyond the phone itself.

import Foundation

enum NativeSharePage {
  /// The page for the share of [title].
  static func html(title: String) -> String {
    let safe = title
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
      .replacingOccurrences(of: "\"", with: "&quot;")
    return page.replacingOccurrences(of: "{{TITLE}}", with: safe).replacingOccurrences(of: "{{LOGO}}", with: logo)
  }

  /// The app icon (assets/branding/dovo_icon_rounded.svg, cropped to its tile) as base64 SVG: the
  /// header's logo and the tab's icon.
  private static let logo = "PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHZpZXdCb3g9IjEwMCAxMDAgODI0IDgyNCI+PGRlZnM+PGNsaXBQYXRoIGlkPSJ0Y3IiPjxwYXRoIHRyYW5zZm9ybT0idHJhbnNsYXRlKDAgMCkgc2NhbGUoMSkiIGQ9Ik02NDAuNjQgMTAwIGM5OS4xODUgMCAxNDguNzc4IDAgMTg2LjY2MiAxOS4zMDMgYTE3Ny4xIDE3Ny4xIDAgMCAxIDc3LjM5NiA3Ny4zOTYgYzE5LjMwMyAzNy44ODQgMTkuMzAzIDg3LjQ3NiAxOS4zMDMgMTg2LjY2MiBMOTI0IDY0MC42NCBjMCA5OS4xODUgMCAxNDguNzc4IC0xOS4zMDMgMTg2LjY2MiBhMTc3LjEgMTc3LjEgMCAwIDEgLTc3LjM5NiA3Ny4zOTYgYy0zNy44ODQgMTkuMzAzIC04Ny40NzYgMTkuMzAzIC0xODYuNjYyIDE5LjMwMyBMMzgzLjM2IDkyNCBjLTk5LjE4NSAwIC0xNDguNzc4IDAgLTE4Ni42NjIgLTE5LjMwMyBhMTc3LjEgMTc3LjEgMCAwIDEgLTc3LjM5NiAtNzcuMzk2IGMtMTkuMzAzIC0zNy44ODQgLTE5LjMwMyAtODcuNDc2IC0xOS4zMDMgLTE4Ni42NjIgTDEwMCAzODMuMzYgYzAgLTk5LjE4NSAwIC0xNDguNzc4IDE5LjMwMyAtMTg2LjY2MiBhMTc3LjEgMTc3LjEgMCAwIDEgNzcuMzk2IC03Ny4zOTYgYzM3Ljg4NCAtMTkuMzAzIDg3LjQ3NiAtMTkuMzAzIDE4Ni42NjIgLTE5LjMwMyBaIi8+PC9jbGlwUGF0aD48ZmlsdGVyIGlkPSJ0c3IiIHg9Ii0yMCUiIHk9Ii0yMCUiIHdpZHRoPSIxNDAlIiBoZWlnaHQ9IjE0MCUiIGNvbG9yLWludGVycG9sYXRpb24tZmlsdGVycz0ic1JHQiI+PGZlR2F1c3NpYW5CbHVyIGluPSJTb3VyY2VBbHBoYSIgc3RkRGV2aWF0aW9uPSIxMiIvPjxmZU9mZnNldCBkeT0iMTAiIHJlc3VsdD0iYmx1ciIvPjxmZUZsb29kIGZsb29kLWNvbG9yPSIjMDAwMDAwIiBmbG9vZC1vcGFjaXR5PSIwLjI4Ii8+PGZlQ29tcG9zaXRlIGluMj0iYmx1ciIgb3BlcmF0b3I9ImluIi8+PC9maWx0ZXI+PC9kZWZzPjxnIGZpbHRlcj0idXJsKCN0c3IpIiBmaWxsPSIjMDAwIj48cGF0aCB0cmFuc2Zvcm09InRyYW5zbGF0ZSgwIDApIHNjYWxlKDEpIiBkPSJNNjQwLjY0IDEwMCBjOTkuMTg1IDAgMTQ4Ljc3OCAwIDE4Ni42NjIgMTkuMzAzIGExNzcuMSAxNzcuMSAwIDAgMSA3Ny4zOTYgNzcuMzk2IGMxOS4zMDMgMzcuODg0IDE5LjMwMyA4Ny40NzYgMTkuMzAzIDE4Ni42NjIgTDkyNCA2NDAuNjQgYzAgOTkuMTg1IDAgMTQ4Ljc3OCAtMTkuMzAzIDE4Ni42NjIgYTE3Ny4xIDE3Ny4xIDAgMCAxIC03Ny4zOTYgNzcuMzk2IGMtMzcuODg0IDE5LjMwMyAtODcuNDc2IDE5LjMwMyAtMTg2LjY2MiAxOS4zMDMgTDM4My4zNiA5MjQgYy05OS4xODUgMCAtMTQ4Ljc3OCAwIC0xODYuNjYyIC0xOS4zMDMgYTE3Ny4xIDE3Ny4xIDAgMCAxIC03Ny4zOTYgLTc3LjM5NiBjLTE5LjMwMyAtMzcuODg0IC0xOS4zMDMgLTg3LjQ3NiAtMTkuMzAzIC0xODYuNjYyIEwxMDAgMzgzLjM2IGMwIC05OS4xODUgMCAtMTQ4Ljc3OCAxOS4zMDMgLTE4Ni42NjIgYTE3Ny4xIDE3Ny4xIDAgMCAxIDc3LjM5NiAtNzcuMzk2IGMzNy44ODQgLTE5LjMwMyA4Ny40NzYgLTE5LjMwMyAxODYuNjYyIC0xOS4zMDMgWiIvPjwvZz48ZyBjbGlwLXBhdGg9InVybCgjdGNyKSI+PGcgdHJhbnNmb3JtPSJ0cmFuc2xhdGUoMTAwIDEwMCkgc2NhbGUoMC44KSI+PGRlZnM+PGxpbmVhckdyYWRpZW50IGlkPSJiZ3IiIGdyYWRpZW50VW5pdHM9InVzZXJTcGFjZU9uVXNlIiB4MT0iMCIgeTE9IjAiIHgyPSIxMDI0IiB5Mj0iMTAyNCI+PHN0b3Agb2Zmc2V0PSIwIiBzdG9wLWNvbG9yPSIjMkEyQTJBIi8+PHN0b3Agb2Zmc2V0PSIxIiBzdG9wLWNvbG9yPSIjMEEwQTBBIi8+PC9saW5lYXJHcmFkaWVudD48bGluZWFyR3JhZGllbnQgaWQ9ImdsciIgZ3JhZGllbnRVbml0cz0idXNlclNwYWNlT25Vc2UiIHgxPSIwIiB5MT0iMCIgeDI9IjAiIHkyPSI1MTIiPjxzdG9wIG9mZnNldD0iMCIgc3RvcC1jb2xvcj0iI0ZGRkZGRiIgc3RvcC1vcGFjaXR5PSIwLjA1Ii8+PHN0b3Agb2Zmc2V0PSIxIiBzdG9wLWNvbG9yPSIjRkZGRkZGIiBzdG9wLW9wYWNpdHk9IjAiLz48L2xpbmVhckdyYWRpZW50PjxmaWx0ZXIgaWQ9InNociIgeD0iLTQwJSIgeT0iLTQwJSIgd2lkdGg9IjE4MCUiIGhlaWdodD0iMTgwJSIgY29sb3ItaW50ZXJwb2xhdGlvbi1maWx0ZXJzPSJzUkdCIj48ZmVHYXVzc2lhbkJsdXIgaW49IlNvdXJjZUFscGhhIiBzdGREZXZpYXRpb249IjI1LjYiLz48ZmVPZmZzZXQgZHk9IjE1LjM2IiByZXN1bHQ9ImJsdXIiLz48ZmVGbG9vZCBmbG9vZC1jb2xvcj0iIzAwMDAwMCIgZmxvb2Qtb3BhY2l0eT0iMC4xNiIvPjxmZUNvbXBvc2l0ZSBpbjI9ImJsdXIiIG9wZXJhdG9yPSJpbiIgcmVzdWx0PSJzaGFkb3ciLz48ZmVNZXJnZT48ZmVNZXJnZU5vZGUgaW49InNoYWRvdyIvPjxmZU1lcmdlTm9kZSBpbj0iU291cmNlR3JhcGhpYyIvPjwvZmVNZXJnZT48L2ZpbHRlcj48L2RlZnM+PHJlY3Qgd2lkdGg9IjEwMjQiIGhlaWdodD0iMTAyNCIgZmlsbD0idXJsKCNiZ3IpIi8+PHJlY3Qgd2lkdGg9IjEwMjQiIGhlaWdodD0iMTAyNCIgZmlsbD0idXJsKCNnbHIpIi8+PGRlZnM+PGNsaXBQYXRoIGlkPSJlY3IiPjxwYXRoIHRyYW5zZm9ybT0idHJhbnNsYXRlKC0xMjQuMjcgLTEyNC4yNykgc2NhbGUoMS4yNCkiIGQ9Ik02NDAuNjQgMTAwIGM5OS4xODUgMCAxNDguNzc4IDAgMTg2LjY2MiAxOS4zMDMgYTE3Ny4xIDE3Ny4xIDAgMCAxIDc3LjM5NiA3Ny4zOTYgYzE5LjMwMyAzNy44ODQgMTkuMzAzIDg3LjQ3NiAxOS4zMDMgMTg2LjY2MiBMOTI0IDY0MC42NCBjMCA5OS4xODUgMCAxNDguNzc4IC0xOS4zMDMgMTg2LjY2MiBhMTc3LjEgMTc3LjEgMCAwIDEgLTc3LjM5NiA3Ny4zOTYgYy0zNy44ODQgMTkuMzAzIC04Ny40NzYgMTkuMzAzIC0xODYuNjYyIDE5LjMwMyBMMzgzLjM2IDkyNCBjLTk5LjE4NSAwIC0xNDguNzc4IDAgLTE4Ni42NjIgLTE5LjMwMyBhMTc3LjEgMTc3LjEgMCAwIDEgLTc3LjM5NiAtNzcuMzk2IGMtMTkuMzAzIC0zNy44ODQgLTE5LjMwMyAtODcuNDc2IC0xOS4zMDMgLTE4Ni42NjIgTDEwMCAzODMuMzYgYzAgLTk5LjE4NSAwIC0xNDguNzc4IDE5LjMwMyAtMTg2LjY2MiBhMTc3LjEgMTc3LjEgMCAwIDEgNzcuMzk2IC03Ny4zOTYgYzM3Ljg4NCAtMTkuMzAzIDg3LjQ3NiAtMTkuMzAzIDE4Ni42NjIgLTE5LjMwMyBaIi8+PC9jbGlwUGF0aD48L2RlZnM+PGcgY2xpcC1wYXRoPSJ1cmwoI2VjcikiPjxwYXRoIHRyYW5zZm9ybT0idHJhbnNsYXRlKC0xMjQuMjcgLTEyNC4yNykgc2NhbGUoMS4yNCkiIGQ9Ik02NDAuNjQgMTAwIGM5OS4xODUgMCAxNDguNzc4IDAgMTg2LjY2MiAxOS4zMDMgYTE3Ny4xIDE3Ny4xIDAgMCAxIDc3LjM5NiA3Ny4zOTYgYzE5LjMwMyAzNy44ODQgMTkuMzAzIDg3LjQ3NiAxOS4zMDMgMTg2LjY2MiBMOTI0IDY0MC42NCBjMCA5OS4xODUgMCAxNDguNzc4IC0xOS4zMDMgMTg2LjY2MiBhMTc3LjEgMTc3LjEgMCAwIDEgLTc3LjM5NiA3Ny4zOTYgYy0zNy44ODQgMTkuMzAzIC04Ny40NzYgMTkuMzAzIC0xODYuNjYyIDE5LjMwMyBMMzgzLjM2IDkyNCBjLTk5LjE4NSAwIC0xNDguNzc4IDAgLTE4Ni42NjIgLTE5LjMwMyBhMTc3LjEgMTc3LjEgMCAwIDEgLTc3LjM5NiAtNzcuMzk2IGMtMTkuMzAzIC0zNy44ODQgLTE5LjMwMyAtODcuNDc2IC0xOS4zMDMgLTE4Ni42NjIgTDEwMCAzODMuMzYgYzAgLTk5LjE4NSAwIC0xNDguNzc4IDE5LjMwMyAtMTg2LjY2MiBhMTc3LjEgMTc3LjEgMCAwIDEgNzcuMzk2IC03Ny4zOTYgYzM3Ljg4NCAtMTkuMzAzIDg3LjQ3NiAtMTkuMzAzIDE4Ni42NjIgLTE5LjMwMyBaIiBmaWxsPSJub25lIiBzdHJva2U9IiNGRkZGRkYiIHN0cm9rZS1vcGFjaXR5PSIwLjE0IiBzdHJva2Utd2lkdGg9IjEyLjg4Ii8+PC9nPjxnIGZpbHRlcj0idXJsKCNzaHIpIj48ZGVmcz48bWFzayBpZD0ia3IiIG1hc2tVbml0cz0idXNlclNwYWNlT25Vc2UiIHg9IjAiIHk9IjAiIHdpZHRoPSIxMDI0IiBoZWlnaHQ9IjEwMjQiPjxyZWN0IHdpZHRoPSIxMDI0IiBoZWlnaHQ9IjEwMjQiIGZpbGw9IiNmZmYiLz48cG9seWdvbiBwb2ludHM9IjUxNiwyODggNTkxLjI0LDQ5NC43MyA3MzYsNDQyLjA1IiBmaWxsPSIjMDAwIiBzdHJva2U9IiMwMDAiIHN0cm9rZS13aWR0aD0iODgiIHN0cm9rZS1saW5lam9pbj0icm91bmQiLz48L21hc2s+PC9kZWZzPjxwYXRoIGQ9Ik0zNTYgMjg4IEw1MTYgMjg4IEw3MzYgNDQyLjA1IEw3MzYgNTIwIEEyMTYgMjE2IDAgMCAxIDUyMCA3MzYgTDM1NiA3MzYgQTY4IDY4IDAgMCAxIDI4OCA2NjggTDI4OCAzNTYgQTY4IDY4IDAgMCAxIDM1NiAyODggWiIgZmlsbD0iI0ZGRkZGRiIgbWFzaz0idXJsKCNrcikiLz48cG9seWdvbiBwb2ludHM9IjUyNy45MywzMjAuNzcgNTkxLjI0LDQ5NC43MyA3MTMuMDYsNDUwLjQiIGZpbGw9IiNFNTA5MTQiIHN0cm9rZT0iI0U1MDkxNCIgc3Ryb2tlLXdpZHRoPSI4IiBzdHJva2UtbGluZWpvaW49InJvdW5kIi8+PC9nPjwvZz48L2c+PC9zdmc+Cg=="

  private static let page = #"""
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="color-scheme" content="dark">
<title>{{TITLE}} · Dovo</title>
<link rel="icon" href="data:image/svg+xml;base64,{{LOGO}}">
<style>
  :root { --bg:#000; --surface:#141414; --line:rgba(255,255,255,.08); --text:#fff; --muted:rgba(255,255,255,.62); --red:#B20710; }
  * { box-sizing:border-box; }
  html, body { margin:0; height:100%; background:var(--bg); color:var(--text);
    font:16px/1.4 -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; }
  body { display:flex; flex-direction:column; min-height:100vh; min-height:100dvh; }
  header { display:flex; align-items:center; gap:12px; padding:16px 16px 0; width:100%; max-width:1132px; margin:0 auto; }
  .logo { width:32px; height:32px; flex:none; display:block; }
  h1 { font-size:18px; margin:0; overflow:hidden; text-overflow:ellipsis; white-space:nowrap; flex:1; }
  /* The video and its bar sit in the middle of the space under the header. */
  main { flex:1; display:flex; flex-direction:column; justify-content:center; width:100%; max-width:1132px;
    margin:0 auto; padding:16px; }
  video { width:100%; max-height:calc(100dvh - 180px); aspect-ratio:16/9; object-fit:contain; background:#000;
    border-radius:12px; display:block; }
  .bar { display:flex; align-items:center; gap:12px; margin-top:12px; padding:12px; background:var(--surface);
    border:1px solid var(--line); border-radius:12px; flex-wrap:wrap; }
  .bar .status { color:var(--muted); font-size:14px; flex:1; min-width:180px; }
  label.toggle { display:flex; align-items:center; gap:8px; cursor:pointer; user-select:none; }
  input[type=checkbox] { width:20px; height:20px; accent-color:var(--red); }
  .overlay { position:fixed; inset:0; background:rgba(0,0,0,.85); display:grid; place-items:center; padding:16px; }
  .card { width:100%; max-width:360px; background:var(--surface); border:1px solid var(--line); border-radius:16px; padding:20px; }
  .card h2 { margin:0 0 4px; font-size:18px; }
  .card p { margin:0 0 16px; color:var(--muted); font-size:14px; }
  .card input { width:100%; padding:12px; border-radius:10px; border:1px solid var(--line); background:#000;
    color:var(--text); font-size:16px; }
  button { margin-top:12px; width:100%; padding:12px; border:0; border-radius:10px; background:var(--red); color:#fff;
    font-size:16px; font-weight:600; cursor:pointer; }
  .hidden { display:none; }
</style>
</head>
<body>
<header><img class="logo" src="data:image/svg+xml;base64,{{LOGO}}" alt="Dovo"><h1 id="title">{{TITLE}}</h1></header>
<main>
  <video id="video" controls playsinline></video>
  <div class="bar">
    <span class="status" id="status">Connecting…</span>
    <label class="toggle"><input type="checkbox" id="together" checked> Watch together</label>
  </div>
</main>
<div class="overlay" id="join">
  <form class="card" id="joinForm">
    <h2>Watch on this device</h2>
    <p>The person sharing sees your name.</p>
    <input id="name" maxlength="40" placeholder="Your name" autocomplete="nickname">
    <button type="submit">Watch</button>
  </form>
</div>
<script>
(() => {
  const $ = (id) => document.getElementById(id);
  const video = $('video'), statusEl = $('status'), together = $('together');
  const link = location.origin + location.pathname.replace(/[^/]*$/, '');
  let base = '', info = null, clockOffset = 0, lastState = null, control = false, applying = 0;
  const say = (text) => { statusEl.textContent = text; };
  const getJson = (url, opts) => fetch(url, opts).then((r) => { if (!r.ok) throw new Error(r.status); return r.json(); });
  const getText = (url) => fetch(url).then((r) => { if (!r.ok) throw new Error(r.status); return r.text(); });
  const getBytes = (url) => fetch(url).then((r) => { if (!r.ok) throw new Error(r.status); return r.arrayBuffer(); });

  try { $('name').value = localStorage.getItem('dovo.name') || ''; } catch (_) {}
  $('joinForm').addEventListener('submit', (e) => {
    e.preventDefault();
    const name = $('name').value.trim() || 'Guest';
    try { localStorage.setItem('dovo.name', name); } catch (_) {}
    $('join').classList.add('hidden');
    video.play().catch(() => {});
    start(name).catch(() => say('This share has ended or the phone left the Wi-Fi.'));
  });

  async function start(name) {
    const session = await getJson(link + 'session', { method: 'POST', body: JSON.stringify({ name }) });
    base = link.replace(/[^/]+\/$/, '') + session.token + '/';
    info = await getJson(base + 'info');
    control = !!info.control;
    say('Shared by ' + info.host);
    const hls = base + info.hls;
    if (video.canPlayType('application/vnd.apple.mpegurl')) {
      video.src = hls;
    } else if (window.ManagedMediaSource || window.MediaSource) {
      await playWithMediaSource(hls, info.timelineOffset || 0);
    } else {
      say('This browser can’t play the stream. Try Safari or Chrome.');
      return;
    }
    await syncClock();
    follow();
  }

  // ---- Watch together ----

  async function syncClock() {
    let best = null;
    for (let i = 0; i < 5; i++) {
      const t0 = performance.now();
      const { now } = await getJson(base + 'clock');
      const t1 = performance.now();
      if (!best || t1 - t0 < best.rtt) best = { rtt: t1 - t0, offset: now - (t0 + t1) / 2 };
    }
    clockOffset = best ? best.offset : 0;
  }

  function follow() {
    const events = new EventSource(base + 'events');
    events.addEventListener('state', (e) => {
      lastState = JSON.parse(e.data);
      control = !!lastState.control;
      apply();
    });
    events.onerror = () => say('Reconnecting…');
    events.onopen = () => say('Shared by ' + info.host);
    setInterval(() => { syncClock().catch(() => {}); }, 30000);
    setInterval(apply, 1000);
  }

  function hostPosition(s) {
    const hostNow = performance.now() + clockOffset;
    const elapsed = s.playing ? Math.max(0, hostNow - s.at) / 1000 * s.rate : 0;
    return s.position / 1000 + elapsed;
  }

  function apply() {
    if (!together.checked || !lastState || video.readyState < 1) return;
    const s = lastState, target = hostPosition(s);
    applying++;
    if (Math.abs(video.currentTime - target) > 0.4) video.currentTime = target;
    if (video.playbackRate !== s.rate) video.playbackRate = s.rate;
    if (s.playing && video.paused) video.play().catch(() => say('Tap play to start watching together.'));
    if (!s.playing && !video.paused) video.pause();
    setTimeout(() => { applying--; }, 300);
  }

  function userAction(action) {
    if (applying > 0 || !together.checked || !lastState) return;
    if (control) {
      fetch(base + 'request', { method: 'POST',
        body: JSON.stringify({ action, position: Math.round(video.currentTime * 1000) }) }).catch(() => {});
    } else {
      together.checked = false;
      say('Watching on your own. Turn on Watch together to follow again.');
    }
  }
  video.addEventListener('pause', () => userAction('pause'));
  video.addEventListener('play', () => userAction('play'));
  video.addEventListener('seeked', () => userAction('seek'));
  together.addEventListener('change', () => { if (together.checked) { say('Shared by ' + (info ? info.host : '')); apply(); } });

  // ---- Media source player for fragmented-MP4 HLS ----

  const attrs = (line) => {
    const out = {}, re = /([A-Z0-9-]+)=("[^"]*"|[^,]*)/g;
    let m;
    while ((m = re.exec(line))) out[m[1]] = m[2].replace(/^"|"$/g, '');
    return out;
  };
  const resolve = (from, uri) => new URL(uri, from).href;

  function parseMedia(text, url) {
    const segments = [];
    let map = null, dur = 0, start = 0;
    for (const raw of text.split('\n')) {
      const line = raw.trim();
      if (line.startsWith('#EXT-X-MAP:')) map = resolve(url, attrs(line.slice(11)).URI);
      else if (line.startsWith('#EXTINF:')) dur = parseFloat(line.slice(8));
      else if (line && !line.startsWith('#')) {
        segments.push({ uri: resolve(url, line), map, start, dur });
        start += dur;
      }
    }
    return { segments, ended: text.includes('#EXT-X-ENDLIST'), total: start };
  }

  async function playWithMediaSource(masterUrl, offset) {
    const master = await getText(masterUrl);
    let audioUri = null, videoUri = null, codecs = '';
    const lines = master.split('\n').map((l) => l.trim());
    for (let i = 0; i < lines.length; i++) {
      const line = lines[i];
      if (line.startsWith('#EXT-X-MEDIA:')) {
        const a = attrs(line.slice(13));
        if (a.TYPE === 'AUDIO' && a.URI && (!audioUri || a.DEFAULT === 'YES')) audioUri = resolve(masterUrl, a.URI);
      } else if (line.startsWith('#EXT-X-STREAM-INF:') && !videoUri) {
        codecs = attrs(line.slice(18)).CODECS || '';
        for (let j = i + 1; j < lines.length; j++) if (lines[j] && !lines[j].startsWith('#')) { videoUri = resolve(masterUrl, lines[j]); break; }
      }
    }
    const parts = codecs.split(',').map((c) => c.trim());
    const vCodec = parts.find((c) => /^(avc1|hvc1|hev1)/.test(c));
    const aCodec = parts.find((c) => /^mp4a/.test(c)) || 'mp4a.40.2';
    const MS = window.ManagedMediaSource || window.MediaSource;
    const tracks = [];
    if (videoUri && vCodec) tracks.push({ url: videoUri, type: 'video/mp4; codecs="' + vCodec + '"' });
    if (audioUri) tracks.push({ url: audioUri, type: 'audio/mp4; codecs="' + aCodec + '"' });
    if (!tracks.length || !tracks.every((t) => MS.isTypeSupported(t.type))) {
      say('This browser can’t play this video’s format. Try Safari.');
      return;
    }
    for (const t of tracks) t.pl = parseMedia(await getText(t.url), t.url);
    const ms = new MS();
    if (window.ManagedMediaSource) video.disableRemotePlayback = true;
    video.src = URL.createObjectURL(ms);
    await new Promise((ok) => ms.addEventListener('sourceopen', ok, { once: true }));
    ms.duration = Math.max(...tracks.map((t) => t.pl.total));
    for (const t of tracks) {
      t.sb = ms.addSourceBuffer(t.type);
      t.sb.timestampOffset = -offset;
      t.next = 0; t.map = null; t.busy = false;
    }
    const append = (t, data) => new Promise((ok, fail) => {
      t.sb.addEventListener('updateend', ok, { once: true });
      t.sb.addEventListener('error', fail, { once: true });
      t.sb.appendBuffer(data);
    });
    const ahead = (sb) => {
      const now = video.currentTime;
      for (let i = 0; i < sb.buffered.length; i++) {
        if (sb.buffered.start(i) <= now + 0.25 && sb.buffered.end(i) > now) return sb.buffered.end(i) - now;
      }
      return 0;
    };
    const indexAt = (pl, time) => {
      const i = pl.segments.findIndex((s) => time < s.start + s.dur);
      return i < 0 ? pl.segments.length : i;
    };
    async function feed(t) {
      if (t.busy || t.sb.updating) return;
      if (t.next >= t.pl.segments.length || ahead(t.sb) > 30) return;
      t.busy = true;
      try {
        const seg = t.pl.segments[t.next];
        if (seg.map !== t.map) { await append(t, await getBytes(seg.map)); t.map = seg.map; }
        await append(t, await getBytes(seg.uri));
        t.next++;
      } catch (_) { /* retried on the next tick */ }
      t.busy = false;
    }
    video.addEventListener('seeking', () => {
      for (const t of tracks) {
        if (ahead(t.sb) > 0) continue;
        t.next = indexAt(t.pl, video.currentTime);
        t.map = null;
        if (!t.sb.updating && t.sb.buffered.length) { try { t.sb.remove(0, Infinity); } catch (_) {} }
      }
    });
    setInterval(() => {
      for (const t of tracks) feed(t);
      if (tracks.every((t) => t.pl.ended && t.next >= t.pl.segments.length && !t.sb.updating) && ms.readyState === 'open') {
        try { ms.endOfStream(); } catch (_) {}
      }
    }, 250);
    setInterval(async () => {
      for (const t of tracks) {
        if (t.pl.ended) continue;
        try { t.pl = parseMedia(await getText(t.url), t.url); ms.duration = Math.max(ms.duration, t.pl.total); } catch (_) {}
      }
    }, 4000);
  }
})();
</script>
</body>
</html>
"""#
}
