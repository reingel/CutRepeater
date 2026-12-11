/// The iPhone remote page served by `RemoteServer`: the top third is left empty, the bottom two
/// thirds take gestures — tap = Space (play / pause), swipe left = A (previous), swipe right = D (next).
enum RemotePage {
    static let html = #"""
<!DOCTYPE html>
<html lang="ko">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no, viewport-fit=cover">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
<meta name="apple-mobile-web-app-title" content="CutRepeater">
<meta name="theme-color" content="#000000">
<title>CutRepeater 리모컨</title>
<style>
  html, body { margin: 0; height: 100%; background: #000; overflow: hidden;
    overscroll-behavior: none; -webkit-user-select: none; user-select: none;
    -webkit-touch-callout: none; -webkit-tap-highlight-color: transparent;
    font-family: -apple-system, system-ui, sans-serif; color: #fff; }
  #top { height: 33.333vh; height: 33.333dvh; }
  #pad { position: absolute; left: 0; right: 0; bottom: 0; height: 66.667vh; height: 66.667dvh;
    background: #1c1c1e; border-radius: 28px 28px 0 0; touch-action: none;
    display: flex; align-items: center; justify-content: center;
    transition: background-color .25s; }
  #pad.error { background: #5a1a1a; }
  #pad.hit { background: #2c2c2e; transition: none; }
  #hint { position: absolute; bottom: calc(18px + env(safe-area-inset-bottom)); width: 100%;
    text-align: center; font-size: 14px; color: #8e8e93; }
  #flash { font-size: 64px; font-weight: 700; opacity: 0; transition: opacity .6s;
    font-variant-numeric: tabular-nums; pointer-events: none; }
  #flash.show { opacity: 1; transition: none; }
</style>
</head>
<body>
<div id="top"></div>
<div id="pad">
  <div id="flash"></div>
  <div id="hint">탭 재생/정지 · ← 이전 문장 · 다음 문장 →</div>
</div>
<script>
const token = new URLSearchParams(location.search).get('t') || '';
const pad = document.getElementById('pad');
const flash = document.getElementById('flash');
let flashTimer = null, start = null;

function show(text, error) {
  flash.textContent = text;
  flash.classList.add('show');
  pad.classList.toggle('error', !!error);
  clearTimeout(flashTimer);
  flashTimer = setTimeout(() => { flash.classList.remove('show'); pad.classList.remove('error'); }, 700);
}

async function send(cmd) {
  keepAwake();  // Safari may want a user gesture before it grants the lock
  pad.classList.add('hit');
  setTimeout(() => pad.classList.remove('hit'), 80);
  try {
    const r = await fetch('/cmd/' + cmd + '?t=' + encodeURIComponent(token), { method: 'POST', cache: 'no-store' });
    const s = await r.json();
    if (!s.ok) { show(s.error === 'token' ? '주소를 다시 여세요' : '미디어 없음', true); return; }
    if (cmd === 'play') show(s.playing ? '▶' : '❚❚');
    else if (cmd === 'prev') show('◀ ' + s.sentence);
    else show(s.sentence + ' ▶');
  } catch (e) {
    show('연결 안 됨', true);
  }
}

function begin(x, y) {
  // Ignore strokes from the screen edges (iOS back / app-switch gestures).
  if (x < 20 || x > window.innerWidth - 20) { start = null; return; }
  start = { x, y, t: Date.now() };
}

function end(x, y) {
  if (!start) return;
  const dx = x - start.x, dy = y - start.y, dt = Date.now() - start.t;
  start = null;
  if (Math.abs(dx) < 15 && Math.abs(dy) < 15 && dt < 500) send('play');
  else if (Math.abs(dx) >= 50 && Math.abs(dx) > 1.5 * Math.abs(dy)) send(dx < 0 ? 'prev' : 'next');
}

pad.addEventListener('touchstart', e => { e.preventDefault(); const t = e.changedTouches[0]; begin(t.clientX, t.clientY); }, { passive: false });
pad.addEventListener('touchmove', e => e.preventDefault(), { passive: false });
pad.addEventListener('touchend', e => { e.preventDefault(); const t = e.changedTouches[0]; end(t.clientX, t.clientY); }, { passive: false });
pad.addEventListener('touchcancel', () => { start = null; });
// Mouse, for trying the page on a computer.
pad.addEventListener('mousedown', e => begin(e.clientX, e.clientY));
pad.addEventListener('mouseup', e => end(e.clientX, e.clientY));
document.addEventListener('gesturestart', e => e.preventDefault());

// Keep the screen on while the remote is open.
let wakeLock = null;
async function keepAwake() {
  try { if ('wakeLock' in navigator && !wakeLock) {
    wakeLock = await navigator.wakeLock.request('screen');
    wakeLock.addEventListener('release', () => { wakeLock = null; });
  } } catch (e) {}
}
document.addEventListener('visibilitychange', () => { if (document.visibilityState === 'visible') keepAwake(); });
keepAwake();
</script>
</body>
</html>
"""#
}
