<%@ Page Language="C#" AutoEventWireup="true" EnableViewState="false" %>
<%@ Import Namespace="System" %>
<%@ Import Namespace="System.Collections.Generic" %>
<%@ Import Namespace="System.Linq" %>
<%@ Import Namespace="System.Text" %>
<%@ Import Namespace="System.Threading" %>
<%@ Import Namespace="System.Diagnostics" %>
<%@ Import Namespace="Sitecore.ContentSearch" %>
<%@ Import Namespace="Sitecore.ContentSearch.Maintenance" %>
<%@ Import Namespace="Newtonsoft.Json" %>

<%--
==============================================================================
  Sitecore Index Rebuild Scheduler
  ------------------------------------------------------------------------------
  Target:   Sitecore 10.2 (XP / XM) + Solr
  Type:     Self-contained ASP.NET Web Forms page (no DLL / no compilation).
            Sitecore JIT-compiles .aspx pages, so this is a true drop-in.

  DEPLOY:
    Copy this file into your Content Management web root under the admin area:
        <webroot>\sitecore\admin\IndexRebuildScheduler.aspx
    Then browse to:
        https://<your-cm-host>/sitecore/admin/IndexRebuildScheduler.aspx
    (The /sitecore/admin/ folder is already protected by Sitecore admin login;
     this page additionally verifies the current user is an administrator.)

  WHAT IT DOES:
    - Lists every index from ContentSearchManager.Indexes.
    - You pick indexes (or "Select all") and click Start.
    - Rebuilds run STRICTLY ONE AT A TIME (sequential queue). A new rebuild is
      never started while ANY index rebuild is already running -- including a
      rebuild triggered elsewhere (checked via IndexCustodian.IsRebuilding).
    - Live board shows: queued (pipeline), running (with live elapsed),
      completed / failed, per-index duration and document count.
    - State is kept in a process-wide singleton and survives page refreshes
      for the life of the app pool.

  NOTE: State lives in the CM process memory. An app-pool recycle clears the
  board and stops any in-flight orchestration (an index rebuild already handed
  to Sitecore's job engine continues, but the scheduler stops queuing more).
==============================================================================
--%>

<script runat="server">

    // ---- shared state (process-wide singleton) ---------------------------
    class IndexJob
    {
        public string Name;
        public string Status;          // Queued | Running | Completed | Failed
        public DateTime? StartUtc;
        public DateTime? EndUtc;
        public double? DurationSeconds;
        public long? DocumentCount;    // live "processed so far" while running; final count when done
        public long? Total;            // total to process (from the job), when known
        public string Error;
    }

    static readonly object _lock = new object();
    static readonly List<IndexJob> _jobs = new List<IndexJob>();
    static bool _workerRunning;
    static bool _stopRequested;
    static string _lastMessage = "";

    // ----------------------------------------------------------------------
    protected void Page_Load(object sender, EventArgs e)
    {
        // Admin-only guard (defence in depth on top of the /sitecore/admin ACL).
        if (!Sitecore.Context.User.IsAdministrator)
        {
            Response.StatusCode = 403;
            Response.Write("Administrator access required.");
            Response.End();
            return;
        }

        string action = (Request["action"] ?? "").ToLowerInvariant();
        if (string.IsNullOrEmpty(action)) return; // render the HTML shell

        Response.ContentType = "application/json";
        Response.Cache.SetCacheability(HttpCacheability.NoCache);

        try
        {
            switch (action)
            {
                case "indexes": WriteJson(GetAllIndexNames()); break;
                case "start":   WriteJson(StartRebuilds(Request["indexes"])); break;
                case "stop":    WriteJson(RequestStop()); break;
                case "clear":   WriteJson(ClearBoard()); break;
                case "status":  WriteJson(GetStatus()); break;
                default:        WriteJson(new { ok = false, message = "Unknown action." }); break;
            }
        }
        catch (Exception ex)
        {
            WriteJson(new { ok = false, message = ex.Message });
        }
        Response.End();
    }

    void WriteJson(object payload)
    {
        Response.Write(JsonConvert.SerializeObject(payload));
    }

    // ---- data helpers ----------------------------------------------------
    static List<string> GetAllIndexNames()
    {
        return ContentSearchManager.Indexes
            .Select(i => i.Name)
            .OrderBy(n => n, StringComparer.OrdinalIgnoreCase)
            .ToList();
    }

    // True if ANY index anywhere is currently rebuilding (ours or external).
    static bool AnyRebuildRunning()
    {
        try
        {
            foreach (var idx in ContentSearchManager.Indexes)
            {
                if (IndexCustodian.IsRebuilding(idx))
                    return true;
            }
        }
        catch { /* ignore transient enumeration errors */ }
        return false;
    }

    static long? SafeDocCount(ISearchIndex index)
    {
        try { return index.Summary.NumberOfDocuments; }
        catch { return null; }
    }

    // Read the live progress the rebuild job reports (items processed / total).
    static void UpdateProgressFromJob(IndexJob job, dynamic sitecoreJob)
    {
        try
        {
            var status = sitecoreJob.Status;
            if (status == null) return;
            long processed = status.Processed;
            long total = status.Total;
            lock (_lock)
            {
                job.DocumentCount = processed;
                job.Total = total > 0 ? total : (long?)null;
            }
        }
        catch { /* status not yet available */ }
    }

    // ---- actions ---------------------------------------------------------
    static object StartRebuilds(string csvIndexes)
    {
        var requested = (csvIndexes ?? "")
            .Split(new[] { ',' }, StringSplitOptions.RemoveEmptyEntries)
            .Select(s => s.Trim())
            .Where(s => s.Length > 0)
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .ToList();

        if (requested.Count == 0)
            return new { ok = false, message = "No indexes selected." };

        // Requirement: if any rebuild is already running, do NOT start.
        if (AnyRebuildRunning())
            return new { ok = false, message = "An index rebuild is already running. Not starting a new one." };

        var valid = new HashSet<string>(GetAllIndexNames(), StringComparer.OrdinalIgnoreCase);

        lock (_lock)
        {
            if (_workerRunning)
                return new { ok = false, message = "The scheduler is already processing a queue." };

            _stopRequested = false;
            foreach (var name in requested)
            {
                if (!valid.Contains(name)) continue;
                // skip if already queued/running from a previous unfinished set
                if (_jobs.Any(j => j.Name.Equals(name, StringComparison.OrdinalIgnoreCase)
                                   && (j.Status == "Queued" || j.Status == "Running")))
                    continue;
                _jobs.Add(new IndexJob { Name = name, Status = "Queued" });
            }

            _lastMessage = "Queued " + requested.Count + " index(es).";
            _workerRunning = true;
        }

        var t = new Thread(WorkerLoop) { IsBackground = true, Name = "IndexRebuildScheduler" };
        t.Start();

        return new { ok = true, message = _lastMessage };
    }

    static object RequestStop()
    {
        lock (_lock)
        {
            _stopRequested = true;
            _lastMessage = "Stop requested. The current rebuild will finish; no further indexes will start.";
        }
        return new { ok = true, message = _lastMessage };
    }

    static object ClearBoard()
    {
        lock (_lock)
        {
            if (_workerRunning)
                return new { ok = false, message = "Cannot clear while the scheduler is running." };
            _jobs.Clear();
            _lastMessage = "Board cleared.";
        }
        return new { ok = true, message = _lastMessage };
    }

    static object GetStatus()
    {
        lock (_lock)
        {
            var jobs = _jobs.Select(j => new
            {
                name = j.Name,
                status = j.Status,
                startUtc = j.StartUtc.HasValue ? j.StartUtc.Value.ToString("o") : null,
                endUtc = j.EndUtc.HasValue ? j.EndUtc.Value.ToString("o") : null,
                durationSeconds = j.DurationSeconds,
                documentCount = j.DocumentCount,
                total = j.Total,
                error = j.Error
            }).ToList();

            return new
            {
                ok = true,
                workerRunning = _workerRunning,
                stopRequested = _stopRequested,
                anyRebuildRunning = AnyRebuildRunning(),
                message = _lastMessage,
                serverTimeUtc = DateTime.UtcNow.ToString("o"),
                jobs = jobs
            };
        }
    }

    // ---- the sequential worker -------------------------------------------
    static void WorkerLoop()
    {
        try
        {
            while (true)
            {
                IndexJob next;
                lock (_lock)
                {
                    if (_stopRequested) break;
                    next = _jobs.FirstOrDefault(j => j.Status == "Queued");
                    if (next == null) break;
                }

                // Never start while any rebuild is running (ours already can't
                // overlap, but this also blocks on externally-triggered rebuilds).
                while (AnyRebuildRunning())
                {
                    if (_stopRequested) return;
                    Thread.Sleep(1000);
                }

                lock (_lock)
                {
                    if (_stopRequested) break;
                    next.Status = "Running";
                    next.StartUtc = DateTime.UtcNow;
                    _lastMessage = "Rebuilding " + next.Name + " ...";
                }

                var sw = Stopwatch.StartNew();
                try
                {
                    var index = ContentSearchManager.GetIndex(next.Name);
                    if (index == null) throw new InvalidOperationException("Index not found.");

                    var job = IndexCustodian.FullRebuild(index);   // hands off to Sitecore's job engine
                    while (job != null && !job.IsDone)
                    {
                        UpdateProgressFromJob(next, job);          // live "processed so far"
                        Thread.Sleep(500);
                    }

                    sw.Stop();
                    lock (_lock)
                    {
                        next.DurationSeconds = Math.Round(sw.Elapsed.TotalSeconds, 1);
                        // Prefer the index's own reported document count; fall back to the
                        // job's final processed count if the summary is unavailable.
                        long? finalCount = SafeDocCount(index);
                        if (finalCount == null && job != null && job.Status != null)
                            finalCount = job.Status.Processed;
                        next.DocumentCount = finalCount;
                        next.EndUtc = DateTime.UtcNow;
                        next.Status = "Completed";
                        _lastMessage = "Completed " + next.Name + " in " + next.DurationSeconds + "s.";
                    }
                }
                catch (Exception ex)
                {
                    sw.Stop();
                    lock (_lock)
                    {
                        next.DurationSeconds = Math.Round(sw.Elapsed.TotalSeconds, 1);
                        next.EndUtc = DateTime.UtcNow;
                        next.Status = "Failed";
                        next.Error = ex.Message;
                        _lastMessage = "Failed " + next.Name + ": " + ex.Message;
                    }
                }
            }
        }
        finally
        {
            lock (_lock)
            {
                _workerRunning = false;
                _stopRequested = false;
                if (!_jobs.Any(j => j.Status == "Queued"))
                    _lastMessage = "Idle. " + _jobs.Count(j => j.Status == "Completed") + " completed, "
                                 + _jobs.Count(j => j.Status == "Failed") + " failed.";
            }
        }
    }

</script>

<!DOCTYPE html>
<html>
<head runat="server">
    <meta charset="utf-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1" />
    <title>Sitecore Index Rebuild Scheduler</title>
    <style>
        :root {
            --bg: #f4f5f7; --card: #ffffff; --ink: #1b1f24; --muted: #6b7480;
            --line: #e3e6ea; --accent: #d0021b; --accent-ink:#fff;
            --queued: #8892a0; --running: #b26a00; --running-bg:#fff4e0;
            --done: #1a7f4b; --done-bg:#e7f6ed; --failed:#c0281d; --failed-bg:#fdecea;
        }
        * { box-sizing: border-box; }
        body { margin: 0; font-family: -apple-system, Segoe UI, Roboto, Arial, sans-serif;
               background: var(--bg); color: var(--ink); font-size: 14px; }
        header { background:#1b1f24; color:#fff; padding:16px 24px; }
        header h1 { margin:0; font-size:18px; font-weight:600; }
        header p { margin:4px 0 0; color:#aeb6c0; font-size:12px; }
        .wrap { max-width: 1180px; margin: 20px auto; padding: 0 20px; }
        .grid { display:grid; grid-template-columns: 360px 1fr; gap:20px; }
        @media (max-width: 900px){ .grid{ grid-template-columns:1fr; } }
        .card { background:var(--card); border:1px solid var(--line); border-radius:10px;
                box-shadow:0 1px 3px rgba(0,0,0,.05); }
        .card h2 { margin:0; padding:14px 16px; border-bottom:1px solid var(--line);
                   font-size:14px; font-weight:600; }
        .card .body { padding:14px 16px; }
        .toolbar { display:flex; gap:8px; flex-wrap:wrap; margin-bottom:12px; }
        button { font: inherit; cursor:pointer; border:1px solid var(--line); background:#fff;
                 border-radius:7px; padding:8px 14px; color:var(--ink); }
        button:hover { background:#f0f1f3; }
        button.primary { background:var(--accent); border-color:var(--accent); color:var(--accent-ink); }
        button.primary:hover { filter:brightness(.94); }
        button:disabled { opacity:.5; cursor:not-allowed; }
        .idxlist { max-height:440px; overflow:auto; border:1px solid var(--line); border-radius:8px; }
        .idxlist label { display:flex; align-items:center; gap:8px; padding:7px 10px;
                         border-bottom:1px solid #f0f1f3; cursor:pointer; }
        .idxlist label:hover { background:#fafbfc; }
        .idxlist input { width:15px; height:15px; }
        .idxname { font-family: Consolas, monospace; font-size:12.5px; word-break:break-all; }
        table { width:100%; border-collapse:collapse; }
        th, td { text-align:left; padding:9px 10px; border-bottom:1px solid var(--line); vertical-align:middle; }
        th { font-size:11px; text-transform:uppercase; letter-spacing:.4px; color:var(--muted); }
        td.name { font-family: Consolas, monospace; font-size:12.5px; }
        .badge { display:inline-block; padding:2px 9px; border-radius:999px; font-size:11px; font-weight:600; }
        .b-queued { color:var(--queued); background:#eef0f2; }
        .b-running{ color:var(--running); background:var(--running-bg); }
        .b-completed{ color:var(--done); background:var(--done-bg); }
        .b-failed { color:var(--failed); background:var(--failed-bg); }
        .stat { display:flex; gap:18px; flex-wrap:wrap; margin-bottom:12px; }
        .stat div span { display:block; }
        .stat .n { font-size:22px; font-weight:700; }
        .stat .l { font-size:11px; color:var(--muted); text-transform:uppercase; letter-spacing:.4px; }
        .msg { padding:10px 12px; border-radius:8px; background:#eef2ff; color:#233; font-size:12.5px;
               border:1px solid #dbe4ff; margin-bottom:12px; min-height:18px; }
        .banner { padding:10px 12px; border-radius:8px; font-size:12.5px; margin-bottom:12px; display:none; }
        .banner.on { display:block; background:var(--running-bg); border:1px solid #f0d9a8; color:#7a4d00; }
        .muted { color:var(--muted); }
        .err { color:var(--failed); font-size:12px; }
        .search { width:100%; padding:8px 10px; border:1px solid var(--line); border-radius:7px; margin-bottom:8px; }
    </style>
</head>
<body>
    <header>
        <h1>Sitecore Index Rebuild Scheduler</h1>
        <p>Sequential, one-at-a-time index rebuilds &middot; Sitecore 10.2 + Solr</p>
    </header>

    <div class="wrap">
        <div id="runningBanner" class="banner">A rebuild is currently running &mdash; new rebuilds are blocked until it finishes.</div>
        <div id="message" class="msg">Loading&hellip;</div>

        <div class="grid">
            <!-- left: index picker -->
            <div class="card">
                <h2>Indexes</h2>
                <div class="body">
                    <input id="search" class="search" placeholder="Filter indexes&hellip;" oninput="filterList()" />
                    <div class="toolbar">
                        <button onclick="selectAll(true)">Select all</button>
                        <button onclick="selectAll(false)">Clear</button>
                    </div>
                    <div id="idxlist" class="idxlist"></div>
                    <div class="toolbar" style="margin-top:12px;">
                        <button id="btnStart" class="primary" onclick="start()">Start rebuild</button>
                        <button id="btnStop" onclick="stop()">Stop after current</button>
                    </div>
                </div>
            </div>

            <!-- right: status board -->
            <div class="card">
                <h2>Status board</h2>
                <div class="body">
                    <div class="stat">
                        <div><span id="cQueued" class="n">0</span><span class="l">Queued</span></div>
                        <div><span id="cRunning" class="n">0</span><span class="l">Running</span></div>
                        <div><span id="cDone" class="n">0</span><span class="l">Completed</span></div>
                        <div><span id="cFail" class="n">0</span><span class="l">Failed</span></div>
                        <div><span id="cTotal" class="n">0</span><span class="l">Total time</span></div>
                    </div>
                    <div class="toolbar">
                        <button onclick="clearBoard()">Clear board</button>
                    </div>
                    <table>
                        <thead>
                            <tr><th style="width:40px;">#</th><th>Index</th><th style="width:110px;">Status</th>
                                <th style="width:110px;">Duration</th><th style="width:150px;">Documents processed</th></tr>
                        </thead>
                        <tbody id="board"><tr><td colspan="5" class="muted">No jobs yet.</td></tr></tbody>
                    </table>
                </div>
            </div>
        </div>
    </div>

    <script>
        var API = location.pathname;
        var serverSkewMs = 0; // (serverNow - clientNow)

        function api(action, params) {
            var url = API + "?action=" + action + (params ? "&" + params : "");
            return fetch(url, { credentials: "same-origin" }).then(function (r) { return r.json(); });
        }

        function loadIndexes() {
            api("indexes").then(function (list) {
                var html = list.map(function (n, i) {
                    return '<label data-name="' + n.toLowerCase() + '"><input type="checkbox" value="' +
                        esc(n) + '"><span class="idxname">' + esc(n) + '</span></label>';
                }).join("");
                document.getElementById("idxlist").innerHTML = html || '<div class="body muted">No indexes found.</div>';
            });
        }

        function esc(s) { return String(s).replace(/[&<>"']/g, function (c) {
            return {'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]; }); }

        function selectAll(v) {
            document.querySelectorAll('#idxlist label').forEach(function (l) {
                if (l.style.display !== 'none') l.querySelector('input').checked = v;
            });
        }
        function filterList() {
            var q = document.getElementById('search').value.toLowerCase();
            document.querySelectorAll('#idxlist label').forEach(function (l) {
                l.style.display = l.getAttribute('data-name').indexOf(q) >= 0 ? '' : 'none';
            });
        }

        function start() {
            var names = [];
            document.querySelectorAll('#idxlist input:checked').forEach(function (c) { names.push(c.value); });
            if (!names.length) { alert('Select at least one index.'); return; }
            var csv = encodeURIComponent(names.join(','));
            api('start', 'indexes=' + csv).then(function (r) {
                if (!r.ok) alert(r.message);
                refresh();
            });
        }
        function stop() { api('stop').then(refresh); }
        function clearBoard() { api('clear').then(function (r) { if (!r.ok) alert(r.message); refresh(); }); }

        function fmtDur(sec) {
            if (sec == null) return '&mdash;';
            if (sec < 60) return sec.toFixed(1) + 's';
            var m = Math.floor(sec / 60), s = Math.round(sec % 60);
            return m + 'm ' + s + 's';
        }

        function render(st) {
            serverSkewMs = new Date(st.serverTimeUtc).getTime() - Date.now();

            document.getElementById('message').textContent = st.message || '';
            document.getElementById('runningBanner').className = 'banner' + (st.anyRebuildRunning ? ' on' : '');

            var q = 0, run = 0, done = 0, fail = 0, total = 0;
            var rows = st.jobs.map(function (j, i) {
                var cls = 'b-' + j.status.toLowerCase();
                if (j.status === 'Queued') q++;
                else if (j.status === 'Running') run++;
                else if (j.status === 'Completed') { done++; total += (j.durationSeconds || 0); }
                else if (j.status === 'Failed') { fail++; total += (j.durationSeconds || 0); }

                var dur;
                if (j.status === 'Running' && j.startUtc) {
                    var elapsed = (Date.now() + serverSkewMs - new Date(j.startUtc).getTime()) / 1000;
                    dur = fmtDur(Math.max(0, elapsed));
                } else {
                    dur = fmtDur(j.durationSeconds);
                }
                var docs;
                if (j.documentCount == null) {
                    docs = '&mdash;';
                } else if (j.status === 'Running' && j.total != null) {
                    docs = Number(j.documentCount).toLocaleString() + ' / ' + Number(j.total).toLocaleString();
                } else {
                    docs = Number(j.documentCount).toLocaleString();
                }
                var err = j.error ? '<div class="err">' + esc(j.error) + '</div>' : '';
                return '<tr><td class="muted">' + (i + 1) + '</td>' +
                    '<td class="name">' + esc(j.name) + err + '</td>' +
                    '<td><span class="badge ' + cls + '">' + j.status + '</span></td>' +
                    '<td>' + dur + '</td><td>' + docs + '</td></tr>';
            });

            document.getElementById('board').innerHTML = rows.length ? rows.join('') :
                '<tr><td colspan="5" class="muted">No jobs yet.</td></tr>';
            document.getElementById('cQueued').textContent = q;
            document.getElementById('cRunning').textContent = run;
            document.getElementById('cDone').textContent = done;
            document.getElementById('cFail').textContent = fail;
            document.getElementById('cTotal').innerHTML = fmtDur(total);

            document.getElementById('btnStart').disabled = st.workerRunning;
            document.getElementById('btnStop').disabled = !st.workerRunning || st.stopRequested;
        }

        function refresh() { return api('status').then(render); }

        loadIndexes();
        refresh();
        setInterval(refresh, 2000); // live polling
    </script>
</body>
</html>