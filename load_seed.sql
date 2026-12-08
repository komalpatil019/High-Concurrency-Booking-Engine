-- =====================================================================
-- Load-test seed: one 100-seat screen, two shows on it, 300 users.
-- Safe to re-run (new screen/shows each time, users are INSERT IGNOREd).
-- Prints the ids the load test needs as its last result set.
-- =====================================================================
USE bookmyshow;
SET time_zone = '+00:00';

INSERT INTO screen (theatre_id, name) VALUES (1, CONCAT('Load ', UNIX_TIMESTAMP()));
SET @screen_id = LAST_INSERT_ID();

-- 10 rows (A-J) x 10 seats, all SILVER
INSERT INTO seat (screen_id, row_label, seat_number, seat_type_id)
SELECT @screen_id, CHAR(65 + r.n), c.n + 1, 1
  FROM (SELECT 0 AS n UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3 UNION ALL SELECT 4
        UNION ALL SELECT 5 UNION ALL SELECT 6 UNION ALL SELECT 7 UNION ALL SELECT 8
        UNION ALL SELECT 9) AS r
  CROSS JOIN
       (SELECT 0 AS n UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3 UNION ALL SELECT 4
        UNION ALL SELECT 5 UNION ALL SELECT 6 UNION ALL SELECT 7 UNION ALL SELECT 8
        UNION ALL SELECT 9) AS c;

-- Show A: random-contention scenario. Show B: single-hot-seat scenario.
INSERT INTO movie_show (movie_id, screen_id, language_id, format_id, start_time) VALUES
  (1, @screen_id, 1, 1, TIMESTAMP(CURDATE() + INTERVAL 3 DAY, '22:00:00'));
SET @show_a = LAST_INSERT_ID();
INSERT INTO movie_show (movie_id, screen_id, language_id, format_id, start_time) VALUES
  (1, @screen_id, 1, 1, TIMESTAMP(CURDATE() + INTERVAL 3 DAY, '23:59:00'));
SET @show_b = LAST_INSERT_ID();

INSERT INTO show_seat_price (show_id, seat_type_id, price) VALUES
  (@show_a, 1, 150.00), (@show_a, 2, 250.00), (@show_a, 3, 450.00),
  (@show_b, 1, 150.00), (@show_b, 2, 250.00), (@show_b, 3, 450.00);

INSERT INTO show_seat (show_id, seat_id)
SELECT ms.show_id, s.seat_id
  FROM movie_show ms JOIN seat s ON s.screen_id = ms.screen_id
 WHERE ms.show_id IN (@show_a, @show_b);

-- 300 users (numbers 1..300 from three digit tables)
INSERT IGNORE INTO app_user (name, email, phone)
SELECT CONCAT('Load User ', u.v), CONCAT('load', u.v, '@example.com'), CONCAT('9100', LPAD(u.v, 6, '0'))
  FROM (SELECT h.n * 100 + t.n * 10 + o.n + 1 AS v
          FROM (SELECT 0 AS n UNION ALL SELECT 1 UNION ALL SELECT 2) AS h
          CROSS JOIN (SELECT 0 AS n UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3
                      UNION ALL SELECT 4 UNION ALL SELECT 5 UNION ALL SELECT 6
                      UNION ALL SELECT 7 UNION ALL SELECT 8 UNION ALL SELECT 9) AS t
          CROSS JOIN (SELECT 0 AS n UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3
                      UNION ALL SELECT 4 UNION ALL SELECT 5 UNION ALL SELECT 6
                      UNION ALL SELECT 7 UNION ALL SELECT 8 UNION ALL SELECT 9) AS o) AS u
 WHERE u.v <= 300;

SELECT @show_a AS show_a, @show_b AS show_b;
