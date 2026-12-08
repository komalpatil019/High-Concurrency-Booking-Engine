-- =====================================================================
-- P2: list all shows on a given date at a given theatre, with show timings
-- Run after 01_schema.sql and 03_sample_data.sql.
-- =====================================================================
USE bookmyshow;

SET @theatre_id = 1;                         -- PVR Phoenix Marketcity
SET @show_date  = CURDATE() + INTERVAL 1 DAY; -- any DATE, e.g. '2026-12-09'

-- ---------------------------------------------------------------------
-- P2 (main answer): one row per show, ordered by movie then time.
-- The half-open range [date, date + 1 day) keeps the predicate sargable, so
-- the unique index (screen_id, start_time) is range-scanned once per screen
-- of the theatre instead of applying DATE() to every row.
-- ---------------------------------------------------------------------
SELECT ms.show_id,
       m.title                                   AS movie,
       l.name                                    AS language,
       f.name                                    AS format,
       sc.name                                   AS screen,
       DATE_FORMAT(ms.start_time, '%h:%i %p')    AS show_time
  FROM screen sc
  JOIN movie_show ms  ON ms.screen_id   = sc.screen_id
  JOIN movie m        ON m.movie_id     = ms.movie_id
  JOIN language l     ON l.language_id  = ms.language_id
  JOIN show_format f  ON f.format_id    = ms.format_id
 WHERE sc.theatre_id = @theatre_id
   AND ms.start_time >= @show_date
   AND ms.start_time <  @show_date + INTERVAL 1 DAY
   AND ms.status = 'SCHEDULED'
 ORDER BY m.title, l.name, ms.start_time;

-- ---------------------------------------------------------------------
-- Same data shaped like the reference UI: one row per movie (+ language and
-- format) with all of its show timings on that day.
-- ---------------------------------------------------------------------
SELECT m.title                                   AS movie,
       l.name                                    AS language,
       f.name                                    AS format,
       GROUP_CONCAT(DATE_FORMAT(ms.start_time, '%h:%i %p')
                    ORDER BY ms.start_time SEPARATOR ' | ') AS show_timings
  FROM screen sc
  JOIN movie_show ms  ON ms.screen_id   = sc.screen_id
  JOIN movie m        ON m.movie_id     = ms.movie_id
  JOIN language l     ON l.language_id  = ms.language_id
  JOIN show_format f  ON f.format_id    = ms.format_id
 WHERE sc.theatre_id = @theatre_id
   AND ms.start_time >= @show_date
   AND ms.start_time <  @show_date + INTERVAL 1 DAY
   AND ms.status = 'SCHEDULED'
 GROUP BY m.movie_id, m.title, l.language_id, l.name, f.format_id, f.name
 ORDER BY m.title, l.name, f.name;

-- ---------------------------------------------------------------------
-- The date strip of the reference UI: the next 7 dates (today + 6).
-- ---------------------------------------------------------------------
WITH RECURSIVE next_7_days (dt) AS (
  SELECT CURDATE()
  UNION ALL
  SELECT dt + INTERVAL 1 DAY FROM next_7_days WHERE dt < CURDATE() + INTERVAL 6 DAY
)
SELECT d.dt AS show_date,
       DATE_FORMAT(d.dt, '%a %d %b') AS label,
       (SELECT COUNT(*)
          FROM screen sc
          JOIN movie_show ms ON ms.screen_id = sc.screen_id
         WHERE sc.theatre_id = @theatre_id
           AND ms.start_time >= d.dt
           AND ms.start_time <  d.dt + INTERVAL 1 DAY
           AND ms.status = 'SCHEDULED') AS shows
  FROM next_7_days d
 ORDER BY d.dt;

-- Check the plan: expect `range` access on uq_show_screen_start, no filesort on the scan.
-- EXPLAIN SELECT ... (any statement above);
