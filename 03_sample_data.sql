-- =====================================================================
-- High-Concurrency Booking Engine  |  sample data + end-to-end demo
-- Run after 01_schema.sql and 02_procedures.sql.
-- Show times are relative to today so the P2 queries return rows
-- whenever the script is run.
-- =====================================================================
USE bookmyshow;
SET time_zone = '+00:00';

INSERT INTO city (city_id, name, state) VALUES
  (1, 'Mumbai',    'Maharashtra'),
  (2, 'Bengaluru', 'Karnataka');

INSERT INTO theatre (theatre_id, city_id, name, address) VALUES
  (1, 1, 'PVR Phoenix Marketcity', 'LBS Marg, Kurla West, Mumbai'),
  (2, 2, 'INOX Garuda Mall',       'Magrath Road, Ashok Nagar, Bengaluru');

INSERT INTO screen (screen_id, theatre_id, name) VALUES
  (1, 1, 'Audi 1'),
  (2, 1, 'Audi 2'),
  (3, 2, 'Screen 1');

INSERT INTO seat_type (seat_type_id, name) VALUES
  (1, 'SILVER'),
  (2, 'GOLD'),
  (3, 'RECLINER');

-- 2 rows x 5 seats per screen: row A = SILVER, row B = GOLD  (10 seats/screen)
INSERT INTO seat (screen_id, row_label, seat_number, seat_type_id)
SELECT sc.screen_id, r.row_label, n.seat_number, r.seat_type_id
  FROM screen sc
  CROSS JOIN (SELECT 'A' AS row_label, 1 AS seat_type_id
              UNION ALL SELECT 'B', 2) AS r
  CROSS JOIN (SELECT 1 AS seat_number
              UNION ALL SELECT 2 UNION ALL SELECT 3
              UNION ALL SELECT 4 UNION ALL SELECT 5) AS n;

INSERT INTO language (language_id, name) VALUES
  (1, 'English'), (2, 'Hindi'), (3, 'Kannada');

INSERT INTO show_format (format_id, name) VALUES
  (1, '2D'), (2, 'IMAX 2D');

INSERT INTO movie (movie_id, title, duration_minutes, certificate, release_date) VALUES
  (1, 'Inception',    148, 'UA', '2010-07-16'),
  (2, 'Interstellar', 169, 'UA', '2014-11-07'),
  (3, 'Kantara',      148, 'UA', '2022-09-30');

-- Shows: tomorrow and the day after.
INSERT INTO movie_show (show_id, movie_id, screen_id, language_id, format_id, start_time) VALUES
  (1, 1, 1, 1, 1, TIMESTAMP(CURDATE() + INTERVAL 1 DAY, '10:00:00')),
  (2, 1, 1, 1, 1, TIMESTAMP(CURDATE() + INTERVAL 1 DAY, '13:30:00')),
  (3, 2, 1, 1, 2, TIMESTAMP(CURDATE() + INTERVAL 1 DAY, '18:00:00')),
  (4, 3, 2, 3, 1, TIMESTAMP(CURDATE() + INTERVAL 1 DAY, '11:00:00')),
  (5, 3, 2, 3, 1, TIMESTAMP(CURDATE() + INTERVAL 1 DAY, '15:00:00')),
  (6, 3, 2, 2, 1, TIMESTAMP(CURDATE() + INTERVAL 1 DAY, '21:00:00')),
  (7, 2, 3, 1, 2, TIMESTAMP(CURDATE() + INTERVAL 1 DAY, '19:00:00')),
  (8, 1, 1, 2, 1, TIMESTAMP(CURDATE() + INTERVAL 2 DAY, '10:00:00'));

-- Price per show and seat category
INSERT INTO show_seat_price (show_id, seat_type_id, price)
SELECT ms.show_id, st.seat_type_id,
       CASE st.name WHEN 'SILVER' THEN 150.00 WHEN 'GOLD' THEN 250.00 ELSE 450.00 END
  FROM movie_show ms CROSS JOIN seat_type st;

-- Create the lockable inventory when a show is scheduled
INSERT INTO show_seat (show_id, seat_id)
SELECT ms.show_id, s.seat_id
  FROM movie_show ms
  JOIN seat s ON s.screen_id = ms.screen_id;

INSERT INTO app_user (user_id, name, email, phone) VALUES
  (1, 'Asha Rao',   'asha@example.com',  '9000000001'),
  (2, 'Vikram Sen', 'vikram@example.com', '9000000002'),
  (3, 'Meera Iyer', 'meera@example.com', '9000000003');

-- ---------------------------------------------------------------------
-- Demo flow on show 1 (booking, payment, webhook, concurrency outcomes)
-- ---------------------------------------------------------------------

-- Asha holds the first two seats of show 1 for 10 minutes  -> HELD
SET @asha_seats = (SELECT JSON_ARRAYAGG(show_seat_id)
                     FROM (SELECT show_seat_id FROM show_seat
                            WHERE show_id = 1 ORDER BY show_seat_id LIMIT 2) AS x);
CALL sp_hold_seats(1, 1, @asha_seats, 600, @asha_booking, @asha_result);
SELECT @asha_booking AS asha_booking, @asha_result AS asha_result;

-- Vikram tries one of the same seats plus a free one -> SEATS_UNAVAILABLE (nothing held)
SET @vikram_seats = (SELECT JSON_ARRAYAGG(show_seat_id)
                       FROM (SELECT show_seat_id FROM show_seat
                              WHERE show_id = 1 ORDER BY show_seat_id LIMIT 1, 2) AS x);
CALL sp_hold_seats(1, 2, @vikram_seats, 600, @vikram_booking, @vikram_result);
SELECT @vikram_booking AS vikram_booking, @vikram_result AS vikram_result;

-- Asha starts a payment for her booking
INSERT INTO payment (booking_id, gateway_txn_id, amount, currency, status)
SELECT @asha_booking, 'pay_TXN1001', SUM(price_paid), 'INR', 'INITIATED'
  FROM booking_seat WHERE booking_id = @asha_booking;

-- Gateway delivers the success webhook -> CONFIRMED
SET @asha_amount = (SELECT amount FROM payment WHERE gateway_txn_id = 'pay_TXN1001');
CALL sp_handle_payment_webhook('evt_1001', 'pay_TXN1001', 'payment.captured',
     @asha_amount, JSON_OBJECT('event', 'payment.captured', 'txn', 'pay_TXN1001'), @r1);

-- Gateway retries the very same event -> DUPLICATE (no second confirmation)
CALL sp_handle_payment_webhook('evt_1001', 'pay_TXN1001', 'payment.captured',
     @asha_amount, JSON_OBJECT('event', 'payment.captured', 'txn', 'pay_TXN1001'), @r2);
SELECT @r1 AS first_delivery, @r2 AS replayed_delivery;

-- Meera holds two seats and never pays; the hold is released by the sweeper
-- once hold_expires_at passes (1 second here to make the demo quick).
SET @meera_seats = (SELECT JSON_ARRAYAGG(show_seat_id)
                      FROM (SELECT show_seat_id FROM show_seat
                             WHERE show_id = 1 ORDER BY show_seat_id LIMIT 5, 2) AS x);
CALL sp_hold_seats(1, 3, @meera_seats, 1, @meera_booking, @meera_result);
SELECT @meera_booking AS meera_booking, @meera_result AS meera_result;
DO SLEEP(2);
CALL sp_release_expired_holds(NULL);

SELECT booking_id, user_id, show_id, status FROM booking ORDER BY booking_id;
SELECT ss.show_seat_id, ss.status FROM show_seat ss WHERE ss.show_id = 1 ORDER BY ss.show_seat_id;
