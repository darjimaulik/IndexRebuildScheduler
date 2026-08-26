<%@ Page Language="C#" AutoEventWireup="true" EnableViewState="false"
         CodeFile="IndexQueueProcess.aspx.cs" Inherits="IndexTools.IndexQueueProcess" %>
<%--
================================================================================
  Sitecore Index Queue Process (markup)
  ------------------------------------------------------------------------------
  Server logic lives in the code-behind IndexQueueProcess.aspx.cs
  (class IndexTools.IndexQueueProcess). This page MERGES the Rebuild Scheduler
  and the Index Status viewer:

    * Top-left card  : the index currently being rebuilt (live elapsed + docs).
    * Top-right card : the pending queue, each with a remove button.
    * Main table     : full-width list of every index with the same sortable
                       columns as the Status page, plus a checkbox column so you
                       can select indexes and add them to the queue.

  It shares the SAME app-domain-wide queue/worker as IndexRebuildScheduler.aspx
  (identical IRS_* Application keys), so both pages drive one queue.

  Deploy BOTH files together in: <webroot>\sitecore\admin\  (admin login required)
================================================================================
--%>
<!DOCTYPE html>
<html>
<head runat="server">
    <meta charset="utf-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1" />
    <title>Sitecore Index Queue Process</title>
    <style>
        :root {
            --bg:#f4f5f7; --card:#fff; --ink:#1b1f24; --muted:#6b7480; --line:#e3e6ea;
            --accent:#d0021b; --accent-ink:#fff;
            --done:#1a7f4b; --done-bg:#e7f6ed; --run:#b26a00; --run-bg:#fff4e0;
            --fail:#c0281d; --fail-bg:#fdecea; --queued:#8892a0;
        }
        * { box-sizing:border-box; }
        body { margin:0; font-family:-apple-system,Segoe UI,Roboto,Arial,sans-serif;
               background:var(--bg); color:var(--ink); font-size:14px; }
        header { background:#1b1f24; color:#fff; padding:14px 24px; display:flex;
                 align-items:center; justify-content:space-between; flex-wrap:wrap; gap:10px; }
        header h1 { margin:0; font-size:18px; font-weight:600; }
        header .sub { color:#aeb6c0; font-size:12px; margin-top:3px; }
        nav a { color:#cfd6de; text-decoration:none; font-size:13px; padding:7px 12px;
                border:1px solid #3a414c; border-radius:7px; margin-left:8px; }
        nav a:hover { background:#2a2f37; color:#fff; }
        nav a.active { background:var(--accent); border-color:var(--accent); color:#fff; }
        .wrap { max-width:1600px; margin:20px auto; padding:0 20px; }
        .card { background:var(--card); border:1px solid var(--line); border-radius:10px;
                box-shadow:0 1px 3px rgba(0,0,0,.05); }
        .card h2 { margin:0; padding:12px 16px; border-bottom:1px solid var(--line);
                   font-size:14px; font-weight:600; display:flex; justify-content:space-between; align-items:center; }
        .card .body { padding:14px 16px; }
        .msg { padding:10px 12px; border-radius:8px; background:#eef2ff; color:#233; font-size:12.5px;
               border:1px solid #dbe4ff; margin-bottom:14px; min-height:18px; }
        .recycle { margin-bottom:14px; font-size:12.5px; color:var(--muted); }
        .recycle .rec-time { color:var(--fail); font-weight:700; }
        .recycle.warn { padding:10px 12px; border-radius:8px; background:var(--run-bg);
                        border:1px solid #f0d9a8; color:#7a4d00; font-weight:600; font-size:13px; }
        .recycle.crit { padding:10px 12px; border-radius:8px; background:var(--fail-bg);
                        border:1px solid #f0c9c5; color:var(--fail); font-weight:700; font-size:13px; }
        .top { display:grid; grid-template-columns:1fr 1fr; gap:20px; margin-bottom:20px; }
        @media (max-width:900px){ .top{ grid-template-columns:1fr; } }
        .runrow { border:1px solid var(--line); border-radius:8px; padding:12px; }
        .runrow .rn { font-family:Consolas,monospace; font-size:13px; font-weight:600; margin-bottom:8px; word-break:break-all; }
        .rf { display:flex; justify-content:space-between; padding:4px 0; border-top:1px dashed #eef0f2; }
        .rf .l { color:var(--muted); font-size:12px; }
        .qrow { display:flex; justify-content:space-between; align-items:center; padding:7px 4px; border-bottom:1px solid #f0f1f3; }
        .qn { font-family:Consolas,monospace; font-size:12.5px; word-break:break-all; }
        .qlist { max-height:260px; overflow:auto; }
        button { font:inherit; cursor:pointer; border:1px solid var(--line); background:#fff;
                 border-radius:7px; padding:8px 14px; color:var(--ink); }
        button:hover { background:#f0f1f3; }
        button.primary { background:var(--accent); border-color:var(--accent); color:var(--accent-ink); }
        button.primary:hover { filter:brightness(.94); }
        button:disabled { opacity:.5; cursor:not-allowed; }
        .rm { padding:1px 9px; line-height:1; font-size:15px; color:var(--fail); border-color:#f0c9c5; }
        .rm:hover { background:var(--fail-bg); }
        .toolbar { display:flex; gap:8px; align-items:center; flex-wrap:wrap; margin-bottom:12px; }
        .stat { display:flex; gap:22px; flex-wrap:wrap; margin-left:auto; }
        .stat .n { font-size:18px; font-weight:700; }
        .stat .l { font-size:10.5px; color:var(--muted); text-transform:uppercase; letter-spacing:.4px; margin-left:4px; }
        .filter-wrap { position:relative; flex:1; min-width:200px; }
        .filter-wrap input { width:100%; padding:8px 30px 8px 10px; border:1px solid var(--line); border-radius:7px; }
        .filter-wrap .clr { position:absolute; right:5px; top:50%; transform:translateY(-50%);
                            border:none; background:transparent; color:var(--muted); font-size:18px;
                            padding:0 6px; line-height:1; visibility:hidden; }
        .filter-wrap .clr:hover { color:var(--ink); background:transparent; }
        table { width:100%; border-collapse:collapse; }
        th, td { text-align:left; padding:8px 10px; border-bottom:1px solid var(--line); vertical-align:middle; }
        th { font-size:11px; text-transform:uppercase; letter-spacing:.4px; color:var(--muted); white-space:nowrap; }
        th.sortable { cursor:pointer; user-select:none; }
        th.sortable:hover { color:var(--ink); }
        td.name { font-family:Consolas,monospace; font-size:12.5px; word-break:break-all; }
        td.num { text-align:right; font-variant-numeric:tabular-nums; }
        td.sel { width:34px; text-align:center; }
        td.sel input { width:15px; height:15px; }
        .badge { display:inline-block; padding:2px 9px; border-radius:999px; font-size:11px; font-weight:600; }
        .b-yes { color:var(--done); background:var(--done-bg); }
        .b-no  { color:var(--fail); background:var(--fail-bg); }
        .b-running { color:var(--run); background:var(--run-bg); }
        .ext { font-weight:600; font-size:9.5px; text-transform:uppercase; color:#7a4d00; }
        .muted { color:var(--muted); }
        .count { font-size:12px; color:var(--muted); font-weight:400; }
        .foot { color:var(--muted); font-size:12px; margin-top:10px; }
    </style>
</head>
<body>
    <header>
        <div>
            <h1>Sitecore Index Queue Process</h1>
            <div class="sub">Rebuild one index at a time &middot; select from the list, watch the queue drain</div>
        </div>
        <nav>
            <a href="IndexRebuildScheduler.aspx">Rebuild Scheduler</a>
            <a href="IndexStatus.aspx">Index Status</a>
            <a href="IndexQueueProcess.aspx" class="active">Queue Process</a>
            <a href="/sitecore/admin/">Admin Tools</a>
        </nav>
    </header>

    <div class="wrap">
        <div id="message" class="msg">Loading&hellip;</div>
        <div id="recycle" class="recycle" style="display:none"></div>

        <!-- TOP: currently building + queue -->
        <div class="top">
            <div class="card">
                <h2>Currently building
                    <button id="btnStop" onclick="stop()" disabled>Stop after current</button>
                </h2>
                <div class="body" id="running"><div class="muted">Loading&hellip;</div></div>
            </div>
            <div class="card">
                <h2>Queue <span id="qCount" class="count">(0)</span></h2>
                <div class="body"><div id="queue" class="qlist"><div class="muted">Loading&hellip;</div></div></div>
            </div>
        </div>

        <!-- MAIN: full index table -->
        <div class="card">
            <h2>All indexes</h2>
            <div class="body">
                <div class="toolbar">
                    <button class="primary" onclick="addToQueue()">Add selected to queue</button>
                    <button onclick="selectAllVisible(true)">Select all</button>
                    <button onclick="selectAllVisible(false)">Clear</button>
                    <div class="filter-wrap">
                        <input id="search" placeholder="Filter indexes&hellip;" oninput="filterRows()" />
                        <button id="clearSearch" class="clr" title="Clear filter" onclick="clearFilter()">&times;</button>
                    </div>
                    <div class="stat">
                        <span><span id="sTotal" class="n"><%= StatTotal %></span><span class="l">Indexes</span></span>
                        <span><span id="sRebuilt" class="n"><%= StatRebuilt %></span><span class="l">Full-rebuilt</span></span>
                        <span><span id="sNever" class="n"><%= StatNever %></span><span class="l">Never</span></span>
                        <span><span id="sDocs" class="n"><%= StatDocs %></span><span class="l">Documents</span></span>
                    </div>
                </div>

                <table id="tbl">
                    <thead>
                        <tr>
                            <th class="sel"></th>
                            <th style="width:40px;">#</th>
                            <th class="sortable" data-key="name" data-type="str">Index name<span class="arr"></span></th>
                            <th class="sortable" data-key="rebuild" data-type="num">Full rebuild<span class="arr"></span></th>
                            <th class="sortable" data-key="duration" data-type="num">Last rebuild time<span class="arr"></span></th>
                            <th class="sortable" data-key="updated" data-type="num">Last updated<span class="arr"></span></th>
                            <th class="sortable" data-key="throughput" data-type="num" style="text-align:right">Items / sec<span class="arr"></span></th>
                            <th class="sortable" data-key="docs" data-type="num" style="text-align:right">Documents<span class="arr"></span></th>
                        </tr>
                    </thead>
                    <tbody><%= RowsHtml %></tbody>
                </table>

                <div id="foot" class="foot">Loaded <%= LoadedAt %> &middot; times in <%= TzLabel %>. Auto-refreshes every 30 seconds.</div>
            </div>
        </div>
    </div>

    <script>
        var API = location.pathname;
        var serverSkewMs = 0, prevActive = false, firstStatus = true;
        var curSortKey = null, curSortDir = null;   // remembered so refresh can re-apply
        var TABLE_REFRESH_MS = 30000;                // full detail-table refresh cadence

        function api(action, params) {
            return fetch(API + "?action=" + action + (params ? "&" + params : ""), { credentials: "same-origin" })
                .then(function (r) { return r.json(); });
        }
        function esc(s){ return String(s).replace(/[&<>"']/g,function(c){
            return {'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]; }); }
        function jsstr(s){ return String(s).replace(/\\/g,'\\\\').replace(/'/g,"\\'"); }
        function num(x){ return Number(x).toLocaleString(); }
        function fmtDur(sec){
            if (sec == null) return '&mdash;';
            if (sec < 60) return sec.toFixed(1) + 's';
            var m = Math.floor(sec/60), s = Math.round(sec%60); return m + 'm ' + s + 's';
        }
        function fmtCountdown(ms){
            if (ms < 0) ms = 0;
            var totalMin = Math.floor(ms/60000);
            var h = Math.floor(totalMin/60), m = totalMin%60;
            if (h > 0) return h + 'h ' + m + 'm';
            var s = Math.floor((ms%60000)/1000);
            return m + 'm ' + s + 's';
        }

        // ---- top sections (polled) ----
        function render(st){
            serverSkewMs = new Date(st.serverTimeUtc).getTime() - Date.now();
            document.getElementById('message').textContent = st.message || '';

            // scheduled app-pool recycle countdown (persistent line -> banner under threshold)
            var recEl = document.getElementById('recycle');
            if (st.recycleAtUtc) {
                var msLeft = new Date(st.recycleAtUtc).getTime() - (Date.now() + serverSkewMs);
                var minsLeft = msLeft / 60000;
                var warnAt = (st.recycleWarnMinutes != null) ? st.recycleWarnMinutes : 15;
                var srcHtml = st.recycleSource ? (' &mdash; ' + esc(st.recycleSource)) : '';
                recEl.style.display = '';
                if (minsLeft <= warnAt) {
                    recEl.className = 'recycle ' + (minsLeft <= 5 ? 'crit' : 'warn');
                    recEl.innerHTML = '&#9888; App-pool recycle in <span class="rec-time">' +
                        esc(fmtCountdown(msLeft)) + '</span> - the queue and board will reset. Finish now or re-queue afterwards.';
                } else {
                    recEl.className = 'recycle';
                    recEl.innerHTML = 'Next app-pool recycle: in <span class="rec-time">' +
                        esc(fmtCountdown(msLeft)) + '</span> (approx' + srcHtml + ').';
                }
            } else {
                recEl.style.display = 'none';
            }

            var running = st.jobs.filter(function(j){ return j.status === 'Running'; });
            var queued  = st.jobs.filter(function(j){ return j.status === 'Queued'; });

            // currently building
            var rEl = document.getElementById('running');
            if (running.length === 0) {
                rEl.innerHTML = '<div class="muted">Nothing is building right now.</div>';
            } else {
                rEl.innerHTML = running.map(function(j){
                    var elapsed = j.startUtc ? fmtDur(Math.max(0,(Date.now()+serverSkewMs-new Date(j.startUtc).getTime())/1000)) : '&mdash;';
                    var docs = (j.documentCount==null) ? '&mdash;'
                        : (j.total!=null ? num(j.documentCount)+' / '+num(j.total) : num(j.documentCount));
                    var ext = j.external ? ' <span class="ext">external</span>' : '';
                    return '<div class="runrow">'
                        + '<div class="rn">'+esc(j.name)+ext+'</div>'
                        + '<div class="rf"><span class="l">Status</span><span class="badge b-running">Running</span></div>'
                        + '<div class="rf"><span class="l">Elapsed</span><span>'+elapsed+'</span></div>'
                        + '<div class="rf"><span class="l">Documents processed</span><span>'+docs+'</span></div>'
                        + '</div>';
                }).join('');
            }

            // queue
            document.getElementById('qCount').textContent = '(' + queued.length + ')';
            var qEl = document.getElementById('queue');
            qEl.innerHTML = queued.length === 0 ? '<div class="muted">Queue is empty.</div>'
                : queued.map(function(j,i){
                    return '<div class="qrow"><span class="qn">'+(i+1)+'. '+esc(j.name)+'</span>'
                        + '<button class="rm" title="Remove from queue" onclick="removeFromQueue(\''+jsstr(j.name)+'\')">&times;</button></div>';
                }).join('');

            document.getElementById('btnStop').disabled = !st.workerRunning || st.stopRequested;

            // refresh the detail table immediately once the whole queue has drained
            // (so freshly rebuilt indexes show updated timing) - no full page reload.
            var active = running.length > 0 || queued.length > 0 || st.workerRunning;
            if (!firstStatus && prevActive && !active) { refreshTable(); }
            prevActive = active; firstStatus = false;
        }
        function poll(){ return api('status').then(render); }

        // ---- periodic full detail-table refresh (preserves selection/filter/sort) ----
        function refreshTable(){
            return api('rows').then(function(res){
                if (!res || !res.ok) return;
                var sel = {};
                document.querySelectorAll('#tbl tbody input[type=checkbox]:checked')
                    .forEach(function(cb){ sel[cb.value] = true; });

                document.querySelector('#tbl tbody').innerHTML = res.rows;

                document.querySelectorAll('#tbl tbody input[type=checkbox]')
                    .forEach(function(cb){ if (sel[cb.value]) cb.checked = true; });

                document.getElementById('sTotal').textContent = res.total;
                document.getElementById('sRebuilt').textContent = res.rebuilt;
                document.getElementById('sNever').textContent = res.never;
                document.getElementById('sDocs').textContent = res.docs;
                document.getElementById('foot').textContent =
                    'Loaded ' + res.loadedAt + ' - times in ' + res.tz +
                    '. Auto-refreshes every ' + (TABLE_REFRESH_MS / 1000) + ' seconds.';

                filterRows(); // re-hide filtered rows + de-select hidden
                if (curSortKey) {
                    var th = document.querySelector('#tbl th.sortable[data-key="' + curSortKey + '"]');
                    if (th) applySort(th, curSortDir);
                }
            });
        }

        // ---- actions ----
        function addToQueue(){
            var names = [];
            document.querySelectorAll('#tbl tbody tr').forEach(function(r){
                if (r.style.display === 'none') return;
                var cb = r.querySelector('input[type=checkbox]');
                if (cb && cb.checked) names.push(cb.value);
            });
            if (!names.length) { alert('Select at least one visible index.'); return; }
            api('start', 'indexes=' + encodeURIComponent(names.join(','))).then(function(res){
                if (!res.ok) alert(res.message);
                document.querySelectorAll('#tbl tbody input:checked').forEach(function(c){ c.checked = false; });
                poll();
            });
        }
        function removeFromQueue(name){ api('remove','index='+encodeURIComponent(name)).then(function(r){ if(!r.ok) alert(r.message); poll(); }); }
        function stop(){ api('stop').then(poll); }

        // ---- table: select / filter / sort ----
        function selectAllVisible(v){
            document.querySelectorAll('#tbl tbody tr').forEach(function(r){
                if (r.style.display === 'none') return;
                var cb = r.querySelector('input[type=checkbox]'); if (cb) cb.checked = v;
            });
        }
        function filterRows(){
            var q = document.getElementById('search').value.toLowerCase();
            document.querySelectorAll('#tbl tbody tr').forEach(function(r){
                var show = (r.getAttribute('data-name')||'').indexOf(q) >= 0;
                r.style.display = show ? '' : 'none';
                if (!show){ var cb = r.querySelector('input[type=checkbox]'); if (cb) cb.checked = false; }
            });
            document.getElementById('clearSearch').style.visibility = q ? 'visible' : 'hidden';
            renumber();
        }
        function clearFilter(){ var s = document.getElementById('search'); s.value=''; filterRows(); s.focus(); }
        function renumber(){
            var i = 1;
            document.querySelectorAll('#tbl tbody tr').forEach(function(r){
                if (r.style.display !== 'none'){ var c = r.querySelector('.rownum'); if (c) c.textContent = i++; }
            });
        }
        function applySort(th, dir){
            var key = th.getAttribute('data-key'), type = th.getAttribute('data-type') || 'num';
            document.querySelectorAll('#tbl th.sortable').forEach(function(h){
                h.setAttribute('data-dir',''); var a = h.querySelector('.arr'); if (a) a.textContent = '';
            });
            th.setAttribute('data-dir', dir);
            th.querySelector('.arr').innerHTML = dir === 'asc' ? ' &#9650;' : ' &#9660;';
            var tbody = document.querySelector('#tbl tbody');
            var rows = Array.prototype.slice.call(tbody.querySelectorAll('tr'));
            rows.sort(function(a,b){
                var va = a.getAttribute('data-'+key), vb = b.getAttribute('data-'+key);
                if (type === 'num'){ va = parseFloat(va)||0; vb = parseFloat(vb)||0; return dir==='asc' ? va-vb : vb-va; }
                va = (va||'').toLowerCase(); vb = (vb||'').toLowerCase();
                if (va < vb) return dir==='asc' ? -1 : 1;
                if (va > vb) return dir==='asc' ? 1 : -1;
                return 0;
            });
            rows.forEach(function(r){ tbody.appendChild(r); });
            renumber();
            curSortKey = key; curSortDir = dir; // remember for the periodic refresh
        }
        function sortBy(th){
            applySort(th, th.getAttribute('data-dir') === 'asc' ? 'desc' : 'asc');
        }
        document.querySelectorAll('#tbl th.sortable').forEach(function(th){
            th.addEventListener('click', function(){ sortBy(th); });
        });

        poll();
        setInterval(poll, 2000);                       // top sections (running + queue)
        setInterval(refreshTable, TABLE_REFRESH_MS);   // full detail table every 30s
    </script>
</body>
</html>
