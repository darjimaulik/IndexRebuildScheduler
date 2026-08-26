# Index Rebuild Scheduler

Three companion admin pages for managing Sitecore Solr indexes (Sitecore 10.2).
Drop them into `<webroot>\sitecore\admin\` — they cross-link via the header nav
and the two scheduler pages share one app-domain-wide queue.

## IndexRebuildScheduler.aspx
Queue indexes and rebuild them **one at a time**. Never starts a new rebuild
while one is running (its own or one started elsewhere). Add to / remove from
the queue at any time. Live board shows each index as Queued / Running /
Completed / Failed, with duration and documents processed.

## IndexStatus.aspx
Read-only view of every index: whether a **full rebuild** has ever been
performed, how long the last rebuild took, when the index was last updated,
throughput (items/sec), and document count. Sortable columns, live filter, and
optional auto-refresh.

## IndexQueueProcess.aspx (+ IndexQueueProcess.aspx.cs)
A merged view: the currently-building index and the pending queue sit above a
full-width, sortable, filterable table of every index (same columns as the
Status page) with a checkbox column. Select indexes and add them to the queue,
remove not-yet-started items, and the list auto-refreshes when the queue drains.
Uses the same shared queue as the Rebuild Scheduler.

This page uses a **code-behind** (`IndexQueueProcess.aspx.cs`, class
`IndexTools.IndexQueueProcess`, `CodeFile` — runtime-compiled, no build step).
**Deploy both files together**; the `.aspx` is inert without its `.aspx.cs`.

All pages require a Sitecore administrator login.
