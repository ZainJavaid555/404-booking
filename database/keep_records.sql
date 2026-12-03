-- =====================================================================
-- 404 Gaming Zone — small screenshots, short life; records kept forever
-- Run AFTER week_limit.sql. Safe to run twice.
--
--   * A payment screenshot can be at most 500 KB. The booking page shrinks
--     every picture before sending it, so real customers never hit this.
--   * Screenshots are deleted about two days after the booking's time has
--     passed (the Edge Function "booking-alert" does the deleting, once a day).
--   * What is kept forever: the booking itself (customer name and phone),
--     the amount, and the transaction ID. The customer can type the ID; the
--     owner must confirm or type it when approving.
-- =====================================================================
update storage.buckets set file_size_limit = 512000, allowed_mime_types = array['image/jpeg','image/png','image/webp'] where id = 'payment-proofs';

drop function if exists gz_create_booking_v2(text, text, bigint, integer, integer, text, text, numeric, text, jsonb);
drop function if exists gz_create_booking_v2(text, text, bigint, integer, integer, text, text, numeric, text, jsonb, text);
create function gz_create_booking_v2(
  p_machine text, p_game text, p_start bigint, p_hours integer, p_players integer,
  p_name text, p_phone text, p_amount numeric, p_proof_path text, p_player_list jsonb, p_txn text default null
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  res   jsonb;
  clean jsonb := '[]'::jsonb;
  el    jsonb;
  nm    text;
  ph    text;
  day0  timestamp;
  last_ms bigint;
begin
  -- Bookings open for today and the next 6 days only (a business day runs 9 AM to 3 AM, Pakistan time).
  day0 := date_trunc('day', (now() at time zone 'Asia/Karachi') - interval '9 hours') + interval '9 hours';
  last_ms := (extract(epoch from ((day0 + interval '7 days') at time zone 'Asia/Karachi')) * 1000)::bigint;
  if p_start >= last_ms then raise exception 'bookings open 7 days ahead only — please pick an earlier day'; end if;

  if p_player_list is null or jsonb_typeof(p_player_list) <> 'array' then p_player_list := '[]'::jsonb; end if;
  if jsonb_array_length(p_player_list) <> greatest(coalesce(p_players, 1) - 1, 0) then
    raise exception 'please enter a name for every player';
  end if;
  for el in select * from jsonb_array_elements(p_player_list) loop
    nm := left(trim(coalesce(el->>'name', '')), 60);
    ph := regexp_replace(coalesce(el->>'phone', ''), '[\s-]', '', 'g');
    if length(nm) < 2 then raise exception 'please enter a name for every player'; end if;
    if ph <> '' and ph !~ '^03[0-9]{9}$' then raise exception 'a player''s mobile number is not valid — use 03XXXXXXXXX or leave it empty'; end if;
    clean := clean || jsonb_build_array(jsonb_build_object('name', nm, 'phone', ph));
  end loop;

  res := gz_create_booking(p_machine, p_game, p_start, p_hours, p_players, p_name, p_phone, p_amount, p_proof_path, nullif(left(trim(coalesce(p_txn, '')), 40), ''));
  update gz_bookings set player_list = clean where id = res->>'id';
  return res;
end $$;
revoke all on function gz_create_booking_v2(text, text, bigint, integer, integer, text, text, numeric, text, jsonb, text) from public;
grant execute on function gz_create_booking_v2(text, text, bigint, integer, integer, text, text, numeric, text, jsonb, text) to anon, authenticated;

-- Owner writes the transaction ID onto the payment while approving it.
create or replace function gz_set_payment_txn(p_booking_id text, p_txn text)
returns void language plpgsql security definer set search_path = public as $$
declare t text := nullif(left(trim(coalesce(p_txn, '')), 40), '');
begin
  if not is_owner() then raise exception 'only an owner can record a transaction ID'; end if;
  if t is null or length(t) < 4 then raise exception 'type the transaction ID'; end if;
  begin
    update gz_booking_payments set txn_id = t where booking_id = p_booking_id and status = 'pending';
  exception when unique_violation then
    raise exception 'this transaction ID is already on another booking — the same receipt may have been used twice';
  end;
end $$;
revoke all on function gz_set_payment_txn(text, text) from public, anon;
grant execute on function gz_set_payment_txn(text, text) to authenticated;

-- Once a day (4:30 AM Pakistan time, while closed) ask the Edge Function to delete old screenshots.
-- !! AT LAUNCH: change the project address below to the live project.
select cron.schedule('gz-proof-cleanup', '30 23 * * *', $job$
  select net.http_post(
    url     := 'https://bxviqxrbyjtsrfwtmsbe.supabase.co/functions/v1/booking-alert',
    headers := '{"Content-Type":"application/json"}'::jsonb,
    body    := '{"cleanup":true}'::jsonb);
$job$);

select 'bucket limit (bytes)' as "check", file_size_limit::text as n from storage.buckets where id = 'payment-proofs'
union all select 'cleanup job', count(*)::text from cron.job where jobname = 'gz-proof-cleanup'
union all select 'gz_set_payment_txn', count(*)::text from pg_proc where proname = 'gz_set_payment_txn';
