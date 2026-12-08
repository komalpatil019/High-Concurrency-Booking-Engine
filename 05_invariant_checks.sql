-- =====================================================================
-- Invariant checks. Run after any load test (or at any time).
-- Every query must return ZERO rows. Any row is a correctness bug.
-- =====================================================================
USE bookmyshow;

-- 1. A seat with more than one active booking (double booking)
SELECT show_seat_id, COUNT(*) AS active_bookings
  FROM booking_seat
 WHERE active_flag = 1
 GROUP BY show_seat_id
HAVING COUNT(*) > 1;

-- 2. HELD seat that is not owned by an active PENDING booking (lost / leaked hold)
SELECT ss.show_seat_id
  FROM show_seat ss
  LEFT JOIN booking_seat bs ON bs.show_seat_id = ss.show_seat_id AND bs.active_flag = 1
  LEFT JOIN booking b       ON b.booking_id = bs.booking_id
 WHERE ss.status = 'HELD'
   AND (b.booking_id IS NULL OR b.status <> 'PENDING');

-- 3. BOOKED seat that is not owned by an active CONFIRMED booking
SELECT ss.show_seat_id
  FROM show_seat ss
  LEFT JOIN booking_seat bs ON bs.show_seat_id = ss.show_seat_id AND bs.active_flag = 1
  LEFT JOIN booking b       ON b.booking_id = bs.booking_id
 WHERE ss.status = 'BOOKED'
   AND (b.booking_id IS NULL OR b.status <> 'CONFIRMED');

-- 4. AVAILABLE seat that still has an active booking attached
SELECT ss.show_seat_id
  FROM show_seat ss
  JOIN booking_seat bs ON bs.show_seat_id = ss.show_seat_id AND bs.active_flag = 1
 WHERE ss.status = 'AVAILABLE';

-- 5. Active booking_seat whose booking is no longer PENDING/CONFIRMED
SELECT bs.booking_id, bs.show_seat_id
  FROM booking_seat bs
  JOIN booking b ON b.booking_id = bs.booking_id
 WHERE bs.active_flag = 1
   AND b.status NOT IN ('PENDING', 'CONFIRMED');

-- 6. Booking seats that belong to a different show than the booking
SELECT bs.booking_id, bs.show_seat_id
  FROM booking_seat bs
  JOIN booking b    ON b.booking_id = bs.booking_id
  JOIN show_seat ss ON ss.show_seat_id = bs.show_seat_id
 WHERE ss.show_id <> b.show_id;

-- 7. CONFIRMED booking without exactly one SUCCESS payment
SELECT b.booking_id, COUNT(p.payment_id) AS success_payments
  FROM booking b
  LEFT JOIN payment p ON p.booking_id = b.booking_id AND p.status = 'SUCCESS'
 WHERE b.status = 'CONFIRMED'
 GROUP BY b.booking_id
HAVING COUNT(p.payment_id) <> 1;

-- 8. SUCCESS payment attached to a booking that is not CONFIRMED
SELECT p.payment_id, p.booking_id
  FROM payment p
  JOIN booking b ON b.booking_id = p.booking_id
 WHERE p.status = 'SUCCESS' AND b.status <> 'CONFIRMED';

-- 9. Expired holds still occupying seats for more than 30 s (sweeper lag)
SELECT b.booking_id, b.hold_expires_at
  FROM booking b
 WHERE b.status = 'PENDING'
   AND b.hold_expires_at < NOW(3) - INTERVAL 30 SECOND;
