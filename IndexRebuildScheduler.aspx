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

    // ---- shared state (APP-DOMAIN-WIDE, survives .aspx recompiles) --------
    //
    // Why Application state instead of page-class statics:
    // Replacing this .aspx recompiles it into a NEW type with FRESH statics,
    // but the previous version's background worker thread keeps running in the
    // same app domain against ITS OWN statics -> a "ghost" queue. Application
    // is a single object for the whole app domain, shared across every
    // recompiled version of the page, so there is ever only ONE queue and ONE
    // worker. Everything is stored with plain BCL types (List/Dictionary) so
    // objects created by one page version can be read by another (type identity
    // holds only for framework types, not page-defined ones).
    //
    // Keys: IRS_Gate (lock object), IRS_Jobs (List<Dictionary<string,object>>),
    //       IRS_Ctl  (Dictionary<string,object>: workerRunning, stopRequested, message)
    // A job row dictionary uses exactly the field names the client expects:
    //   name, status, startUtc, endUtc, durationSeconds, documentCount, total, external, error

    static HttpApplicationState App;

    static void EnsureState()
    {
        if (App["IRS_Gate"] != null) return;
        App.Lock();
        try
        {
            if (App["IRS_Gate"] == null)
            {
                App["IRS_Jobs"] = new List<Dictionary<string, object>>();
                App["IRS_Ctl"] = new Dictionary<string, object>
                {
                    { "workerRunning", false }, { "stopRequested", false }, { "message", "" }
                };
                App["IRS_Gate"] = new object(); // set last: its presence means fully initialised
            }
        }
        finally { App.UnLock(); }
    }

    static object Gate { get { return App["IRS_Gate"]; } }
    static List<Dictionary<string, object>> Jobs { get { return (List<Dictionary<string, object>>)App["IRS_Jobs"]; } }
    static Dictionary<string, object> Ctl { get { return (Dictionary<string, object>)App["IRS_Ctl"]; } }

    // ---- helpers (callers hold lock(Gate) unless noted) ------------------
    static bool GetFlag(string k) { object v; return Ctl.TryGetValue(k, out v) && v is bool && (bool)v; }
    static void SetFlag(string k, bool v) { Ctl[k] = v; }
    static void SetMsg(string m) { Ctl["message"] = m; }
    static string GetMsg() { object v; return Ctl.TryGetValue("message", out v) ? (v as string ?? "") : ""; }
    static string MsgSnapshot() { lock (Gate) { return GetMsg(); } }

    static Dictionary<string, object> NewJob(string name, string status)
    {
        return new Dictionary<string, object>
        {
            { "name", name }, { "status", status }, { "startUtc", null }, { "endUtc", null },
            { "durationSeconds", null }, { "documentCount", null }, { "total", null },
            { "external", false }, { "error", null }
        };
    }

    static string St(Dictionary<string, object> j) { return (string)j["status"]; }
    static string Nm(Dictionary<string, object> j) { return (string)j["name"]; }
    static bool IsExternal(Dictionary<string, object> j) { object v; return j.TryGetValue("external", out v) && v is bool && (bool)v; }

    // Compact "N completed, M failed[, K left queued]." for status messages. Caller holds lock.
    static string Summary()
    {
        int c = Jobs.Count(j => St(j) == "Completed");
        int f = Jobs.Count(j => St(j) == "Failed");
        int q = Jobs.Count(j => St(j) == "Queued");
        return c + " completed, " + f + " failed" + (q > 0 ? ", " + q + " left queued." : ".");
    }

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

        if (App == null) App = this.Application; // same singleton across all page versions
        EnsureState();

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
                case "remove":  WriteJson(RemoveFromQueue(Request["index"])); break;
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

    // Names of every index Sitecore currently reports as rebuilding (ours or external).
    static HashSet<string> GetRebuildingNames()
    {
        var set = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        try
        {
            foreach (var idx in ContentSearchManager.Indexes)
            {
                if (IndexCustodian.IsRebuilding(idx))
                    set.Add(idx.Name);
            }
        }
        catch { /* ignore transient enumeration errors */ }
        return set;
    }

    // True if ANY index anywhere is currently rebuilding (ours or external).
    static bool AnyRebuildRunning()
    {
        return GetRebuildingNames().Count > 0;
    }

    static long? SafeDocCount(ISearchIndex index)
    {
        try { return index.Summary.NumberOfDocuments; }
        catch { return null; }
    }

    // Read the live progress the rebuild job reports (items processed / total).
    static void UpdateProgressFromJob(Dictionary<string, object> jobRow, dynamic sitecoreJob)
    {
        try
        {
            var status = sitecoreJob.Status;
            if (status == null) return;
            long processed = status.Processed;
            long total = status.Total;
            lock (Gate)
            {
                jobRow["documentCount"] = (long?)processed;
                jobRow["total"] = total > 0 ? (long?)total : null;
            }
        }
        catch { /* status not yet available */ }
    }

    // ---- actions ---------------------------------------------------------
    // Enqueue indexes. Always allowed -- even while a rebuild is running. The
    // worker starts them one at a time and never overlaps a running rebuild, so
    // "don't start a new one while one is running" is enforced at start time,
    // not at queue time.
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

        var valid = new HashSet<string>(GetAllIndexNames(), StringComparer.OrdinalIgnoreCase);
        bool needStart = false;
        int added = 0, skipped = 0;

        lock (Gate)
        {
            foreach (var name in requested)
            {
                if (!valid.Contains(name)) { skipped++; continue; }
                // skip if already queued or running (ours or adopted)
                if (Jobs.Any(j => Nm(j).Equals(name, StringComparison.OrdinalIgnoreCase)
                                   && (St(j) == "Queued" || St(j) == "Running")))
                { skipped++; continue; }
                Jobs.Add(NewJob(name, "Queued"));
                added++;
            }

            SetMsg(added > 0
                ? ("Queued " + added + " index(es)" + (skipped > 0 ? " (" + skipped + " already queued/running)." : "."))
                : "Nothing added — selected indexes are already queued or running.");

            if (added > 0 && !GetFlag("workerRunning"))
            {
                SetFlag("workerRunning", true);
                SetFlag("stopRequested", false);
                needStart = true;
            }
        }

        if (needStart)
        {
            var t = new Thread(WorkerLoop) { IsBackground = true, Name = "IndexRebuildScheduler" };
            t.Start();
        }

        return new { ok = true, message = MsgSnapshot(), added = added };
    }

    // Remove a not-yet-started index from the queue.
    static object RemoveFromQueue(string name)
    {
        name = (name ?? "").Trim();
        if (name.Length == 0)
            return new { ok = false, message = "No index specified." };

        lock (Gate)
        {
            var job = Jobs.FirstOrDefault(j =>
                Nm(j).Equals(name, StringComparison.OrdinalIgnoreCase) && St(j) == "Queued");
            if (job == null)
                return new { ok = false, message = "'" + name + "' is not in the queue (only not-yet-started items can be removed)." };
            Jobs.Remove(job);
            SetMsg("Removed " + name + " from the queue.");
        }
        return new { ok = true, message = MsgSnapshot() };
    }

    // Reflect on the board any rebuild Sitecore reports that the scheduler is not
    // already tracking as Running (e.g. an in-flight rebuild that survived a
    // redeploy, or one started from the Sitecore control panel).
    static void ReconcileExternal(HashSet<string> rebuilding)
    {
        lock (Gate)
        {
            // adopted rebuilds that have since finished -> mark completed
            foreach (var j in Jobs.Where(j => IsExternal(j) && St(j) == "Running").ToList())
            {
                if (!rebuilding.Contains(Nm(j)))
                {
                    j["status"] = "Completed";
                    var end = DateTime.UtcNow;
                    j["endUtc"] = end.ToString("o");
                    object su;
                    if (j.TryGetValue("startUtc", out su) && su is string)
                    {
                        DateTime start = DateTime.Parse((string)su, null,
                            System.Globalization.DateTimeStyles.RoundtripKind);
                        j["durationSeconds"] = Math.Round((end - start).TotalSeconds, 1);
                    }
                }
            }

            // newly-seen rebuilds we aren't already tracking as Running -> adopt
            foreach (var name in rebuilding)
            {
                bool trackedRunning = Jobs.Any(j =>
                    Nm(j).Equals(name, StringComparison.OrdinalIgnoreCase) && St(j) == "Running");
                if (trackedRunning) continue;

                var adopted = NewJob(name, "Running");
                adopted["external"] = true;
                adopted["startUtc"] = DateTime.UtcNow.ToString("o"); // approximate: first time we saw it
                try { adopted["documentCount"] = (long?)ContentSearchManager.GetIndex(name).Summary.NumberOfDocuments; }
                catch { }
                Jobs.Insert(0, adopted); // show it at the top
            }
        }
    }

    static object RequestStop()
    {
        lock (Gate)
        {
            SetFlag("stopRequested", true);
            SetMsg("Stop requested. The current rebuild will finish; no further indexes will start.");
        }
        return new { ok = true, message = MsgSnapshot() };
    }

    // Clear only finished rows; queued/running entries are left untouched.
    static object ClearBoard()
    {
        lock (Gate)
        {
            int removed = Jobs.RemoveAll(j => St(j) == "Completed" || St(j) == "Failed");
            SetMsg(removed > 0 ? ("Cleared " + removed + " finished row(s).") : "Nothing to clear.");
        }
        return new { ok = true, message = MsgSnapshot() };
    }

    static object GetStatus()
    {
        var rebuilding = GetRebuildingNames();   // one scan, reused below
        ReconcileExternal(rebuilding);           // surface rebuilds we didn't start (survives redeploys)
        lock (Gate)
        {
            // Snapshot (copy list + each row) so serialisation can't collide with
            // the worker mutating a row on its own thread.
            var jobs = Jobs.Select(j => new Dictionary<string, object>(j)).ToList();
            return new
            {
                ok = true,
                workerRunning = GetFlag("workerRunning"),
                stopRequested = GetFlag("stopRequested"),
                anyRebuildRunning = rebuilding.Count > 0,
                message = GetMsg(),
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
                Dictionary<string, object> next;
                lock (Gate)
                {
                    // Deciding to exit and clearing workerRunning happen under the
                    // SAME lock as the queue check, so an index enqueued concurrently
                    // either is seen here or (re)starts the worker in StartRebuilds.
                    if (GetFlag("stopRequested"))
                    {
                        SetFlag("workerRunning", false);
                        SetFlag("stopRequested", false);
                        SetMsg("Stopped. " + Summary());
                        return;
                    }
                    next = Jobs.FirstOrDefault(j => St(j) == "Queued");
                    if (next == null)
                    {
                        SetFlag("workerRunning", false);
                        SetMsg("Idle. " + Summary());
                        return;
                    }
                }

                // Never start while any rebuild is running (ours already can't
                // overlap, but this also blocks on externally-triggered rebuilds).
                while (AnyRebuildRunning())
                {
                    bool stop; lock (Gate) { stop = GetFlag("stopRequested"); }
                    if (stop) { lock (Gate) { SetFlag("workerRunning", false); SetFlag("stopRequested", false); } return; }
                    Thread.Sleep(1000);
                }

                lock (Gate)
                {
                    if (GetFlag("stopRequested"))
                    {
                        SetFlag("workerRunning", false);
                        SetFlag("stopRequested", false);
                        SetMsg("Stopped. " + Summary());
                        return;
                    }
                    next["status"] = "Running";
                    next["startUtc"] = DateTime.UtcNow.ToString("o");
                    SetMsg("Rebuilding " + Nm(next) + " ...");
                }

                var sw = Stopwatch.StartNew();
                try
                {
                    var index = ContentSearchManager.GetIndex(Nm(next));
                    if (index == null) throw new InvalidOperationException("Index not found.");

                    var job = IndexCustodian.FullRebuild(index);   // hands off to Sitecore's job engine
                    while (job != null && !job.IsDone)
                    {
                        UpdateProgressFromJob(next, job);          // live "processed so far"
                        Thread.Sleep(500);
                    }

                    sw.Stop();
                    lock (Gate)
                    {
                        next["durationSeconds"] = Math.Round(sw.Elapsed.TotalSeconds, 1);
                        // Prefer the index's own reported document count; fall back to the
                        // job's final processed count if the summary is unavailable.
                        long? finalCount = SafeDocCount(index);
                        if (finalCount == null && job != null && job.Status != null)
                            finalCount = job.Status.Processed;
                        next["documentCount"] = finalCount;
                        next["endUtc"] = DateTime.UtcNow.ToString("o");
                        next["status"] = "Completed";
                        SetMsg("Completed " + Nm(next) + " in " + next["durationSeconds"] + "s.");
                    }
                }
                catch (Exception ex)
                {
                    sw.Stop();
                    lock (Gate)
                    {
                        next["durationSeconds"] = Math.Round(sw.Elapsed.TotalSeconds, 1);
                        next["endUtc"] = DateTime.UtcNow.ToString("o");
                        next["status"] = "Failed";
                        next["error"] = ex.Message;
                        SetMsg("Failed " + Nm(next) + ": " + ex.Message);
                    }
                }
            }
        }
        finally
        {
            // Safety net: normal exits already cleared these under lock above; this
            // covers any unexpected exception escaping the loop.
            lock (Gate) { SetFlag("workerRunning", false); SetFlag("stopRequested", false); }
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
        header { background:#1b1f24; color:#fff; padding:14px 24px; display:flex;
                 align-items:center; justify-content:space-between; flex-wrap:wrap; gap:10px; }
        header h1 { margin:0; font-size:18px; font-weight:600; }
        header p { margin:4px 0 0; color:#aeb6c0; font-size:12px; }
        nav a { color:#cfd6de; text-decoration:none; font-size:13px; padding:7px 12px;
                border:1px solid #3a414c; border-radius:7px; margin-left:8px; }
        nav a:hover { background:#2a2f37; color:#fff; }
        nav a.active { background:var(--accent); border-color:var(--accent); color:#fff; }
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
        .ext { font-weight:600; font-size:9.5px; text-transform:uppercase; letter-spacing:.3px;
               color:#7a4d00; opacity:.85; }
        .rm { padding:2px 9px; line-height:1; font-size:15px; border-radius:6px; color:var(--failed);
              border-color:#f0c9c5; }
        .rm:hover { background:var(--failed-bg); }
        .muted { color:var(--muted); }
        .err { color:var(--failed); font-size:12px; }
        .search { width:100%; padding:8px 10px; border:1px solid var(--line); border-radius:7px; margin-bottom:8px; }
    </style>
</head>
<body>
    <header>
        <div>
            <h1>Sitecore Index Rebuild Scheduler</h1>
            <p>Sequential, one-at-a-time index rebuilds &middot; Sitecore 10.2 + Solr</p>
        </div>
        <nav>
            <a href="IndexRebuildScheduler.aspx" class="active">Rebuild Scheduler</a>
            <a href="IndexStatus.aspx">Index Status</a>
            <a href="IndexQueueProcess.aspx">Queue Process</a>
            <a href="/sitecore/admin/">Admin Tools</a>
        </nav>
    </header>

    <div class="wrap">
        <div id="runningBanner" class="banner">A rebuild is currently running &mdash; new selections are added to the queue and will start automatically once it finishes.</div>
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
                        <button id="btnStart" class="primary" onclick="start()">Add to queue</button>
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
                            <tr><th style="width:40px;">#</th><th>Index</th><th style="width:120px;">Status</th>
                                <th style="width:100px;">Duration</th><th style="width:150px;">Documents processed</th>
                                <th style="width:60px;"></th></tr>
                        </thead>
                        <tbody id="board"><tr><td colspan="6" class="muted">No jobs yet.</td></tr></tbody>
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
        function removeFromQueue(name) {
            api('remove', 'index=' + encodeURIComponent(name)).then(function (r) {
                if (!r.ok) alert(r.message);
                refresh();
            });
        }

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
                var tag = j.external ? ' <span class="ext" title="Started outside this scheduler">external</span>' : '';
                var badgeLabel = j.status + tag;
                var action = (j.status === 'Queued')
                    ? '<button class="rm" title="Remove from queue" onclick="removeFromQueue(\'' +
                      j.name.replace(/\\/g, '\\\\').replace(/'/g, "\\'") + '\')">&times;</button>'
                    : '';
                return '<tr><td class="muted">' + (i + 1) + '</td>' +
                    '<td class="name">' + esc(j.name) + err + '</td>' +
                    '<td><span class="badge ' + cls + '">' + badgeLabel + '</span></td>' +
                    '<td>' + dur + '</td><td>' + docs + '</td>' +
                    '<td>' + action + '</td></tr>';
            });

            document.getElementById('board').innerHTML = rows.length ? rows.join('') :
                '<tr><td colspan="6" class="muted">No jobs yet.</td></tr>';
            document.getElementById('cQueued').textContent = q;
            document.getElementById('cRunning').textContent = run;
            document.getElementById('cDone').textContent = done;
            document.getElementById('cFail').textContent = fail;
            document.getElementById('cTotal').innerHTML = fmtDur(total);

            document.getElementById('btnStart').disabled = false; // queueing is always allowed
            document.getElementById('btnStop').disabled = !st.workerRunning || st.stopRequested;
        }

        function refresh() { return api('status').then(render); }

        loadIndexes();
        refresh();
        setInterval(refresh, 2000); // live polling
    </script>
</body>
</html>