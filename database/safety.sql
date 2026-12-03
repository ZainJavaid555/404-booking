-- =====================================================================
-- 404 Gaming Zone — safety fixes from the second review
-- Run LAST, after staff_only.sql. Safe to run twice.
--
--  1. Staff cannot write the money or booking link on a session. Only the
--     database's own booking functions can.
--  2. One session per machine, and a session can never run into someone
--     else's booking. Enforced here, not only on the screen.
--  3. A counter payment saved twice by a retry is stored once.
--  4. No-shows: staff can close a booked session nobody came for, without
--     recording money that was never collected. The advance already paid
--     is kept and recorded.
--  5. Old bookings clean themselves up: a confirmed booking that never
--     started becomes a no-show; an unchecked booking past its time expires.
-- =====================================================================

-- 3. one payment, one line
alter table gz_session_payments add column if not exists ref text;
create unique index if not exists gz_session_payments_ref_uniq on gz_session_payments (ref) where ref is not null;

-- 1 + 2. guard on sessions
create or replace function gz_sessions_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  trusted boolean := coalesce(current_setting('gz.trusted', true), '') = '1';
  now_ms  bigint := (extract(epoch from now()) * 1000)::bigint;
  other   text;
  bk      record;
begin
  if trusted or auth.uid() is null then return new; end if;          -- the database's own functions, cron, migrations

  if tg_op = 'INSERT' then
    new.advance_paid := 0;                                            -- only a booking can bring an advance
    new.booking_id   := null;
    -- the app saves with "insert, or update if it exists": for a session that
    -- already exists the update half runs next and does the checking
    if exists (select 1 from gz_sessions where id = new.id) then return new; end if;
  else
    new.advance_paid := old.advance_paid;
    new.booking_id   := old.booking_id;
    if not is_owner() then
      new.machine_id := old.machine_id;                               -- a session does not jump machines
      if old.booking_id is not null then new.start_time := old.start_time; end if;   -- a booked session starts when it was booked
    end if;
  end if;

  if new.machine_id is not null and (tg_op = 'INSERT'
       or new.end_time is distinct from old.end_time
       or new.start_time is distinct from old.start_time
       or new.machine_id is distinct from old.machine_id) then
    if tg_op = 'INSERT' or new.machine_id is distinct from old.machine_id then
      select coalesce(players->0->>'name', 'another session') into other
        from gz_sessions where machine_id = new.machine_id and id <> new.id limit 1;
      if other is not null then raise exception '% is already in use by %. End that session first.', new.machine_id, other; end if;
    end if;
    select customer_name, start_time into bk from gz_bookings
     where machine_id = new.machine_id and state in ('pending', 'confirmed') and session_id is null
       and id <> coalesce(new.booking_id, '')
       and start_time < new.end_time and end_time > greatest(new.start_time, now_ms)
     order by start_time limit 1;
    if found then
      raise exception '% is booked by % at %. This session cannot run into that booking.', new.machine_id, bk.customer_name,
        to_char(to_timestamp(bk.start_time / 1000.0) at time zone 'Asia/Karachi', 'HH12:MI AM');
    end if;
  end if;
  return new;
end $$;
drop trigger if exists gz_sessions_guard_trg on gz_sessions;
create trigger gz_sessions_guard_trg before insert or update on gz_sessions
  for each row execute function gz_sessions_guard();

-- the database's own functions may remove a session (no-show)
create or replace function gz_sessions_guard_delete()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return old; end if;
  if coalesce(current_setting('gz.trusted', true), '') = '1' then return old; end if;
  if is_owner() then return old; end if;
  if not exists (select 1 from gz_history where id = old.id) then
    raise exception 'end the session instead — deleting it would erase the money';
  end if;
  return old;
end $$;

-- the two trusted writers (same as before, plus the trusted mark)
create or replace function gz_booking_to_session(p_id text, p_who text)
returns text language plpgsql security definer set search_path = public as $$
declare
  b    gz_bookings%rowtype;
  plat text;
  hrs  integer;
  rate numeric;
  segs jsonb := '[]'::jsonb;
  ppl  jsonb;
  el   jsonb;
  sid  text := 'sess_' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 10);
  i    integer;
  n    integer := 1;
begin
  select * into b from gz_bookings where id = p_id for update;
  if not found or b.state <> 'confirmed' or b.session_id is not null then return null; end if;
  if exists (select 1 from gz_sessions where machine_id = b.machine_id) then return null; end if;

  select platform into plat from gz_machines where id = b.machine_id;
  hrs  := greatest(1, ((b.end_time - b.start_time) / 3600000)::integer);
  rate := round(b.total / hrs);
  for i in 0 .. hrs - 1 loop
    segs := segs || jsonb_build_array(jsonb_build_object('startTime', b.start_time + i * 3600000::bigint, 'rate', rate, 'hours', 1));
  end loop;
  ppl := jsonb_build_array(jsonb_build_object('name', b.customer_name, 'phone', '+92' || substr(b.customer_phone, 2)));
  for el in select * from jsonb_array_elements(coalesce(b.player_list, '[]'::jsonb)) loop
    exit when n >= b.players;
    ppl := ppl || jsonb_build_array(jsonb_build_object('name', el->>'name',
             'phone', case when coalesce(el->>'phone', '') <> '' then '+92' || substr(el->>'phone', 2) else '' end));
    n := n + 1;
  end loop;
  for i in n + 1 .. b.players loop
    ppl := ppl || jsonb_build_array(jsonb_build_object('name', 'Player ' || i, 'phone', ''));
  end loop;

  perform set_config('gz.trusted', '1', true);   -- only for this one write: the booking link and the advance
  insert into gz_sessions (id, platform, game, players, start_time, end_time, total_ms, paid_hours,
                           hourly_rate, price_segments, started_by, machine_id, booking_id, advance_paid)
  values (sid, coalesce(plat, 'ps5'), b.game, ppl, b.start_time, b.end_time, b.end_time - b.start_time, hrs,
          rate, segs, coalesce(p_who, 'auto'), b.machine_id, b.id, b.paid);
  perform set_config('gz.trusted', '', true);
  update gz_bookings set session_id = sid where id = b.id;
  return sid;
end $$;
revoke all on function gz_booking_to_session(text, text) from public, anon, authenticated;

create or replace function gz_shift_booking(p_id text, p_minutes integer)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  b        gz_bookings%rowtype;
  now_ms   bigint := (extract(epoch from now()) * 1000)::bigint;
  delta    bigint := coalesce(p_minutes, 0)::bigint * 60000;
  base     bigint;
  ns       bigint;
  ne       bigint;
  mins_open integer;
  other    text;
  who      text;
begin
  if auth.uid() is null or not is_staff() then raise exception 'not signed in'; end if;
  if coalesce(p_minutes, 0) = 0 then raise exception 'choose how many minutes'; end if;
  select * into b from gz_bookings where id = p_id for update;
  if not found then raise exception 'no such booking'; end if;
  if b.state not in ('pending', 'confirmed') then raise exception 'this booking is %', b.state; end if;

  if b.session_id is not null and not is_owner() then
    raise exception 'this session is already running — only an owner can shift it now';
  end if;
  if b.session_id is null and p_minutes > 0 and now_ms >= b.start_time and not is_owner() then
    raise exception 'the booked time has already come — only an owner can move it later now';
  end if;

  base := coalesce(b.orig_start, b.start_time);
  ns := b.start_time + delta;
  ne := b.end_time + delta;
  if abs(ns - base) > 30 * 60000 then
    raise exception 'a booking can move at most 30 minutes from the time the customer booked';
  end if;
  if b.session_id is null and ns < now_ms - 60000 then
    raise exception 'that start time has already passed';
  end if;

  -- opening hours: minutes since 9 AM Pakistan time on that business day
  mins_open := ((((ns + 5 * 3600000) / 60000) - 540) % 1440)::integer;
  if mins_open < 0 then mins_open := mins_open + 1440; end if;
  if mins_open + ((ne - ns) / 60000) > 18 * 60 then
    raise exception 'that would go outside opening hours (9 AM to 3 AM)';
  end if;

  select customer_name into other from gz_bookings
   where machine_id = b.machine_id and id <> b.id and state in ('pending', 'confirmed')
     and start_time < ne and end_time > ns limit 1;
  if other is not null then raise exception '% is booked by % at that time', b.machine_id, other; end if;

  select coalesce(players->0->>'name', 'another session') into other from gz_sessions
   where machine_id = b.machine_id and coalesce(booking_id, '') <> b.id
     and start_time < ne and greatest(end_time, now_ms) > ns limit 1;
  if other is not null then raise exception '% is in use by % at that time', b.machine_id, other; end if;

  update gz_bookings set start_time = ns, end_time = ne, orig_start = base where id = b.id;

  if b.session_id is not null then
    perform set_config('gz.trusted', '1', true);   -- only for this one write
    update gz_sessions
       set start_time = start_time + delta, end_time = end_time + delta,
           price_segments = (select coalesce(jsonb_agg(
               case when seg ? 'startTime' then jsonb_set(seg, '{startTime}', to_jsonb((seg->>'startTime')::bigint + delta)) else seg end
               order by ord), '[]'::jsonb)
             from jsonb_array_elements(price_segments) with ordinality as t(seg, ord))
     where id = b.session_id;
    perform set_config('gz.trusted', '', true);
  end if;

  select name into who from profiles where id = auth.uid();
  insert into gz_booking_shifts (booking_id, minutes, from_start, to_start, by_uid, by_name)
  values (b.id, p_minutes, b.start_time, ns, auth.uid(), who);

  return jsonb_build_object('start_time', ns, 'end_time', ne);
end $$;
revoke all on function gz_shift_booking(text, integer) from public, anon;
grant execute on function gz_shift_booking(text, integer) to authenticated;

-- 4. no-show: free the machine, keep the advance, record nothing that was not paid
create or replace function gz_close_unplayed(p_id text, p_reason text, p_by text)
returns void language plpgsql security definer set search_path = public as $$
declare
  b    gz_bookings%rowtype;
  s    gz_sessions%rowtype;
  hrs  numeric;
  plat text;
begin
  select * into b from gz_bookings where id = p_id for update;
  if not found then return; end if;
  perform set_config('gz.trusted', '1', true);
  hrs := greatest(1, (b.end_time - b.start_time) / 3600000.0);
  select platform into plat from gz_machines where id = b.machine_id;
  if b.session_id is not null then select * into s from gz_sessions where id = b.session_id; end if;
  -- the advance that was paid is still income: one history line says so
  if b.paid > 0 then
    insert into gz_history (id, platform, game, player_count, player_names, start_time, end_time, paid_hours, hourly_rate,
                            price_segments, revenue, ended_by, pay_method, cash_amount, online_amount, machine_id, booking_id)
    values (coalesce(b.session_id, 'ns_' || b.id), coalesce(plat, 'ps5'), coalesce(b.game, ''), b.players,
            jsonb_build_array(b.customer_name || ' (no-show)'), b.start_time, b.end_time, hrs, round(b.paid / hrs),
            '[]'::jsonb, b.paid, p_by, 'online', 0, b.paid, b.machine_id, b.id)
    on conflict (id) do nothing;
  end if;
  if b.session_id is not null then delete from gz_sessions where id = b.session_id; end if;
  update gz_bookings set state = 'released', decline_reason = p_reason, decided_by = p_by, decided_at = now() where id = b.id;
  perform set_config('gz.trusted', '', true);
end $$;
revoke all on function gz_close_unplayed(text, text, text) from public, anon, authenticated;

create or replace function gz_no_show(p_id text)
returns boolean language plpgsql security definer set search_path = public as $$
declare
  b      gz_bookings%rowtype;
  who    text;
  now_ms bigint := (extract(epoch from now()) * 1000)::bigint;
begin
  if auth.uid() is null or not is_staff() then raise exception 'not signed in'; end if;
  select * into b from gz_bookings where id = p_id for update;
  if not found or b.state <> 'confirmed' then raise exception 'that booking cannot be marked as a no-show'; end if;
  if now_ms < b.start_time + 30 * 60000 then raise exception 'wait until 30 minutes after the booked time'; end if;
  if b.paid >= b.total and not is_owner() then
    raise exception 'this booking is paid in full, so the seat is held for the whole slot — only an owner can release it';
  end if;
  if b.session_id is not null and exists (select 1 from gz_session_payments where session_id = b.session_id and (cash + online) > 0) then
    raise exception 'money was taken at the counter for this session, so the customer did come — end the session normally';
  end if;
  select name into who from profiles where id = auth.uid();
  perform gz_close_unplayed(b.id, 'No-show: customer did not come', coalesce(who, 'staff'));
  return true;
end $$;
revoke all on function gz_no_show(text) from public, anon;
grant execute on function gz_no_show(text) to authenticated;

-- two owners deciding the same booking at the same moment: the second one waits, then is refused
create or replace function gz_decide_booking(p_id text, p_approve boolean, p_reason text default null, p_amount numeric default null)
returns text language plpgsql security definer set search_path = public as $$
declare
  who     text;
  claimed numeric;
  amt     numeric;
  b       gz_bookings%rowtype;
begin
  if auth.uid() is null or not is_staff() then raise exception 'not signed in'; end if;
  if not is_owner() then raise exception 'only an owner can approve or decline a payment'; end if;
  select * into b from gz_bookings where id = p_id for update;
  if not found or b.state <> 'pending' then raise exception 'that booking is not waiting for a decision'; end if;
  select name into who from profiles where id = auth.uid();

  if p_approve then
    if b.end_time < (extract(epoch from now()) * 1000)::bigint then
      raise exception 'this slot is already over — decline it and refund the customer instead';
    end if;
    select coalesce(sum(amount), 0) into claimed from gz_booking_payments where booking_id = p_id and status = 'pending';
    amt := coalesce(p_amount, claimed);
    if amt <= 0 then raise exception 'enter the amount that actually arrived'; end if;
    if amt > b.total then raise exception 'that is more than the booking total (Rs %)', b.total; end if;
    update gz_booking_payments set status = 'approved', received = amt where booking_id = p_id and status = 'pending';
    update gz_bookings set state = 'confirmed', paid = amt, decided_by = who, decided_at = now() where id = p_id;
    return 'confirmed';
  end if;

  if coalesce(trim(p_reason), '') = '' then raise exception 'a reason is required to decline'; end if;
  update gz_booking_payments set status = 'declined' where booking_id = p_id and status = 'pending';
  update gz_bookings set state = 'declined', decline_reason = p_reason, decided_by = who, decided_at = now() where id = p_id;
  return 'declined';
end $$;

create or replace function gz_cancel_booking(p_id text, p_reason text)
returns boolean language plpgsql security definer set search_path = public as $$
declare
  who text;
  b   gz_bookings%rowtype;
begin
  if auth.uid() is null or not is_staff() then raise exception 'not signed in'; end if;
  if not is_owner() then raise exception 'only an owner can cancel a booking'; end if;
  if coalesce(trim(p_reason), '') = '' then raise exception 'a reason is required to cancel'; end if;
  select * into b from gz_bookings where id = p_id for update;
  if not found then raise exception 'no such booking'; end if;
  if b.state not in ('pending','confirmed') then raise exception 'this booking is already %', b.state; end if;
  if b.session_id is not null then raise exception 'the session has already started — end it instead'; end if;
  select name into who from profiles where id = auth.uid();
  update gz_booking_payments set status = 'declined' where booking_id = p_id and status = 'pending';
  update gz_bookings set state = 'cancelled', cancel_reason = p_reason, cancelled_by = who, cancelled_at = now() where id = p_id;
  return true;
end $$;

-- The booking page lost the internet at the last step and never got its answer:
-- it can ask "was my booking made?" using the screenshot's own unguessable file name.
create or replace function gz_booking_by_proof(p_path text, p_phone text)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('booking_no', b.booking_no, 'total', b.total)
    from gz_booking_payments p join gz_bookings b on b.id = p.booking_id
   where p.proof_path = p_path and length(coalesce(p_path, '')) > 20 and b.customer_phone = p_phone
   order by b.created_at desc limit 1;
$$;
revoke all on function gz_booking_by_proof(text, text) from public;
grant execute on function gz_booking_by_proof(text, text) to anon, authenticated;

-- 5. the sweep, run by the clock
create or replace function gz_sweep_bookings()
returns integer language plpgsql security definer set search_path = public as $$
declare
  r      record;
  n      integer := 0;
  now_ms bigint := (extract(epoch from now()) * 1000)::bigint;
begin
  -- confirmed, time over, never played (never started, or its session row is gone)
  for r in select b.id from gz_bookings b
            where b.state = 'confirmed' and b.end_time < now_ms
              and (b.session_id is null or not exists (select 1 from gz_sessions s where s.id = b.session_id))
              and not exists (select 1 from gz_history h where h.booking_id = b.id)
  loop
    perform gz_close_unplayed(r.id, 'No-show: the booking never started', 'auto'); n := n + 1;
  end loop;
  -- confirmed, played and already in history, but still marked confirmed
  update gz_bookings b set state = 'completed'
   where b.state = 'confirmed' and b.end_time < now_ms
     and (b.session_id is null or not exists (select 1 from gz_sessions s where s.id = b.session_id))
     and exists (select 1 from gz_history h where h.booking_id = b.id);
  -- never checked by an owner and the slot is over
  for r in select id from gz_bookings where state = 'pending' and end_time < now_ms loop
    update gz_booking_payments set status = 'declined' where booking_id = r.id and status = 'pending';
    update gz_bookings set state = 'declined', decline_reason = 'Expired: the payment was not checked before the slot ended',
           decided_by = 'auto', decided_at = now() where id = r.id;
    n := n + 1;
  end loop;
  return n;
end $$;
revoke all on function gz_sweep_bookings() from public, anon, authenticated;
select cron.schedule('gz-sweep', '*/10 * * * *', 'select public.gz_sweep_bookings()');

-- An alert that reached no phone is tried again every 5 minutes, for up to 2 hours.
-- NOTE: this address is the TEST project. On live it must be the live project's address.
select cron.schedule('gz-alert-retry', '*/5 * * * *', $job$
  select net.http_post(url := 'https://bxviqxrbyjtsrfwtmsbe.supabase.co/functions/v1/booking-alert',
                       headers := '{"Content-Type":"application/json"}'::jsonb, body := '{}'::jsonb)
   where exists (select 1 from public.gz_bookings where state = 'pending' and alerted_at is null and created_at > now() - interval '2 hours')
$job$);

select 'session guard' as "check", count(*)::text as n from pg_trigger where tgname = 'gz_sessions_guard_trg'
union all select 'no-show + sweep functions', count(*)::text from pg_proc where proname in ('gz_no_show', 'gz_sweep_bookings', 'gz_close_unplayed')
union all select 'sweep job', count(*)::text from cron.job where jobname = 'gz-sweep';
