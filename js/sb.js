// Minimal Supabase client for 2Raw (REST, Auth and Storage over fetch, no library needed).
(function () {
  const C = window.SUPA_CONFIG;
  if (!C || !C.url || !C.key) return;
  const SK = '2raw-sb-session';
  let session = null;
  try { session = JSON.parse(localStorage.getItem(SK) || 'null'); } catch (e) {}
  const save = s => { session = s; try { s ? localStorage.setItem(SK, JSON.stringify(s)) : localStorage.removeItem(SK); } catch (e) {} };
  const setSession = s => { if (s && s.access_token) { s.expires_at = s.expires_at || Math.floor(Date.now() / 1000) + (s.expires_in || 3600); save(s); } };
  let refreshing = null;

  async function call(path, opts = {}) {
    const { method = 'GET', body, headers = {}, auth = true, keepalive = false } = opts;
    if (auth && session) await refresh();
    const h = { apikey: C.key, ...headers };
    if (auth && session && session.access_token) h.Authorization = 'Bearer ' + session.access_token;
    let payload = body;
    if (body !== undefined && !(body instanceof Blob)) { h['Content-Type'] = 'application/json'; payload = JSON.stringify(body); }
    const r = await fetch(C.url + path, { method, headers: h, body: payload, keepalive });
    const txt = await r.text();
    let data = null;
    try { data = txt ? JSON.parse(txt) : null; } catch (e) { data = txt; }
    if (!r.ok) {
      const msg = (data && (data.msg || data.message || data.error_description || data.error)) || ('Request failed (' + r.status + ')');
      const err = new Error(msg); err.status = r.status; err.data = data;
      if (r.status === 401 && auth && session) save(null);
      throw err;
    }
    return data;
  }
  async function refresh() {
    if (!session || !session.refresh_token || Date.now() / 1000 < (session.expires_at || 0) - 60) return;
    if (!refreshing) refreshing = call('/auth/v1/token?grant_type=refresh_token', { method: 'POST', body: { refresh_token: session.refresh_token }, auth: false })
      .then(setSession).catch(() => save(null)).finally(() => { refreshing = null; });
    await refreshing;
  }
  const enc = encodeURIComponent;
  const publicUrl = p => `${C.url}/storage/v1/object/public/${C.bucket}/${p}`;

  window.SB = {
    url: C.url,
    get session() { return session; },
    get email() { return session && session.user ? session.user.email : ''; },
    async signIn(email, password) { const s = await call('/auth/v1/token?grant_type=password', { method: 'POST', body: { email, password }, auth: false }); setSession(s); return s; },
    async signUp(email, password, redirect, data) { const r = await call('/auth/v1/signup' + (redirect ? '?redirect_to=' + enc(redirect) : ''), { method: 'POST', body: data ? { email, password, data } : { email, password }, auth: false }); if (r && r.access_token) setSession(r); return r; },
    recover(email, redirect) { return call('/auth/v1/recover' + (redirect ? '?redirect_to=' + enc(redirect) : ''), { method: 'POST', body: { email }, auth: false }); },
    updatePassword(password) { return call('/auth/v1/user', { method: 'PUT', body: { password } }); },
    async signOut() { try { await call('/auth/v1/logout', { method: 'POST' }); } catch (e) {} save(null); },
    async user() { const u = await call('/auth/v1/user'); if (session) { session.user = u; save(session); } return u; },
    // Reads the tokens Supabase puts in the address after an email link (sign-up confirmation or password reset).
    fromLink() {
      const h = new URLSearchParams(location.hash.replace(/^#/, ''));
      if (h.get('error_description')) { history.replaceState(null, '', location.pathname); return { error: h.get('error_description') }; }
      if (!h.get('access_token')) return null;
      setSession({ access_token: h.get('access_token'), refresh_token: h.get('refresh_token'), expires_in: +h.get('expires_in') || 3600, expires_at: +h.get('expires_at') || 0 });
      history.replaceState(null, '', location.pathname);
      return { type: h.get('type') || 'signin' };
    },
    select(table, query = '') { return call(`/rest/v1/${table}?${query}`); },
    upsert(table, row) { return call(`/rest/v1/${table}`, { method: 'POST', body: row, headers: { Prefer: 'resolution=merge-duplicates,return=minimal' } }); },
    insert(table, row, auth = true, keepalive = false) { return call(`/rest/v1/${table}`, { method: 'POST', body: row, headers: { Prefer: 'return=minimal' }, auth, keepalive }); },
    remove(table, match) { return call(`/rest/v1/${table}?${match}`, { method: 'DELETE' }); },
    rpc(fn, args = {}, auth = true, keepalive = false) { return call(`/rest/v1/rpc/${fn}`, { method: 'POST', body: args, auth, keepalive }); },
    async upload(path, file) {
      await call(`/storage/v1/object/${C.bucket}/${path}`, { method: 'POST', body: file, headers: { 'Content-Type': file.type || 'application/octet-stream', 'x-upsert': 'true', 'cache-control': '31536000' } });
      return publicUrl(path);
    },
    publicUrl,
    // Only files in this project's public media folder are accepted as pictures or audio from the database.
    isMediaUrl: s => typeof s === 'string' && s.startsWith(`${C.url}/storage/v1/object/public/${C.bucket}/`) && !/["'<>\s]/.test(s)
  };
})();
