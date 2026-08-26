<%@ Page Language="c#" Inherits="Sitecore.sitecore.admin.AdminPage" EnableEventValidation="false" AutoEventWireup="true" %>

<%@ Import Namespace="System" %>
<%@ Import Namespace="System.Collections.Generic" %>
<%@ Import Namespace="System.Linq" %>
<%@ Import Namespace="System.Text" %>
<%@ Import Namespace="System.Globalization" %>
<%@ Import Namespace="Sitecore" %>
<%@ Import Namespace="Sitecore.ContentSearch" %>
<%@ Import Namespace="Sitecore.ContentSearch.Maintenance" %>
<%@ Import Namespace="Sitecore.ContentSearch.Summary" %>

<%--
================================================================================
  Sitecore Index Status Viewer
  ------------------------------------------------------------------------------
  Read-only companion to IndexRebuildScheduler.aspx. Lists every index and,
  for each, whether a FULL rebuild has ever been performed, how long that
  rebuild took, when the index was last updated, throughput, and document count.

  Original idea: Maulik Darji. Reworked: cleaner data model, safe timezone
  handling, explicit "Full rebuild" column, sortable headers, live filter, and
  a shared nav that links to the Rebuild Scheduler.

  Deploy alongside the scheduler in: <webroot>\sitecore\admin\
  Security: inherits Sitecore's AdminPage + CheckSecurity (admin login required).
================================================================================
--%>

<!DOCTYPE html>
<html>
<head runat="server">
    <meta charset="utf-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1" />
    <title>Sitecore Index Status</title>
    <style>
        :root {
            --bg:#f4f5f7; --card:#fff; --ink:#1b1f24; --muted:#6b7480; --line:#e3e6ea;
            --accent:#d0021b; --done:#1a7f4b; --done-bg:#e7f6ed; --warn:#b26a00; --warn-bg:#fff4e0;
            --fail:#c0281d; --fail-bg:#fdecea;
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
        .wrap { max-width:1240px; margin:20px auto; padding:0 20px; }
        .card { background:var(--card); border:1px solid var(--line); border-radius:10px;
                box-shadow:0 1px 3px rgba(0,0,0,.05); }
        .card .body { padding:14px 16px; }
        .stat { display:flex; gap:26px; flex-wrap:wrap; margin-bottom:14px; }
        .stat .n { font-size:22px; font-weight:700; display:block; }
        .stat .l { font-size:11px; color:var(--muted); text-transform:uppercase; letter-spacing:.4px; }
        .bar { display:flex; gap:12px; align-items:center; flex-wrap:wrap; margin-bottom:12px; }
        .search { flex:1; min-width:220px; padding:8px 10px; border:1px solid var(--line); border-radius:7px; }
        .refresh { font-size:12px; color:var(--muted); }
        .refresh a { color:var(--accent); text-decoration:none; margin:0 3px; }
        .refresh a.sel { font-weight:700; text-decoration:underline; }
        table { width:100%; border-collapse:collapse; }
        th, td { text-align:left; padding:9px 10px; border-bottom:1px solid var(--line); vertical-align:middle; }
        th { font-size:11px; text-transform:uppercase; letter-spacing:.4px; color:var(--muted); white-space:nowrap; }
        th a { color:var(--muted); text-decoration:none; }
        th a:hover { color:var(--ink); }
        td.name { font-family:Consolas,monospace; font-size:12.5px; word-break:break-all; }
        td.num { text-align:right; font-variant-numeric:tabular-nums; }
        .badge { display:inline-block; padding:2px 9px; border-radius:999px; font-size:11px; font-weight:600; }
        .b-yes { color:var(--done); background:var(--done-bg); }
        .b-no  { color:var(--fail); background:var(--fail-bg); }
        .muted { color:var(--muted); }
        .foot { color:var(--muted); font-size:12px; margin-top:10px; }
    </style>
    <script type="text/javascript">
        // Auto-refresh: reload after ?refresh=<seconds>, preserving the URL.
        (function () {
            var m = /[?&]refresh=(\d+)/.exec(location.search);
            if (m && parseInt(m[1], 10) > 0) {
                setTimeout(function () { location.href = location.href; }, parseInt(m[1], 10) * 1000);
            }
        })();
        function filterRows() {
            var q = document.getElementById('search').value.toLowerCase();
            var rows = document.querySelectorAll('#tbl tbody tr');
            for (var i = 0; i < rows.length; i++) {
                var n = rows[i].getAttribute('data-name') || '';
                rows[i].style.display = n.indexOf(q) >= 0 ? '' : 'none';
            }
        }
    </script>
</head>
<body>
    <form id="Form1" runat="server">
        <header>
            <div>
                <h1>Sitecore Index Status</h1>
                <div class="sub">Read-only view &middot; full-rebuild history, timing &amp; document counts</div>
            </div>
            <nav>
                <a href="IndexRebuildScheduler.aspx">Rebuild Scheduler</a>
                <a href="IndexStatus.aspx" class="active">Index Status</a>
                <a href="IndexQueueProcess.aspx">Queue Process</a>
                <a href="/sitecore/admin/">Admin Tools</a>
            </nav>
        </header>

        <div class="wrap">
            <div class="card">
                <div class="body">
                    <div class="stat">
                        <div><span id="sTotal" class="n"><asp:Literal runat="server" ID="ltTotal" /></span><span class="l">Indexes</span></div>
                        <div><span class="n"><asp:Literal runat="server" ID="ltRebuilt" /></span><span class="l">Full-rebuilt</span></div>
                        <div><span class="n"><asp:Literal runat="server" ID="ltNever" /></span><span class="l">Never rebuilt</span></div>
                        <div><span class="n"><asp:Literal runat="server" ID="ltDocs" /></span><span class="l">Total documents</span></div>
                    </div>

                    <div class="bar">
                        <input id="search" class="search" placeholder="Filter indexes&hellip;" oninput="filterRows()" />
                        <span class="refresh"><asp:Literal runat="server" ID="ltRefresh" /></span>
                    </div>

                    <table id="tbl">
                        <thead>
                            <tr>
                                <th style="width:40px;">#</th>
                                <asp:Literal runat="server" ID="ltHeaders" />
                            </tr>
                        </thead>
                        <tbody>
                            <asp:Literal runat="server" ID="ltRows" />
                        </tbody>
                    </table>

                    <div class="foot"><asp:Literal runat="server" ID="ltFoot" /></div>
                </div>
            </div>
        </div>
    </form>
</body>
</html>

<script runat="server">

    protected override void OnInit(EventArgs e)
    {
        CheckSecurity(true); // admin-only (required)
        base.OnInit(e);
    }

    void Page_Load(object sender, EventArgs e)
    {
        string sort = (Request.QueryString["sort"] ?? "name").ToLowerInvariant();
        string dir = (Request.QueryString["dir"] ?? "asc").ToLowerInvariant();
        if (dir != "desc") dir = "asc";

        var rows = BuildRows();

        // ---- sort ----
        Func<LocalSearchIndex, object> key;
        switch (sort)
        {
            case "rebuild": key = r => r.FullRebuild ? 1 : 0; break;
            case "duration": key = r => r.RebuildTimeMs ?? -1; break;
            case "updated": key = r => r.LastUpdatedUtc ?? DateTime.MinValue; break;
            case "throughput": key = r => r.ThroughputPerSec; break;
            case "docs": key = r => r.DocumentCount; break;
            default: sort = "name"; key = r => r.IndexName; break;
        }
        rows = (dir == "desc" ? rows.OrderByDescending(key) : rows.OrderBy(key))
               .ThenBy(r => r.IndexName).ToList();

        // ---- summary ----
        ltTotal.Text = rows.Count.ToString();
        ltRebuilt.Text = rows.Count(r => r.FullRebuild).ToString();
        ltNever.Text = rows.Count(r => !r.FullRebuild).ToString();
        ltDocs.Text = rows.Sum(r => r.DocumentCount).ToString("N0");

        ltHeaders.Text = BuildHeaders(sort, dir);
        ltRefresh.Text = BuildRefreshNav(sort, dir);
        ltRows.Text = BuildRowsHtml(rows);
        ltFoot.Text = "Last loaded: " + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") +
                      " &middot; times shown in " + TimeZoneLabel + ".";
    }

    // ---- rendering -------------------------------------------------------
    private string BuildHeaders(string sort, string dir)
    {
        var sb = new StringBuilder();
        sb.Append(SortTh("Index name", "name", sort, dir, null));
        sb.Append(SortTh("Full rebuild", "rebuild", sort, dir, null));
        sb.Append(SortTh("Last rebuild time", "duration", sort, dir, null));
        sb.Append(SortTh("Last updated", "updated", sort, dir, null));
        sb.Append(SortTh("Items / sec", "throughput", sort, dir, "num"));
        sb.Append(SortTh("Documents", "docs", sort, dir, "num"));
        return sb.ToString();
    }

    private string SortTh(string label, string key, string curSort, string curDir, string cls)
    {
        string nextDir = (curSort == key && curDir == "asc") ? "desc" : "asc";
        string arrow = curSort == key ? (curDir == "asc" ? " &#9650;" : " &#9660;") : "";
        string refreshQs = RefreshQs();
        string href = string.Format("IndexStatus.aspx?sort={0}&dir={1}{2}", key, nextDir, refreshQs);
        string style = cls == "num" ? " style=\"text-align:right\"" : "";
        return string.Format("<th{0}><a href='{1}'>{2}{3}</a></th>", style, href, label, arrow);
    }

    private string BuildRowsHtml(List<LocalSearchIndex> rows)
    {
        if (rows.Count == 0)
            return "<tr><td colspan='7' class='muted'>No indexes found.</td></tr>";

        var sb = new StringBuilder();
        int i = 1;
        foreach (var r in rows)
        {
            string badge = r.FullRebuild
                ? "<span class='badge b-yes'>Yes</span>"
                : "<span class='badge b-no'>Never</span>";
            sb.AppendFormat(
                "<tr data-name='{0}'>" +
                "<td class='muted'>{1}</td>" +
                "<td class='name'>{2}</td>" +
                "<td>{3}</td>" +
                "<td>{4}</td>" +
                "<td>{5}</td>" +
                "<td class='num'>{6}</td>" +
                "<td class='num'>{7}</td>" +
                "</tr>",
                Enc(r.IndexName.ToLowerInvariant()), i++, Enc(r.IndexName), badge,
                r.RebuildDuration, r.LastUpdatedDisplay, r.ThroughputDisplay,
                r.DocumentCount.ToString("N0"));
        }
        return sb.ToString();
    }

    private string BuildRefreshNav(string sort, string dir)
    {
        int cur; int.TryParse(Request.QueryString["refresh"], out cur);
        var sb = new StringBuilder("Auto-refresh: ");
        Action<string, int> add = (label, secs) =>
        {
            string sel = cur == secs ? " sel" : "";
            string href = string.Format("IndexStatus.aspx?sort={0}&dir={1}{2}",
                sort, dir, secs > 0 ? "&refresh=" + secs : "");
            sb.AppendFormat("<a class='{0}' href='{1}'>{2}</a>", sel.Trim(), href, label);
        };
        add("Off", 0);
        foreach (int s in new[] { 5, 10, 30, 60 }) add(s + "s", s);
        return sb.ToString();
    }

    private string RefreshQs()
    {
        int cur; int.TryParse(Request.QueryString["refresh"], out cur);
        return cur > 0 ? "&refresh=" + cur : "";
    }

    private static string Enc(string s) { return HttpUtility.HtmlEncode(s ?? ""); }

    // ---- data ------------------------------------------------------------
    private List<LocalSearchIndex> BuildRows()
    {
        var result = new List<LocalSearchIndex>();
        foreach (var index in ContentSearchManager.Indexes)
        {
            int? rebuildMs = GetIndexRebuildTime(index);
            long docCount = 0;
            try
            {
                var summary = GetIndexSummary(index);
                if (summary != null) docCount = summary.NumberOfDocuments;
            }
            catch { /* summary unavailable for this index */ }

            bool fullRebuilt = rebuildMs.HasValue && rebuildMs.Value > 0;
            float throughput = GetThroughput(docCount, rebuildMs ?? 0);
            DateTime? updatedUtc = GetLastUpdatedUtc(index);

            result.Add(new LocalSearchIndex
            {
                IndexName = index.Name,
                FullRebuild = fullRebuilt,
                RebuildTimeMs = rebuildMs,
                RebuildDuration = fullRebuilt ? FormatDuration(rebuildMs) : "<span class='muted'>&mdash;</span>",
                LastUpdatedUtc = updatedUtc,
                LastUpdatedDisplay = FormatLocal(updatedUtc),
                ThroughputPerSec = throughput,
                ThroughputDisplay = throughput > 0 ? Math.Round(throughput).ToString("N0")
                                                   : "<span class='muted'>&mdash;</span>",
                DocumentCount = docCount
            });
        }
        return result;
    }

    private static int? GetIndexRebuildTime(ISearchIndex index)
    {
        string s = index.PropertyStore.Get(IndexProperties.RebuildTime);
        int v;
        if (string.IsNullOrEmpty(s)) return null;
        return int.TryParse(s, out v) ? v : 0;
    }

    private static DateTime? GetLastUpdatedUtc(ISearchIndex index)
    {
        string iso = index.PropertyStore.Get(IndexProperties.LastUpdatedKey);
        if (string.IsNullOrEmpty(iso)) return null;
        DateTime dt = DateUtil.IsoDateToDateTime(iso, DateTime.MinValue);
        return dt == DateTime.MinValue ? (DateTime?)null : dt; // stored as UTC
    }

    private ISearchIndexSummary GetIndexSummary(ISearchIndex index)
    {
        var src = index as IIndexSummarySource;
        if (src == null) return null;
        var client = src.GetClient();
        return client == null ? null : client.RequestSummary();
    }

    private static float GetThroughput(long docs, int rebuildMs)
    {
        int secs = rebuildMs / 1000;
        return (docs < 1 || secs < 1) ? 0f : (float)docs / secs;
    }

    // ---- formatting ------------------------------------------------------
    private static string FormatDuration(int? ms)
    {
        if (!ms.HasValue || ms.Value <= 0) return "<span class='muted'>&mdash;</span>";
        double sec = ms.Value / 1000.0;
        if (sec < 1) return ms.Value + " ms";
        if (sec < 120) return Math.Round(sec, 1) + " s";
        double min = sec / 60.0;
        if (min < 60) return Math.Round(min, 1) + " min";
        return Math.Round(min / 60.0, 2) + " hr";
    }

    // Lazily resolved display timezone: prefer Eastern, fall back to UTC if the
    // OS has no such zone (avoids the original page throwing on some servers).
    private static TimeZoneInfo _tz;
    private static bool _tzResolved;
    private static TimeZoneInfo DisplayTz
    {
        get
        {
            if (!_tzResolved)
            {
                try { _tz = TimeZoneInfo.FindSystemTimeZoneById("Eastern Standard Time"); }
                catch { _tz = null; }
                _tzResolved = true;
            }
            return _tz;
        }
    }
    private static string TimeZoneLabel { get { return DisplayTz != null ? "Eastern time" : "UTC"; } }

    private static string FormatLocal(DateTime? utc)
    {
        if (!utc.HasValue) return "<span class='muted'>Never</span>";
        DateTime shown = DisplayTz != null ? TimeZoneInfo.ConvertTimeFromUtc(utc.Value, DisplayTz) : utc.Value;
        return shown.ToString("yyyy-MM-dd HH:mm");
    }

    public class LocalSearchIndex
    {
        public string IndexName { get; set; }
        public bool FullRebuild { get; set; }
        public int? RebuildTimeMs { get; set; }
        public string RebuildDuration { get; set; }
        public DateTime? LastUpdatedUtc { get; set; }
        public string LastUpdatedDisplay { get; set; }
        public float ThroughputPerSec { get; set; }
        public string ThroughputDisplay { get; set; }
        public long DocumentCount { get; set; }
    }

</script>
