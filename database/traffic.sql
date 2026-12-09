-- =====================================================================
-- 404 Gaming Zone — website traffic (owner-only Traffic tab)
-- Additive: one new table, two functions, one monthly clean-up job.
-- Touches nothing that already exists. Safe to run twice.
--
-- One person = one visit: a device gets a random id (no name, no phone,
-- no IP address is stored). One row per device, per page, per day, so
-- refreshing or coming back the same day never adds a second visit.
-- =====================================================================
create table if not exists gz_visits (
  day      date        not null,                       -- Pakistan calendar day
  vid      text        not null,                       -- random device id
  page     text        not null check (page in ('home', 'book')),
  source   text        not null default 'direct',      -- instagram, google, facebook, direct ...
  campaign text,                                       -- from a tagged ad link, if any
  step     smallint    not null default 0,             -- furthest booking step reached (1-5)
  booked   boolean     not null default false,         -- finished a booking
  at       timestamptz not null default now(),
  primary key (day, vid, page)
);
create index if not exists gz_visits_day_idx on gz_visits (day);
alter table gz_visits enable row level security;       -- no policies: nobody reads or writes it directly
revoke all on gz_visits from anon, authenticated;

-- Called by the landing page and the booking page. Anyone may call it; it can only add or raise a visit.
create or replace function gz_track(p_vid text, p_page text, p_source text default null, p_campaign text default null,
                                    p_step integer default 0, p_booked boolean default false)
returns void language plpgsql security definer set search_path = public as $$
declare
  d    date := (now() at time zone 'Asia/Karachi')::date;
  src  text;
  camp text;
begin
  if p_vid is null or p_vid !~ '^[a-z0-9]{10,40}$' then return; end if;
  if p_page is null or p_page not in ('home', 'book') then return; end if;
  if (select count(*) from gz_visits where day = d) > 20000 then return; end if;      -- a flood cannot fill the database
  src := left(lower(regexp_replace(coalesce(p_source, ''), '[^A-Za-z0-9 ._-]', '', 'g')), 30);
  if coalesce(trim(src), '') = '' then src := 'direct'; end if;
  camp := nullif(left(regexp_replace(coalesce(p_campaign, ''), '[^A-Za-z0-9 ._-]', '', 'g'), 50), '');
  insert into gz_visits (day, vid, page, source, campaign, step, booked)
  values (d, p_vid, p_page, trim(src), camp, least(greatest(coalesce(p_step, 0), 0), 5), coalesce(p_booked, false))
  on conflict (day, vid, page) do update
     set step     = greatest(gz_visits.step, excluded.step),
         booked   = gz_visits.booked or excluded.booked,
         campaign = coalesce(gz_visits.campaign, excluded.campaign);          -- the first source of the day is kept
end $$;
revoke all on function gz_track(text, text, text, text, integer, boolean) from public;
grant execute on function gz_track(text, text, text, text, integer, boolean) to anon, authenticated;

-- The numbers for the Traffic tab. Owners only.
create or replace function gz_traffic(p_from date, p_to date)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare out jsonb;
begin
  if auth.uid() is null or not is_owner() then raise exception 'owners only'; end if;
  select jsonb_build_object(
    'totals', (select jsonb_build_object(
        'people',  count(distinct vid),
        'home',    count(distinct vid) filter (where page = 'home'),
        'book',    count(distinct vid) filter (where page = 'book'),
        'started', count(distinct vid) filter (where page = 'book' and step >= 2),
        'pay',     count(distinct vid) filter (where page = 'book' and step >= 5),
        'booked',  count(distinct vid) filter (where booked))
      from gz_visits where day between p_from and p_to),
    'days', (select coalesce(jsonb_agg(x order by x->>'day'), '[]'::jsonb) from (
        select jsonb_build_object('day', day, 'people', count(distinct vid),
                 'home', count(*) filter (where page = 'home'), 'book', count(*) filter (where page = 'book'),
                 'booked', count(*) filter (where booked)) as x
          from gz_visits where day between p_from and p_to group by day) t),
    'sources', (select coalesce(jsonb_agg(x order by (x->>'people')::int desc), '[]'::jsonb) from (
        select jsonb_build_object('source', source, 'people', count(distinct vid),
                 'book',    count(distinct vid) filter (where page = 'book'),
                 'started', count(distinct vid) filter (where page = 'book' and step >= 2),
                 'pay',     count(distinct vid) filter (where page = 'book' and step >= 5),
                 'booked',  count(distinct vid) filter (where booked)) as x
          from gz_visits where day between p_from and p_to group by source) t),
    'campaigns', (select coalesce(jsonb_agg(x order by (x->>'people')::int desc), '[]'::jsonb) from (
        select jsonb_build_object('campaign', campaign, 'source', source, 'people', count(distinct vid),
                 'book',   count(distinct vid) filter (where page = 'book'),
                 'booked', count(distinct vid) filter (where booked)) as x
          from gz_visits where day between p_from and p_to and campaign is not null group by campaign, source) t),
    'steps', (select jsonb_build_object(
        's0', count(distinct vid),
        's1', count(distinct vid) filter (where step >= 1), 's2', count(distinct vid) filter (where step >= 2),
        's3', count(distinct vid) filter (where step >= 3), 's4', count(distinct vid) filter (where step >= 4),
        's5', count(distinct vid) filter (where step >= 5), 'done', count(distinct vid) filter (where booked))
      from gz_visits where page = 'book' and day between p_from and p_to),
    'bookings_made', (select count(*) from gz_bookings
                       where (created_at at time zone 'Asia/Karachi')::date between p_from and p_to)
  ) into out;
  return out;
end $$;
revoke all on function gz_traffic(date, date) from public, anon;
grant execute on function gz_traffic(date, date) to authenticated;

-- Once a month, visits older than about 13 months are removed.
select cron.schedule('gz-visits-tidy', '40 4 1 * *', $$delete from public.gz_visits where day < current_date - 400$$);

select 'gz_visits table' as "check", count(*)::text as n from information_schema.tables where table_name = 'gz_visits'
union all select 'functions', count(*)::text from pg_proc where proname in ('gz_track', 'gz_traffic')
union all select 'tidy job', count(*)::text from cron.job where jobname = 'gz-visits-tidy';
