'use strict';
// OnSite phone app. Talks only to the server it was loaded from.

const $ = (id) => document.getElementById(id);
const state = {
  token: localStorage.getItem('token'),
  me: null,
  channelId: localStorage.getItem('channelId'),
  messages: new Map(),      // channelId -> array of messages
  info: null,
  events: null,
  addingChannel: false,
  // Invite code from a channel's QR code / link (?join=...).
  invite: new URLSearchParams(location.search).get('join'),
};

// Make "Add to Home Screen" keep the invite: iPhone gives Home Screen apps their
// own storage, so the invite has to travel in the app's start address.
if (state.invite && /^[A-Za-z0-9_-]{12,64}$/.test(state.invite)) {
  document.getElementById('manifest-link').href = '/api/manifest?join=' + encodeURIComponent(state.invite);
} else {
  state.invite = null;
}

const isIOS = /iPad|iPhone|iPod/.test(navigator.userAgent) ||
  (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
const isStandalone = window.matchMedia('(display-mode: standalone)').matches || navigator.standalone === true;

// ---------- API ----------
async function api(path, options = {}) {
  const headers = { 'Content-Type': 'application/json' };
  if (state.token) headers.Authorization = 'Bearer ' + state.token;
  let res;
  try {
    res = await fetch('/api/' + path, { ...options, headers });
  } catch (e) {
    $('offline-banner').classList.remove('hidden');
    throw new Error("Can't reach the server.");
  }
  $('offline-banner').classList.add('hidden');
  const data = await res.json().catch(() => ({}));
  if (res.status === 401) { signedOut(); throw new Error(data.error || 'Please join again.'); }
  if (!res.ok) throw new Error(data.error || 'Something went wrong.');
  return data;
}

// ---------- screens ----------
function show(id) {
  for (const s of ['install', 'join', 'main']) $(s).classList.toggle('hidden', s !== id);
}

function signedOut() {
  localStorage.removeItem('token');
  localStorage.removeItem('pushEndpoint');
  state.token = null; state.me = null;
  if (state.events) { state.events.close(); state.events = null; }
  showJoin(false);
}

function showJoin(adding) {
  state.addingChannel = adding;
  const invited = !!state.invite && !adding;
  $('join-error').textContent = '';
  $('join-password').value = '';
  $('name-label').classList.toggle('hidden', adding);
  $('password-label').classList.toggle('hidden', invited);
  $('join-cancel').classList.toggle('hidden', !adding);
  $('join-intro').textContent = invited
    ? "You've been invited. Enter your name to join."
    : adding
      ? 'Enter the password for the channel you want to add.'
      : 'Enter your name and the channel password you were given.';
  show('join');
  (adding ? $('join-password') : $('join-name')).focus();
  loadOpenChannels(adding);
}

// Open channels need no password; list them as buttons on the join screen.
async function loadOpenChannels(adding) {
  const box = $('open-channels'), list = $('open-list');
  list.replaceChildren();
  box.classList.add('hidden');
  if (state.invite && !adding) return;
  let open;
  try { open = await (await fetch('/api/open-channels')).json(); } catch { return; }
  if (!Array.isArray(open)) return;
  const joined = new Set((state.me?.channels || []).map(c => c.id));
  for (const c of open) {
    if (adding && joined.has(c.id)) continue;
    const b = document.createElement('button');
    b.type = 'button';
    b.textContent = c.name;
    b.addEventListener('click', () => joinChannel({ open: c.id }, b));
    list.append(b);
  }
  box.classList.toggle('hidden', !list.children.length);
}

function clearInvite() {
  state.invite = null;
  const params = new URLSearchParams(location.search);
  if (params.has('join')) { params.delete('join'); history.replaceState(null, '', '/' + (params.toString() ? '?' + params : '')); }
}

// ---------- start ----------
async function start() {
  if ('serviceWorker' in navigator) {
    navigator.serviceWorker.register('/sw.js').catch(() => {});
  }
  try {
    state.info = await (await fetch('/api/info')).json();
    for (const el of document.querySelectorAll('.org-name')) el.textContent = state.info.organizationName;
    document.title = state.info.organizationName;
  } catch {}

  if (isIOS && !isStandalone && !localStorage.getItem('skipInstall')) {
    $('install-invited').classList.toggle('hidden', !state.invite);
    show('install'); return;
  }
  if (!state.token) { showJoin(false); return; }
  if (state.invite) {
    // Already signed in: just add the invited channel.
    try {
      const data = await api('join', { method: 'POST', body: JSON.stringify({ name: '', invite: state.invite }) });
      state.channelId = data.joinedChannel.id;
    } catch (e) { alert(e.message); }
    clearInvite();
  }
  await enterMain();
}

async function enterMain() {
  try {
    state.me = await api('me');
  } catch (e) {
    if (!state.token) return; // signed out
    show('main'); renderEmpty(e.message); return;
  }
  const params = new URLSearchParams(location.search);
  if (params.get('c')) { state.channelId = params.get('c'); history.replaceState(null, '', '/'); }
  if (!state.me.channels.some(c => c.id === state.channelId)) state.channelId = state.me.channels[0]?.id || null;
  renderChannels();
  show('main');
  updateNotifyBanner();
  connectEvents();
  await loadMessages();
}

// ---------- channels ----------
function renderChannels() {
  const sel = $('channel-select');
  sel.replaceChildren();
  for (const c of state.me.channels) {
    const o = document.createElement('option');
    o.value = c.id; o.textContent = c.name;
    sel.append(o);
  }
  if (state.channelId) sel.value = state.channelId;
  const current = currentChannel();
  $('composer').classList.toggle('hidden', !current || !current.canPost);
  $('readonly-note').classList.toggle('hidden', !current || current.canPost);
  if (state.channelId) localStorage.setItem('channelId', state.channelId);
}

function currentChannel() { return state.me?.channels.find(c => c.id === state.channelId); }

$('channel-select').addEventListener('change', async (e) => {
  state.channelId = e.target.value;
  renderChannels();
  await loadMessages();
});

// ---------- messages ----------
async function loadMessages() {
  if (!state.channelId) { renderEmpty('You are not in any channels yet. Use the menu to join one.'); return; }
  const id = state.channelId;
  const list = state.messages.get(id) || [];
  const since = list.length ? '?since=' + list[list.length - 1].sentAt : '';
  try {
    const data = await api(`channels/${encodeURIComponent(id)}/messages${since}`);
    addMessages(id, data.messages);
  } catch (e) {
    if (!list.length) renderEmpty(e.message);
    return;
  }
  renderMessages();
}

function addMessages(channelId, incoming) {
  const list = state.messages.get(channelId) || [];
  const seen = new Set(list.map(m => m.id));
  for (const m of incoming) if (!seen.has(m.id)) { list.push(m); seen.add(m.id); }
  list.sort((a, b) => a.sentAt - b.sentAt);
  state.messages.set(channelId, list);
}

function renderEmpty(text) {
  const box = $('messages');
  const p = document.createElement('p');
  p.className = 'empty'; p.textContent = text;
  box.replaceChildren(p);
}

function renderMessages() {
  const box = $('messages');
  const list = state.messages.get(state.channelId) || [];
  if (!list.length) { renderEmpty('No messages yet.'); return; }
  const atBottom = box.scrollHeight - box.scrollTop - box.clientHeight < 80;
  const frag = document.createDocumentFragment();
  let lastDay = '';
  for (const m of list) {
    const d = new Date(m.sentAt);
    const day = d.toLocaleDateString(undefined, { weekday: 'long', month: 'short', day: 'numeric' });
    if (day !== lastDay) {
      const el = document.createElement('div'); el.className = 'day'; el.textContent = day; frag.append(el); lastDay = day;
    }
    const el = document.createElement('div');
    el.className = 'msg' + (m.memberID === state.me.id ? ' mine' : '') + (m.fromAdmin ? ' admin' : '');
    const meta = document.createElement('div');
    meta.className = 'meta';
    meta.textContent = `${m.authorName} · ${d.toLocaleTimeString(undefined, { hour: 'numeric', minute: '2-digit' })}`;
    const body = document.createElement('div');
    body.textContent = m.text;
    el.append(meta, body);
    frag.append(el);
  }
  box.replaceChildren(frag);
  if (atBottom || !renderMessages.done) box.scrollTop = box.scrollHeight;
  renderMessages.done = true;
}

$('composer').addEventListener('submit', async (e) => {
  e.preventDefault();
  const ta = $('composer-text');
  const text = ta.value.trim();
  if (!text || !state.channelId) return;
  ta.disabled = true;
  try {
    const msg = await api(`channels/${encodeURIComponent(state.channelId)}/messages`, {
      method: 'POST', body: JSON.stringify({ text }),
    });
    ta.value = ''; autosize();
    addMessages(state.channelId, [msg]);
    renderMessages.done = false;
    renderMessages();
  } catch (err) {
    alert(err.message);
  } finally {
    ta.disabled = false; ta.focus();
  }
});

function autosize() {
  const ta = $('composer-text');
  ta.style.height = 'auto';
  ta.style.height = Math.min(ta.scrollHeight, 140) + 'px';
}
$('composer-text').addEventListener('input', autosize);
$('composer-text').addEventListener('keydown', (e) => {
  if (e.key === 'Enter' && !e.shiftKey && !isIOS && !/Android/.test(navigator.userAgent)) {
    e.preventDefault(); $('composer').requestSubmit();
  }
});

// Reloads channels and permissions, e.g. after being allowed to post.
async function refreshMe() {
  let me;
  try { me = await api('me'); } catch { return; }
  state.me = me;
  if (!me.channels.some(c => c.id === state.channelId)) {
    state.channelId = me.channels[0]?.id || null;
    renderChannels();
    await loadMessages();
    return;
  }
  renderChannels();
}

// ---------- live updates ----------
function connectEvents() {
  if (state.events) state.events.close();
  if (!state.token) return;
  const es = new EventSource('/api/events?token=' + encodeURIComponent(state.token));
  es.addEventListener('message', (e) => {
    let m; try { m = JSON.parse(e.data); } catch { return; }
    addMessages(m.channelID, [m]);
    if (m.channelID === state.channelId) renderMessages();
  });
  // A channel was cleared, or one message was deleted.
  es.addEventListener('cleared', (e) => {
    let d; try { d = JSON.parse(e.data); } catch { return; }
    state.messages.set(d.channelID, []);
    if (d.channelID === state.channelId) renderMessages();
  });
  es.addEventListener('deleted', (e) => {
    let d; try { d = JSON.parse(e.data); } catch { return; }
    const list = state.messages.get(d.channelID);
    if (list) state.messages.set(d.channelID, list.filter(m => m.id !== d.id));
    if (d.channelID === state.channelId) renderMessages();
  });
  // Sent when the Mac changes this person's channels or permissions.
  es.addEventListener('me', () => { refreshMe(); });
  es.onerror = () => { /* EventSource reconnects by itself */ };
  state.events = es;
}

document.addEventListener('visibilitychange', () => {
  if (document.visibilityState === 'visible' && state.me) {
    if (!state.events || state.events.readyState === EventSource.CLOSED) connectEvents();
    // Pick up changes made on the Mac while the app was in the background,
    // and report whether notifications are still allowed on this phone.
    refreshMe();
    updateNotifyBanner();
    loadMessages();
  }
});

// ---------- join ----------
$('join-form').addEventListener('submit', (e) => {
  e.preventDefault();
  const invite = state.addingChannel ? null : state.invite;
  const password = $('join-password').value;
  if (!invite && !password) { $('join-error').textContent = 'Please enter the channel password.'; return; }
  joinChannel(invite ? { invite } : { password }, e.submitter || e.target.querySelector('button[type=submit]'));
});

// how: { invite }, { password } or { open: channelId }.
async function joinChannel(how, btn) {
  $('join-error').textContent = '';
  const name = $('join-name').value.trim();
  if (!state.addingChannel && !name) { $('join-error').textContent = 'Please enter your name.'; $('join-name').focus(); return; }
  // Ask for notifications right away, while this tap still counts as the user's action (needed on iPhone).
  const permission = (!state.addingChannel && pushSupported() && Notification.permission === 'default')
    ? Notification.requestPermission().catch(() => 'default') : null;
  btn.disabled = true;
  try {
    const body = { name, ...how };
    const data = await api('join', { method: 'POST', body: JSON.stringify(body) });
    if (data.token) { state.token = data.token; localStorage.setItem('token', data.token); }
    state.channelId = data.joinedChannel.id;
    clearInvite();
    if (permission && (await permission) === 'granted') await subscribeForPush().catch(() => {});
    await enterMain();
  } catch (err) {
    $('join-error').textContent = err.message;
  } finally {
    btn.disabled = false;
  }
}
$('join-cancel').addEventListener('click', () => show('main'));
$('install-skip').addEventListener('click', () => {
  localStorage.setItem('skipInstall', '1');
  state.token ? enterMain() : showJoin(false);
});

// ---------- notifications ----------
function pushSupported() {
  return 'serviceWorker' in navigator && 'PushManager' in window && 'Notification' in window;
}

// Also tells the server whether this phone can still get notifications,
// so the Mac shows the right on/off status.
async function updateNotifyBanner() {
  let show = false;
  let sub = null;
  if (pushSupported() && state.info?.vapidPublicKey) {
    const turnedOff = localStorage.getItem('notifyOff') === '1';  // chosen in the menu
    if (Notification.permission === 'default') show = !turnedOff;
    else if (Notification.permission === 'granted') {
      try {
        const reg = await navigator.serviceWorker.ready;
        sub = await reg.pushManager.getSubscription();
        // Make sure the server has this device's subscription (it may have been removed).
        if (sub) await sendSubscription(sub); else show = !turnedOff;
      } catch {}
    }
  }
  // Notifications were turned off on this phone: drop the old subscription on the server.
  const old = localStorage.getItem('pushEndpoint');
  if (old && (!sub || sub.endpoint !== old)) {
    try {
      await api('push/unsubscribe', { method: 'POST', body: JSON.stringify({ endpoint: old }) });
      if (!sub) localStorage.removeItem('pushEndpoint');
    } catch {}
  }
  $('notify-banner').classList.toggle('hidden', !show);
}

function base64UrlToBytes(s) {
  const pad = '='.repeat((4 - (s.length % 4)) % 4);
  const b = atob((s + pad).replace(/-/g, '+').replace(/_/g, '/'));
  return Uint8Array.from(b, c => c.charCodeAt(0));
}

async function sendSubscription(sub) {
  const j = sub.toJSON();
  await api('push/subscribe', { method: 'POST', body: JSON.stringify({ endpoint: j.endpoint, keys: j.keys }) });
  localStorage.setItem('pushEndpoint', j.endpoint);
}

async function subscribeForPush() {
  const reg = await navigator.serviceWorker.ready;
  let sub = await reg.pushManager.getSubscription();
  if (!sub) {
    sub = await reg.pushManager.subscribe({
      userVisibleOnly: true,
      applicationServerKey: base64UrlToBytes(state.info.vapidPublicKey),
    });
  }
  await sendSubscription(sub);
  localStorage.removeItem('notifyOff');
}

$('notify-enable').addEventListener('click', async () => {
  try {
    // Must run directly from the tap on iPhone.
    const permission = await Notification.requestPermission();
    if (permission !== 'granted') {
      alert('Notifications are turned off. You can turn them on in Settings > Notifications.');
      return;
    }
    await subscribeForPush();
    localStorage.removeItem('notifyOff');
    $('notify-banner').classList.add('hidden');
  } catch (err) {
    alert('Could not turn on notifications: ' + err.message);
  }
});

// ---------- menu ----------
async function currentSubscription() {
  if (!pushSupported() || Notification.permission !== 'granted') return null;
  try { return await (await navigator.serviceWorker.ready).pushManager.getSubscription(); } catch { return null; }
}

async function updateNotifyMenu() {
  const b = $('menu-notify');
  b.classList.toggle('hidden', !pushSupported() || !state.info?.vapidPublicKey);
  b.textContent = (await currentSubscription()) ? 'Turn off notifications' : 'Turn on notifications';
}

$('menu-notify').addEventListener('click', async () => {
  const status = $('menu-status');
  const sub = await currentSubscription();
  try {
    if (sub) {
      const endpoint = sub.endpoint;
      await sub.unsubscribe();
      localStorage.setItem('notifyOff', '1');
      localStorage.removeItem('pushEndpoint');
      await api('push/unsubscribe', { method: 'POST', body: JSON.stringify({ endpoint }) }).catch(() => {});
      status.textContent = 'Notifications are off on this phone.';
    } else {
      // Must run directly from the tap on iPhone.
      const permission = await Notification.requestPermission();
      if (permission !== 'granted') {
        status.textContent = 'Notifications are blocked. Turn them on in your phone\'s Settings › Notifications, then try again.';
        return;
      }
      await subscribeForPush();
      localStorage.removeItem('notifyOff');
      status.textContent = 'Notifications are on.';
    }
  } catch (err) {
    status.textContent = 'Could not change notifications: ' + err.message;
  }
  $('notify-banner').classList.add('hidden');
  updateNotifyMenu();
});

$('menu-button').addEventListener('click', () => {
  $('menu-who').textContent = `Signed in as ${state.me?.name || ''}`;
  $('menu-status').textContent = '';
  updateNotifyMenu();
  $('menu-leave').classList.toggle('hidden', !state.channelId);
  $('menu-clear').classList.toggle('hidden', !currentChannel()?.canClear);
  $('menu').showModal();
});
$('menu-add').addEventListener('click', () => { $('menu').close(); showJoin(true); });
$('menu-rename').addEventListener('click', async () => {
  const name = prompt('Your name', state.me.name);
  if (!name || !name.trim()) return;
  try { state.me = await api('me', { method: 'PATCH', body: JSON.stringify({ name }) }); $('menu-who').textContent = `Signed in as ${state.me.name}`; }
  catch (e) { $('menu-status').textContent = e.message; }
});
$('menu-test').addEventListener('click', async () => {
  $('menu-status').textContent = 'Sending…';
  try { const r = await api('push/test', { method: 'POST' }); $('menu-status').textContent = r.message; }
  catch (e) { $('menu-status').textContent = e.message; }
});
$('menu-clear').addEventListener('click', async () => {
  const c = currentChannel();
  if (!c || !confirm(`Delete every message in "${c.name}" for everyone? This can't be undone.`)) return;
  try {
    await api(`channels/${encodeURIComponent(c.id)}/clear`, { method: 'POST' });
    state.messages.set(c.id, []);
    $('menu').close();
    renderMessages();
  } catch (e) { $('menu-status').textContent = e.message; }
});

$('menu-leave').addEventListener('click', async () => {
  const c = currentChannel();
  if (!c || !confirm(`Leave "${c.name}"? You'll need its password to rejoin.`)) return;
  try {
    state.me = await api(`channels/${encodeURIComponent(c.id)}/leave`, { method: 'POST' });
    state.messages.delete(c.id);
    state.channelId = state.me.channels[0]?.id || null;
    $('menu').close();
    renderChannels(); await loadMessages();
  } catch (e) { $('menu-status').textContent = e.message; }
});

start();
