# 404 Gaming Zone — QA and security review, round 2

2 December 2026 · test site and test database only. Nothing on live was touched.

## How this was done

- Two independent code reviews: one of every database file, one of the booking page, the staff site and the changed parts of Sessions and Snacks.
- Live checks against the test database as a visitor who is not signed in.

Findings marked **confirmed** follow directly from the code or were seen on the test site. Findings marked **needs a test** are likely but were not reproduced.

## What held up

- A visitor who is not signed in cannot read any table (bookings, payments, sessions, history, settings, sales, items, players all returned nothing or were refused) and cannot call any staff function.
- Approve, decline, cancel and refunds are enforced in the database, not just hidden on screen.
- No customer-typed text (names, game, reasons, phone) reaches the page unescaped.
- Double booking of two online bookings is impossible.
- Time handling does not depend on the phone's own time zone.

## Must fix before launch

| # | Problem | How it happens | Status |
|---|---|---|---|
| 1 | **Anyone can create their own staff login** | Sign-ups are switched on in the test project (seen in its settings). "Staff" in the database means "any signed-in account", so a stranger who registers and confirms an email could read every booking with names and phone numbers, and start, shift or release bookings | Confirmed on test. Live not checked |
| 2 | **Staff can mark money as already paid** | The Sessions app saves the whole session row, including the "advance paid" figure and the booking link. A staff member who knows how can set an advance on a walk-in so the bill reads "Rs 0 to collect", or attach a session to someone's paid booking and end it | Confirmed in code |
| 3 | **Customer pays for extra time and does not get it** | Staff tap "+1 hour", the payment box stays open more than about 30 seconds (or another phone changes any session), then they confirm. The payment is saved but the time is added to a stale copy of the session and lost. Same for add player and refunds | Confirmed in code |
| 4 | **A booked session that nobody shows up for cannot be closed honestly** | Bookings now start by themselves, so "Release seat (30+ min late)" is never offered. The only way to free the machine is End, which records the unpaid half as collected | Confirmed in code |
| 5 | **A booking can be stuck forever** | If the machine is still occupied for the whole booked hour (earlier session not ended), the booking never starts and stays "confirmed" with the advance held. It cannot then be started or released. Approving a payment after the slot has passed does the same | Confirmed in code |
| 6 | **A stranger can fill the whole timetable** | The 5-bookings limit is per phone number, and any made-up number works. Each fake booking needs an image upload, sends an alert to your phones and must be declined by hand. Unchecked bookings never expire | Confirmed in code |
| 7 | **End session can go wrong four ways** | Double tap opens two boxes and saves twice; a failed save of the final payment is ignored; if the payments list failed to load, a customer who already paid is shown the full bill; a snack just paid on another phone can be missed | Confirmed in code |
| 8 | **Walk-in and booking can still overlap** | The block on starting or extending a walk-in into a booked slot exists only on the screen. Two phones, or the auto-start and a staff member in the same second, can put two sessions on one machine | Confirmed in code |

## Should fix soon

| # | Problem | Status |
|---|---|---|
| 9 | Customer leaves the booking page to open the bank app; a weak phone closes the tab and all progress is lost, possibly after paying | Confirmed no saving; the tab closing needs a real phone |
| 10 | If the connection drops at the last step, the booking is created but the customer is told it failed, has no booking number, and may pay twice | Confirmed in code |
| 11 | Phone numbers typed as +92… or 0092… leave "Lock my slot" greyed out with no explanation | Confirmed |
| 12 | Two owners tapping Approve and Decline at the same moment leaves a declined booking marked as paid | Confirmed in code |
| 13 | A payment that saved but whose reply was lost shows "could not be recorded"; retrying saves it twice | Needs a test |
| 14 | Snack paid for a session while offline: the sale is saved later but the payment is not, so the customer is asked again at the end | Confirmed in code |
| 15 | A brief internet drop at start-up signs staff out with "This account has no access"; a failed check reloads the whole site and resets Sessions and Snacks | Confirmed in code |
| 16 | A shifted booking (for example 5:20–6:20) shows to the customer as "5 PM – 6 PM" | Confirmed |
| 17 | Between 3 AM and 9 AM the booking page shows yesterday as "Today" with no times | Confirmed |
| 18 | Staff can shift a booking 30 minutes earlier and it then starts early with no message to the customer | Confirmed |
| 19 | Completed part-paid bookings still show "Collect Rs X" in the day list and "Pay at counter" on the customer's receipt | Confirmed |
| 20 | "Ending soon" and "Time up" cards no longer pulse since the light-mode change (the colour and red timer remain) | Confirmed |
| 21 | Alerts: if sending fails once, that booking is never alerted again | Confirmed in code |
| 22 | Session cards briefly show "still to collect" before the payments list has loaded | Confirmed |

## Launch traps (things that break when moving to live)

- The launch list in the first QA report is out of date: it misses `auto_start`, `player_names`, `pay_first` and `shift_booking`. Without them the booking page and every counter payment fail.
- `push_alerts.sql` points at the test project. On live, alerts would silently not arrive.
- `booking_tables.sql` creates placeholder machines with invented game lists that are bookable straight away.
- Several files replace the same function. Run in the wrong order, an older version quietly wins.
- Sessions running on live at the moment of the switch have no machine, so no overlap check sees them. The switch must happen when nothing is running.
- Whether staff can change the settings that hold the payment account details has not been checked. If they can, a staff member could point customer payments at their own account.

## Still open from round 1

Staff can read cost and profit through the database; session prices are calculated on the staff device (item 2 above is the worst case of this); no automatic backups on the free plan; payment screenshots are kept forever.

## Update, 3 December 2026: what has been fixed (test site only)

| # | Status | What changed |
|---|---|---|
| 1 | Fixed earlier | Sign-ups off on test; only accounts an owner added count as staff (`staff_only.sql`) |
| 2 | Fixed, tested | The database ignores any advance or booking link a staff device sends. Only the booking functions can set them |
| 3 | Fixed | After a payment box closes, the app works on the current session, never an old copy. The screen is not redrawn under an open payment box |
| 4 | Fixed, tested | "Customer didn't come (no-show)" on the session card and in the booking details. Frees the machine, keeps and records the advance, collects nothing more |
| 5 | Fixed, tested | Every 10 minutes: a confirmed booking that never started becomes a no-show after its end time; an unchecked booking expires. An owner can no longer approve a slot that is already over |
| 6 | Partly | Unchecked bookings now expire by themselves, and the screenshot reader rejects pictures that are not receipts. A determined person with real-looking receipts could still fill slots until an owner declines them |
| 7 | Fixed | Second tap ignored; the final payment must save (or is kept on the device when offline and sent later); if earlier payments cannot be checked, staff are told before the bill is shown; snacks are re-read first |
| 8 | Fixed, tested | The database refuses a second session on a machine and refuses a session that runs into a booking, on start and on extend |
| 9 | Fixed | The booking page keeps everything chosen (including the checked screenshot) on the phone for 2 hours and restores it |
| 10 | Fixed | After a dropped connection the page asks the server whether the booking was made, using the screenshot's file name, before trying again |
| 11 | Fixed | +92, 0092, 92 and 3XX… are accepted; a line under the form says what is still missing |
| 12 | Fixed | Approve, decline and cancel lock the booking first; the second person is refused |
| 13 | Fixed, tested | Every counter payment has a unique reference; a retry is stored once |
| 14 | Fixed | A snack payment taken offline waits on the device and is sent when the internet is back |
| 15 | Fixed | A dropped connection no longer signs staff out or reloads the site |
| 16 | Fixed | Shifted times show minutes (5:20 PM) |
| 17 | Fixed | Between 3 AM and 9 AM, "Today" is the day that opens at 9 AM |
| 18 | Open | Shifting a booking earlier still sends no message to the customer. Staff should call or WhatsApp them |
| 19 | Fixed | Completed bookings show "Settled"; no-shows show "Nothing"; the customer's receipt no longer shows "Pay at counter" for finished bookings |
| 20 | Fixed | "Ending soon" and "Time up" cards blink again (a cheap background blink) |
| 21 | Fixed | If an alert reaches no phone, it is tried again every 5 minutes for 2 hours |
| 22 | Fixed | Cards show "Checking payments…" until the payments list has loaded |

Not yet tested by hand on a phone: items 3, 7, 9, 10, 14, 15 (they need a real device, a slow connection or two phones).

## STEP 0 BEFORE TOUCHING LIVE: TAKE A FULL DATABASE BACKUP

Zain asked to be reminded. Before the new site is connected to the live database ("Snacks & Drinks"), take a fresh full backup of live and check the file opens. Do not run any file on live until that is done.

## Files to run on live, in this order

`close_the_holes` (if not already there) → `booking_tables` → `half_hours` → `close_public_functions` → `link_sessions_bookings` → `push_alerts` → `auto_start` → `player_names` → `pay_first` → `shift_booking` → `week_limit` → `keep_records` → `read_receipts` → `games` → `staff_only` → `safety`

Before running on live: replace the test project address in `push_alerts.sql`, `keep_records.sql` and `safety.sql` with the live one; replace the placeholder machines and game lists; do it after closing with no session running.

## LIVE since 5 December 2026

- Backup taken first: `404 LIVE BACKUP 2026-12-05 before new site.csv` (all 8 tables, logins without passwords, functions, rules, triggers). Checked: every table parses and matches the live row counts.
- The 15 database files were rehearsed on a copy built from that backup (run once, then all again), then run on live in the order above. Old data unchanged: 1,225 history rows, Rs 661,900 revenue, 694 players, 565 sales, 41 items, 1,237 stock lines, 3 profiles.
- `booking-alert` function deployed on live with Verify JWT off. `ANTHROPIC_API_KEY` secret: to be pasted by Zain.
- Sign-ups are off on live. Pages point at the live project. A one-time clean start removes anything a device saved while this address was the test site.
- M5 is hidden. Machines shown: M1 M2 M3 M4 PS4 XBOX.
- Still to do: staff accounts for Moiz, Ahmed, Fahad; remove the shared Staff login afterwards; retire the old Sessions and Snacks sites; private repository.
