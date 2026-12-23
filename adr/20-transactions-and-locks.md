# ADR 20: Transactions and Locks

**Status:** Implemented (2026-12-23)  
**Area:** collection, integration  
**Related:** [ADR 08](./08-query-diagnostics.md) (the query events it reads), [ADR 13](./13-report-read-api.md) (`Report`), [ADR 15](./15-mcp-endpoint.md) (the MCP tools)

## Context

A deadlock, a lock timeout or a page that blocks others cannot be read from a flat
query list, and an agent that guesses at it is worse than one that says it does
not know. Measured on Postgres 17 with Ecto: inside a transaction (or
`Repo.checkout`) no query has a `queue_time`, `begin` always has one; a nested
`Repo.transaction` emits nothing; a query that waited for a row lock ends within
1 ms of the holder's `commit`; a deadlock reads `40P01 (deadlock_detected)` on the
victim's query, then `rollback`; a `NOWAIT` failure reads `55P03`; an aborted
`commit` reads `rollback`.

## Decision

Transactions and locks are built **at read time** from the stored Ecto events.
Nothing new runs in the host's processes but one copy: when the stored SQL is cut,
its last 200 bytes are kept too (`sql_tail`), because a `FOR UPDATE` clause comes
last.

**Only what the events prove** is `certain: true`: an inference from timing or order
says "Likely" or "may", and a row count, a lock or an idle time that cannot be told is
`unknown` or nil.

**Grouping** (`Transactions`, pure): per `{sid, process, repo}` in `seq` order. A
successful `begin` opens, `commit` or `rollback` closes, the queries without
`queue_time` between belong to it. A query with one, or another `begin`, proves the
connection was given back: the open one is `lost`. Without an end it is `open`.
An end whose `begin` was trimmed is `partial`: its times are nil.

**Times**: `held_us` from the end of `begin` (the connection is had; the pool wait is
before) to the end of the last statement, `sql_us`, `idle_us` (the rest) and
`longest_gap`. `retry_of` links a transaction to the one just before it in the same
group that had a failed statement, with the same `begin` origin, or the same origin
and first SQL (Ecto gives `begin` no stacktrace).

**Locks** (`Locks`, pure): a hand written tokenizer, one pass, so literals, comments
and quoted identifiers never match. The locks and ids of at most 20 tables of one
statement are read: a hostile one of 16 KB, twice the stored cap, then costs under 50 ms. Read for repos whose adapter is `Ecto.Adapters.Postgres`
only: the others keep transactions and times, with `locks: []` and a `locks_note`.

| Kind | Read from | `mode`, `scope` |
|---|---|---|
| Row clause | `FOR UPDATE`, `NO KEY UPDATE`, `SHARE`, `KEY SHARE` (`OF`, `NOWAIT`, `SKIP LOCKED`, subqueries too) | `for_*`, `row` |
| Implied | `UPDATE`, `DELETE`, `ON CONFLICT DO UPDATE` | `write`, `row`, `explicit: false` |
| Table | `LOCK TABLE ... IN x MODE`, `TRUNCATE` | the mode, `table` |
| Advisory | `pg_[try_]advisory_*` | `exclusive`/`shared`, `advisory_xact`/`advisory_session` |

`EXPLAIN` locks no row unless `ANALYZE` runs its statement, and then the rows counted are
the plan's: `unknown`. A lock has its `order`, `tables` (empty when
unknown), `rows` (the redacted params preview), `row`, `requested_us`, `duration_us`,
`held_us`, `released_by`, `held_certain` and `result`: `acquired`, `none`, `failed` or
`unknown`. The row count speaks for the statement's top level: below it (a subquery, a
data modifying CTE) zero proves nothing, and a row only proves a lock under an
`UPDATE`, `DELETE` or `INSERT`. A try lock is always `unknown`. A statement repeating
the same rows (a stream's fetches) is one lock.

**Release**: Postgres drops a transaction's locks the moment a statement fails. When no
later statement but the end succeeds (and the end is not a successful `commit`), they
read as ended at the error (`released_by: error`): in `held_us` and as holders of
`waited`. A savepoint the events do not show (Ecto's `mode: :savepoint`) would have kept
them, so `held_certain` is false unless a later statement failed with 25P02
(`in_failed_sql_transaction`), and a silence after such an error is a `held_idle` that
is possible, not certain. A later success proves a savepoint: they go on. An error that
did not come from the database ends nothing, `held_certain` false. When the last errors
say the session is over (FATAL, 57P01, 57P05, 25P03, a connection error) or the
transaction is `lost`, the locks could have gone sooner: `held_certain` false.
`ROLLBACK TO SAVEPOINT` releases what was taken after that savepoint (`RELEASE` and
nesting followed). Session advisory locks end only with an unlock.

**Open now**: `open_for_us` is now less the end of `begin`, for an `open` transaction
whose process is alive. Its `held_us` ends at its last statement. A silence of 100 ms
since then is `held_idle` "so far", unless its process is running a query (read from
its stack, at read time).

**Row identity** is, first, the id: a row lock of one table whose top level WHERE
compares `id` by equality (`= $3`, `= 5`, `= ANY($1)`, `IN (...)`), ANDed with anything
(a `lock_version`, a tenant column), names its rows. The same table, prefix included,
and a common id is the same row, whatever the statement: a `SELECT ... FOR UPDATE`, a
`Repo.update` and a `Repo.delete` match. Ids with none in common prove the rows differ.
An `OR`, a subquery, a `CASE`, a join or a second table, a cut statement or a value that
was not captured: no id. Only `id` is read: the schema, so the primary key, is not known.

Rows are apart too when another ANDed equality on the same `*_id` column has no value in
common (one `id` in two tenants). Other columns do not count: a version or a status of
one row changes over time. Tables under different `search_path`s set in the transaction
(`SET [LOCAL] search_path`, `set_config` with a literal) are different tables; after a
`set_config` with a param the path is unknown and nothing matches another transaction.

Values come from what the database got: the raw params kept for EXPLAIN (a SELECT),
`where_params` for a write, or the SQL's literal. A UUID written as text equals its 16
bytes, `'5'` equals `5`. A lock's `row` shows them (`id = 1`, `id in (1, 2, +3)`, at most
50), `id = [REDACTED]` when `id` is a redacted key.

`where_params` (collect time, `UPDATE` and `DELETE` only): the last 3 params with their
positions, kept when integers, binaries of at most 64 bytes, date, time, decimal or
`Postgrex` scalars, or a list of at most 50 of those. Never output. The only cost that
grows with the params is walking to the end of the list.

Without an id, a row is the same whole SQL with the same params: the raw ones kept for
EXPLAIN, else a preview with nothing cut or redacted. `SKIP LOCKED` never proves two
rows equal.

**Findings**: a `kind`, a short sentence, the `seqs`, the transactions, a `count`, and
`certain`. The sentence leads with what happened and to which row, names one call site
per transaction as `file:line`, and ends with the advice; full frames are in `sides`,
`origin` and `caller`. Sorted by severity (the table's order), then by time lost, then
newest; the `opposite_order` of a deadlock's victim follows that deadlock. Conflicts
follow Postgres' row and table lock matrices (an `UPDATE` is `FOR NO KEY UPDATE`, a
`DELETE` `FOR UPDATE`).

| Kind | When | Certain |
|---|---|---|
| `deadlock`, `lock_timeout`, `serialization` | the database said so. What it waited for is named only if the message names it: else it may be another lock (foreign key, unique index, trigger) | yes |
| `lock_outside_transaction` | an explicit row or `xact` lock on a queued query that writes nothing (`UPDATE ... (SELECT ... SKIP LOCKED)` is right as it is) | yes |
| `session_advisory` | a session advisory lock with no later unlock of that process that may release it | yes for a lock surely got, unless the page lost events; "if it was granted" for a try |
| `waited` | a lock query ended between 1 ms before and 5 ms after another process released the same row (or advisory key, or a `LOCK TABLE`) held in a conflicting mode, got before the query ended. The wait claimed is at most the time the query ran while the holder had the lock, never the query's own time: 10 ms of it or more, which is also the sorting weight. A holder that got it during the query (the next in a queue) counts from then, and an earlier one that had the row longer is named too (among 64). The waiter may be a statement outside a transaction | no |
| `held_idle` | locks held through 100 ms or more with no SQL of that process on any repo | yes, unless the page lost events or `held_certain` is false |
| `opposite_order` | two processes take the same two rows the other way round, or two tables ("tables only: may touch different rows", never when the rows are apart). The second lock must be one that waits. Without ids, two statements on one table with the same params count as one row. No finding under a common earlier lock on the same row, key or table (`LOCK TABLE`) | no |

A wait is never claimed from a duration alone. Each pattern is one finding with a
count. Matching costs grow with the queries, not their square: holders are indexed
by resource and release time, and order pairs by resource (the first 16 of a
transaction, a common earlier lock looked for among 64). The SQL of one read is parsed
once per distinct statement. Measured: 500 queries of a page in a few ms; a full Store of
25,000 queries in 0.7 to 0.9 s, 1.7 to 2.5 s when every SQL differs; lists of 50 ids on
every lock cost about 0.5 ms per query.

**Read by**: `Report.transactions/2`, `lock_findings/2` (a page) and
`lock_conflicts/1` (every page, since the other side of a deadlock is usually
another tab), MCP `page_transactions` and `lock_conflicts`, `txn` and `lock` on
query rows and the full export, `summary/2` and Markdown. The two MCP answers carry a
`note` of what was read and what is not seen, empty or not.

**In the tab** (the Ecto tab's Transactions sub-tab, `Panels.EctoTransactions`,
positions and words in the pure `Panels.EctoTimeline`):

- Findings first, each a sentence, `certain` or `likely`, linked to what it names.
  One about two transactions (or a transaction and a statement outside any) draws
  them on one time axis: their conflicting locks, numbered in the order taken, a
  line where the holder of a wait ended. The same letter means provably the same
  table and row (the lock's `row`, or the same SQL and params); what cannot be told
  has no letter. Sides that did not run near each other are each drawn from their
  own start, and it says so. The figures of the first two findings are open, the
  others behind a button. Findings about the same transactions share one.
- A database error names the victim only. The other side is any captured
  transaction that was running while the failed query did and held, or asked for, a
  conflicting lock on a row or table of the victim (one provably the same wins):
  said to be likely, "one of" when several, and the victim alone when none was
  captured.
- A card per transaction (newest, longest or most idle; those with locks by
  default): a SQL lane where silences show, then a lane per lock, hatched while the
  query that asked ran, solid while held. A lock given up before the transaction
  ended (an error, a rollback to a savepoint) says so. Unknown times get words and
  no bar. Each group of lanes is one tab stop, arrow keys move inside.
- A lane or a statement goes to its query row, a row back to its transaction. A row
  the filter hides or the list no longer keeps is said, not skipped.
- "Check other pages" runs `lock_conflicts/1` in a task, one at a time, cancelled on
  a page change. What only this page has is not repeated.
- Server rendered HTML, no chart library: the bars are decoration, every fact is
  also text, and mode and state are never colour alone. Two small scripts: bring a
  linked row into view (`reveal.mjs`), arrow keys in the lanes (`rove.mjs`).
- Cost and bounds: read only while the sub-tab is shown, at most every 500 ms (and
  once when the tab's page is loaded, for its warn mark; on the Queries view the
  mark otherwise follows only the database's lock errors and locks outside a
  transaction). A page of 500 queries reads in about 8 ms. At most 50 cards, 12
  lanes each (50 expanded), 100 statement blocks a card, 20 findings, 20 conflicts.

## Consequences

- An agent reads which locks were taken, in what order and for how long, and can
  tell a fact from an inference.
- Everything is recomputed on each read: no state to bound, a cost per read.

## Open limits

- Not seen: locks of untracked processes (background jobs, other nodes, a psql
  session), foreign key and unique index locks, locks taken in triggers or
  functions, `MERGE`, `ALTER TABLE` and other DDL, the row order of a multi row
  `FOR UPDATE`, repos other than Postgres. No finding does not mean no contention.
- An `UPDATE` of a key column blocks `FOR KEY SHARE` too; key columns are not known, so
  it reads as `FOR NO KEY UPDATE`.
- A `search_path` set outside the transaction (`after_connect`, a session `SET`
  before it) is not seen: its tables read as one with the same names elsewhere.
- A `*_id` column that changes on one row (an owner or a worker) reads it as two rows.
- A row named another way (a unique `email`, a primary key not called `id`, a composite
  one) is only matched with the same SQL and params: an `UPDATE` with a changing
  `updated_at` then never matches, and its waits and opposite orders are missed.
- No id for a statement starting with a CTE, or an `id` before
  the last 3 params of a write (three or more conditions after it, or an `IN` list of
  more than 3 inlined params).
- A column called `id` that does not identify a row reads two rows as one.
- A statement that failed under a savepoint Ecto does not show, with nothing after it,
  reads as an abort.
- Two dynamic repos of one module read as one; two repos on one database as two.
- Mode upgrades of one row (share, then update) are not reported.
- A dropped `commit` reads as `lost`, and a dropped query as a silence.
