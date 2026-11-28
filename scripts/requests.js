/* ============================================================
   requests.js — private clubs work like a private Instagram account.
   Non-members see a private club only as its name + school (a "locked" stub
   from private_club_stubs() / club_preview()), with Request to join.
   The President answers in Members & roles → Requests (Accept adds
   them as a Member; Delete voids it, and they may ask again). A red
   dot marks requests the President hasn't looked at yet (cleared when
   the Requests tab is opened; remembered per browser).
   Server rules: supabase/join_requests_2026_11.sql. Loaded after editors.js.
   ============================================================ */
var _myJoinReqs = {};      // clubId -> true: my pending requests
var _clubJoinReqs = {};    // clubId -> [{ id, member_id, name, created_at }] (President only)

/* A private club I'm not in: all I get is its name. */
function isLockedClub(c) { return !!(c && c.locked); }
function hasRequested(clubId) { return !!_myJoinReqs[clubId] && !isClubMember(getClub(clubId) || {}); }

/* ---------- The person asking ---------- */
function loadMyJoinRequests(cb) {
  var done = function () { if (typeof cb === 'function') cb(); };
  if (!currentUser || !currentUser.memberId || typeof sbRest !== 'function') { _myJoinReqs = {}; return done(); }
  sbRest('club_join_requests?member_id=eq.' + encodeURIComponent(currentUser.memberId) + '&select=club_id').then(function (rows) {
    _myJoinReqs = {}; (rows || []).forEach(function (r) { _myJoinReqs[r.club_id] = true; });
    done();
  }).catch(done);
}
/* Request to join, or cancel a pending request (tapping "Requested"). */
function toggleJoinRequest(clubId) {
  if (!currentUser) { pendingAuthAction = function () { toggleJoinRequest(clubId); }; openAuth('login'); return; }
  var club = getClub(clubId); if (!club || isClubMember(club)) return _afterRequestChange();
  if (isBanned(club)) return toast('You have been banned from this club and cannot rejoin.');
  if (hasRequested(clubId)) {
    sbRest('club_join_requests?club_id=eq.' + encodeURIComponent(clubId) + '&member_id=eq.' + encodeURIComponent(currentUser.memberId),
      { method: 'DELETE', headers: { Prefer: 'return=minimal' } })
      .then(function () { delete _myJoinReqs[clubId]; _afterRequestChange(); toast('Request canceled.'); })
      .catch(function (ex) { toast(ex.message); });
    return;
  }
  sbRest('club_join_requests', { method: 'POST', headers: { Prefer: 'return=minimal' }, body: JSON.stringify({ club_id: clubId, member_id: currentUser.memberId }) })
    .then(function () { _myJoinReqs[clubId] = true; _afterRequestChange(); toast('Request sent.'); })
    .catch(function (ex) {
      if (/duplicate|unique/i.test(ex.message || '')) { _myJoinReqs[clubId] = true; _afterRequestChange(); return toast('Request sent.'); }
      toast(ex.message);
    });
}
function _afterRequestChange() {
  if (typeof applyFilters === 'function') applyFilters();
  if (typeof refreshClubModalState === 'function') refreshClubModalState();
}
function joinRequestButton(club, extraClass) {
  var req = hasRequested(club.id);
  return '<button class="btn ' + (req ? 'ghost' : 'join') + (extraClass ? ' ' + extraClass : '') + '"' +
    (req ? ' title="Cancel request"' : '') + ' onclick="event.stopPropagation(); toggleJoinRequest(\'' + club.id + '\')">' +
    (req ? 'Requested' : 'Request to join') + '</button>';
}

/* ---------- What a non-member sees ---------- */
function lockedCardHTML(club) {
  return '<article class="card locked-card">' +
    '<div class="card-cover locked-cover" onclick="openClub(\'' + club.id + '\')">' + cardDoodles(club.id) +
      '<span class="locked-mark">' + svgIcon('lock', 30) + '</span>' +
      '<button class="card-share" title="' + escAttr(t('share_club')) + '" onclick="event.stopPropagation(); openShare(\'' + club.id + '\')">' + (typeof ICON_SHARE !== 'undefined' ? ICON_SHARE : '') + '</button>' +
      '<button class="card-flag" title="Report this club" onclick="event.stopPropagation(); openReport(\'club\',\'' + club.id + '\',\'' + jsArg(club.name) + '\')">' + (typeof ICON_FLAG !== 'undefined' ? ICON_FLAG : '') + '</button></div>' +
    '<div class="card-body">' +
      '<div class="card-title" onclick="openClub(\'' + club.id + '\')"><h3>' + escHtml(club.name) + '</h3></div>' +
      (club.school ? '<div class="card-meta">' + escHtml(club.school) + '</div>' : '') +
      '<p class="card-desc locked-line">' + svgIcon('lock', 14) + '<span>This club is private.</span></p>' +
      '<div class="chips">' + recruitBadge('Private') + '</div>' +
      '<div class="card-foot">' + joinRequestButton(club) +
        '<button class="btn primary" onclick="openClub(\'' + club.id + '\')">' + t('card_view') + '</button></div>' +
    '</div></article>';
}
function renderLockedClub(club) {
  $('clubBody').innerHTML =
    '<div class="biz-slideshow is-paper locked-hero" id="clubSlideshow">' +
      '<div class="biz-slide active paper-slide">' + doodleLayer('banner') + '</div><div class="biz-slide-scrim"></div>' +
      '<button class="banner-back" onclick="backFromClub()">‹ Back</button>' +
      '<div class="biz-hero-info container"><div class="name-row"><h1>' + escHtml(club.name) + '</h1>' +
        '<button class="name-ico share" title="' + escAttr(t('share_club')) + '" onclick="openShare(\'' + club.id + '\')">' + ICON_SHARE + '</button>' +
        '<button class="name-ico flag" title="Report this club" onclick="openReport(\'club\',\'' + club.id + '\',\'' + jsArg(club.name) + '\')">' + (typeof ICON_FLAG !== 'undefined' ? ICON_FLAG : '') + '</button></div>' +
        '<div class="biz-tagline">' + (club.school ? '<span class="biz-cuisines">' + escHtml(club.school) + '</span>' : '') + recruitBadge('Private') + '</div></div></div>' +
    '<div class="biz-wrap"><div class="locked-club">' +
      '<div class="locked-ico">' + svgIcon('lock', 34) + '</div>' +
      '<h2>This club is private</h2>' +
      '<p>Only members can see its details, members, chat and reviews. Send a request, and the club’s President will review it.</p>' +
      joinRequestButton(club, 'lg') +
    '</div></div>';
}

/* ---------- The President's side ---------- */
function loadClubJoinRequests(clubId, cb) {
  var done = function () { if (typeof cb === 'function') cb(); };
  var c = getClub(clubId);
  if (!c || !ownerOf(c) || c.recruitment !== 'Private' || typeof sbRest !== 'function') return done();
  sbRest('club_join_requests?club_id=eq.' + encodeURIComponent(clubId) + '&select=id,member_id,name,created_at&order=created_at.asc').then(function (rows) {
    _clubJoinReqs[clubId] = rows || []; done();
  }).catch(done);
}
function _jrSeenKey(clubId) { return 'sch_jr_seen:' + (currentUser ? currentUser.memberId : '') + ':' + clubId; }
/* Any request newer than the last time I opened the Requests tab? */
function hasUnseenRequests(clubId) {
  var c = getClub(clubId), list = _clubJoinReqs[clubId] || [];
  if (!c || c.recruitment !== 'Private' || !list.length) return false;
  var seen = ''; try { seen = localStorage.getItem(_jrSeenKey(clubId)) || ''; } catch (e) {}
  return list.some(function (r) { return String(r.created_at || '') > seen; });
}
function markRequestsSeen(clubId) {
  var last = (_clubJoinReqs[clubId] || []).reduce(function (m, r) { return String(r.created_at || '') > m ? String(r.created_at) : m; }, '');
  if (last) { try { localStorage.setItem(_jrSeenKey(clubId), last); } catch (e) {} }
}
/* Centered Members | Requests switch under the popup title (private clubs only). */
function rosterTabsHTML(club) {
  var dot = hasUnseenRequests(club.id) ? '<span class="req-dot" aria-label="New requests"></span>' : '';
  return '<div class="settings-tabs centered-tabs roster-tabs">' +
    '<button class="settings-tab' + (_rosterTab === 'members' ? ' active' : '') + '" onclick="rosterTab(\'members\')">Members</button>' +
    '<button class="settings-tab req-tab' + (_rosterTab === 'requests' ? ' active' : '') + '" onclick="rosterTab(\'requests\')">Requests' + dot + '</button></div>';
}
function rosterTab(tab) {
  var id = _rosterEditId; if (!id) return;
  _rosterTab = tab;
  if (tab === 'requests') {
    markRequestsSeen(id);   // clicking the tab clears the dot, whatever happens next
    editClubRoster(id, true);
    loadClubJoinRequests(id, function () { markRequestsSeen(id); _reopenRoster(); refreshClubModalState(); });
    return;
  }
  editClubRoster(id, true);
}
function joinRequestsHTML(club) {
  var list = _clubJoinReqs[club.id];
  if (!list) return '<p class="form-note jr-empty">Loading…</p>';
  if (!list.length) return '<p class="form-note jr-empty">No requests right now.</p>';
  return '<div class="roster jr-list">' + list.map(function (r) {
    return '<div class="roster-item"><div class="roster-row">' + avatarHTML(r.name || '?', 'sm') +
      '<div class="who"><div class="n">' + escHtml(r.name || r.member_id) + '</div><div class="jr-id">' + escHtml(r.member_id) + '</div></div>' +
      '<span class="jr-time">' + escHtml(timeAgo(new Date(r.created_at).getTime())) + '</span>' +
      '<button class="btn primary sm-btn" onclick="answerJoinRequest(\'' + club.id + '\',\'' + r.id + '\',true,this)">Accept</button>' +
      '<button class="btn ghost sm-btn" onclick="answerJoinRequest(\'' + club.id + '\',\'' + r.id + '\',false,this)">Delete</button></div></div>';
  }).join('') + '</div>';
}
function answerJoinRequest(clubId, reqId, accept, btn) {
  var row = btn && btn.closest ? btn.closest('.roster-row') : null;
  if (row) row.querySelectorAll('button').forEach(function (b) { b.disabled = true; });
  sbRpc('decide_join_request', { p_id: reqId, p_accept: !!accept }).then(function () {
    _clubJoinReqs[clubId] = (_clubJoinReqs[clubId] || []).filter(function (r) { return r.id !== reqId; });
    toast(accept ? 'Request accepted.' : 'Request deleted.');
    var redraw = function () { _reopenRoster(); refreshClubModalState(); };
    if (accept && typeof loadClubMembers === 'function') loadClubMembers(clubId, redraw); else redraw();
  }).catch(function (ex) {
    toast(ex.message);
    loadClubJoinRequests(clubId, _reopenRoster);
  });
}
