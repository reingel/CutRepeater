/// The iPhone remote page served by `RemoteServer`. The top third holds two toggles — continuous /
/// repeat mode (M) and the current sentence's bookmark (B); the bottom two thirds take gestures — tap = Space
/// (play / pause), double tap = V (subtitles), swipe left = D (next), swipe right = A (previous) (like turning a page),
/// swipe up = S (replay the sentence).
/// Text follows the phone's language (Korean or English).
enum RemotePage {
    static let html = #"""
<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no, viewport-fit=cover">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
<meta name="apple-mobile-web-app-title" content="CutRepeater">
<meta name="theme-color" content="#000000">
<title>CutRepeater</title>
<style>
  html, body { margin: 0; height: 100%; background: #000; overflow: hidden;
    overscroll-behavior: none; -webkit-user-select: none; user-select: none;
    -webkit-touch-callout: none; -webkit-tap-highlight-color: transparent;
    font-family: -apple-system, system-ui, sans-serif; color: #fff; }
  #top { position: absolute; left: 0; right: 0; top: 0; height: 33.333vh; height: 33.333dvh;
    box-sizing: border-box; padding: calc(12px + env(safe-area-inset-top)) 16px 16px;
    display: flex; gap: 12px; align-items: center; }
  #top button { flex: 1; height: 72px; border: 0; border-radius: 18px; font: inherit;
    font-size: 19px; font-weight: 600; color: #fff; background: #3a3a3c;
    touch-action: manipulation; transition: background-color .2s, opacity .2s; }
  #top button:active { filter: brightness(1.3); }
  #top button small { display: block; font-size: 12px; font-weight: 500; opacity: .7; margin-top: 3px; }
  #mode.repeat { background: #e07b00; }
  #bookmark.on { background: #1f9d45; }
  #top button:disabled { opacity: .35; }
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
  #flash.text { font-size: 36px; }
</style>
</head>
<body>
<div id="top">
  <button id="mode" disabled></button>
  <button id="bookmark" disabled></button>
</div>
<div id="pad">
  <div id="flash"></div>
  <div id="hint"></div>
</div>
<script>
const ko = (navigator.language || '').toLowerCase().startsWith('ko');
const L = ko ? {
  hint: '탭 재생/정지 · 두 번 탭 자막 · ← 다음 · 이전 → · ↑ 다시', cont: '연속 재생', rep: '반복 재생', modeKey: 'M',
  subsOn: '자막 켬', subsOff: '자막 끔', subsNone: '자막 없음',
  bmOn: '북마크됨', bmOff: '북마크', bmKey: 'B',
  token: '주소를 다시 여세요', nomedia: '미디어 없음', offline: '연결 안 됨'
} : {
  hint: 'Tap play/pause · double tap subtitles · ← next · previous → · ↑ replay', cont: 'Continuous', rep: 'Repeat', modeKey: 'M',
  subsOn: 'Subtitles on', subsOff: 'Subtitles off', subsNone: 'No subtitles',
  bmOn: 'Bookmarked', bmOff: 'Bookmark', bmKey: 'B',
  token: 'Open the address again', nomedia: 'No media', offline: 'Not connected'
};
document.documentElement.lang = ko ? 'ko' : 'en';
document.getElementById('hint').textContent = L.hint;
const modeBtn = document.getElementById('mode');
const bmBtn = document.getElementById('bookmark');
const token = new URLSearchParams(location.search).get('t') || '';
const pad = document.getElementById('pad');
const flash = document.getElementById('flash');
let flashTimer = null, start = null;

function show(text, error) {
  flash.textContent = text;
  flash.classList.toggle('text', text.length > 6);
  flash.classList.add('show');
  pad.classList.toggle('error', !!error);
  clearTimeout(flashTimer);
  flashTimer = setTimeout(() => { flash.classList.remove('show'); pad.classList.remove('error'); }, 700);
}

// Buttons show the mode and the current sentence's bookmark; the Mac can change them too (M, B), so poll.
function render(s) {
  const ok = !!(s && s.ok);
  modeBtn.disabled = !ok;
  modeBtn.classList.toggle('repeat', ok && s.repeat);
  modeBtn.innerHTML = (ok && s.repeat ? L.rep : L.cont) + '<small>' + L.modeKey + '</small>';
  bmBtn.disabled = !ok;
  bmBtn.classList.toggle('on', ok && s.bookmarked);
  bmBtn.innerHTML = (ok && s.bookmarked ? '★ ' + L.bmOn : '☆ ' + L.bmOff) + '<small>' + L.bmKey + '</small>';
}
render(null);

async function poll() {
  if (document.visibilityState !== 'visible') return;
  try {
    const r = await fetch('/state?t=' + encodeURIComponent(token), { cache: 'no-store' });
    render(await r.json());
  } catch (e) { render(null); }
}
poll();
setInterval(poll, 2000);
document.addEventListener('visibilitychange', poll);

modeBtn.addEventListener('click', () => send('mode', true));
bmBtn.addEventListener('click', () => send('bookmark', true));

async function send(cmd, quiet) {
  keepAwake();  // Safari may want a user gesture before it grants the lock
  if (!quiet) {
    pad.classList.add('hit');
    setTimeout(() => pad.classList.remove('hit'), 80);
  }
  try {
    const r = await fetch('/cmd/' + cmd + '?t=' + encodeURIComponent(token), { method: 'POST', cache: 'no-store' });
    const s = await r.json();
    render(s);
    if (quiet) return;  // the top buttons show their own state
    if (!s.ok) { show(s.error === 'token' ? L.token : L.nomedia, true); return; }
    if (cmd === 'play') show(s.playing ? '▶' : '❚❚');
    else if (cmd === 'subs') show(!s.hasSubs ? L.subsNone : s.subs ? L.subsOn : L.subsOff);
    else if (cmd === 'prev') show('◀ ' + s.sentence);
    else if (cmd === 'replay') show('↺ ' + s.sentence);
    else show(s.sentence + ' ▶');
  } catch (e) {
    show(L.offline, true);
  }
}

function begin(x, y) {
  // Ignore strokes from the screen edges (iOS back / app-switch gestures).
  if (x < 20 || x > window.innerWidth - 20) { start = null; return; }
  start = { x, y, t: Date.now() };
}

// A tap waits briefly for a second one: one tap = play / pause, two = subtitles on / off.
const DOUBLE_TAP_MS = 250;
let pendingTap = null;

function tap(x, y) {
  if (pendingTap && Math.hypot(x - pendingTap.x, y - pendingTap.y) < 60) {
    clearTimeout(pendingTap.timer);
    pendingTap = null;
    send('subs');
    return;
  }
  if (pendingTap) { clearTimeout(pendingTap.timer); send('play'); }  // far apart: two separate taps
  pendingTap = { x, y, timer: setTimeout(() => { pendingTap = null; send('play'); }, DOUBLE_TAP_MS) };
}

function end(x, y) {
  if (!start) return;
  const dx = x - start.x, dy = y - start.y, dt = Date.now() - start.t;
  start = null;
  if (Math.abs(dx) < 15 && Math.abs(dy) < 15 && dt < 500) tap(x, y);
  else if (Math.abs(dx) >= 50 && Math.abs(dx) > 1.5 * Math.abs(dy)) send(dx < 0 ? 'next' : 'prev');
  else if (dy <= -50 && -dy > 1.5 * Math.abs(dx)) send('replay');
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
