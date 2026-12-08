# High-Concurrency Booking Engine (BookMyShow-style) - Schema, Locking & P2 Query

MySQL 8.0.19+ / InnoDB. All SQL is in [`sql/`](sql) and runs top to bottom:

| File | Purpose |
|---|---|
| [`01_schema.sql`](sql/01_schema.sql) | **P1** - all `CREATE TABLE` statements (re-runnable) |
| [`02_procedures.sql`](sql/02_procedures.sql) | **P1** - seat hold, hold expiry, idempotent payment webhook (run with the `mysql` client; uses `DELIMITER`) |
| [`03_sample_data.sql`](sql/03_sample_data.sql) | **P1** - sample rows + an end-to-end demo (hold -> contention -> pay -> webhook replay -> expiry) |
| [`04_p2_show_listing.sql`](sql/04_p2_show_listing.sql) | **P2** - shows on a date at a theatre (+ 7-day date strip) |
| [`05_invariant_checks.sql`](sql/05_invariant_checks.sql) | Correctness checks; every query must return 0 rows |
| [`tests/`](tests) | Load test ([`load_test.ps1`](tests/load_test.ps1), [`load_seed.sql`](tests/load_seed.sql)) |

```
mysql -u root -p < sql/01_schema.sql
mysql -u root -p < sql/02_procedures.sql
mysql -u root -p < sql/03_sample_data.sql
mysql -u root -p < sql/04_p2_show_listing.sql
```

---

## 1. Entities and relationships

```
city 1â”€* theatre 1â”€* screen 1â”€* seat *â”€1 seat_type
                       â”‚
                       1
                       *
movie 1â”€* movie_show *â”€1 language          movie_show 1â”€* show_seat_price *â”€1 seat_type
         (screen, format)  show_format     movie_show 1â”€* show_seat *â”€1 seat
                                                              â”‚ 1
app_user 1â”€* booking *â”€1 movie_show                           â”‚ *
             booking 1â”€* booking_seat *â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”˜ (show_seat)
             booking 1â”€* payment 1â”€* payment_webhook_event
```

| Entity | Meaning |
|---|---|
| `city`, `theatre`, `screen` | Location hierarchy; a theatre has many screens (auditoriums) |
| `seat_type`, `seat` | Static physical layout of a screen and each seat's category |
| `movie`, `language`, `show_format` | Catalogue; a show picks one language and one format (2D, IMAX...) |
| `movie_show` | A screening: movie + screen + language + format + start time |
| `show_seat_price` | Price of a seat category for one show |
| **`show_seat`** | **Per-show seat inventory - the contended row.** One row per (show, seat) with `status` AVAILABLE / HELD / BOOKED |
| `app_user` | Customer |
| `booking`, `booking_seat` | A booking is a *hold* while `PENDING` (with `hold_expires_at`), then `CONFIRMED` / `EXPIRED` / `CANCELLED`; `booking_seat` links it to seats with a price snapshot |
| `payment`, `payment_webhook_event` | Payment attempts, and the idempotency ledger of gateway events |

## 2. Tables, attributes and example rows

PK = primary key, FK = foreign key, UK = unique key. Full DDL (types, checks, indexes) is in `01_schema.sql`.

**city** - PK `city_id`; UK (`name`,`state`)

| city_id | name | state |
|---|---|---|
| 1 | Mumbai | Maharashtra |
| 2 | Bengaluru | Karnataka |

**theatre** - PK `theatre_id`; FK `city_id`; UK (`city_id`,`name`)

| theatre_id | city_id | name | address |
|---|---|---|---|
| 1 | 1 | PVR Phoenix Marketcity | LBS Marg, Kurla West, Mumbai |
| 2 | 2 | INOX Garuda Mall | Magrath Road, Ashok Nagar, Bengaluru |

**screen** - PK `screen_id`; FK `theatre_id`; UK (`theatre_id`,`name`)

| screen_id | theatre_id | name |
|---|---|---|
| 1 | 1 | Audi 1 |
| 2 | 1 | Audi 2 |
| 3 | 2 | Screen 1 |

**seat_type** - PK `seat_type_id`; UK `name`

| seat_type_id | name |
|---|---|
| 1 | SILVER |
| 2 | GOLD |
| 3 | RECLINER |

**seat** - PK `seat_id`; FK `screen_id`, `seat_type_id`; UK (`screen_id`,`row_label`,`seat_number`)

| seat_id | screen_id | row_label | seat_number | seat_type_id |
|---|---|---|---|---|
| 1 | 1 | A | 1 | 1 |
| 2 | 1 | A | 2 | 1 |
| 6 | 1 | B | 1 | 2 |

**language** (`language_id`, `name`) - (1, English), (2, Hindi), (3, Kannada)
**show_format** (`format_id`, `name`) - (1, 2D), (2, IMAX 2D)

**movie** - PK `movie_id`

| movie_id | title | duration_minutes | certificate | release_date |
|---|---|---|---|---|
| 1 | Inception | 148 | UA | 2010-07-16 |
| 2 | Interstellar | 169 | UA | 2014-11-07 |
| 3 | Kantara | 148 | UA | 2022-09-30 |

**movie_show** - PK `show_id`; FK `movie_id`, `screen_id`, `language_id`, `format_id`; UK (`screen_id`,`start_time`). `start_time` is the theatre's local wall-clock time.

| show_id | movie_id | screen_id | language_id | format_id | start_time | status |
|---|---|---|---|---|---|---|
| 1 | 1 | 1 | 1 | 1 | tomorrow 10:00 | SCHEDULED |
| 2 | 1 | 1 | 1 | 1 | tomorrow 13:30 | SCHEDULED |
| 3 | 2 | 1 | 1 | 2 | tomorrow 18:00 | SCHEDULED |
| 4 | 3 | 2 | 3 | 1 | tomorrow 11:00 | SCHEDULED |

**show_seat_price** - PK (`show_id`,`seat_type_id`)

| show_id | seat_type_id | price |
|---|---|---|
| 1 | 1 | 150.00 |
| 1 | 2 | 250.00 |

**show_seat** - PK `show_seat_id`; UK (`show_id`,`seat_id`); index (`show_id`,`status`)

| show_seat_id | show_id | seat_id | status | version |
|---|---|---|---|---|
| 1 | 1 | 1 | BOOKED | 2 |
| 2 | 1 | 2 | BOOKED | 2 |
| 3 | 1 | 3 | AVAILABLE | 0 |
| 6 | 1 | 6 | AVAILABLE | 2 (held by an unpaid booking, then released) |

**app_user** - PK `user_id`; UK `email`, UK `phone`

| user_id | name | email | phone |
|---|---|---|---|
| 1 | Asha Rao | asha@example.com | 9000000001 |
| 2 | Vikram Sen | vikram@example.com | 9000000002 |

**booking** - PK `booking_id`; FK `user_id`, `show_id`; index (`status`,`hold_expires_at`)

| booking_id | user_id | show_id | status | hold_expires_at | confirmed_at |
|---|---|---|---|---|---|
| 1 | 1 | 1 | CONFIRMED | 10 min after creation | set by webhook |
| 2 | 3 | 1 | EXPIRED | 1 s after creation | NULL |

**booking_seat** - PK (`booking_id`,`show_seat_id`); **UK (`show_seat_id`,`active_flag`)**

| booking_id | show_seat_id | price_paid | active_flag |
|---|---|---|---|
| 1 | 1 | 150.00 | 1 |
| 1 | 2 | 150.00 | 1 |
| 2 | 6 | 250.00 | NULL (released) |
| 2 | 7 | 250.00 | NULL (released) |

**payment** - PK `payment_id`; FK `booking_id`; UK `gateway_txn_id`

| payment_id | booking_id | gateway_txn_id | amount | currency | status |
|---|---|---|---|---|---|
| 1 | 1 | pay_TXN1001 | 300.00 | INR | SUCCESS |

**payment_webhook_event** - **PK `event_id`** (the gateway's event id); FK `payment_id`

| event_id | payment_id | event_type | outcome |
|---|---|---|---|
| evt_1001 | 1 | payment.captured | CONFIRMED |

## 3. Normalization (1NF -> BCNF)

* **1NF** - every column is atomic, every table has a primary key, no repeating groups. A booking's seats are rows in `booking_seat`, not a list column; `payment_webhook_event.payload` is an opaque audit blob, never queried field-by-field.
* **2NF** - every non-key attribute depends on the *whole* key. Composite-key tables: `show_seat_price` (`price` needs show *and* seat type) and `booking_seat` (`price_paid` is the price of this seat in this booking). Their only other attribute (`active_flag`) also needs both. `booking_seat` carries no `show_id`, which would depend on part of the key; the show is reached via `show_seat`.
* **3NF** - no transitive dependencies. City/theatre/screen are split (theatre address depends on the theatre, not the screen). Language, format and seat category are lookup tables. Hold expiry lives only on `booking` (not copied to `show_seat`, where it would depend on the booking and not the seat). Show end time is *not* stored; it is `start_time + movie.duration_minutes`.
* **BCNF** - every determinant is a candidate key. Candidate keys are declared as unique constraints: (`screen_id`,`start_time`) in `movie_show`, (`show_id`,`seat_id`) in `show_seat`, (`screen_id`,`row_label`,`seat_number`) in `seat`, `gateway_txn_id` in `payment`, `email`/`phone` in `app_user`. No attribute determines part of a key.

Deliberate points to be upfront about:

* `show_seat.status` is the authoritative *current state* of a seat and the row we lock; `booking_seat` is the history/ownership link. Both change in one transaction, and `05_invariant_checks.sql` verifies they agree.
* `booking.show_id` and the seats' show must match. That cross-table rule cannot be declared in MySQL; the procedures enforce it and invariant check #6 verifies it.
* Two screening rules are application/admin-side: a seat row is created by `INSERT ... SELECT` from the screen's seats, and overlapping shows on one screen are prevented by the scheduler (serialize on the `screen` row with `SELECT ... FOR UPDATE`); the unique key only blocks identical start times.

## 4. Concurrency design - no double booking, no lost holds

### 4.1 Layers of defence

| Layer | What it guarantees |
|---|---|
| **Redis** seat keys with TTL (optional fast path, section 4.3) | Cheap rejection of most losers; automatic hold timer |
| **MySQL guarded UPDATE** in `sp_hold_seats` | The *only* thing that grants a seat. Correct even if Redis is down, stale or flushed |
| **`UNIQUE (show_seat_id, active_flag)`** on `booking_seat` | Even a buggy code path cannot attach two active bookings to a seat |
| **`payment_webhook_event` PK + row lock** | A payment event can be applied at most once |
| **Sweeper** `sp_release_expired_holds` | Seats of unpaid holds always come back |

### 4.2 Pessimistic vs optimistic - and what I chose

| | Pessimistic (`UPDATE ... WHERE status='AVAILABLE'` / `SELECT ... FOR UPDATE`) | Optimistic (`version` column, retry on 0 rows) |
|---|---|---|
| Best when | High contention on the *same* rows (a blockbuster's opening seats) | Low contention, mostly distinct rows |
| Cost | Short row-lock waits | Wasted work + retry storms as conflicts grow |
| Failure mode | Deadlocks if lock order differs | Starvation under hot rows |

Seat booking is the textbook **hot-row** workload: thousands of users hit the same few "best" seats, and the loser must be told immediately, not retried. So the hold path is **pessimistic**:

* One statement, `UPDATE show_seat SET status='HELD' WHERE show_id=? AND status='AVAILABLE' AND show_seat_id IN (...) ORDER BY show_seat_id`, takes row locks in **ascending primary-key order**, flips only free seats, and the procedure compares `ROW_COUNT()` with the number requested. Any shortfall -> `ROLLBACK` (all-or-nothing). Consistent ordering removes the classic deadlock between users selecting overlapping seat sets.
* Only the requested rows are locked (row-level, InnoDB, `READ COMMITTED` recommended) - never the show or the table - so different users booking different seats do not block each other.
* The `version` column is incremented on every transition and gives an **optimistic variant** for low-contention paths (e.g. admin edits): `UPDATE show_seat SET ... , version = version + 1 WHERE show_seat_id=? AND version=?` and retry on 0 rows.
* Locks are held only for the statement and a short transaction (no user think-time inside a transaction). The *hold* that spans the payment page is a **status + timestamp**, not a database lock, so it survives connection drops.
* Lock order across procedures is `booking -> booking_seat -> show_seat`. Remaining deadlocks (error 1213) are detected by InnoDB; the app retries the call.

### 4.3 Timed holds with Redis (fast path + timer)

Redis is a gate in front of MySQL; MySQL stays the source of truth.

```lua
-- hold.lua  KEYS = seat:{show}:{seat} ...   ARGV[1] = booking token, ARGV[2] = ttl ms
for i = 1, #KEYS do
  if redis.call('EXISTS', KEYS[i]) == 1 then return 0 end   -- already held: reject
end
for i = 1, #KEYS do
  redis.call('SET', KEYS[i], ARGV[1], 'PX', ARGV[2])
end
return 1
```

```lua
-- release.lua  (only the owner may release)
for i = 1, #KEYS do
  if redis.call('GET', KEYS[i]) == ARGV[1] then redis.call('DEL', KEYS[i]) end
end
```

Flow: Lua `hold.lua` (atomic across all seats, TTL = hold time) -> `CALL sp_hold_seats(...)` -> on `SEATS_UNAVAILABLE`/error run `release.lua`. Why no hold is lost or leaked:

* Redis key expires -> a new user may pass the gate, but MySQL still refuses until the old booking is expired (the DB `hold_expires_at` is authoritative). Safe.
* Redis loses the key early / is flushed -> MySQL still blocks double hold. Safe.
* App crashes after the DB hold -> `hold_expires_at` + the sweeper releases it. No orphan.
* The sweeper (`CALL sp_release_expired_holds(NULL)` every ~5 s, any number of instances) and a lazy per-show call inside every `sp_hold_seats` make expiry exact to within one request.
* Redis keyspace expiry events can additionally trigger an immediate sweep for that show.

### 4.4 Idempotent payment webhooks (`sp_handle_payment_webhook`)

One transaction does: lock the `payment` row (`FOR UPDATE`) -> insert the event into `payment_webhook_event` (PK = gateway event id) -> apply the state change -> record the outcome -> commit.

| Situation | Result | How |
|---|---|---|
| Gateway retries the same event (even concurrently) | `DUPLICATE`, no change | Payment row lock serialises deliveries; PK violation (1062) on the ledger |
| Crash between "recorded" and "applied" | Impossible | Ledger row and state change commit atomically |
| Same payment, new event id | `IGNORED` | Payment already `SUCCESS` / refunding |
| Payment arrives after hold expired | `REFUND_REQUIRED`, payment -> `REFUND_PENDING` | Booking row lock decides the race against the sweeper |
| Two successful payments for one booking | second -> `DUPLICATE_PAYMENT`, `REFUND_PENDING` | Booking already `CONFIRMED` |
| Amount differs from what we charged | `AMOUNT_MISMATCH`, payment -> `NEEDS_REVIEW` | Compared with `payment.amount` |

A payment captured while the booking is still `PENDING` is confirmed even if `hold_expires_at` just passed - the seats are still ours until the sweeper expires the booking, and the booking row lock makes that race deterministic. The HTTP endpoint should only verify the gateway signature, enqueue the event and return `200` fast (section 4.6); workers call the procedure.

### 4.5 Indexing and query optimisation at scale

| Index | Serves |
|---|---|
| `movie_show` UK (`screen_id`,`start_time`) | **P2**: range scan per screen for one day; also forbids two shows starting together |
| `screen` UK (`theatre_id`,`name`) | Theatre -> its screens |
| `show_seat` UK (`show_id`,`seat_id`) and (`show_id`,`status`) | Seat map of one show; "seats left" counts without scanning other shows |
| `booking` (`status`,`hold_expires_at`) | Sweeper reads only expired `PENDING` rows |
| `booking` (`user_id`,`created_at`) | "My bookings" |
| `booking_seat` UK (`show_seat_id`,`active_flag`) | Double-booking guard (also the index behind the FK) |
| `payment` UK `gateway_txn_id`, `payment_webhook_event` PK `event_id` | O(1) webhook lookup and dedup |

Practices: sargable half-open date ranges (no `DATE(start_time)=...` on the indexed column); narrow integer keys; `show_seat` is the largest table (shows x seats) so keep it lean and **archive/purge `show_seat`, `booking_seat` rows of finished shows** (MySQL partitioning cannot be combined with foreign keys, so archive by job instead); serve the seat map from Redis/read replica and only the *hold* from the primary; verify plans with `EXPLAIN`.

### 4.6 Burst handling with queues

On-sale moments create a thundering herd on a handful of `show_seat` rows. Mitigations, in order of cost:

1. **Redis gate** (4.3) absorbs most losing requests before they reach MySQL.
2. **Per-show queue** (Kafka/SQS/Redis Streams partitioned by `show_id`): hold requests for one show are consumed by one worker at a time, so row-lock contention disappears and requests are processed in arrival order. The user gets "you are in the queue" and a result via polling/WebSocket.
3. **Virtual waiting room** for very hot titles: admit users at a fixed rate that the DB sustains.
4. **Webhook queue**: ingest endpoint -> durable queue -> workers; the idempotent procedure makes at-least-once delivery safe.
5. Backpressure: bounded connection pool, short `innodb_lock_wait_timeout` (e.g. 3 s), reject with `429`/retry-after instead of piling up.

## 5. Load test

Design (implemented in [`tests/load_test.ps1`](tests/load_test.ps1); needs only the `mysql` client; each simulated user is a separate OS process = a separate MySQL connection, all started together):

| Scenario | Load | Pass criteria |
|---|---|---|
| A. Random contention | 300 users each hold 2 random seats of a 100-seat show | No seat with 2 active bookings; `HELD` rows == 2 x successful holds; every request ends `HELD` or `SEATS_UNAVAILABLE` (deadlock errors are counted as retryable) |
| B. Hot seat | 300 users fight for **one** seat | Exactly 1 winner |
| C. Webhook replay | Same event delivered 50x concurrently | Exactly 1 `CONFIRMED`, 49 `DUPLICATE`; booking `CONFIRMED` once |
| D. Expiry | 1 s hold, sweeper, re-hold | Seat re-bookable after expiry |
| E. Invariants | `sql/05_invariant_checks.sql` | All 9 queries return zero rows |

```powershell
$env:MYSQL_PWD = 'your-password'
.\tests\load_test.ps1 -User root -Users 300
```

To go bigger (thousands of users, throughput/latency percentiles) point k6, JMeter or `mysqlslap` at the same procedures and re-run `05_invariant_checks.sql`; the pass criteria stay the same. Record p95 latency of `sp_hold_seats`, deadlock/retry rate and sweeper lag (invariant #9).

## 6. P2 - shows on a date at a theatre

Full script with the date strip: [`sql/04_p2_show_listing.sql`](sql/04_p2_show_listing.sql).

```sql
SET @theatre_id = 1;
SET @show_date  = CURDATE() + INTERVAL 1 DAY;   -- any DATE

SELECT ms.show_id,
       m.title                                AS movie,
       l.name                                 AS language,
       f.name                                 AS format,
       sc.name                                AS screen,
       DATE_FORMAT(ms.start_time, '%h:%i %p') AS show_time
  FROM screen sc
  JOIN movie_show ms ON ms.screen_id  = sc.screen_id
  JOIN movie m       ON m.movie_id    = ms.movie_id
  JOIN language l    ON l.language_id = ms.language_id
  JOIN show_format f ON f.format_id   = ms.format_id
 WHERE sc.theatre_id = @theatre_id
   AND ms.start_time >= @show_date
   AND ms.start_time <  @show_date + INTERVAL 1 DAY
   AND ms.status = 'SCHEDULED'
 ORDER BY m.title, l.name, ms.start_time;
```

Expected output for theatre 1 (PVR Phoenix Marketcity), tomorrow, with the sample data:

| show_id | movie | language | format | screen | show_time |
|---|---|---|---|---|---|
| 1 | Inception | English | 2D | Audi 1 | 10:00 AM |
| 2 | Inception | English | 2D | Audi 1 | 01:30 PM |
| 3 | Interstellar | English | IMAX 2D | Audi 1 | 06:00 PM |
| 6 | Kantara | Hindi | 2D | Audi 2 | 09:00 PM |
| 4 | Kantara | Kannada | 2D | Audi 2 | 11:00 AM |
| 5 | Kantara | Kannada | 2D | Audi 2 | 03:00 PM |

(Ordered by movie, then language, then start time. Show 8 is the day after, so it is not listed.)

The reference-UI shape (one row per movie with all timings) is the second query in the script, using `GROUP_CONCAT(... ORDER BY start_time)`. The first 7 dates for the date picker come from a recursive CTE in the same file.

**Why it is fast:** `screen` is found by `theatre_id` (unique index prefix), then each screen's shows are a single range scan on `uq_show_screen_start (screen_id, start_time)`; the lookups of movie/language/format are primary-key joins. Nothing wraps `start_time` in a function.


