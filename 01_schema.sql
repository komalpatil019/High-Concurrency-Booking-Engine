-- =====================================================================
-- High-Concurrency Booking Engine  |  P1: schema
-- Target: MySQL 8.0.19+ (InnoDB). Re-runnable: drops and recreates tables.
-- Run order: 01_schema.sql -> 02_procedures.sql -> 03_sample_data.sql
-- =====================================================================

CREATE DATABASE IF NOT EXISTS bookmyshow
  CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;
USE bookmyshow;

-- Operational timestamps (holds, payments, webhooks) are UTC.
-- movie_show.start_time is the theatre's local wall-clock time (a show is a local event).
SET time_zone = '+00:00';

SET FOREIGN_KEY_CHECKS = 0;
DROP TABLE IF EXISTS payment_webhook_event;
DROP TABLE IF EXISTS payment;
DROP TABLE IF EXISTS booking_seat;
DROP TABLE IF EXISTS booking;
DROP TABLE IF EXISTS app_user;
DROP TABLE IF EXISTS show_seat;
DROP TABLE IF EXISTS show_seat_price;
DROP TABLE IF EXISTS movie_show;
DROP TABLE IF EXISTS movie;
DROP TABLE IF EXISTS show_format;
DROP TABLE IF EXISTS language;
DROP TABLE IF EXISTS seat;
DROP TABLE IF EXISTS seat_type;
DROP TABLE IF EXISTS screen;
DROP TABLE IF EXISTS theatre;
DROP TABLE IF EXISTS city;
SET FOREIGN_KEY_CHECKS = 1;

-- ---------------------------------------------------------------------
-- Catalogue: where and what
-- ---------------------------------------------------------------------
CREATE TABLE city (
  city_id  INT UNSIGNED NOT NULL AUTO_INCREMENT,
  name     VARCHAR(100) NOT NULL,
  state    VARCHAR(100) NOT NULL,
  PRIMARY KEY (city_id),
  UNIQUE KEY uq_city_name_state (name, state)
) ENGINE=InnoDB;

CREATE TABLE theatre (
  theatre_id  INT UNSIGNED NOT NULL AUTO_INCREMENT,
  city_id     INT UNSIGNED NOT NULL,
  name        VARCHAR(150) NOT NULL,
  address     VARCHAR(255) NOT NULL,
  PRIMARY KEY (theatre_id),
  UNIQUE KEY uq_theatre_city_name (city_id, name),
  CONSTRAINT fk_theatre_city FOREIGN KEY (city_id) REFERENCES city (city_id)
) ENGINE=InnoDB;

CREATE TABLE screen (
  screen_id   INT UNSIGNED NOT NULL AUTO_INCREMENT,
  theatre_id  INT UNSIGNED NOT NULL,
  name        VARCHAR(50)  NOT NULL,
  PRIMARY KEY (screen_id),
  UNIQUE KEY uq_screen_theatre_name (theatre_id, name),  -- also serves "screens of a theatre"
  CONSTRAINT fk_screen_theatre FOREIGN KEY (theatre_id) REFERENCES theatre (theatre_id)
) ENGINE=InnoDB;

CREATE TABLE seat_type (
  seat_type_id  TINYINT UNSIGNED NOT NULL AUTO_INCREMENT,
  name          VARCHAR(30) NOT NULL,
  PRIMARY KEY (seat_type_id),
  UNIQUE KEY uq_seat_type_name (name)
) ENGINE=InnoDB;

-- Physical seat of a screen (static layout, never locked on the hot path)
CREATE TABLE seat (
  seat_id       INT UNSIGNED NOT NULL AUTO_INCREMENT,
  screen_id     INT UNSIGNED NOT NULL,
  row_label     VARCHAR(3)   NOT NULL,
  seat_number   SMALLINT UNSIGNED NOT NULL,
  seat_type_id  TINYINT UNSIGNED  NOT NULL,
  PRIMARY KEY (seat_id),
  UNIQUE KEY uq_seat_position (screen_id, row_label, seat_number),
  KEY ix_seat_type (seat_type_id),
  CONSTRAINT fk_seat_screen    FOREIGN KEY (screen_id)    REFERENCES screen (screen_id),
  CONSTRAINT fk_seat_seat_type FOREIGN KEY (seat_type_id) REFERENCES seat_type (seat_type_id)
) ENGINE=InnoDB;

CREATE TABLE language (
  language_id  SMALLINT UNSIGNED NOT NULL AUTO_INCREMENT,
  name         VARCHAR(50) NOT NULL,
  PRIMARY KEY (language_id),
  UNIQUE KEY uq_language_name (name)
) ENGINE=InnoDB;

CREATE TABLE show_format (
  format_id  TINYINT UNSIGNED NOT NULL AUTO_INCREMENT,
  name       VARCHAR(30) NOT NULL,            -- 2D, 3D, IMAX 2D, 4DX ...
  PRIMARY KEY (format_id),
  UNIQUE KEY uq_format_name (name)
) ENGINE=InnoDB;

CREATE TABLE movie (
  movie_id          INT UNSIGNED NOT NULL AUTO_INCREMENT,
  title             VARCHAR(200) NOT NULL,
  duration_minutes  SMALLINT UNSIGNED NOT NULL,
  certificate       ENUM('U','UA','A','S') NOT NULL,
  release_date      DATE NOT NULL,
  PRIMARY KEY (movie_id),
  CONSTRAINT ck_movie_duration CHECK (duration_minutes > 0)
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- A screening of a movie on a screen at a point in time
-- ---------------------------------------------------------------------
CREATE TABLE movie_show (
  show_id      BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
  movie_id     INT UNSIGNED NOT NULL,
  screen_id    INT UNSIGNED NOT NULL,
  language_id  SMALLINT UNSIGNED NOT NULL,
  format_id    TINYINT UNSIGNED  NOT NULL,
  start_time   DATETIME NOT NULL,                        -- theatre-local wall-clock time
  status       ENUM('SCHEDULED','CANCELLED','COMPLETED') NOT NULL DEFAULT 'SCHEDULED',
  PRIMARY KEY (show_id),
  -- A screen cannot start two shows at the same instant; the index also drives
  -- the P2 range scan (screen_id = ? AND start_time within the day).
  UNIQUE KEY uq_show_screen_start (screen_id, start_time),
  KEY ix_show_movie (movie_id, start_time),
  KEY ix_show_language (language_id),
  KEY ix_show_format (format_id),
  CONSTRAINT fk_show_movie    FOREIGN KEY (movie_id)    REFERENCES movie (movie_id),
  CONSTRAINT fk_show_screen   FOREIGN KEY (screen_id)   REFERENCES screen (screen_id),
  CONSTRAINT fk_show_language FOREIGN KEY (language_id) REFERENCES language (language_id),
  CONSTRAINT fk_show_format   FOREIGN KEY (format_id)   REFERENCES show_format (format_id)
) ENGINE=InnoDB;

-- Price of a seat category for one show (depends on the whole key)
CREATE TABLE show_seat_price (
  show_id       BIGINT UNSIGNED  NOT NULL,
  seat_type_id  TINYINT UNSIGNED NOT NULL,
  price         DECIMAL(8,2) NOT NULL,
  PRIMARY KEY (show_id, seat_type_id),
  KEY ix_ssp_seat_type (seat_type_id),
  CONSTRAINT ck_ssp_price CHECK (price >= 0),
  CONSTRAINT fk_ssp_show      FOREIGN KEY (show_id)      REFERENCES movie_show (show_id),
  CONSTRAINT fk_ssp_seat_type FOREIGN KEY (seat_type_id) REFERENCES seat_type (seat_type_id)
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- Per-show seat inventory: THE contended resource.
-- One row per (show, seat), created when the show is scheduled.
-- `status` is the single authoritative current state and the row that is
-- locked/guarded on every hold. `version` supports the optimistic variant.
-- ---------------------------------------------------------------------
CREATE TABLE show_seat (
  show_seat_id  BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
  show_id       BIGINT UNSIGNED NOT NULL,
  seat_id       INT UNSIGNED    NOT NULL,
  status        ENUM('AVAILABLE','HELD','BOOKED') NOT NULL DEFAULT 'AVAILABLE',
  version       INT UNSIGNED    NOT NULL DEFAULT 0,
  PRIMARY KEY (show_seat_id),
  UNIQUE KEY uq_show_seat (show_id, seat_id),
  KEY ix_show_seat_status (show_id, status),            -- seat map / "N seats left"
  KEY ix_show_seat_seat (seat_id),
  CONSTRAINT fk_show_seat_show FOREIGN KEY (show_id) REFERENCES movie_show (show_id),
  CONSTRAINT fk_show_seat_seat FOREIGN KEY (seat_id) REFERENCES seat (seat_id)
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- Users, bookings (a booking is a hold while PENDING), payments
-- ---------------------------------------------------------------------
CREATE TABLE app_user (
  user_id     BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
  name        VARCHAR(100) NOT NULL,
  email       VARCHAR(190) NOT NULL,
  phone       VARCHAR(15)  NOT NULL,
  created_at  DATETIME(3)  NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  PRIMARY KEY (user_id),
  UNIQUE KEY uq_user_email (email),
  UNIQUE KEY uq_user_phone (phone)
) ENGINE=InnoDB;

CREATE TABLE booking (
  booking_id       BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
  user_id          BIGINT UNSIGNED NOT NULL,
  show_id          BIGINT UNSIGNED NOT NULL,
  status           ENUM('PENDING','CONFIRMED','CANCELLED','EXPIRED') NOT NULL DEFAULT 'PENDING',
  hold_expires_at  DATETIME(3) NOT NULL,                 -- meaningful while PENDING
  created_at       DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  confirmed_at     DATETIME(3) NULL,
  PRIMARY KEY (booking_id),
  KEY ix_booking_expiry (status, hold_expires_at),       -- expiry sweeper
  KEY ix_booking_user (user_id, created_at),
  KEY ix_booking_show (show_id),
  CONSTRAINT fk_booking_user FOREIGN KEY (user_id) REFERENCES app_user (user_id),
  CONSTRAINT fk_booking_show FOREIGN KEY (show_id) REFERENCES movie_show (show_id)
) ENGINE=InnoDB;

-- Seats of a booking, with the price snapshot. `active_flag` is 1 while the
-- booking owns the seat and NULL once it is expired/cancelled (history is kept).
-- MySQL unique indexes ignore NULLs, so UNIQUE (show_seat_id, active_flag)
-- means "at most ONE active booking per show seat" - the database-level
-- safety net against double booking, independent of any application bug.
CREATE TABLE booking_seat (
  booking_id    BIGINT UNSIGNED NOT NULL,
  show_seat_id  BIGINT UNSIGNED NOT NULL,
  price_paid    DECIMAL(8,2) NOT NULL,
  active_flag   TINYINT NULL DEFAULT 1,
  PRIMARY KEY (booking_id, show_seat_id),
  UNIQUE KEY uq_one_active_booking_per_seat (show_seat_id, active_flag),
  CONSTRAINT ck_bs_active CHECK (active_flag IS NULL OR active_flag = 1),
  CONSTRAINT ck_bs_price  CHECK (price_paid >= 0),
  CONSTRAINT fk_bs_booking   FOREIGN KEY (booking_id)   REFERENCES booking (booking_id),
  CONSTRAINT fk_bs_show_seat FOREIGN KEY (show_seat_id) REFERENCES show_seat (show_seat_id)
) ENGINE=InnoDB;

CREATE TABLE payment (
  payment_id       BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
  booking_id       BIGINT UNSIGNED NOT NULL,
  gateway_txn_id   VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  amount           DECIMAL(10,2) NOT NULL,
  currency         CHAR(3) NOT NULL DEFAULT 'INR',
  status           ENUM('INITIATED','SUCCESS','FAILED','REFUND_PENDING','REFUNDED','NEEDS_REVIEW')
                   NOT NULL DEFAULT 'INITIATED',
  created_at       DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  updated_at       DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3),
  PRIMARY KEY (payment_id),
  UNIQUE KEY uq_payment_gateway_txn (gateway_txn_id),
  KEY ix_payment_booking (booking_id),
  CONSTRAINT ck_payment_amount CHECK (amount > 0),
  CONSTRAINT fk_payment_booking FOREIGN KEY (booking_id) REFERENCES booking (booking_id)
) ENGINE=InnoDB;

-- Idempotency ledger: the gateway's event id is the primary key, so a replayed
-- webhook can never be applied twice (case-sensitive, binary-safe comparison).
CREATE TABLE payment_webhook_event (
  event_id     VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  payment_id   BIGINT UNSIGNED NOT NULL,
  event_type   VARCHAR(30) NOT NULL,
  payload      JSON NOT NULL,
  outcome      VARCHAR(30) NULL,
  received_at  DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  PRIMARY KEY (event_id),
  KEY ix_pwe_payment (payment_id),
  CONSTRAINT fk_pwe_payment FOREIGN KEY (payment_id) REFERENCES payment (payment_id)
) ENGINE=InnoDB;


