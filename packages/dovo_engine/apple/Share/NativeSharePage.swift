// OWNER: SHR-05, SHR-06, SHR-09
//
// The browser page of Share on Wi-Fi (docs/v1.2/BUILD_PLAN.md §1C, ENGINE_TODO §3B), for people
// without Dovo: it opens a session with the viewer's name, then
// - for one shared video, plays its HLS stream (the browser's own HLS where it has one, else our
//   small media-source player for fragmented-MP4 HLS) and follows the host's playback when "Watch
//   together" is on (server-sent events and the host's clock), with a Download button;
// - for anything else (a photo, an album, a document, a mixed selection), shows the items as a
//   grid or a list to open one by one in a viewer (photos, videos, PDFs and text in the page, other
//   documents offered as a download) or play in order, each with Download, and Download all (one
//   zip the phone streams).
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
  :root { --bg:#000; --surface:#141414; --raised:#1c1c1c; --line:rgba(255,255,255,.08); --text:#fff;
    --muted:rgba(255,255,255,.62); --red:#B20710; }
  * { box-sizing:border-box; }
  html, body { margin:0; min-height:100%; background:var(--bg); color:var(--text);
    font:16px/1.4 -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; }
  body { display:flex; flex-direction:column; min-height:100vh; min-height:100dvh; overflow-y:auto; }
  header { flex:none; display:flex; align-items:center; gap:12px; padding:max(16px, env(safe-area-inset-top)) 16px 0;
    width:100%; max-width:1132px; margin:0 auto; }
  .logo { width:32px; height:32px; flex:none; display:block; }
  .heading { flex:1; min-width:0; }
  h1 { font-size:18px; margin:0; overflow:hidden; text-overflow:ellipsis; white-space:nowrap; }
  .sub { color:var(--muted); font-size:13px; overflow:hidden; text-overflow:ellipsis; white-space:nowrap; }
  main { flex:1; min-height:0; display:flex; flex-direction:column; width:100%; max-width:1132px; margin:0 auto;
    padding:12px 16px max(16px, env(safe-area-inset-bottom)); }
  #watch { flex:1; min-height:0; display:flex; flex-direction:column; justify-content:center; gap:12px; }
  .video-stage { position:relative; flex:1 1 auto; min-height:220px; max-height:calc(100dvh - 170px); width:100%;
    display:flex; align-items:center; justify-content:center; background:#000; border-radius:12px; overflow:hidden; }
  .video-stage video { position:absolute; inset:0; width:100%; height:100%; object-fit:contain; background:#000;
    border-radius:12px; display:block; }
  .bar { flex:none; display:flex; align-items:center; gap:12px; padding:12px; background:var(--surface);
    border:1px solid var(--line); border-radius:12px; flex-wrap:wrap; }
  .status { color:var(--muted); font-size:14px; flex:1; min-width:160px; }
  label.toggle { display:flex; align-items:center; gap:8px; cursor:pointer; user-select:none; }
  input[type=checkbox] { width:20px; height:20px; accent-color:var(--red); }
  button, .btn { display:inline-flex; align-items:center; justify-content:center; gap:6px; min-height:40px;
    padding:8px 14px; border:0; border-radius:10px; background:var(--raised); color:var(--text); font:inherit;
    font-size:15px; font-weight:600; cursor:pointer; text-decoration:none; white-space:nowrap; }
  .btn.primary, button.primary { background:var(--red); }
  .tools { display:flex; align-items:center; gap:8px; flex-wrap:wrap; margin-bottom:12px; }
  .grid { display:grid; grid-template-columns:repeat(auto-fill, minmax(150px, 1fr)); gap:8px; }
  .list { display:flex; flex-direction:column; gap:1px; background:var(--line); border-radius:12px; overflow:hidden; }
  .tile { display:flex; flex-direction:column; align-items:stretch; gap:0; padding:0; min-height:0; text-align:left;
    background:var(--surface); border-radius:12px; overflow:hidden; font-weight:400; }
  .tile .pic { aspect-ratio:1; background:#0a0a0a; display:grid; place-items:center; overflow:hidden; position:relative; }
  .tile .pic img { width:100%; height:100%; object-fit:cover; display:block; }
  .tile .glyph { font-size:13px; font-weight:700; color:var(--muted); letter-spacing:.04em; }
  .tile .badge { position:absolute; right:6px; bottom:6px; font-size:12px; padding:1px 6px; border-radius:6px;
    background:rgba(0,0,0,.7); }
  .tile .text { padding:8px 10px 10px; min-width:0; }
  .name { font-size:14px; overflow:hidden; text-overflow:ellipsis; white-space:nowrap; }
  .meta { font-size:12px; color:var(--muted); overflow:hidden; text-overflow:ellipsis; white-space:nowrap; }
  .list .tile { flex-direction:row; align-items:center; border-radius:0; }
  .list .tile .pic { width:56px; height:56px; flex:none; aspect-ratio:auto; }
  .list .tile .badge { display:none; }
  .list .tile .text { flex:1; padding:8px 12px; }
  .viewer { position:fixed; inset:0; height:100vh; height:100dvh; background:#000; display:flex; flex-direction:column;
    z-index:5; overflow:hidden; padding-top:env(safe-area-inset-top); padding-bottom:env(safe-area-inset-bottom); }
  .vbar { flex:none; display:flex; align-items:center; gap:8px; padding:10px 12px; background:var(--surface);
    border-bottom:1px solid var(--line); }
  .vbar .name { flex:1; font-size:15px; font-weight:600; }
  .stage { flex:1; min-height:0; position:relative; overflow:hidden; display:flex; align-items:center;
    justify-content:center; background:#000; }
  .stage img, .stage video { position:absolute; inset:0; width:100%; height:100%; max-width:100%; max-height:100%;
    object-fit:contain; border-radius:0; display:block; margin:auto; }
  .stage iframe { width:100%; height:100%; border:0; background:#fff; }
  .stage .card { margin:16px; }
  .nav { position:absolute; top:50%; transform:translateY(-50%); width:44px; height:64px; padding:0;
    background:rgba(20,20,20,.7); font-size:28px; z-index:2; }
  .nav.prev { left:8px; } .nav.next { right:8px; }
  .overlay { position:fixed; inset:0; background:rgba(0,0,0,.85); display:grid; place-items:center; padding:16px; z-index:9; }
  .card { width:100%; max-width:360px; background:var(--surface); border:1px solid var(--line); border-radius:16px; padding:20px; }
  .card h2 { margin:0 0 4px; font-size:18px; }
  .card p { margin:0 0 16px; color:var(--muted); font-size:14px; }
  .card input { width:100%; padding:12px; border-radius:10px; border:1px solid var(--line); background:#000;
    color:var(--text); font-size:16px; }
  .card button, .card .btn { margin-top:12px; width:100%; }
  .hidden { display:none !important; }
</style>
</head>
<body>
<header><img class="logo" src="data:image/svg+xml;base64,{{LOGO}}" alt="Dovo">
  <div class="heading"><h1 id="title">{{TITLE}}</h1><div class="sub" id="sub"></div></div></header>
<main>
  <section id="watch" class="hidden">
    <div class="video-stage"><video id="video" controls playsinline></video></div>
    <div class="bar">
      <span class="status" id="status">Connecting…</span>
      <label class="toggle"><input type="checkbox" id="together" checked> Watch together</label>
      <a class="btn" id="saveVideo" download>Download</a>
    </div>
  </section>
  <section id="set" class="hidden">
    <div class="tools">
      <span class="status" id="setStatus">Connecting…</span>
      <button id="layout" type="button">List</button>
      <button id="playAll" type="button" class="hidden">Play all</button>
      <a class="btn primary" id="saveAll" download>Download all</a>
    </div>
    <div id="items" class="grid"></div>
  </section>
</main>
<div class="viewer hidden" id="viewer" role="dialog" aria-modal="true">
  <div class="vbar">
    <button id="close" type="button" aria-label="Close">✕</button>
    <span class="name" id="vname"></span>
    <span class="meta" id="vpos"></span>
    <a class="btn" id="vsave" download>Download</a>
  </div>
  <div class="stage" id="stage"></div>
  <button class="nav prev" id="prev" type="button" aria-label="Previous">‹</button>
  <button class="nav next" id="next" type="button" aria-label="Next">›</button>
</div>
<div class="overlay" id="join">
  <form class="card" id="joinForm">
    <h2>Open on this device</h2>
    <p>The person sharing sees your name.</p>
    <input id="name" maxlength="40" placeholder="Your name" autocomplete="nickname">
    <button type="submit" class="primary">Open</button>
  </form>
</div>
<script>
(() => {
  const $ = (id) => document.getElementById(id);
  const link = location.origin + location.pathname.replace(/[^/]*$/, '');
  let base = '', info = null;
  const getJson = (url, opts) => fetch(url, opts).then((r) => { if (!r.ok) throw new Error(r.status); return r.json(); });
  const getText = (url) => fetch(url).then((r) => { if (!r.ok) throw new Error(r.status); return r.text(); });
  const getBytes = (url) => fetch(url).then((r) => { if (!r.ok) throw new Error(r.status); return r.arrayBuffer(); });
  const ended = 'This share has ended or the phone left the Wi-Fi.';
  const store = (k, v) => { try { if (v === undefined) return localStorage.getItem(k); localStorage.setItem(k, v); } catch (_) {} return null; };

  $('name').value = store('dovo.name') || '';
  $('joinForm').addEventListener('submit', (e) => {
    e.preventDefault();
    const name = $('name').value.trim() || 'Guest';
    store('dovo.name', name);
    $('join').classList.add('hidden');
    $('video').play().catch(() => {});
    start(name).catch(() => { $('status').textContent = ended; $('setStatus').textContent = ended; $('set').classList.remove('hidden'); });
  });

  async function start(name) {
    const session = await getJson(link + 'session', { method: 'POST', body: JSON.stringify({ name }) });
    base = link.replace(/[^/]+\/$/, '') + session.token + '/';
    info = await getJson(base + 'info');
    $('sub').textContent = summary(info.items) + ' · Shared by ' + info.host;
    if (info.items.length === 1 && info.items[0].kind === 'video') return watch(info.items[0], !!info.watch);
    showSet();
  }

  // ---- Sizes, times, kinds ----

  const size = (n) => n >= 1e9 ? (n / 1e9).toFixed(1) + ' GB' : n >= 1e6 ? (n / 1e6).toFixed(1) + ' MB'
    : n >= 1e3 ? Math.round(n / 1e3) + ' KB' : n + ' B';
  const time = (ms) => { const s = Math.round(ms / 1000), h = Math.floor(s / 3600), m = Math.floor(s / 60) % 60;
    const ss = String(s % 60).padStart(2, '0'); return h ? h + ':' + String(m).padStart(2, '0') + ':' + ss : m + ':' + ss; };
  const plural = (n, one) => n + ' ' + one + (n === 1 ? '' : 's');
  function summary(items) {
    const count = (k) => items.filter((i) => i.kind === k).length;
    const parts = [['video', count('video')], ['photo', count('photo')], ['document', count('document')]]
      .filter(([, n]) => n).map(([k, n]) => plural(n, k));
    return parts.join(', ') || 'Nothing shared';
  }
  const extOf = (name) => (name.match(/\.([^.]+)$/) || [, ''])[1].toUpperCase().slice(0, 5);
  const save = (item) => base + item.file + '?dl=1';

  // ---- One video: Watch together (optional, only when host is playing) ----

  function watch(item, followHost) {
    const video = $('video'), statusEl = $('status'), together = $('together'), toggleLabel = together.parentElement;
    const say = (text) => { statusEl.textContent = text; };
    let clockOffset = 0, lastState = null, control = !!info.control, activeWatch = !!followHost, applying = 0;
    let events = null, clockTimer = 0, applyTimer = 0, watchdog = 0;
    $('watch').classList.remove('hidden');
    $('saveVideo').href = save(item);
    together.checked = activeWatch;
    toggleLabel.classList.toggle('hidden', !activeWatch);
    say(activeWatch ? 'Shared by ' + info.host : 'Ready to play · Shared by ' + info.host);
    // The sharing phone may step away (Dovo left the screen, the phone locked): the share carries on
    // when Dovo is open there again, so the page waits for it and picks up where it was.
    const away = 'The phone sharing this stepped away. Playback carries on when Dovo is open there again.';
    const reachable = () => fetch(base + 'clock', { cache: 'no-store' }).then((r) => r.ok, () => false);
    let lastTime = 0, wasPlaying = false, recovering = false;
    video.addEventListener('timeupdate', () => { if (!recovering && video.currentTime > 0) lastTime = video.currentTime; });
    video.addEventListener('playing', () => { wasPlaying = true; });
    function recover() {
      if (recovering) return;
      recovering = true;
      say(away);
      const poll = setInterval(async () => {
        if (!(await reachable())) return;
        clearInterval(poll);
        if (!video.stopFeed) {
          // The browser's own HLS gave up: load it again at the same place.
          applying++;
          video.src = base + item.hls;
          video.addEventListener('loadedmetadata', () => {
            video.currentTime = lastTime;
            if (wasPlaying) video.play().catch(() => {});
            setTimeout(() => { applying--; }, 1000);
          }, { once: true });
        }
        recovering = false;
        say('Shared by ' + info.host);
        if (activeWatch && !events) syncClock().then(follow, follow);
      }, 3000);
    }
    video.addEventListener('error', () => {
      const e = video.error;
      if (e && e.code === e.MEDIA_ERR_NETWORK) return recover();
      say('This browser cannot stream this video format. Tap Download to save and open it.');
    });
    video.addEventListener('stalled', () => { reachable().then((ok) => { if (!ok) recover(); }); });
    play(video, item).then((ok) => {
      if (!ok) return;
      if (!activeWatch) { video.play().catch(() => {}); return; }
      return syncClock().then(follow);
    }).catch(() => say(ended));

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

    function stopFollow() {
      if (events) { events.close(); events = null; }
      clearInterval(clockTimer);
      clearInterval(applyTimer);
      clearInterval(watchdog);
    }

    function follow() {
      events = new EventSource(base + 'events');
      // The host pings every 5 s; when three go missing its phone stopped answering without closing
      // the connection, so start over (the browser keeps retrying a closed one by itself).
      let lastBeat = Date.now();
      events.addEventListener('ping', () => { lastBeat = Date.now(); });
      watchdog = setInterval(() => {
        if (Date.now() - lastBeat < 15000) return;
        stopFollow();
        say(away);
        follow();
      }, 5000);
      events.addEventListener('state', (e) => {
        lastBeat = Date.now();
        lastState = JSON.parse(e.data);
        control = !!lastState.control;
        if (lastState.watch === false) {
          activeWatch = false;
          together.checked = false;
          toggleLabel.classList.add('hidden');
          stopFollow();
          say('Shared by ' + info.host);
          return;
        }
        apply();
      });
      events.onerror = () => say('Reconnecting…');
      events.onopen = () => say('Shared by ' + info.host);
      clockTimer = setInterval(() => { syncClock().catch(() => {}); }, 30000);
      applyTimer = setInterval(apply, 1000);
    }

    function hostPosition(s) {
      const hostNow = performance.now() + clockOffset;
      const elapsed = s.playing ? Math.max(0, hostNow - s.at) / 1000 * s.rate : 0;
      return s.position / 1000 + elapsed;
    }

    function apply() {
      if (!activeWatch || !together.checked || !lastState || video.readyState < 1) return;
      const s = lastState, target = hostPosition(s);
      applying++;
      if (Math.abs(video.currentTime - target) > 0.4) video.currentTime = target;
      if (video.playbackRate !== s.rate) video.playbackRate = s.rate;
      if (s.playing && video.paused) video.play().catch(() => say('Tap play to start watching together.'));
      if (!s.playing && !video.paused) video.pause();
      setTimeout(() => { applying--; }, 300);
    }

    function userAction(action) {
      if (!activeWatch || applying > 0 || !together.checked || !lastState) return;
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
    together.addEventListener('change', () => { if (activeWatch && together.checked) { say('Shared by ' + info.host); apply(); } });
  }

  // ---- A set: grid or list, a viewer, play in order ----

  let order = [], at = -1, auto = false, timer = 0, stopPlayer = null;

  function showSet() {
    const items = info.items, grid = $('items');
    $('set').classList.remove('hidden');
    $('setStatus').textContent = plural(items.length, 'item') + ' · ' + size(items.reduce((t, i) => t + i.size, 0));
    $('saveAll').href = base + info.zip;
    const layout = (list) => { grid.className = list ? 'list' : 'grid'; $('layout').textContent = list ? 'Grid' : 'List'; };
    layout(store('dovo.layout') === 'list');
    $('layout').addEventListener('click', () => { const list = grid.className !== 'list'; layout(list); store('dovo.layout', list ? 'list' : 'grid'); });
    const playable = items.filter((i) => i.kind !== 'document').map((i) => i.index);
    if (playable.length > 1) {
      $('playAll').classList.remove('hidden');
      $('playAll').addEventListener('click', () => { order = playable; auto = true; open(0); });
    }
    for (const item of items) {
      const tile = document.createElement('button');
      tile.type = 'button';
      tile.className = 'tile';
      const pic = document.createElement('div');
      pic.className = 'pic';
      const glyph = () => { pic.textContent = ''; const g = document.createElement('span'); g.className = 'glyph'; g.textContent = extOf(item.name) || item.kind.toUpperCase(); pic.appendChild(g); };
      const img = new Image();
      img.loading = 'lazy';
      img.alt = '';
      img.onerror = glyph;
      img.src = base + item.thumb;
      pic.appendChild(img);
      if (item.kind === 'video' && item.durationMs) {
        const badge = document.createElement('span'); badge.className = 'badge'; badge.textContent = time(item.durationMs); pic.appendChild(badge);
      }
      const text = document.createElement('div');
      text.className = 'text';
      const name = document.createElement('div'); name.className = 'name'; name.textContent = item.name;
      const meta = document.createElement('div'); meta.className = 'meta';
      meta.textContent = [item.kind === 'video' && item.durationMs ? time(item.durationMs) : extOf(item.name), size(item.size)].filter(Boolean).join(' · ');
      text.append(name, meta);
      tile.append(pic, text);
      tile.addEventListener('click', () => { order = items.map((i) => i.index); auto = false; open(order.indexOf(item.index)); });
      grid.appendChild(tile);
    }
    if (items.length === 1) { order = [items[0].index]; open(0); }
  }

  function open(position) {
    clearTimeout(timer);
    if (stopPlayer) { stopPlayer(); stopPlayer = null; }
    if (position < 0 || position >= order.length) return close();
    at = position;
    const item = info.items[order[at]], stage = $('stage');
    stage.textContent = '';
    $('viewer').classList.remove('hidden');
    $('vname').textContent = item.name;
    $('vpos').textContent = order.length > 1 ? (at + 1) + ' of ' + order.length : '';
    $('vsave').href = save(item);
    $('prev').classList.toggle('hidden', at === 0);
    $('next').classList.toggle('hidden', at === order.length - 1);
    if (item.kind === 'photo') {
      const img = new Image();
      img.alt = item.name;
      img.src = base + item.show;
      stage.appendChild(img);
      if (auto) timer = setTimeout(() => open(at + 1), 5000);
    } else if (item.kind === 'video') {
      const video = document.createElement('video');
      video.controls = true;
      video.playsInline = true;
      video.autoplay = true;
      stage.appendChild(video);
      if (auto) video.addEventListener('ended', () => open(at + 1));
      play(video, item).then(() => video.play().catch(() => {})).catch(() => {});
      stopPlayer = () => { video.pause(); video.removeAttribute('src'); video.load(); if (video.stopFeed) video.stopFeed(); };
    } else if (item.show) {
      const frame = document.createElement('iframe');
      frame.title = item.name;
      frame.src = base + item.show;
      stage.appendChild(frame);
    } else {
      const card = document.createElement('div');
      card.className = 'card';
      const h = document.createElement('h2'); h.textContent = item.name;
      const p = document.createElement('p'); p.textContent = 'This browser can’t show this kind of file. Download it to open it on this device.';
      const a = document.createElement('a'); a.className = 'btn primary'; a.href = save(item); a.textContent = 'Download · ' + size(item.size); a.download = '';
      card.append(h, p, a);
      stage.appendChild(card);
    }
  }

  function close() {
    clearTimeout(timer);
    if (stopPlayer) { stopPlayer(); stopPlayer = null; }
    $('stage').textContent = '';
    $('viewer').classList.add('hidden');
    auto = false;
  }

  $('close').addEventListener('click', close);
  $('prev').addEventListener('click', () => open(at - 1));
  $('next').addEventListener('click', () => open(at + 1));
  document.addEventListener('keydown', (e) => {
    if ($('viewer').classList.contains('hidden')) return;
    if (e.key === 'Escape') close();
    if (e.key === 'ArrowLeft' && at > 0) open(at - 1);
    if (e.key === 'ArrowRight' && at < order.length - 1) open(at + 1);
  });

  // ---- Playing a video: the browser's HLS, or a media source player for fragmented-MP4 HLS ----

  async function play(video, item) {
    const hls = base + item.hls;
    if (video.canPlayType('application/vnd.apple.mpegurl')) {
      try {
        const res = await fetch(hls, { method: 'HEAD' });
        if (!res.ok) throw new Error(res.status);
      } catch (_) {
        const fallback = document.createElement('div');
        fallback.className = 'card';
        const p = document.createElement('p');
        p.textContent = 'This browser cannot play this video stream. Download the file to open it on this device.';
        const a = document.createElement('a');
        a.className = 'btn primary'; a.href = save(item); a.download = '';
        a.textContent = 'Download' + (item.size ? ' · ' + size(item.size) : '');
        fallback.append(p, a);
        video.replaceWith(fallback);
        return false;
      }
      video.src = hls;
      return true;
    }
    if (window.ManagedMediaSource || window.MediaSource) return playWithMediaSource(video, hls, info.timelineOffset || 0);
    video.replaceWith(Object.assign(document.createElement('p'), { textContent: 'This browser can’t play the stream. Try Safari or Chrome, or download the video.' }));
    return false;
  }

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

  async function playWithMediaSource(video, masterUrl, offset) {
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
      video.replaceWith(Object.assign(document.createElement('p'), { textContent: 'This browser can’t play this video’s format. Try Safari, or download the video.' }));
      return false;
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
    const feeding = setInterval(() => {
      for (const t of tracks) feed(t);
      if (tracks.every((t) => t.pl.ended && t.next >= t.pl.segments.length && !t.sb.updating) && ms.readyState === 'open') {
        try { ms.endOfStream(); } catch (_) {}
      }
    }, 250);
    const refreshing = setInterval(async () => {
      for (const t of tracks) {
        if (t.pl.ended) continue;
        try { t.pl = parseMedia(await getText(t.url), t.url); ms.duration = Math.max(ms.duration, t.pl.total); } catch (_) {}
      }
    }, 4000);
    video.stopFeed = () => { clearInterval(feeding); clearInterval(refreshing); };
    return true;
  }
})();
</script>
</body>
</html>
"""#
}
