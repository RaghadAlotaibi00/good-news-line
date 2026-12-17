// Small client for the Supabase REST API (no library needed).
window.GN_API = (() => {
  const c = window.GN_CONFIG || {};
  const ready = !!(c.url && c.key);
  const base = (c.url || '').replace(/\/$/, '');
  async function call(path, { method = 'POST', body, token, prefer } = {}) {
    // New publishable keys (sb_publishable_...) go only in apikey; a Bearer header is sent only with a signed-in user's token.
    const h = { apikey: c.key, 'Content-Type': 'application/json' };
    if (token) h.Authorization = 'Bearer ' + token;
    if (prefer) h.Prefer = prefer;
    const r = await fetch(base + path, { method, headers: h, body: body === undefined ? undefined : JSON.stringify(body) });
    const txt = await r.text();
    let data = null; try { data = txt ? JSON.parse(txt) : null } catch (e) { data = txt }
    if (!r.ok) { const err = new Error((data && (data.message || data.error_description || data.msg)) || ('HTTP ' + r.status)); err.status = r.status; throw err }
    return data;
  }
  const rpc = (name, body, token) => call('/rest/v1/rpc/' + name, { body: body || {}, token });
  return {
    ready,
    send: row => call('/rest/v1/news', { body: row, prefer: 'return=minimal' }),
    randomCall: exclude => rpc('random_call', { p_exclude: exclude }).then(r => r && r[0] || null),
    callsFor: (name, exclude) => rpc('calls_for', { p_name: name, p_exclude: exclude }),
    stats: () => rpc('stats'),
    report: id => rpc('report_news', { p_id: id }),
    // admin
    login: (email, password) => call('/auth/v1/token?grant_type=password', { body: { email, password } }),
    isAdmin: token => rpc('is_admin', {}, token),
    list: (token, q) => call('/rest/v1/news?select=*&order=created_at.desc&limit=300' + (q || ''), { method: 'GET', token }),
    update: (token, id, patch) => call('/rest/v1/news?id=eq.' + encodeURIComponent(id), { method: 'PATCH', body: patch, token, prefer: 'return=minimal' }),
    remove: (token, id) => call('/rest/v1/news?id=eq.' + encodeURIComponent(id), { method: 'DELETE', token, prefer: 'return=minimal' }),
    words: token => call('/rest/v1/bad_words?select=word&order=word', { method: 'GET', token }),
    addWord: (token, word) => call('/rest/v1/bad_words', { body: { word }, token, prefer: 'return=minimal,resolution=ignore-duplicates' }),
    delWord: (token, word) => call('/rest/v1/bad_words?word=eq.' + encodeURIComponent(word), { method: 'DELETE', token, prefer: 'return=minimal' })
  };
})();
