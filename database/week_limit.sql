-- =====================================================================
-- 404 Gaming Zone — one week only
-- Run AFTER player_names.sql (and before staff_only.sql). Safe to run twice.
--
--   * A customer can book today and the next 6 days, no further.
--   * A customer can look up only bookings that are still to come. Once a
--     booking's time has passed, the public lookup no longer returns it.
--   * The old booking function (14 days, no player names) is closed to the
--     public; the page uses gz_create_booking_v2.
-- Staff and owners still see every booking, past and future, in the staff site.
-- =====================================================================
create or replace function gz_create_booking_v2(
  p_machine text, p_game text, p_start bigint, p_hours integer, p_players integer,
  p_name text, p_phone text, p_amount numeric, p_proof_path text, p_player_list jsonb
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

  res := gz_create_booking(p_machine, p_game, p_start, p_hours, p_players, p_name, p_phone, p_amount, p_proof_path, null);
  update gz_bookings set player_list = clean where id = res->>'id';
  return res;
end $$;
revoke all on function gz_create_booking_v2(text, text, bigint, integer, integer, text, text, numeric, text, jsonb) from public;
grant execute on function gz_create_booking_v2(text, text, bigint, integer, integer, text, text, numeric, text, jsonb) to anon, authenticated;

-- The older function stays for gz_create_booking_v2 to call, but the public can no longer call it directly.
revoke all on function gz_create_booking(text, text, bigint, integer, integer, text, text, numeric, text, text) from public, anon, authenticated;

-- Public lookup: upcoming bookings only.
create or replace function gz_booking_status(p_booking_no integer, p_phone text)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('booking_no', b.booking_no, 'machine_id', b.machine_id, 'game', b.game,
                            'start_time', b.start_time, 'end_time', b.end_time, 'players', b.players,
                            'total', b.total, 'paid', b.paid, 'state', b.state,
                            'decline_reason', b.decline_reason, 'cancel_reason', b.cancel_reason)
    from gz_bookings b
   where b.booking_no = p_booking_no and b.customer_phone = p_phone
     and b.end_time > (extract(epoch from now()) * 1000)::bigint;
$$;
revoke all on function gz_booking_status(integer, text) from public;
grant execute on function gz_booking_status(integer, text) to anon, authenticated;

select 'week limit installed' as "check", count(*)::text as n from pg_proc where proname = 'gz_create_booking_v2' and prosrc like '%7 days ahead%';
