-- =====================================================================
-- High-Concurrency Booking Engine  |  P1: locking + payment procedures
-- Target: MySQL 8.0.19+. Run after 01_schema.sql, in the mysql client
-- (DELIMITER is a client command).
--
-- Recommended isolation for the app connections:
--   SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED;
-- (fewer gap/next-key locks; correctness does not depend on REPEATABLE READ)
--
-- Lock order used everywhere:  booking  ->  booking_seat  ->  show_seat
-- and show_seat rows are always touched in ascending show_seat_id order.
-- Deadlock (error 1213) / lock wait timeout (1205) are still possible in rare
-- races; callers must simply retry the whole procedure call.
-- =====================================================================
USE bookmyshow;

DROP PROCEDURE IF EXISTS sp_release_expired_holds;
DROP PROCEDURE IF EXISTS sp_hold_seats;
DROP PROCEDURE IF EXISTS sp_handle_payment_webhook;

DELIMITER $$

-- ---------------------------------------------------------------------
-- Expire PENDING bookings whose hold timer ran out and free their seats.
-- p_show_id = NULL sweeps every show (scheduler, e.g. every 5 s);
-- p_show_id = <id> is used lazily before a hold on that show.
-- Idempotent and safe to run concurrently with holds and webhooks.
-- ---------------------------------------------------------------------
CREATE PROCEDURE sp_release_expired_holds(IN p_show_id BIGINT UNSIGNED)
BEGIN
  DECLARE v_now DATETIME(3);
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    ROLLBACK;
    RESIGNAL;
  END;

  SET v_now = NOW(3);
  START TRANSACTION;

  -- 1) Flip the booking first. This takes the booking row lock, so a
  --    concurrent payment webhook either confirmed it before us (no longer
  --    PENDING, untouched here) or sees EXPIRED afterwards.
  UPDATE booking
     SET status = 'EXPIRED'
   WHERE status = 'PENDING'
     AND hold_expires_at <= v_now
     AND (p_show_id IS NULL OR show_id = p_show_id);

  -- 2) Give the seats back.
  UPDATE show_seat ss
    JOIN booking_seat bs ON bs.show_seat_id = ss.show_seat_id AND bs.active_flag = 1
    JOIN booking b       ON b.booking_id = bs.booking_id
     SET ss.status = 'AVAILABLE', ss.version = ss.version + 1
   WHERE b.status = 'EXPIRED'
     AND ss.status = 'HELD'
     AND (p_show_id IS NULL OR b.show_id = p_show_id);

  -- 3) Detach the expired booking from the seats (history row is kept).
  UPDATE booking_seat bs
    JOIN booking b ON b.booking_id = bs.booking_id
     SET bs.active_flag = NULL
   WHERE b.status = 'EXPIRED'
     AND bs.active_flag = 1
     AND (p_show_id IS NULL OR b.show_id = p_show_id);

  COMMIT;
END$$

-- ---------------------------------------------------------------------
-- Hold a set of seats for a user (all-or-nothing).
-- p_show_seat_ids : JSON array of show_seat_id, e.g. '[101,102]' (max 10)
-- p_result        : HELD | SEATS_UNAVAILABLE | INVALID_REQUEST | PRICE_MISSING
--
-- Pessimistic strategy: one guarded UPDATE takes X row locks on the requested
-- show_seat rows (in ascending PK order) and only flips rows that are still
-- AVAILABLE. If fewer rows changed than requested, someone else owns at least
-- one seat -> roll back everything. No seat can be handed to two users.
-- ---------------------------------------------------------------------
CREATE PROCEDURE sp_hold_seats(
  IN  p_show_id        BIGINT UNSIGNED,
  IN  p_user_id        BIGINT UNSIGNED,
  IN  p_show_seat_ids  JSON,
  IN  p_hold_seconds   INT,
  OUT p_booking_id     BIGINT UNSIGNED,
  OUT p_result         VARCHAR(30)
)
main_block: BEGIN
  DECLARE v_requested INT DEFAULT 0;
  DECLARE v_changed   INT DEFAULT 0;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    ROLLBACK;
    RESIGNAL;
  END;

  SET p_booking_id = NULL;

  SELECT COUNT(DISTINCT j.id) INTO v_requested
    FROM JSON_TABLE(p_show_seat_ids, '$[*]' COLUMNS (id BIGINT UNSIGNED PATH '$')) AS j;

  IF v_requested = 0 OR v_requested > 10 OR v_requested <> JSON_LENGTH(p_show_seat_ids) THEN
    SET p_result = 'INVALID_REQUEST';
    LEAVE main_block;
  END IF;

  -- Lazily reclaim seats whose previous hold already timed out.
  CALL sp_release_expired_holds(p_show_id);

  START TRANSACTION;

  UPDATE show_seat
     SET status = 'HELD', version = version + 1
   WHERE show_id = p_show_id
     AND status = 'AVAILABLE'
     AND show_seat_id IN (
           SELECT j.id
             FROM JSON_TABLE(p_show_seat_ids, '$[*]' COLUMNS (id BIGINT UNSIGNED PATH '$')) AS j
         )
   ORDER BY show_seat_id;

  SET v_changed = ROW_COUNT();

  IF v_changed <> v_requested THEN
    ROLLBACK;
    SET p_result = 'SEATS_UNAVAILABLE';
    LEAVE main_block;
  END IF;

  INSERT INTO booking (user_id, show_id, status, hold_expires_at)
  VALUES (p_user_id, p_show_id, 'PENDING', NOW(3) + INTERVAL p_hold_seconds SECOND);

  SET p_booking_id = LAST_INSERT_ID();

  INSERT INTO booking_seat (booking_id, show_seat_id, price_paid, active_flag)
  SELECT p_booking_id, ss.show_seat_id, ssp.price, 1
    FROM show_seat ss
    JOIN seat s            ON s.seat_id = ss.seat_id
    JOIN show_seat_price ssp ON ssp.show_id = ss.show_id AND ssp.seat_type_id = s.seat_type_id
   WHERE ss.show_id = p_show_id
     AND ss.show_seat_id IN (
           SELECT j.id
             FROM JSON_TABLE(p_show_seat_ids, '$[*]' COLUMNS (id BIGINT UNSIGNED PATH '$')) AS j
         );

  IF ROW_COUNT() <> v_requested THEN
    ROLLBACK;
    SET p_booking_id = NULL;
    SET p_result = 'PRICE_MISSING';
    LEAVE main_block;
  END IF;

  COMMIT;
  SET p_result = 'HELD';
END$$

-- ---------------------------------------------------------------------
-- Idempotent payment webhook.
-- Safe against: duplicate delivery, concurrent delivery of the same event,
-- redelivery under a new event id, late payment after the hold expired,
-- double payment of one booking and amount tampering.
--
-- p_result : CONFIRMED | DUPLICATE | PAYMENT_FAILED | REFUND_REQUIRED |
--            DUPLICATE_PAYMENT | AMOUNT_MISMATCH | IGNORED | UNKNOWN_PAYMENT
-- The ledger row and every state change commit (or roll back) together, so a
-- crash can never leave an event recorded-but-unapplied.
-- ---------------------------------------------------------------------
CREATE PROCEDURE sp_handle_payment_webhook(
  IN  p_event_id        VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin,
  IN  p_gateway_txn_id  VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin,
  IN  p_event_type      VARCHAR(30),
  IN  p_amount          DECIMAL(10,2),
  IN  p_payload         JSON,
  OUT p_result          VARCHAR(30)
)
main_block: BEGIN
  DECLARE v_found           TINYINT DEFAULT 1;
  DECLARE v_dup             TINYINT DEFAULT 0;
  DECLARE v_payment_id      BIGINT UNSIGNED;
  DECLARE v_booking_id      BIGINT UNSIGNED;
  DECLARE v_pay_status      VARCHAR(20);
  DECLARE v_pay_amount      DECIMAL(10,2);
  DECLARE v_booking_status  VARCHAR(20);
  DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_found = 0;
  DECLARE CONTINUE HANDLER FOR 1062 SET v_dup = 1;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    ROLLBACK;
    RESIGNAL;
  END;

  START TRANSACTION;

  -- Serialise every delivery for this payment (duplicates queue up here).
  SELECT payment_id, booking_id, status, amount
    INTO v_payment_id, v_booking_id, v_pay_status, v_pay_amount
    FROM payment
   WHERE gateway_txn_id = p_gateway_txn_id
     FOR UPDATE;

  IF v_found = 0 THEN
    ROLLBACK;
    SET p_result = 'UNKNOWN_PAYMENT';
    LEAVE main_block;
  END IF;

  -- Idempotency gate: the event id is the PRIMARY KEY of the ledger.
  INSERT INTO payment_webhook_event (event_id, payment_id, event_type, payload)
  VALUES (p_event_id, v_payment_id, p_event_type, p_payload);

  IF v_dup = 1 THEN
    ROLLBACK;
    SET p_result = 'DUPLICATE';
    LEAVE main_block;
  END IF;

  IF p_event_type = 'payment.failed' THEN
    IF v_pay_status = 'INITIATED' THEN
      UPDATE payment SET status = 'FAILED' WHERE payment_id = v_payment_id;
      SET p_result = 'PAYMENT_FAILED';
    ELSE
      SET p_result = 'IGNORED';
    END IF;

  ELSEIF p_event_type = 'payment.captured' THEN
    IF v_pay_status IN ('SUCCESS', 'REFUND_PENDING', 'REFUNDED', 'NEEDS_REVIEW') THEN
      SET p_result = 'IGNORED';

    ELSEIF p_amount <> v_pay_amount THEN
      UPDATE payment SET status = 'NEEDS_REVIEW' WHERE payment_id = v_payment_id;
      SET p_result = 'AMOUNT_MISMATCH';

    ELSE
      -- booking lock comes before any show_seat lock (same order as the sweeper)
      SELECT status INTO v_booking_status
        FROM booking
       WHERE booking_id = v_booking_id
         FOR UPDATE;

      IF v_booking_status = 'PENDING' THEN
        UPDATE booking
           SET status = 'CONFIRMED', confirmed_at = NOW(3)
         WHERE booking_id = v_booking_id;

        UPDATE show_seat ss
          JOIN booking_seat bs ON bs.show_seat_id = ss.show_seat_id
           SET ss.status = 'BOOKED', ss.version = ss.version + 1
         WHERE bs.booking_id = v_booking_id
           AND bs.active_flag = 1
           AND ss.status = 'HELD';

        UPDATE payment SET status = 'SUCCESS' WHERE payment_id = v_payment_id;
        SET p_result = 'CONFIRMED';

      ELSEIF v_booking_status = 'CONFIRMED' THEN
        UPDATE payment SET status = 'REFUND_PENDING' WHERE payment_id = v_payment_id;
        SET p_result = 'DUPLICATE_PAYMENT';

      ELSE
        -- hold expired or booking cancelled before the money arrived
        UPDATE payment SET status = 'REFUND_PENDING' WHERE payment_id = v_payment_id;
        SET p_result = 'REFUND_REQUIRED';
      END IF;
    END IF;

  ELSE
    SET p_result = 'IGNORED';
  END IF;

  UPDATE payment_webhook_event SET outcome = p_result WHERE event_id = p_event_id;
  COMMIT;
END$$

DELIMITER ;
