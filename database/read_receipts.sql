-- =====================================================================
-- 404 Gaming Zone — the system reads the payment screenshot
-- Run AFTER keep_records.sql. Safe to run twice.
--
-- The Edge Function "booking-alert" reads each uploaded screenshot with the
-- Claude API (secret ANTHROPIC_API_KEY) and writes what it found here.
-- When the booking is made, the database (not the customer's phone) copies
-- that reading onto the payment:
--   * transaction ID found            -> saved; a repeated ID is refused
--   * no ID but sender name/account   -> saved
--   * neither                         -> the customer must type the sender's name
--   * a bare notification, an old receipt, or not a payment -> refused
-- Kept forever on the payment: transaction ID, sender name and account, what was read.
-- =====================================================================
create table if not exists gz_proof_reads (
  path             text primary key,
  verdict          text not null,             -- ok | need_name | reject | duplicate
  why              text,
  kind             text,
  txn_id           text,
  amount           numeric,
  pay_date         text,
  pay_time         text,
  sender_name      text,
  sender_account   text,
  receiver_name    text,
  receiver_account text,
  flags            text[] not null default '{}',
  usage            jsonb,
  created_at       timestamptz not null default now()
);
alter table gz_proof_reads enable row level security;
drop policy if exists "proof_reads_owner" on gz_proof_reads;
create policy "proof_reads_owner" on gz_proof_reads for select using (is_owner());
revoke all on gz_proof_reads from anon;

alter table gz_booking_payments add column if not exists sender_name text;
alter table gz_booking_payments add column if not exists sender_account text;

drop function if exists gz_create_booking_v2(text, text, bigint, integer, integer, text, text, numeric, text, jsonb);
drop function if exists gz_create_booking_v2(text, text, bigint, integer, integer, text, text, numeric, text, jsonb, text);
drop function if exists gz_create_booking_v2(text, text, bigint, integer, integer, text, text, numeric, text, jsonb, text, text);
create function gz_create_booking_v2(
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

  -- What the reader found in the screenshot decides what happens next. The customer never types a transaction ID.
  select * into rd from gz_proof_reads where path = p_proof_path;
  seen := found;
  if seen and rd.verdict = 'duplicate' then raise exception 'this payment receipt has already been used'; end if;
  if seen and rd.verdict = 'reject' then raise exception 'this picture was not accepted — please upload the payment screen from your bank app'; end if;
  if (not seen or rd.verdict = 'need_name') and (snd is null or length(snd) < 3) then
    raise exception 'please enter the name on the account the money was sent from';
  end if;

  res := gz_create_booking(p_machine, p_game, p_start, p_hours, p_players, p_name, p_phone, p_amount, p_proof_path, case when seen then rd.txn_id end);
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
revoke all on function gz_create_booking_v2(text, text, bigint, integer, integer, text, text, numeric, text, jsonb, text, text) from public;
grant execute on function gz_create_booking_v2(text, text, bigint, integer, integer, text, text, numeric, text, jsonb, text, text) to anon, authenticated;

select 'gz_proof_reads' as "check", count(*)::text as n from information_schema.tables where table_name = 'gz_proof_reads'
union all select 'v2 reads the screenshot', count(*)::text from pg_proc where proname = 'gz_create_booking_v2' and prosrc like '%gz_proof_reads%';
