/* Admin: view and delete a user's notifications */
(function () {
  const byId = id => document.getElementById(id);
  const overlay = byId('notif-admin-overlay');
  if (!overlay) return;

  let openUserId = null;

  function toast(message, type) {
    if (typeof showToast === 'function') showToast(message, type);
  }

  function textBlock(text, style) {
    const el = document.createElement('div');
    el.style.cssText = style;
    el.textContent = text;
    return el;
  }

  function showMessage(text) {
    byId('notif-admin-list').replaceChildren(textBlock(text, 'text-align:center;color:var(--muted2);padding:1.5rem'));
  }

  function buildRow(n) {
    const row = document.createElement('div');
    row.style.cssText = 'display:flex;gap:0.75rem;align-items:flex-start;padding:0.875rem 1rem;border-bottom:1px solid var(--border2)';

    const body = document.createElement('div');
    body.style.cssText = 'flex:1;min-width:0;overflow-wrap:anywhere';
    const meta = `${new Date(n.createdAt).toLocaleString('en-US')} · ${n.read ? 'read' : 'unread'}`;
    body.append(
      textBlock(n.title, 'font-size:0.875rem;font-weight:600'),
      textBlock(n.message, 'font-size:0.8125rem;color:var(--muted2);margin-top:0.2rem'),
      textBlock(meta, 'font-size:0.75rem;color:var(--muted2);margin-top:0.35rem'),
    );

    const del = document.createElement('button');
    del.type = 'button';
    del.className = 'btn btn-danger btn-sm';
    del.textContent = '×';
    del.setAttribute('aria-label', 'Delete notification');
    del.addEventListener('click', () => {
      del.disabled = true;
      remove(VaultStore.deleteNotification(n.id));
    });

    row.append(body, del);
    return row;
  }

  async function refresh() {
    const userId = openUserId;
    const res = await VaultStore.adminListNotifications(userId);
    if (userId !== openUserId) return; // modal closed or switched while loading
    const list = res.ok ? res.notifications : [];
    byId('notif-admin-clear').disabled = !list.length;
    if (!res.ok) return showMessage(res.error);
    if (!list.length) return showMessage('No notifications for this user.');
    byId('notif-admin-list').replaceChildren(...list.map(buildRow));
  }

  async function remove(request) {
    const res = await request;
    if (res.ok) toast(`Deleted ${res.deleted} notification${res.deleted === 1 ? '' : 's'}.`, 'success');
    else toast(res.error, 'error');
    await refresh();
  }

  function close() {
    openUserId = null;
    overlay.style.display = 'none';
    overlay.setAttribute('aria-hidden', 'true');
  }

  window.openNotifModal = function (id) {
    const user = window.usersData?.find(x => String(x.id) === String(id));
    if (!user) return;
    openUserId = id;
    byId('notif-admin-user').textContent = `${user.name} · ${user.email}`;
    byId('notif-admin-clear').disabled = true;
    showMessage('Loading…');
    overlay.style.display = 'flex';
    overlay.removeAttribute('aria-hidden');
    refresh();
  };

  byId('notif-admin-close').addEventListener('click', close);
  byId('notif-admin-cancel').addEventListener('click', close);
  overlay.addEventListener('click', e => { if (e.target === overlay) close(); });
  byId('notif-admin-clear').addEventListener('click', () => {
    if (!confirm('Delete all notifications for this user? This cannot be undone.')) return;
    byId('notif-admin-clear').disabled = true;
    remove(VaultStore.clearNotifications(openUserId));
  });
})();
