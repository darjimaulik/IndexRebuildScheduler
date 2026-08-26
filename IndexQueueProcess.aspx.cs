using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Text;
using System.Threading;
using System.Web;
using System.Web.UI;
using Newtonsoft.Json;
using Sitecore;
using Sitecore.ContentSearch;
using Sitecore.ContentSearch.Maintenance;
using Sitecore.ContentSearch.Summary;

namespace IndexTools;

/// <summary>
/// Code-behind for the Index Queue Process admin page. Merges the Rebuild Scheduler
/// (a sequential, one-at-a-time rebuild queue) and the Index Status viewer (a full-width
/// sortable/filterable table of every index) onto one page.
///
/// The rebuild queue/worker is stored in <see cref="HttpApplicationState"/> under the keys
/// IRS_Gate / IRS_Jobs / IRS_Ctl using plain BCL types, so it survives .aspx recompiles and is
/// SHARED with the sibling IndexRebuildScheduler.aspx (one queue, one worker across both pages).
///
/// Deliberate deviations from the global coding standard, justified by this page's architecture:
///   * "No static classes that hold data/state" — the queue/worker is intentionally static so it
///     survives .aspx recompiles and is shared cross-page. Making it instance/DI would reintroduce
///     the previously-fixed "ghost queue" bug.
///   * "Use DI for services" — a runtime-compiled drop-in page (CodeFile, no /bin build) has no
///     composition root; the static ContentSearchManager facade is intentional.
///   * "One type per file" — <see cref="LocalSearchIndex"/> stays in this file; a loose .cs in
///     \sitecore\admin\ is not compiled by CodeFile and App_Code is out of scope.
///   * "Private fields readonly" — <see cref="App"/>, <see cref="Tz"/>, <see cref="TzResolved"/>
///     are legitimately lazy-assigned; only <see cref="EpochUtc"/> is readonly.
///   * "Prefer init/records for DTOs" — not usable here: .NET Framework 4.8 lacks
///     System.Runtime.CompilerServices.IsExternalInit, which init accessors require (CS0518),
///     so LocalSearchIndex uses get/set. (Target-typed new(), file-scoped namespaces and switch
///     expressions are fine — they need no runtime support type.)
///   * Best-effort empty catch blocks are intentional (transient index/summary faults must not
///     break the page); they swallow rather than log to keep this dependency-free.
/// </summary>
public partial class IndexQueueProcess : Page
{
    // =====================================================================================
    //  Shared scheduler state (app-domain-wide; identical contract to IndexRebuildScheduler.aspx).
    //  The IRS_* keys, the job dictionary field names, and the JSON property names are a
    //  cross-page/client contract and MUST NOT be renamed.
    // =====================================================================================

    private static HttpApplicationState App;

    private static object Gate => App["IRS_Gate"];

    private static List<Dictionary<string, object>> Jobs => (List<Dictionary<string, object>>)App["IRS_Jobs"];

    private static Dictionary<string, object> Ctl => (Dictionary<string, object>)App["IRS_Ctl"];

    /// <summary>Creates the shared Application-state containers once per app domain.</summary>
    private static void _EnsureState()
    {
        if (App["IRS_Gate"] != null)
        {
            return;
        }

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
                App["IRS_Gate"] = new object();
            }
        }
        finally
        {
            App.UnLock();
        }
    }

    private static bool _GetFlag(string key) => Ctl.TryGetValue(key, out object value) && value is bool flag && flag;

    private static void _SetFlag(string key, bool value) => Ctl[key] = value;

    private static void _SetMsg(string message) => Ctl["message"] = message;

    private static string _GetMsg() => Ctl.TryGetValue("message", out object value) ? value as string ?? "" : "";

    private static string _MsgSnapshot()
    {
        lock (Gate)
        {
            return _GetMsg();
        }
    }

    private static Dictionary<string, object> _NewJob(string name, string status) => new()
    {
        { "name", name }, { "status", status }, { "startUtc", null }, { "endUtc", null },
        { "durationSeconds", null }, { "documentCount", null }, { "total", null },
        { "external", false }, { "error", null }
    };

    private static string _JobStatus(Dictionary<string, object> job) => (string)job["status"];

    private static string _JobName(Dictionary<string, object> job) => (string)job["name"];

    private static bool _IsExternal(Dictionary<string, object> job) =>
        job.TryGetValue("external", out object value) && value is bool flag && flag;

    /// <summary>Compact "N completed, M failed[, K left queued]." for status messages. Caller holds the lock.</summary>
    private static string _Summary()
    {
        int completed = Jobs.Count(j => _JobStatus(j) == "Completed");
        int failed = Jobs.Count(j => _JobStatus(j) == "Failed");
        int queued = Jobs.Count(j => _JobStatus(j) == "Queued");

        return $"{completed} completed, {failed} failed{(queued > 0 ? $", {queued} left queued." : ".")}";
    }

    // ---- detail-table outputs read by the markup (must stay protected) --------------------
    protected string RowsHtml = "";
    protected string StatTotal = "0", StatRebuilt = "0", StatNever = "0", StatDocs = "0";
    protected string TzLabel = "UTC", LoadedAt = "";

    /// <summary>
    /// Entry point. Serves the JSON action endpoints (status/rows/start/remove/stop/clear) when an
    /// <c>action</c> query parameter is present, otherwise renders the full page. Admin-only.
    /// </summary>
    protected void Page_Load(object sender, EventArgs e)
    {
        if (!Sitecore.Context.User.IsAdministrator)
        {
            Response.StatusCode = 403;
            Response.Write("Administrator access required.");
            Response.End();
            return;
        }

        if (App == null)
        {
            App = this.Application; // same singleton across all page versions
        }

        _EnsureState();

        string action = (Request["action"] ?? "").ToLowerInvariant();
        if (!string.IsNullOrEmpty(action))
        {
            Response.ContentType = "application/json";
            Response.Cache.SetCacheability(HttpCacheability.NoCache);
            try
            {
                object result = action switch
                {
                    "start" => _StartRebuilds(Request["indexes"]),
                    "remove" => _RemoveFromQueue(Request["index"]),
                    "stop" => _RequestStop(),
                    "clear" => _ClearBoard(),
                    "status" => _GetStatus(),
                    "rows" => _BuildRowsPayload(),
                    _ => new { ok = false, message = "Unknown action." }
                };
                _WriteJson(result);
            }
            catch (Exception ex)
            {
                _WriteJson(new { ok = false, message = ex.Message });
            }

            Response.End();
            return;
        }

        _BuildRowsPayload(); // sets RowsHtml + stat fields for the initial full-page render
    }

    private void _WriteJson(object payload) => Response.Write(JsonConvert.SerializeObject(payload));

    // ---- data helpers -----------------------------------------------------------------------

    /// <summary>Every index name, ordered case-insensitively.</summary>
    private static IReadOnlyList<string> _GetAllIndexNames() =>
        ContentSearchManager.Indexes.Select(i => i.Name)
            .OrderBy(n => n, StringComparer.OrdinalIgnoreCase).ToList();

    /// <summary>Names of every index Sitecore currently reports as rebuilding (ours or external).</summary>
    private static HashSet<string> _GetRebuildingNames()
    {
        HashSet<string> names = new(StringComparer.OrdinalIgnoreCase);
        try
        {
            foreach (ISearchIndex index in ContentSearchManager.Indexes)
            {
                if (IndexCustodian.IsRebuilding(index))
                {
                    names.Add(index.Name);
                }
            }
        }
        catch
        {
            // transient enumeration fault; return what we have
        }

        return names;
    }

    private static bool _AnyRebuildRunning() => _GetRebuildingNames().Count > 0;

    private static long? _SafeDocCount(ISearchIndex index)
    {
        try
        {
            return index.Summary.NumberOfDocuments;
        }
        catch
        {
            return null; // summary unavailable
        }
    }

    /// <summary>Copies the rebuild job's live progress (items processed / total) onto the job row.</summary>
    private static void _UpdateProgressFromJob(Dictionary<string, object> jobRow, dynamic sitecoreJob)
    {
        if (jobRow is null)
        {
            throw new ArgumentNullException(nameof(jobRow));
        }

        try
        {
            dynamic status = sitecoreJob.Status;
            if (status == null)
            {
                return;
            }

            long processed = status.Processed;
            long total = status.Total;
            lock (Gate)
            {
                jobRow["documentCount"] = (long?)processed;
                jobRow["total"] = total > 0 ? (long?)total : null;
            }
        }
        catch
        {
            // status not yet available
        }
    }

    // ---- actions ----------------------------------------------------------------------------

    /// <summary>
    /// Enqueues the given comma-separated indexes. Always allowed, even while a rebuild runs; the
    /// worker starts them one at a time and never overlaps a running rebuild.
    /// </summary>
    private static object _StartRebuilds(string csvIndexes)
    {
        List<string> requested = (csvIndexes ?? "")
            .Split(new[] { ',' }, StringSplitOptions.RemoveEmptyEntries)
            .Select(s => s.Trim()).Where(s => s.Length > 0)
            .Distinct(StringComparer.OrdinalIgnoreCase).ToList();

        if (requested.Count == 0)
        {
            return new { ok = false, message = "No indexes selected." };
        }

        HashSet<string> valid = new(_GetAllIndexNames(), StringComparer.OrdinalIgnoreCase);
        bool needStart = false;
        int added = 0, skipped = 0;

        lock (Gate)
        {
            foreach (string name in requested)
            {
                if (!valid.Contains(name))
                {
                    skipped++;
                    continue;
                }

                if (Jobs.Any(j => _JobName(j).Equals(name, StringComparison.OrdinalIgnoreCase)
                                  && (_JobStatus(j) == "Queued" || _JobStatus(j) == "Running")))
                {
                    skipped++;
                    continue;
                }

                Jobs.Add(_NewJob(name, "Queued"));
                added++;
            }

            _SetMsg(added > 0
                ? $"Queued {added} index(es){(skipped > 0 ? $" ({skipped} already queued/running)." : ".")}"
                : "Nothing added — selected indexes are already queued or running.");

            if (added > 0 && !_GetFlag("workerRunning"))
            {
                _SetFlag("workerRunning", true);
                _SetFlag("stopRequested", false);
                needStart = true;
            }
        }

        if (needStart)
        {
            new Thread(_WorkerLoop) { IsBackground = true, Name = "IndexRebuildScheduler" }.Start();
        }

        return new { ok = true, message = _MsgSnapshot(), added };
    }

    /// <summary>Removes a not-yet-started index from the queue.</summary>
    private static object _RemoveFromQueue(string name)
    {
        name = (name ?? "").Trim();
        if (name.Length == 0)
        {
            return new { ok = false, message = "No index specified." };
        }

        lock (Gate)
        {
            Dictionary<string, object> job = Jobs.FirstOrDefault(j =>
                _JobName(j).Equals(name, StringComparison.OrdinalIgnoreCase) && _JobStatus(j) == "Queued");

            if (job == null)
            {
                return new { ok = false, message = $"'{name}' is not in the queue (only not-yet-started items can be removed)." };
            }

            Jobs.Remove(job);
            _SetMsg($"Removed {name} from the queue.");
        }

        return new { ok = true, message = _MsgSnapshot() };
    }

    /// <summary>
    /// Reflects on the board any rebuild Sitecore reports that we are not already tracking as
    /// Running (e.g. an in-flight rebuild that survived a redeploy, or one started elsewhere).
    /// </summary>
    private static void _ReconcileExternal(HashSet<string> rebuilding)
    {
        if (rebuilding is null)
        {
            throw new ArgumentNullException(nameof(rebuilding));
        }

        lock (Gate)
        {
            foreach (Dictionary<string, object> job in Jobs.Where(j => _IsExternal(j) && _JobStatus(j) == "Running").ToList())
            {
                if (rebuilding.Contains(_JobName(job)))
                {
                    continue;
                }

                job["status"] = "Completed";
                DateTime end = DateTime.UtcNow;
                job["endUtc"] = end.ToString("o");

                if (job.TryGetValue("startUtc", out object startValue) && startValue is string startIso)
                {
                    DateTime start = DateTime.Parse(startIso, null, DateTimeStyles.RoundtripKind);
                    job["durationSeconds"] = Math.Round((end - start).TotalSeconds, 1);
                }
            }

            foreach (string name in rebuilding)
            {
                if (Jobs.Any(j => _JobName(j).Equals(name, StringComparison.OrdinalIgnoreCase) && _JobStatus(j) == "Running"))
                {
                    continue;
                }

                Dictionary<string, object> adopted = _NewJob(name, "Running");
                adopted["external"] = true;
                adopted["startUtc"] = DateTime.UtcNow.ToString("o");
                try
                {
                    adopted["documentCount"] = (long?)ContentSearchManager.GetIndex(name).Summary.NumberOfDocuments;
                }
                catch
                {
                    // summary unavailable; leave document count unset
                }

                Jobs.Insert(0, adopted);
            }
        }
    }

    /// <summary>Requests the worker to stop after the current rebuild finishes.</summary>
    private static object _RequestStop()
    {
        lock (Gate)
        {
            _SetFlag("stopRequested", true);
            _SetMsg("Stop requested. The current rebuild will finish; no further indexes will start.");
        }

        return new { ok = true, message = _MsgSnapshot() };
    }

    /// <summary>Clears only finished (Completed/Failed) rows; queued/running entries are left alone.</summary>
    private static object _ClearBoard()
    {
        lock (Gate)
        {
            int removed = Jobs.RemoveAll(j => _JobStatus(j) == "Completed" || _JobStatus(j) == "Failed");
            _SetMsg(removed > 0 ? $"Cleared {removed} finished row(s)." : "Nothing to clear.");
        }

        return new { ok = true, message = _MsgSnapshot() };
    }

    /// <summary>Snapshot of the queue/worker state for the polling client (running + queue sections).</summary>
    private static object _GetStatus()
    {
        HashSet<string> rebuilding = _GetRebuildingNames();
        _ReconcileExternal(rebuilding);

        // Resolve/compute the recycle time OUTSIDE the Gate lock so the one-time IIS read never
        // blocks the queue lock. RecycleSourceLabel is set by the resolution inside _NextRecycleUtc.
        string recycleAtUtc = _NextRecycleUtc()?.ToString("o");
        string recycleSource = RecycleSourceLabel;

        lock (Gate)
        {
            List<Dictionary<string, object>> jobs = Jobs.Select(j => new Dictionary<string, object>(j)).ToList();
            return new
            {
                ok = true,
                workerRunning = _GetFlag("workerRunning"),
                stopRequested = _GetFlag("stopRequested"),
                anyRebuildRunning = rebuilding.Count > 0,
                message = _GetMsg(),
                serverTimeUtc = DateTime.UtcNow.ToString("o"),
                recycleAtUtc,
                recycleWarnMinutes = RecycleWarnMinutes,
                recycleSource,
                jobs
            };
        }
    }

    /// <summary>
    /// The sequential worker: processes the queue one index at a time, never overlapping a running
    /// rebuild (ours or external), until the queue drains or a stop is requested.
    /// </summary>
    private static void _WorkerLoop()
    {
        try
        {
            while (true)
            {
                Dictionary<string, object> next;
                lock (Gate)
                {
                    if (_GetFlag("stopRequested"))
                    {
                        _SetFlag("workerRunning", false);
                        _SetFlag("stopRequested", false);
                        _SetMsg($"Stopped. {_Summary()}");
                        return;
                    }

                    next = Jobs.FirstOrDefault(j => _JobStatus(j) == "Queued");
                    if (next == null)
                    {
                        _SetFlag("workerRunning", false);
                        _SetMsg($"Idle. {_Summary()}");
                        return;
                    }
                }

                while (_AnyRebuildRunning())
                {
                    bool stop;
                    lock (Gate)
                    {
                        stop = _GetFlag("stopRequested");
                    }

                    if (stop)
                    {
                        lock (Gate)
                        {
                            _SetFlag("workerRunning", false);
                            _SetFlag("stopRequested", false);
                        }

                        return;
                    }

                    Thread.Sleep(1000);
                }

                lock (Gate)
                {
                    if (_GetFlag("stopRequested"))
                    {
                        _SetFlag("workerRunning", false);
                        _SetFlag("stopRequested", false);
                        _SetMsg($"Stopped. {_Summary()}");
                        return;
                    }

                    next["status"] = "Running";
                    next["startUtc"] = DateTime.UtcNow.ToString("o");
                    _SetMsg($"Rebuilding {_JobName(next)} ...");
                }

                Stopwatch sw = Stopwatch.StartNew();
                try
                {
                    ISearchIndex index = ContentSearchManager.GetIndex(_JobName(next));
                    if (index == null)
                    {
                        throw new InvalidOperationException("Index not found.");
                    }

                    // FullRebuild returns Sitecore.Jobs.Job on some builds and BaseJob on others;
                    // `var` keeps this version-agnostic (both expose IsDone / Status).
                    var job = IndexCustodian.FullRebuild(index);
                    while (job != null && !job.IsDone)
                    {
                        _UpdateProgressFromJob(next, job);
                        Thread.Sleep(500);
                    }

                    sw.Stop();
                    lock (Gate)
                    {
                        next["durationSeconds"] = Math.Round(sw.Elapsed.TotalSeconds, 1);

                        // Prefer the index's own document count; fall back to the job's final processed count.
                        long? finalCount = _SafeDocCount(index);
                        if (finalCount == null && job != null && job.Status != null)
                        {
                            finalCount = job.Status.Processed;
                        }

                        next["documentCount"] = finalCount;
                        next["endUtc"] = DateTime.UtcNow.ToString("o");
                        next["status"] = "Completed";
                        _SetMsg($"Completed {_JobName(next)} in {next["durationSeconds"]}s.");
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
                        _SetMsg($"Failed {_JobName(next)}: {ex.Message}");
                    }
                }
            }
        }
        finally
        {
            // Safety net for an unexpected exception escaping the loop.
            lock (Gate)
            {
                _SetFlag("workerRunning", false);
                _SetFlag("stopRequested", false);
            }
        }
    }

    // =====================================================================================
    //  Detail table — server-rendered on GET, then sorted/filtered client-side.
    // =====================================================================================

    private static readonly DateTime EpochUtc = new(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc);

    /// <summary>
    /// Builds the detail rows + summary counts. Sets the protected fields for the initial full-page
    /// render AND returns the same data as a payload for the periodic 'rows' AJAX refresh.
    /// </summary>
    private object _BuildRowsPayload()
    {
        List<LocalSearchIndex> rows = new();
        foreach (ISearchIndex index in ContentSearchManager.Indexes)
        {
            int? rebuildMs = _GetIndexRebuildTime(index);

            long docCount = 0;
            try
            {
                ISearchIndexSummary summary = _GetIndexSummary(index);
                if (summary != null)
                {
                    docCount = summary.NumberOfDocuments;
                }
            }
            catch
            {
                // summary unavailable for this index
            }

            bool fullRebuild = rebuildMs.HasValue && rebuildMs.Value > 0;
            float throughput = _GetThroughput(docCount, rebuildMs ?? 0);
            DateTime? updated = _GetLastUpdatedUtc(index);

            rows.Add(new LocalSearchIndex
            {
                IndexName = index.Name,
                FullRebuild = fullRebuild,
                RebuildTimeMs = rebuildMs,
                RebuildDuration = fullRebuild ? _FormatDuration(rebuildMs) : "<span class='muted'>&mdash;</span>",
                LastUpdatedUtc = updated,
                LastUpdatedDisplay = _FormatLocal(updated),
                ThroughputPerSec = throughput,
                ThroughputDisplay = throughput > 0 ? Math.Round(throughput).ToString("N0") : "<span class='muted'>&mdash;</span>",
                DocumentCount = docCount
            });
        }

        rows = rows.OrderBy(r => r.IndexName, StringComparer.OrdinalIgnoreCase).ToList();

        StatTotal = rows.Count.ToString();
        StatRebuilt = rows.Count(r => r.FullRebuild).ToString();
        StatNever = rows.Count(r => !r.FullRebuild).ToString();
        StatDocs = rows.Sum(r => r.DocumentCount).ToString("N0");
        LoadedAt = DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss");

        StringBuilder sb = new();
        int rowNumber = 1;
        foreach (LocalSearchIndex row in rows)
        {
            string badge = row.FullRebuild
                ? "<span class='badge b-yes'>Yes</span>"
                : "<span class='badge b-no'>Never</span>";
            string nameEnc = _Enc(row.IndexName);
            long updatedEpoch = row.LastUpdatedUtc.HasValue
                ? (long)(DateTime.SpecifyKind(row.LastUpdatedUtc.Value, DateTimeKind.Utc) - EpochUtc).TotalMilliseconds
                : 0;

            sb.AppendFormat(
                "<tr data-name='{0}' data-rebuild='{1}' data-duration='{2}' data-updated='{3}' data-throughput='{4}' data-docs='{5}'>" +
                "<td class='sel'><input type='checkbox' value=\"{6}\"></td>" +
                "<td class='muted rownum'>{7}</td>" +
                "<td class='name'>{6}</td>" +
                "<td>{8}</td><td>{9}</td><td>{10}</td>" +
                "<td class='num'>{11}</td><td class='num'>{12}</td></tr>",
                _Enc(row.IndexName.ToLowerInvariant()),
                row.FullRebuild ? 1 : 0,
                row.RebuildTimeMs ?? -1,
                updatedEpoch,
                row.ThroughputPerSec.ToString(CultureInfo.InvariantCulture),
                row.DocumentCount,
                nameEnc, rowNumber++,
                badge, row.RebuildDuration, row.LastUpdatedDisplay,
                row.ThroughputDisplay, row.DocumentCount.ToString("N0"));
        }

        RowsHtml = sb.Length > 0
            ? sb.ToString()
            : "<tr><td colspan='8' class='muted'>No indexes found.</td></tr>";

        return new
        {
            ok = true,
            rows = RowsHtml,
            total = StatTotal,
            rebuilt = StatRebuilt,
            never = StatNever,
            docs = StatDocs,
            loadedAt = LoadedAt,
            tz = TzLabel
        };
    }

    /// <summary>The last full-rebuild duration (ms) recorded for the index, or null if never rebuilt.</summary>
    private static int? _GetIndexRebuildTime(ISearchIndex index)
    {
        if (index is null)
        {
            throw new ArgumentNullException(nameof(index));
        }

        string stored = index.PropertyStore.Get(IndexProperties.RebuildTime);
        if (string.IsNullOrEmpty(stored))
        {
            return null;
        }

        return int.TryParse(stored, out int value) ? value : 0;
    }

    /// <summary>The index's last-updated timestamp (UTC), or null if never updated.</summary>
    private static DateTime? _GetLastUpdatedUtc(ISearchIndex index)
    {
        if (index is null)
        {
            throw new ArgumentNullException(nameof(index));
        }

        string iso = index.PropertyStore.Get(IndexProperties.LastUpdatedKey);
        if (string.IsNullOrEmpty(iso))
        {
            return null;
        }

        DateTime updated = DateUtil.IsoDateToDateTime(iso, DateTime.MinValue);
        return updated == DateTime.MinValue ? (DateTime?)null : updated;
    }

    private static ISearchIndexSummary _GetIndexSummary(ISearchIndex index)
    {
        if (index is null)
        {
            throw new ArgumentNullException(nameof(index));
        }

        return index is IIndexSummarySource source ? source.GetClient()?.RequestSummary() : null;
    }

    private static float _GetThroughput(long docs, int rebuildMs)
    {
        int seconds = rebuildMs / 1000;
        return docs < 1 || seconds < 1 ? 0f : (float)docs / seconds;
    }

    /// <summary>Human-friendly duration from a millisecond count (or an em-dash when never rebuilt).</summary>
    private static string _FormatDuration(int? ms)
    {
        if (!ms.HasValue || ms.Value <= 0)
        {
            return "<span class='muted'>&mdash;</span>";
        }

        double seconds = ms.Value / 1000.0;
        if (seconds < 1)
        {
            return $"{ms.Value} ms";
        }

        if (seconds < 120)
        {
            return $"{Math.Round(seconds, 1)} s";
        }

        double minutes = seconds / 60.0;
        return minutes < 60 ? $"{Math.Round(minutes, 1)} min" : $"{Math.Round(minutes / 60.0, 2)} hr";
    }

    // Lazily-resolved display timezone: prefer Eastern, fall back to UTC if the OS lacks the zone.
    private static TimeZoneInfo Tz;
    private static bool TzResolved;

    private static TimeZoneInfo DisplayTz
    {
        get
        {
            if (!TzResolved)
            {
                try
                {
                    Tz = TimeZoneInfo.FindSystemTimeZoneById("Eastern Standard Time");
                }
                catch
                {
                    Tz = null; // zone not present on this OS
                }

                TzResolved = true;
            }

            return Tz;
        }
    }

    private string _FormatLocal(DateTime? utc)
    {
        TzLabel = DisplayTz != null ? "Eastern time" : "UTC";
        if (!utc.HasValue)
        {
            return "<span class='muted'>Never</span>";
        }

        DateTime shown = DisplayTz != null
            ? TimeZoneInfo.ConvertTimeFromUtc(DateTime.SpecifyKind(utc.Value, DateTimeKind.Utc), DisplayTz)
            : utc.Value;

        return shown.ToString("yyyy-MM-dd HH:mm");
    }

    private static string _Enc(string s) => HttpUtility.HtmlEncode(s ?? "");

    // =====================================================================================
    //  App-pool recycle warning.
    //  The next recycle time is read ONCE per app domain from the live IIS app-pool config
    //  (Microsoft.Web.Administration via reflection — no compile-time dependency, no web.config
    //  change) and cached in statics for the life of the worker process. That is the right
    //  lifetime: a recycle ends the process and clears the cache. If the IIS read is unavailable
    //  (assembly missing, or the pool identity cannot read applicationHost.config) it falls back
    //  to the RecycleSchedule constant below.
    //
    //  Only "regular interval" and "specific times" recycles are predictable; memory-limit,
    //  request-count, config/bin-change and manual (iisreset) recycles give no advance notice.
    // =====================================================================================

    // Fallback only — used when the live IIS config cannot be read. Server-local 24-hour "HH:mm".
    private static readonly string[] RecycleSchedule = { "03:00" };
    private const int RecycleWarnMinutes = 15;

    private static readonly object RecycleGate = new();
    private static bool RecycleResolved;
    private static int RecycleIntervalMinutes;                 // 0 = no interval recycle
    private static List<TimeSpan> RecycleTimes = new();        // specific times of day
    private static string RecycleSourceLabel = "configured schedule";
    private static DateTime WorkerStartUtc;

    /// <summary>
    /// Resolves the recycle configuration once per app domain: the live IIS app-pool settings when
    /// readable, otherwise the <see cref="RecycleSchedule"/> fallback. Cached for the process life.
    /// </summary>
    private static void _EnsureRecycleResolved()
    {
        if (RecycleResolved)
        {
            return;
        }

        lock (RecycleGate)
        {
            if (RecycleResolved)
            {
                return;
            }

            try
            {
                WorkerStartUtc = Process.GetCurrentProcess().StartTime.ToUniversalTime();
            }
            catch
            {
                WorkerStartUtc = DateTime.UtcNow; // extremely unlikely; keeps interval math sane
            }

            if (_TryReadIisRecycle(out int intervalMinutes, out List<TimeSpan> times))
            {
                RecycleIntervalMinutes = intervalMinutes;
                RecycleTimes = times;
                RecycleSourceLabel = "IIS config";
            }
            else
            {
                RecycleIntervalMinutes = 0;
                RecycleTimes = _ParseTimes(RecycleSchedule);
                RecycleSourceLabel = "configured schedule";
            }

            RecycleResolved = true;
        }
    }

    /// <summary>
    /// Reads the current app pool's periodic-restart interval and specific times from IIS via
    /// reflection into Microsoft.Web.Administration. Returns false (caller falls back) on any
    /// failure: missing assembly, no permission to read applicationHost.config, pool not found, or
    /// an unexpected object model.
    /// </summary>
    private static bool _TryReadIisRecycle(out int intervalMinutes, out List<TimeSpan> times)
    {
        intervalMinutes = 0;
        times = new List<TimeSpan>();

        string poolName = Environment.GetEnvironmentVariable("APP_POOL_ID");
        if (string.IsNullOrEmpty(poolName))
        {
            return false;
        }

        object serverManager = null;
        try
        {
            string windir = Environment.GetEnvironmentVariable("windir");
            string dll = Path.Combine(windir ?? "", "System32", "inetsrv", "Microsoft.Web.Administration.dll");
            Assembly asm = Assembly.LoadFrom(dll);

            Type smType = asm.GetType("Microsoft.Web.Administration.ServerManager");
            if (smType == null)
            {
                return false;
            }

            serverManager = Activator.CreateInstance(smType);
            object pools = smType.GetProperty("ApplicationPools")?.GetValue(serverManager);
            if (pools == null)
            {
                return false;
            }

            object pool = null;
            foreach (object candidate in (System.Collections.IEnumerable)pools)
            {
                string name = candidate.GetType().GetProperty("Name")?.GetValue(candidate) as string;
                if (string.Equals(name, poolName, StringComparison.OrdinalIgnoreCase))
                {
                    pool = candidate;
                    break;
                }
            }

            if (pool == null)
            {
                return false;
            }

            object recycling = pool.GetType().GetProperty("Recycling")?.GetValue(pool);
            object periodic = recycling?.GetType().GetProperty("PeriodicRestart")?.GetValue(recycling);
            if (periodic == null)
            {
                return false;
            }

            if (periodic.GetType().GetProperty("Time")?.GetValue(periodic) is TimeSpan interval)
            {
                intervalMinutes = (int)Math.Round(interval.TotalMinutes);
            }

            if (periodic.GetType().GetProperty("Schedule")?.GetValue(periodic) is System.Collections.IEnumerable scheduleItems)
            {
                foreach (object item in scheduleItems)
                {
                    if (item.GetType().GetProperty("Time")?.GetValue(item) is TimeSpan tod)
                    {
                        times.Add(tod);
                    }
                }
            }

            // A pool with neither an interval nor specific times has no predictable recycle.
            return intervalMinutes > 0 || times.Count > 0;
        }
        catch
        {
            return false; // fall back to the constant
        }
        finally
        {
            (serverManager as IDisposable)?.Dispose();
        }
    }

    /// <summary>Parses "HH:mm" fallback entries into times of day, skipping malformed values.</summary>
    private static List<TimeSpan> _ParseTimes(string[] entries)
    {
        List<TimeSpan> times = new();
        if (entries == null)
        {
            return times;
        }

        foreach (string entry in entries)
        {
            if (DateTime.TryParseExact(entry?.Trim(), new[] { "HH:mm", "H:mm" },
                    CultureInfo.InvariantCulture, DateTimeStyles.None, out DateTime parsed))
            {
                times.Add(parsed.TimeOfDay);
            }
        }

        return times;
    }

    /// <summary>
    /// The next app-pool recycle time (UTC), or null when nothing predictable is configured.
    /// Resolves the source once, then computes cheaply on every call.
    /// </summary>
    private static DateTime? _NextRecycleUtc()
    {
        _EnsureRecycleResolved();
        return _ComputeNextRecycleUtc(RecycleIntervalMinutes, RecycleTimes);
    }

    /// <summary>Earliest future recycle among the interval (from worker start) and the daily times.</summary>
    private static DateTime? _ComputeNextRecycleUtc(int intervalMinutes, List<TimeSpan> times)
    {
        DateTime? next = null;

        if (intervalMinutes > 0)
        {
            next = WorkerStartUtc.AddMinutes(intervalMinutes);
        }

        if (times != null && times.Count > 0)
        {
            DateTime nowLocal = DateTime.Now;
            foreach (TimeSpan tod in times)
            {
                DateTime candidateLocal = nowLocal.Date.Add(tod);
                if (candidateLocal <= nowLocal)
                {
                    candidateLocal = candidateLocal.AddDays(1); // today's slot has passed
                }

                DateTime candidateUtc = candidateLocal.ToUniversalTime();
                if (next == null || candidateUtc < next.Value)
                {
                    next = candidateUtc;
                }
            }
        }

        return next;
    }

    /// <summary>
    /// Row DTO for the detail table. Uses <c>get; set;</c> rather than the standard's preferred
    /// <c>init</c>/<c>record</c> because .NET Framework 4.8 does not define
    /// <c>System.Runtime.CompilerServices.IsExternalInit</c>, which <c>init</c> accessors require
    /// (CS0518). It is built once in <see cref="_BuildRowsPayload"/> and only read thereafter.
    /// </summary>
    private sealed class LocalSearchIndex
    {
        public string IndexName { get; set; }
        public bool FullRebuild { get; set; }
        public int? RebuildTimeMs { get; set; }
        public string RebuildDuration { get; set; }
        public DateTime? LastUpdatedUtc { get; set; }
        public string LastUpdatedDisplay { get; set; }
        public float ThroughputPerSec { get; set; }
        public long DocumentCount { get; set; }
        public string ThroughputDisplay { get; set; }
    }
}
