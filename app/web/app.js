/* Slide Remote - phone side. Talks to SlideRemote.ps1 running on the computer. */
(() => {
  'use strict';

  const $ = (s, r = document) => r.querySelector(s);
  const $$ = (s, r = document) => Array.from(r.querySelectorAll(s));
  const clamp = (v, lo = 0, hi = 1) => Math.min(hi, Math.max(lo, v));

  // ---------------------------------------------------------------- storage
  const LS = {
    get(k, d) { try { const v = localStorage.getItem('sr.' + k); return v == null ? d : JSON.parse(v); } catch (e) { return d; } },
    set(k, v) { try { localStorage.setItem('sr.' + k, JSON.stringify(v)); } catch (e) { /* private mode */ } },
    del(k) { try { localStorage.removeItem('sr.' + k); } catch (e) { /* ignore */ } },
  };

  const DEFAULTS = {
    haptics: true, swipe: true, lefty: false, wake: true, sens: 1.8, notesSize: 22, bigNotes: false, lightNotes: false, liveView: true,
    timerMode: 'up', timerTarget: 20, warn5: true, warn1: true, warn0: true, autoStart: true,
    ptrMode: 'laser', penColor: '#ff3b30', tab: 'present',
  };
  const S = Object.assign({}, DEFAULTS, LS.get('settings', {}));
  const saveSettings = () => LS.set('settings', S);
  if (!S.v) { // settings from the first version: notes text was smaller then
    if (S.notesSize < 22) S.notesSize = 22;
    S.v = 2;
    saveSettings();
  }

  const urlKey = new URLSearchParams(location.search).get('k');
  let KEY = urlKey && /^\d{6}$/.test(urlKey) ? urlKey : LS.get('key', '');
  if (KEY) LS.set('key', KEY);

  const canVibrate = typeof navigator.vibrate === 'function';

  // ---------------------------------------------------------------- small UI helpers
  let toastT = 0;
  function toast(msg, ms = 2600) {
    const el = $('#toast');
    el.textContent = msg;
    el.classList.add('show');
    clearTimeout(toastT);
    toastT = setTimeout(() => el.classList.remove('show'), ms);
  }
  const lastToast = {};
  function toastOnce(msg) {
    const now = Date.now();
    if (lastToast[msg] && now - lastToast[msg] < 5000) return;
    lastToast[msg] = now;
    toast(msg);
  }
  function buzz(pattern = 12) {
    if (S.haptics && canVibrate) { try { navigator.vibrate(pattern); } catch (e) { /* ignore */ } }
  }
  function alertBuzz(pattern) {
    if (canVibrate) { try { navigator.vibrate(pattern); } catch (e) { /* ignore */ } }
  }

  // ---------------------------------------------------------------- network
  class HttpError extends Error {
    constructor(status, msg) { super(msg); this.status = status; }
  }

  async function api(path, { method = 'GET', params = null, body = null, timeout = 8000 } = {}) {
    const u = new URL(path, location.href);
    if (params) for (const [k, v] of Object.entries(params)) if (v != null) u.searchParams.set(k, v);
    const ctl = new AbortController();
    const t = setTimeout(() => ctl.abort(), timeout);
    let r;
    try {
      r = await fetch(u, { method, body, headers: { 'X-Key': KEY }, cache: 'no-store', signal: ctl.signal });
    } finally {
      clearTimeout(t);
    }
    if (r.status === 401) { needPairing(); throw new HttpError(401, 'wrong-code'); }
    if (r.status === 429) {
      const j = await r.json().catch(() => ({}));
      throw new HttpError(429, j.error || 'Too many tries. Wait a minute.');
    }
    if (!r.ok && r.status !== 500) throw new HttpError(r.status, 'HTTP ' + r.status);
    return r;
  }
  const apiJson = async (path, opts) => (await api(path, opts)).json();
  // An error reply (e.g. PowerPoint busy with a dialog) carries only a message, not the slide state.
  const isState = (s) => s && typeof s.index === 'number';

  let online = null;
  function setOnline(v) {
    if (online === v) return;
    online = v;
    $('#dot').className = 'dot ' + (v ? 'ok' : 'bad');
    const b = $('#banner');
    b.hidden = v;
    if (!v) b.textContent = "Can't reach your computer. Check that Slide Remote is still running there and that this phone is on the same Wi-Fi.";
  }

  // ---------------------------------------------------------------- state polling
  let state = null;
  let paired = false;
  let pollT = 0, polling = false, fails = 0;

  async function poll() {
    clearTimeout(pollT);
    if (!paired || polling) return;
    polling = true;
    try {
      const s = await apiJson('/api/state');
      fails = 0;
      setOnline(true);
      if (isState(s)) render(s);
    } catch (e) {
      if (e.status !== 401) { fails++; if (fails >= 2) setOnline(false); }
    }
    polling = false;
    if (!paired) return;
    const delay = document.hidden ? 5000 : fails ? Math.min(1000 * fails, 5000) : 700;
    pollT = setTimeout(poll, delay);
  }

  let cmdBusy = 0;
  async function cmd(c, extra) {
    buzz();
    cmdBusy++;
    try {
      const s = await apiJson('/api/cmd', { method: 'POST', params: Object.assign({ c }, extra || {}) });
      setOnline(true);
      if (isState(s)) render(s);
      if (s.error) toast(s.error);
      return s;
    } catch (e) {
      if (e.status === 429) toast(e.message);
      else if (e.status !== 401) toast("Couldn't reach your computer");
    } finally {
      cmdBusy--;
      pumpImages();
    }
    return null;
  }

  // ---------------------------------------------------------------- slide pictures
  // Pictures are fetched one at a time so a button press never waits behind a
  // pile of thumbnails (PowerPoint makes each picture on demand).
  const imgCache = new Map();
  const imgFailed = new Map();
  let imgQ = [];
  let imgBusy = false;

  const bigWidth = () => {
    const px = Math.min(window.innerWidth, 900) * (window.devicePixelRatio || 1);
    return px > 1100 ? 1280 : px > 700 ? 960 : 640;
  };
  const imgKey = (n, w) => state.key + '|' + n + '|' + w;

  function wantImage(el, n, w, prio) {
    if (!state || !state.key || !n) {
      if (el) { el.removeAttribute('src'); el.dataset.k = ''; }
      return;
    }
    const k = imgKey(n, w);
    if (el) {
      if (el.dataset.k === k && el.getAttribute('src')) return;
      el.dataset.k = k;
      const url = imgCache.get(k);
      if (url) { el.src = url; return; }
    } else if (imgCache.has(k)) {
      return;
    }
    const failedAt = imgFailed.get(k);
    if (failedAt && Date.now() - failedAt < 5000) return;
    let job = imgQ.find((j) => j.k === k);
    if (!job) {
      job = { k, n, w, presKey: state.key, els: new Set() };
      if (prio) imgQ.unshift(job); else imgQ.push(job);
    } else if (prio) {
      imgQ.splice(imgQ.indexOf(job), 1);
      imgQ.unshift(job);
    }
    if (el) job.els.add(el);
    pumpImages();
  }

  async function pumpImages() {
    if (imgBusy || cmdBusy || !state) return;
    imgQ = imgQ.filter((j) => j.presKey === state.key);
    const job = imgQ.shift();
    if (!job) return;
    imgBusy = true;
    try {
      const r = await api('/api/img', { params: { n: job.n, w: job.w }, timeout: 30000 });
      if (r.ok) {
        const url = URL.createObjectURL(await r.blob());
        imgCache.set(job.k, url);
        trimCache();
        for (const el of job.els) if (el.dataset.k === job.k) el.src = url;
      } else {
        imgFailed.set(job.k, Date.now());
      }
    } catch (e) {
      imgFailed.set(job.k, Date.now());
    }
    imgBusy = false;
    pumpImages();
  }

  function trimCache() {
    if (imgCache.size <= 160) return;
    const inUse = new Set($$('img').map((i) => i.getAttribute('src')));
    for (const [k, url] of imgCache) {
      if (imgCache.size <= 120) break;
      if (inUse.has(url)) continue;
      URL.revokeObjectURL(url);
      imgCache.delete(k);
    }
  }

  function clearImages() {
    dropLive();
    for (const url of imgCache.values()) URL.revokeObjectURL(url);
    imgCache.clear();
    imgFailed.clear();
    imgQ = [];
    $$('img[data-k]').forEach((i) => { i.removeAttribute('src'); i.dataset.k = ''; });
  }

  // ---------------------------------------------------------------- live view
  // While presenting, the computer sends a picture of what is on the big screen
  // right now, so click animations, color changes and ink show on the phone too.
  // The saved slide picture is shown until the first live picture arrives.
  let liveUrl = '', liveFor = '', liveSig = '', liveBusy = false, liveAt = 0, liveFails = 0;
  let liveT1 = 0, liveT2 = 0;
  const slideSig = (s) => s.key + '|' + s.index;
  const liveWanted = (s) => !!(S.liveView && s && s.live && deckInfo(s).deck && s.inShow && s.screen === 'normal');
  const liveEls = () => [$('#curImg'), $('#ptrImg')];

  function dropLive() {
    clearTimeout(liveT1); clearTimeout(liveT2);
    liveSig = '';
    liveFor = '';
    if (liveUrl) {
      const old = liveUrl;
      liveUrl = '';
      for (const el of liveEls()) if (el.dataset.k === 'live') { el.removeAttribute('src'); el.dataset.k = ''; }
      URL.revokeObjectURL(old);
    }
  }

  // Called on every state update: grab a fresh picture after each click or slide change,
  // and every few seconds anyway (for animations that play on their own).
  function liveCheck(s) {
    if (!liveWanted(s)) { if (liveSig || liveUrl) dropLive(); return; }
    if (liveUrl && liveFor !== slideSig(s)) { // new slide: show the saved picture until the live one arrives
      const old = liveUrl;
      liveUrl = '';
      liveFor = '';
      for (const el of liveEls()) if (el.dataset.k === 'live') el.dataset.k = '';
      setTimeout(() => URL.revokeObjectURL(old), 1000);
    }
    const sig = slideSig(s) + '|' + (s.click || 0);
    if (sig !== liveSig) {
      liveSig = sig;
      clearTimeout(liveT1); clearTimeout(liveT2);
      liveT1 = setTimeout(fetchLive, 300);
      liveT2 = setTimeout(fetchLive, 1300); // animations take a moment to finish
    } else if (Date.now() - liveAt > 4000) {
      fetchLive();
    }
  }

  async function fetchLive() {
    if (!liveWanted(state) || document.hidden) return;
    if (liveBusy || cmdBusy || pDown) { clearTimeout(liveT1); liveT1 = setTimeout(fetchLive, 250); return; }
    const forSlide = slideSig(state);
    liveBusy = true;
    liveAt = Date.now();
    try {
      const r = await api('/api/live', { params: { w: bigWidth() }, timeout: 8000 });
      if (!r.ok) throw new Error('no picture');
      const blob = await r.blob();
      liveFails = 0;
      // still presenting the same slide? (Next may have been pressed meanwhile)
      if (liveWanted(state) && slideSig(state) === forSlide) {
        const old = liveUrl;
        liveUrl = URL.createObjectURL(blob);
        liveFor = forSlide;
        for (const el of liveEls()) { el.src = liveUrl; el.dataset.k = 'live'; }
        if (old) setTimeout(() => URL.revokeObjectURL(old), 1000);
      }
    } catch (e) {
      // no live picture (e.g. slideshow window hidden): keep the saved one, try again less often
      liveFails++;
      if (liveFails >= 3) liveAt = Date.now() + 15000;
    }
    liveBusy = false;
  }

  // The current slide: live picture when we have one, else the saved picture.
  function showCurrent(el, s) {
    if (liveUrl && liveFor === slideSig(s) && liveWanted(s)) {
      if (el.getAttribute('src') !== liveUrl) { el.src = liveUrl; el.dataset.k = 'live'; }
      return;
    }
    wantImage(el, s.index, bigWidth(), true);
  }

  // ---------------------------------------------------------------- render
  let prevIndex = -1, prevKey = '', slideSince = Date.now();

  function deckInfo(s) {
    const keys = s.mode === 'keys';
    return { keys, deck: s.hasPres && !keys, keyLike: keys || !s.hasPres };
  }

  function setAspect(a) {
    const ratio = a > 0.3 && a < 4 ? a : 16 / 9;
    for (const el of [$('#stage'), $('#pstage')]) el.style.aspectRatio = String(ratio);
    document.documentElement.style.setProperty('--aspect', String(ratio));
  }

  function render(s) {
    const prev = state;
    state = s;
    const { keys, deck, keyLike } = deckInfo(s);

    // header
    let name, sub;
    if (keys) { name = 'Any app (clicker keys)'; sub = 'Next / Back press Page Down / Page Up'; }
    else if (s.hasPres) {
      name = s.name;
      sub = !s.inShow ? 'Not presenting yet' :
        s.screen === 'black' ? 'Presenting - screen is black' :
        s.screen === 'white' ? 'Presenting - screen is white' :
        s.screen === 'done' ? 'End of slideshow' : 'Presenting';
      if (s.demo) sub += ' (demo)';
    } else if (s.protected) { name = 'PowerPoint is open'; sub = 'Click "Enable Editing" on the computer'; }
    else if (s.ppt) { name = 'PowerPoint is open'; sub = 'Open your presentation on the computer'; }
    else { name = 'Waiting for PowerPoint'; sub = 'Open your presentation on the computer'; }
    $('#presName').textContent = name;
    $('#presSub').textContent = sub;

    if (deck) setAspect(s.aspect);

    // slide changed?
    if (s.index !== prevIndex || s.key !== prevKey) {
      slideSince = Date.now();
      clearInk();
    }
    if (s.key !== prevKey) {
      prevKey = s.key;
      slidesKey = null;
      if (S.tab === 'slides') loadSlides();
    }
    prevIndex = s.index;
    liveCheck(s);

    // auto-start timer with the slideshow
    if (prev && !prev.inShow && s.inShow && S.autoStart && !T.running && tElapsed() === 0) {
      tStart();
      toast('Timer started');
    }

    // stage
    const stageMsg = $('#stageMsg');
    const badge = $('#stageBadge');
    const cur = $('#curImg');
    if (deck) {
      showCurrent(cur, s);
      stageMsg.hidden = true;
      if (s.inShow && s.screen === 'black') { badge.hidden = false; badge.className = 'stage-badge'; badge.textContent = 'Screen is black'; }
      else if (s.inShow && s.screen === 'white') { badge.hidden = false; badge.className = 'stage-badge white'; badge.textContent = 'Screen is white'; }
      else if (s.inShow && s.screen === 'done') { badge.hidden = false; badge.className = 'stage-badge'; badge.textContent = 'End of show - Next exits'; }
      else if (s.inShow) {
        badge.hidden = false;
        badge.className = 'stage-badge live';
        badge.textContent = s.clicks > 0 ? 'Live \u00b7 click ' + Math.min(s.click || 0, s.clicks) + ' of ' + s.clicks : 'Live';
      }
      else { badge.hidden = false; badge.className = 'stage-badge'; badge.textContent = 'Not presenting'; }
    } else {
      wantImage(cur, 0);
      badge.hidden = true;
      stageMsg.hidden = false;
      if (keys) {
        stageMsg.innerHTML = '<b>Clicker-key mode</b>Next and Back press Page Down / Page Up on your computer, so they work with Google Slides, PDFs, Canva and more. Click the slides on the computer once so they are in front.';
      } else if (s.protected) {
        stageMsg.innerHTML = '<b>Click "Enable Editing"</b>PowerPoint opened the file in Protected View. Click Enable Editing on the computer to control it.';
      } else {
        stageMsg.innerHTML = '<b>Open your presentation in PowerPoint</b>Until then, Next and Back work like a clicker for whatever is on screen.';
      }
    }

    // counter and next slide
    $('#slideNum').textContent = deck && s.index ? (s.screen === 'done' ? 'End' : s.index) : '-';
    $('#slideCount').textContent = deck ? s.count : '-';
    const nextUp = $('#nextUp');
    if (deck && s.next) {
      nextUp.hidden = false;
      wantImage($('#nextImg'), s.next, 320, true);
      $('#nextTitle').textContent = s.nextTitle || 'Slide ' + s.next;
      wantImage(null, s.next, bigWidth(), false); // prefetch so Next feels instant
    } else if (deck && s.index) {
      nextUp.hidden = false;
      wantImage($('#nextImg'), 0);
      $('#nextTitle').textContent = 'Last slide';
    } else {
      nextUp.hidden = true;
    }

    // notes
    const notes = $('#notes');
    const text = deck ? (s.notes || '') : '';
    const shown = text || (deck ? 'No notes on this slide.' : 'Speaker notes appear here.');
    if (notes.textContent !== shown) { notes.textContent = shown; notes.scrollTop = 0; }
    notes.classList.toggle('empty', !text);
    $('#notesLabel').textContent = deck && s.index && s.screen !== 'done' ? 'Notes \u00b7 ' + s.index + '/' + s.count : 'Notes';

    // action buttons
    const bShow = $('#btnShow');
    if (deck) {
      bShow.disabled = false;
      bShow.className = 'act ' + (s.inShow ? 'end' : 'go');
      bShow.dataset.c = s.inShow ? 'end' : 'start';
      bShow.querySelector('span').textContent = s.inShow ? 'End show' : 'Start';
      bShow.querySelector('svg').innerHTML = s.inShow ? '<path d="M6 6h12v12H6z"/>' : '<path d="M8 5v14l11-7z"/>';
    } else {
      bShow.disabled = !keyLike;
      bShow.className = 'act';
      bShow.dataset.c = 'end';
      bShow.querySelector('span').textContent = 'Esc';
      bShow.querySelector('svg').innerHTML = '<path d="M6 6h12v12H6z"/>';
    }
    $('#btnHere').disabled = !(deck && !s.inShow);
    const bw = (deck && s.inShow) || keyLike;
    $('#btnBlack').disabled = !bw;
    $('#btnWhite').disabled = !bw;
    $('#btnBlack').classList.toggle('on', s.screen === 'black');
    $('#btnWhite').classList.toggle('on', s.screen === 'white');

    // other panels
    renderPointer();
    markCurrentThumb();
    renderMode();
  }

  // ---------------------------------------------------------------- tabs
  function showTab(tab) {
    S.tab = tab;
    saveSettings();
    $$('#tabs button').forEach((b) => b.classList.toggle('on', b.dataset.tab === tab));
    $$('.panel').forEach((p) => { p.hidden = p.id !== 'p-' + tab; });
    if (tab === 'slides') loadSlides();
    if (tab === 'pointer') { renderPointer(); sizeInk(); }
  }

  // ---------------------------------------------------------------- swipe to change slides
  function addSwipe(el) {
    let x0 = 0, y0 = 0, t0 = 0, id = null;
    el.addEventListener('pointerdown', (e) => { id = e.pointerId; x0 = e.clientX; y0 = e.clientY; t0 = Date.now(); });
    el.addEventListener('pointerup', (e) => {
      if (e.pointerId !== id) return;
      id = null;
      if (!S.swipe) return;
      const dx = e.clientX - x0, dy = e.clientY - y0;
      if (Math.abs(dx) > 50 && Math.abs(dx) > Math.abs(dy) * 1.5 && Date.now() - t0 < 900) {
        pressFx(dx < 0 ? '#btnNext' : '#btnPrev');
        cmd(dx < 0 ? 'next' : 'prev');
      }
    });
    el.addEventListener('pointercancel', () => { id = null; });
  }
  function pressFx(sel) {
    const b = $(sel);
    b.classList.add('pressed');
    setTimeout(() => b.classList.remove('pressed'), 150);
  }

  // ---------------------------------------------------------------- pointer: laser / pen
  const COLORS = ['#ff3b30', '#ffd60a', '#34c759', '#0a84ff', '#ffffff', '#111111'];
  let pDown = false, pQueue = [], pFlying = false, pFirst = false, pUp = false;
  let inkCtx = null, inkLast = null;

  function canPoint() {
    return state && deckInfo(state).deck && state.inShow;
  }

  function renderPointer() {
    if (!state) return;
    const mode = S.ptrMode;
    $$('#ptrSeg button').forEach((b) => b.classList.toggle('on', b.dataset.pm === mode));
    const isMouse = mode === 'mouse';
    $('#ptrSlideWrap').hidden = isMouse;
    $('#padWrap').hidden = !isMouse;
    $('#penTools').hidden = mode !== 'pen';
    if (isMouse) return;
    const { deck } = deckInfo(state);
    const msg = $('#ptrMsg');
    if (deck) showCurrent($('#ptrImg'), state);
    else wantImage($('#ptrImg'), 0);
    if (!deck) { msg.hidden = false; msg.innerHTML = '<b>No presentation</b>Open your presentation in PowerPoint to use the laser and pen.'; }
    else if (!state.inShow) { msg.hidden = false; msg.innerHTML = '<b>Start the slideshow first</b>The laser and pen work while you are presenting.'; }
    else msg.hidden = true;
    $('#ptrHint').textContent = mode === 'laser'
      ? 'Touch and drag on the slide. A red laser dot follows your finger on the big screen.'
      : 'Draw on the slide with your finger. The ink shows on the big screen.';
  }

  function sizeInk() {
    const c = $('#ink');
    const r = c.getBoundingClientRect();
    if (!r.width) return;
    const dpr = window.devicePixelRatio || 1;
    c.width = Math.round(r.width * dpr);
    c.height = Math.round(r.height * dpr);
    inkCtx = c.getContext('2d');
    inkCtx.scale(dpr, dpr);
    inkCtx.lineCap = 'round';
    inkCtx.lineJoin = 'round';
  }
  function clearInk() {
    const c = $('#ink');
    if (inkCtx) inkCtx.clearRect(0, 0, c.width, c.height);
    inkLast = null;
  }

  function pointerPos(e) {
    const r = $('#pstage').getBoundingClientRect();
    return [clamp((e.clientX - r.left) / r.width), clamp((e.clientY - r.top) / r.height), r];
  }

  function addPointerPoint(e) {
    const [x, y, r] = pointerPos(e);
    if (S.ptrMode === 'laser') {
      const dot = $('#laserDot');
      dot.hidden = false;
      dot.style.left = x * r.width + 'px';
      dot.style.top = y * r.height + 'px';
      pQueue = [[x, y]];
    } else {
      pQueue.push([x, y]);
      if (!inkCtx) sizeInk();
      if (inkCtx) {
        inkCtx.strokeStyle = S.penColor;
        inkCtx.lineWidth = 3;
        inkCtx.beginPath();
        const px = x * r.width, py = y * r.height;
        if (inkLast) inkCtx.moveTo(inkLast[0], inkLast[1]); else inkCtx.moveTo(px - 0.5, py - 0.5);
        inkCtx.lineTo(px, py);
        inkCtx.stroke();
        inkLast = [px, py];
      }
    }
    flushPointer();
  }

  async function flushPointer() {
    if (pFlying) return;
    if (pQueue.length) {
      const pts = pQueue;
      pQueue = [];
      const params = { m: S.ptrMode };
      if (pFirst) { params.s = 1; pFirst = false; }
      if (S.ptrMode === 'pen') params.c = S.penColor.slice(1);
      pFlying = true;
      try {
        const j = await apiJson('/api/pointer', {
          method: 'POST', params,
          body: pts.map((p) => p[0].toFixed(4) + ',' + p[1].toFixed(4)).join(';'),
        });
        if (j.error) toastOnce(j.error);
      } catch (e) { /* offline banner covers it */ }
      pFlying = false;
      flushPointer();
      return;
    }
    if (pUp && !pDown) {
      pUp = false;
      pFlying = true;
      try { await api('/api/pointer', { method: 'POST', params: { m: 'up' } }); } catch (e) { /* ignore */ }
      pFlying = false;
      if (pQueue.length) flushPointer();
    }
  }

  function setupPointer() {
    const ps = $('#pstage');
    ps.addEventListener('pointerdown', (e) => {
      if (!canPoint()) { toastOnce(state && deckInfo(state).deck ? 'Start the slideshow to use the pointer.' : 'Open your presentation in PowerPoint first.'); return; }
      e.preventDefault();
      try { ps.setPointerCapture(e.pointerId); } catch (err) { /* ignore */ }
      pDown = true; pFirst = true; pUp = false; inkLast = null;
      addPointerPoint(e);
    });
    ps.addEventListener('pointermove', (e) => { if (pDown) addPointerPoint(e); });
    const end = () => {
      if (!pDown) return;
      pDown = false; pUp = true; inkLast = null;
      $('#laserDot').hidden = true;
      flushPointer();
    };
    ps.addEventListener('pointerup', end);
    ps.addEventListener('pointercancel', end);

    $$('#ptrSeg button').forEach((b) => b.addEventListener('click', () => {
      S.ptrMode = b.dataset.pm; saveSettings(); buzz(); renderPointer(); sizeInk();
    }));

    const sw = $('#swatches');
    for (const c of COLORS) {
      const b = document.createElement('button');
      b.type = 'button';
      b.className = 'swatch' + (c === S.penColor ? ' on' : '');
      b.style.background = c;
      b.setAttribute('aria-label', 'Pen color ' + c);
      b.addEventListener('click', () => {
        S.penColor = c; saveSettings(); buzz();
        $$('.swatch').forEach((x) => x.classList.toggle('on', x === b));
      });
      sw.appendChild(b);
    }
    $('#btnErase').addEventListener('click', () => { clearInk(); cmd('erase'); });
  }

  // ---------------------------------------------------------------- pointer: touchpad mouse
  function setupPad() {
    const pad = $('#pad');
    const touches = new Map();
    let t0 = 0, moved = 0, maxTouches = 0, first = false;
    let mx = 0, my = 0, scrollAcc = 0, flying = false;

    async function flushMouse() {
      if (flying) return;
      const dx = Math.trunc(mx), dy = Math.trunc(my);
      if (!dx && !dy) return;
      mx -= dx; my -= dy;
      const params = { dx, dy };
      if (first) { params.start = 1; first = false; }
      flying = true;
      try {
        const j = await apiJson('/api/mouse', { method: 'POST', params });
        if (j.error) toastOnce(j.error);
      } catch (e) { /* ignore */ }
      flying = false;
      flushMouse();
    }
    function click(b) {
      buzz();
      api('/api/click', { method: 'POST', params: { b } }).then((r) => r.json()).then((j) => { if (j.error) toastOnce(j.error); }).catch(() => {});
    }

    pad.addEventListener('pointerdown', (e) => {
      e.preventDefault();
      try { pad.setPointerCapture(e.pointerId); } catch (err) { /* ignore */ }
      touches.set(e.pointerId, { x: e.clientX, y: e.clientY });
      if (touches.size === 1) { t0 = Date.now(); moved = 0; maxTouches = 1; first = true; scrollAcc = 0; }
      maxTouches = Math.max(maxTouches, touches.size);
      pad.classList.add('active');
    });
    pad.addEventListener('pointermove', (e) => {
      const t = touches.get(e.pointerId);
      if (!t) return;
      const dx = e.clientX - t.x, dy = e.clientY - t.y;
      t.x = e.clientX; t.y = e.clientY;
      moved += Math.abs(dx) + Math.abs(dy);
      if (touches.size >= 2) {
        scrollAcc += dy;
        if (Math.abs(scrollAcc) > 24) {
          const d = scrollAcc > 0 ? -120 : 120;
          scrollAcc = 0;
          api('/api/click', { method: 'POST', params: { b: 'scroll', d } }).catch(() => {});
        }
        return;
      }
      const speed = Math.hypot(dx, dy);
      const accel = 1 + Math.min(speed / 10, 2.5);
      mx += dx * S.sens * accel;
      my += dy * S.sens * accel;
      flushMouse();
    });
    const up = (e) => {
      if (!touches.has(e.pointerId)) return;
      touches.delete(e.pointerId);
      if (touches.size === 0) {
        pad.classList.remove('active');
        if (Date.now() - t0 < 260 && moved < 14) click(maxTouches >= 2 ? 'right' : 'left');
      }
    };
    pad.addEventListener('pointerup', up);
    pad.addEventListener('pointercancel', up);
    $('#padLeft').addEventListener('click', () => click('left'));
    $('#padRight').addEventListener('click', () => click('right'));
  }

  // ---------------------------------------------------------------- slides grid
  let slidesKey = null, slideList = [];
  let io = null;

  async function loadSlides(force) {
    const msg = $('#gridMsg');
    const grid = $('#grid');
    if (!state || !deckInfo(state).deck) {
      grid.innerHTML = '';
      slidesKey = null;
      msg.hidden = false;
      msg.textContent = state && state.mode === 'keys'
        ? 'Slide pictures need PowerPoint mode (see More).'
        : 'Open your presentation in PowerPoint to see all its slides here.';
      return;
    }
    if (!force && slidesKey === state.key) return;
    try {
      const j = await apiJson('/api/slides');
      slideList = j.slides || [];
      slidesKey = j.key;
      buildGrid();
    } catch (e) { /* offline banner covers it */ }
  }

  function buildGrid() {
    const grid = $('#grid');
    const msg = $('#gridMsg');
    grid.innerHTML = '';
    if (io) io.disconnect();
    msg.hidden = slideList.length > 0;
    msg.textContent = 'This presentation has no slides.';
    io = new IntersectionObserver((entries) => {
      for (const en of entries) {
        if (!en.isIntersecting) continue;
        const b = en.target;
        wantImage(b.querySelector('img'), Number(b.dataset.n), 320, false);
        io.unobserve(b);
      }
    }, { rootMargin: '300px 0px' });
    const aspect = state && state.aspect ? state.aspect : 16 / 9;
    for (const sl of slideList) {
      const b = document.createElement('button');
      b.type = 'button';
      b.className = 'thumb' + (sl.hidden ? ' hidden-slide' : '');
      b.dataset.n = sl.n;
      b.innerHTML = '<div class="tb-img"><img alt=""></div><div class="tb-cap"><b></b><span></span></div>';
      b.querySelector('.tb-img').style.aspectRatio = String(aspect);
      b.querySelector('b').textContent = sl.n;
      b.querySelector('span').textContent = sl.title || (sl.hidden ? '(hidden slide)' : '');
      b.addEventListener('click', () => cmd('goto', { n: sl.n }));
      grid.appendChild(b);
      io.observe(b);
    }
    markCurrentThumb();
  }

  function markCurrentThumb() {
    if (!state) return;
    $$('#grid .thumb').forEach((b) => b.classList.toggle('current', Number(b.dataset.n) === state.index));
  }

  // ---------------------------------------------------------------- timer
  const T = Object.assign({ running: false, start: 0, acc: 0 }, LS.get('timer', {}));
  const fired = new Set(LS.get('timerFired', []));
  const tSave = () => { LS.set('timer', T); LS.set('timerFired', Array.from(fired)); };
  const tElapsed = () => T.acc + (T.running ? Date.now() - T.start : 0);
  function tStart() { if (T.running) return; T.running = true; T.start = Date.now(); tSave(); tTick(); }
  function tPause() { if (!T.running) return; T.acc = tElapsed(); T.running = false; tSave(); tTick(); }
  function tReset() { T.running = false; T.acc = 0; fired.clear(); tSave(); tTick(); }
  function tToggle() { buzz(); if (T.running) tPause(); else tStart(); }

  function fmt(ms) {
    const neg = ms < 0;
    const total = Math.floor(Math.abs(ms) / 1000);
    const h = Math.floor(total / 3600), m = Math.floor((total % 3600) / 60), s = total % 60;
    const body = h ? h + ':' + String(m).padStart(2, '0') + ':' + String(s).padStart(2, '0') : m + ':' + String(s).padStart(2, '0');
    return (neg ? '+' : '') + body;
  }

  function timerAlert(id, msg, pattern) {
    if (fired.has(id)) return;
    fired.add(id);
    tSave();
    alertBuzz(pattern);
    toast(msg, 4000);
    for (const el of [$('#timerChip'), $('.tcard')]) {
      el.classList.remove('flash');
      void el.offsetWidth; // restart animation
      el.classList.add('flash');
    }
  }

  function tTick() {
    const el = tElapsed();
    const target = S.timerTarget * 60000;
    const left = target - el;
    const level = el === 0 ? '' : left <= 0 ? 'over' : left <= 60000 ? 'warn1' : left <= 300000 ? 'warn5' : '';
    const text = S.timerMode === 'down' ? fmt(left) : fmt(el);
    const chip = $('#timerChip');
    chip.textContent = text;
    chip.dataset.level = level;
    chip.classList.toggle('running', T.running);
    const big = $('#tBig');
    big.textContent = text;
    big.dataset.level = level;
    $('#tSub').textContent = S.timerMode === 'down'
      ? (left < 0 ? 'over time' : 'time left of ' + S.timerTarget + ' min')
      : 'time used of ' + S.timerTarget + ' min';
    const bar = $('#tBar');
    bar.style.width = Math.min(100, (el / target) * 100) + '%';
    bar.dataset.level = level;
    $('#tStart').textContent = T.running ? 'Pause' : el ? 'Resume' : 'Start';
    $('#tTarget').textContent = S.timerTarget + ' min';
    $('#clock').textContent = new Date().toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });

    if (T.running) {
      if (S.warn5 && target > 300000 && left <= 300000 && left > 240000) timerAlert('w5', '5 minutes left', [300, 150, 300]);
      if (S.warn1 && target > 60000 && left <= 60000 && left > 0) timerAlert('w1', '1 minute left', [300, 150, 300, 150, 300]);
      if (S.warn0 && left <= 0 && left > -60000) timerAlert('w0', "Time's up", [800, 200, 800]);
    }

    const on = $('#onSlide');
    if (state && state.inShow && deckInfo(state).deck) on.textContent = fmt(Date.now() - slideSince) + ' on this slide';
    else on.textContent = '';
  }

  function setupTimer() {
    $('#timerChip').addEventListener('click', tToggle);
    $('#tStart').addEventListener('click', tToggle);
    $('#tReset').addEventListener('click', () => { buzz(); tReset(); });
    $$('#tModeSeg button').forEach((b) => b.addEventListener('click', () => {
      S.timerMode = b.dataset.tm; saveSettings(); buzz(); renderTimerMode(); tTick();
    }));
    $$('.stepper button').forEach((b) => b.addEventListener('click', () => {
      S.timerTarget = clamp(S.timerTarget + Number(b.dataset.step), 1, 240);
      fired.clear(); tSave(); saveSettings(); buzz(); tTick();
    }));
    $('#buzzNote').hidden = canVibrate;
    renderTimerMode();
    setInterval(tTick, 250);
    tTick();
  }
  function renderTimerMode() {
    $$('#tModeSeg button').forEach((b) => b.classList.toggle('on', b.dataset.tm === S.timerMode));
  }

  // ---------------------------------------------------------------- screen wake lock
  let wakeLock = null;
  async function keepAwake() {
    if (!S.wake || !('wakeLock' in navigator) || document.hidden) return;
    if (wakeLock && !wakeLock.released) return;
    try { wakeLock = await navigator.wakeLock.request('screen'); } catch (e) { /* not allowed right now */ }
  }
  function releaseWake() {
    if (wakeLock) { wakeLock.release().catch(() => {}); wakeLock = null; }
  }

  // ---------------------------------------------------------------- settings / mode
  function renderMode() {
    if (!state) return;
    $$('#modeSeg button').forEach((b) => b.classList.toggle('on', b.dataset.mode === state.mode));
    $('#modeHelp').textContent = state.mode === 'keys'
      ? 'Next / Back press Page Down / Page Up on the computer, like a USB clicker. Use this for Google Slides, PDFs, Canva, Keynote-style web decks and more.'
      : 'Full control of PowerPoint: slide pictures, notes, black screen, laser and pen. If PowerPoint is not open, Next / Back still work like a clicker.';
  }

  function applySettings() {
    $('#navbar').classList.toggle('lefty', !!S.lefty);
    $('#notes').style.fontSize = S.notesSize + 'px';
    $('#p-present').classList.toggle('notes-mode', !!S.bigNotes);
    $('#notesBox').classList.toggle('light', !!S.lightNotes);
    const big = $('#btnBigNotes');
    big.classList.toggle('on', !!S.bigNotes);
    big.setAttribute('aria-pressed', S.bigNotes ? 'true' : 'false');
    big.setAttribute('aria-label', S.bigNotes ? 'Show the slide picture again' : 'Make the notes fill the screen');
    big.querySelector('svg').innerHTML = S.bigNotes
      ? '<path d="M8 3h2v7H3V8h5zM14 3h2v5h5v2h-7zM3 14h7v7H8v-5H3zM14 14h7v2h-5v5h-2z"/>'
      : '<path d="M3 3h7v2H5v5H3zM14 3h7v7h-2V5h-5zM3 14h2v5h5v2H3zM19 14h2v7h-7v-2h5z"/>';
    $('#btnLightNotes').classList.toggle('on', !!S.lightNotes);
    $('#btnLightNotes').setAttribute('aria-pressed', S.lightNotes ? 'true' : 'false');
    $$('[data-set]').forEach((el) => {
      const k = el.dataset.set;
      if (el.type === 'checkbox') el.checked = !!S[k];
      else el.value = S[k];
    });
    const wn = $('#wakeNote');
    if (!('wakeLock' in navigator)) {
      wn.hidden = false;
      wn.textContent = "This phone doesn't let local web pages keep the screen on. Before you present, set Screen timeout (Android) or Auto-Lock (iPhone) to 10 minutes or more.";
    } else {
      wn.hidden = true;
    }
  }

  function setupSettings() {
    $$('[data-set]').forEach((el) => {
      el.addEventListener(el.type === 'range' ? 'input' : 'change', () => {
        const k = el.dataset.set;
        S[k] = el.type === 'checkbox' ? el.checked : Number(el.value);
        saveSettings();
        applySettings();
        if (k === 'wake') { if (S.wake) keepAwake(); else releaseWake(); }
        if (k === 'warn5' || k === 'warn1' || k === 'warn0') tTick();
        if (k === 'liveView') { dropLive(); if (state) { render(state); renderPointer(); } }
      });
    });
    $$('[data-notes]').forEach((b) => b.addEventListener('click', () => {
      S.notesSize = clamp(S.notesSize + Number(b.dataset.notes), 14, 48);
      saveSettings(); applySettings(); buzz();
    }));
    $('#btnBigNotes').addEventListener('click', () => {
      S.bigNotes = !S.bigNotes; saveSettings(); applySettings(); buzz();
      toast(S.bigNotes ? 'Big notes on. Tap the same button to see the slide again.' : 'Slide picture is back');
    });
    $('#btnLightNotes').addEventListener('click', () => {
      S.lightNotes = !S.lightNotes; saveSettings(); applySettings(); buzz();
    });
    $$('#modeSeg button').forEach((b) => b.addEventListener('click', async () => {
      buzz();
      try {
        const s = await apiJson('/api/mode', { method: 'POST', params: { m: b.dataset.mode } });
        clearImages();
        if (isState(s)) render(s); else if (s.error) toast(s.error);
      } catch (e) { toast("Couldn't reach your computer"); }
    }));
    $('#btnForget').addEventListener('click', () => {
      if (!confirm('Disconnect this phone? You will need the pairing code again.')) return;
      LS.del('key');
      KEY = '';
      needPairing();
    });
    applySettings();
  }

  // ---------------------------------------------------------------- pairing
  function needPairing() {
    paired = false;
    clearTimeout(pollT);
    $('#app').hidden = true;
    $('#pair').hidden = false;
    const inp = $('#pairCode');
    inp.value = '';
    setTimeout(() => inp.focus(), 50);
  }

  function startApp() {
    paired = true;
    $('#pair').hidden = true;
    $('#app').hidden = false;
    showTab(S.tab || 'present');
    poll();
  }

  function setupPairing() {
    const inp = $('#pairCode');
    inp.addEventListener('input', () => { inp.value = inp.value.replace(/\D/g, '').slice(0, 6); $('#pairErr').hidden = true; });
    $('#pairForm').addEventListener('submit', async (e) => {
      e.preventDefault();
      const code = inp.value.trim();
      const err = $('#pairErr');
      if (!/^\d{6}$/.test(code)) { err.hidden = false; err.textContent = 'The code has 6 digits.'; return; }
      KEY = code;
      try {
        const r = await fetch('/api/state', { headers: { 'X-Key': KEY }, cache: 'no-store' });
        if (r.status === 401) { err.hidden = false; err.textContent = "That code didn't match. Check the code in the Slide Remote window on your computer."; return; }
        if (r.status === 429) { err.hidden = false; err.textContent = 'Too many wrong codes. Wait a minute, then try again.'; return; }
        LS.set('key', KEY);
        startApp();
      } catch (ex) {
        err.hidden = false;
        err.textContent = "Can't reach your computer. Is Slide Remote running, and is this phone on the same Wi-Fi?";
      }
    });
  }

  // ---------------------------------------------------------------- wire up
  function setup() {
    $$('#tabs button').forEach((b) => b.addEventListener('click', () => { buzz(8); showTab(b.dataset.tab); }));

    $('#btnNext').addEventListener('click', () => cmd('next'));
    $('#btnPrev').addEventListener('click', () => cmd('prev'));
    $('#btnShow').addEventListener('click', (e) => cmd(e.currentTarget.dataset.c || 'start'));
    $('#btnHere').addEventListener('click', () => cmd('startHere'));
    $('#btnBlack').addEventListener('click', () => cmd('black'));
    $('#btnWhite').addEventListener('click', () => cmd('white'));
    $('#btnFirst').addEventListener('click', () => cmd('goto', { n: 1 }));
    $('#btnLast').addEventListener('click', () => cmd('goto', { n: state ? state.count : 1 }));
    $('#btnRefresh').addEventListener('click', async () => {
      await cmd('refresh');
      clearImages();
      slidesKey = null;
      if (state) render(state);
      loadSlides(true);
      toast('Slide pictures reloaded');
    });
    $('#gotoForm').addEventListener('submit', (e) => {
      e.preventDefault();
      const inp = $('#gotoNum');
      const n = parseInt(inp.value, 10);
      if (!state || !n || n < 1 || n > state.count) { toast('Pick a slide from 1 to ' + (state ? state.count : 1)); return; }
      inp.blur();
      inp.value = '';
      cmd('goto', { n });
    });

    addSwipe($('#stage'));
    addSwipe($('#notes'));
    setupPointer();
    setupPad();
    setupTimer();
    setupSettings();
    setupPairing();

    // Bluetooth keyboards / testing on a computer
    document.addEventListener('keydown', (e) => {
      if (!paired || e.target.tagName === 'INPUT') return;
      if (e.key === 'ArrowRight' || e.key === 'PageDown' || e.key === ' ') { e.preventDefault(); cmd('next'); }
      else if (e.key === 'ArrowLeft' || e.key === 'PageUp') { e.preventDefault(); cmd('prev'); }
      else if (e.key === 'b' || e.key === 'B') cmd('black');
      else if (e.key === 'w' || e.key === 'W') cmd('white');
    });

    document.addEventListener('visibilitychange', () => {
      if (!document.hidden) { keepAwake(); poll(); }
    });
    document.addEventListener('pointerdown', keepAwake, { passive: true });
    window.addEventListener('resize', () => { sizeInk(); });

    if (KEY) startApp(); else needPairing();
  }

  setup();
})();
