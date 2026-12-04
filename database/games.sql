-- =====================================================================
-- 404 Gaming Zone — the real game list, and more than one game per booking
-- Run AFTER read_receipts.sql. Safe to run twice.
--
-- GAME LIST: edit the four lines below whenever a game is added or removed,
-- then run this file again. (M5 is left as it is: its list was not given.)
-- A booking can now name several games ("GTA 6, Tekken 8") so staff know
-- which controllers and discs to have ready.
-- =====================================================================
update gz_machines set games = '["GTA 6", "Mortal Kombat 1", "FC 26", "Tekken 8", "The Last of Us Part II", "Spider-Man 2", "God of War 2", "Black Myth: Wukong", "Astro''s Playroom"]'::jsonb where id = 'M1';
update gz_machines set games = '["FC 26", "GTA 6", "Roblox", "Tekken 8", "Ghost of Tsushima", "WWE 2K24"]'::jsonb where id = 'M2';
update gz_machines set games = '["FC 26", "Tekken 8", "GTA 6", "Ghost of Tsushima", "God of War 2", "Black Myth: Wukong", "Mortal Kombat 1"]'::jsonb where id = 'M3';
update gz_machines set games = '["Tekken 8", "FC 26", "GTA 6"]'::jsonb where id = 'M4';

create or replace function gz_create_booking_v2(
  p_machine text, p_game text, p_start bigint, p_hours integer, p_players integer,
  p_name text, p_phone text, p_amount numeric, p_proof_path text, p_player_list jsonb, p_txn text default null, p_sender text default null
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  res   jsonb;
  clean jsonb := '[]'::jsonb;
  el    jsonb;
  nm    text;
  ph    text;
  day0  timestamp;
  rd    gz_proof_reads%rowtype;
  seen  boolean;
  snd   text := nullif(left(trim(coalesce(p_sender, '')), 60), '');
  gl    text[];
  mg    jsonb;
  g     text;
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

  -- One or more games, sent as "GTA 6, Tekken 8". Every one must be on this machine.
  gl := array(select trim(x) from unnest(string_to_array(coalesce(p_game, ''), ',')) x where trim(x) <> '');
  if coalesce(array_length(gl, 1), 0) = 0 then raise exception 'pick at least one game'; end if;
  if array_length(gl, 1) > 8 then raise exception 'too many games picked'; end if;
  select games into mg from gz_machines where id = p_machine;
  foreach g in array gl loop
    if mg is null or not (mg ? g) then raise exception '% is not on %', g, p_machine; end if;
  end loop;

  -- What the reader found in the screenshot decides what happens next. The customer never types a transaction ID.
  select * into rd from gz_proof_reads where path = p_proof_path;
  seen := found;
  if seen and rd.verdict = 'duplicate' then raise exception 'this payment receipt has already been used'; end if;
  if seen and rd.verdict = 'reject' then raise exception 'this picture was not accepted — please upload the payment screen from your bank app'; end if;
  if (not seen or rd.verdict = 'need_name') and (snd is null or length(snd) < 3) then
    raise exception 'please enter the name on the account the money was sent from';
  end if;

  res := gz_create_booking(p_machine, gl[1], p_start, p_hours, p_players, p_name, p_phone, p_amount, p_proof_path, case when seen then rd.txn_id end);
  update gz_bookings set game = array_to_string(gl, ', ') where id = res->>'id';
  update gz_booking_payments
     set sender_name = case when seen and rd.verdict = 'ok' then rd.sender_name else coalesce(snd, rd.sender_name) end,   -- a typed name counts only when one was asked for
         sender_account = case when seen then rd.sender_account end,
         ai_pass = (seen and rd.verdict = 'ok' and coalesce(array_length(rd.flags, 1), 0) = 0),
         ai_read = case when seen then jsonb_build_object('kind', rd.kind, 'txn_id', rd.txn_id, 'amount', rd.amount, 'date', rd.pay_date, 'time', rd.pay_time,
                     'sender_name', rd.sender_name, 'sender_account', rd.sender_account, 'receiver_name', rd.receiver_name,
                     'receiver_account', rd.receiver_account, 'flags', to_jsonb(rd.flags), 'verdict', rd.verdict)
                   else jsonb_build_object('verdict', 'unread', 'flags', jsonb_build_array('picture was not read automatically')) end
   where booking_id = res->>'id';
  update gz_bookings set player_list = clean where id = res->>'id';
  return res;
end $$;

select id, games::text from gz_machines where bookable is not false order by sort;

-- M5 is away from the zone for now: hidden from the booking page, the staff
-- calendar and the session machine picker. To bring it back, set active = true.
update gz_machines set active = false where id = 'M5';
