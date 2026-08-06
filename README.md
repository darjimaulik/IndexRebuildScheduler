# Index Rebuild Scheduler

Two companion admin pages for managing Sitecore Solr indexes (Sitecore 10.2).
Drop both into `<webroot>\sitecore\admin\` — they cross-link via the header nav.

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

Both pages require a Sitecore administrator login.
