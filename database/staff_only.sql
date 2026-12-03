-- =====================================================================
-- 404 Gaming Zone — "signed in" is not the same as "staff"
-- Run AFTER every other file. Safe to run twice.
--
-- Before this, any account that could sign in was treated as staff. If
-- sign-ups are open, a stranger could register and read bookings. Now an
-- account only counts if an owner has added it to the profiles table.
--
-- ALSO REQUIRED, in the Supabase dashboard (not SQL):
--   Authentication > Sign In / Providers > turn OFF "Allow new users to sign up".
-- =====================================================================
create or replace function is_staff()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where id = auth.uid() and role in ('owner', 'staff'));
$$;
revoke all on function is_staff() from public;
grant execute on function is_staff() to anon, authenticated;

-- 1. Every table rule that asks "is someone signed in?" now also asks "are they staff?".
do $$
declare p record; sql text; n int := 0;
begin
  for p in select schemaname, tablename, policyname, qual, with_check from pg_policies
            where schemaname = 'public'
              and (coalesce(qual, '') ilike '%auth.uid()%' or coalesce(with_check, '') ilike '%auth.uid()%')
              and coalesce(qual, '') not ilike '%is_staff()%' and coalesce(with_check, '') not ilike '%is_staff()%'
  loop
    sql := format('alter policy %I on %I.%I', p.policyname, p.schemaname, p.tablename);
    if p.qual is not null then sql := sql || format(' using ((%s) and is_staff())', p.qual); end if;
    if p.with_check is not null then sql := sql || format(' with check ((%s) and is_staff())', p.with_check); end if;
    begin
      execute sql; n := n + 1;
    exception when others then raise warning 'policy % on % not changed: %', p.policyname, p.tablename, sqlerrm;
    end;
  end loop;
  raise notice 'policies tightened: %', n;
end $$;

-- 2. Every staff function that says "not signed in" now also refuses non-staff.
--    Only the exact "... is null then raise" form is touched, so the guards that
--    deliberately let the system itself through are left alone.
do $$
declare f record; def text; newdef text; n int := 0;
begin
  for f in select p.oid, p.proname from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace
            where ns.nspname = 'public' and p.prokind = 'f'
              and p.prosrc ~* 'auth\.uid\(\)\s+is\s+null\s+then\s+raise'
              and p.prosrc !~* 'is\s+null\s+or\s+not\s+is_staff\(\)'
  loop
    def := pg_get_functiondef(f.oid);
    newdef := regexp_replace(def, 'auth\.uid\(\)\s+is\s+null\s+then(\s+)raise', 'auth.uid() is null or not is_staff() then\1raise', 'gi');
    begin
      if newdef <> def then execute newdef; n := n + 1; end if;
    exception when others then raise warning 'function % not changed: %', f.proname, sqlerrm;
    end;
  end loop;
  raise notice 'functions tightened: %', n;
end $$;

select 'policies requiring staff' as "check", count(*)::text as n from pg_policies where schemaname = 'public' and (coalesce(qual,'') ilike '%is_staff()%' or coalesce(with_check,'') ilike '%is_staff()%')
union all select 'policies still only asking signed-in', count(*)::text from pg_policies where schemaname = 'public' and (coalesce(qual,'') ilike '%auth.uid()%' or coalesce(with_check,'') ilike '%auth.uid()%') and coalesce(qual,'') not ilike '%is_staff()%' and coalesce(with_check,'') not ilike '%is_staff()%'
union all select 'functions requiring staff', count(*)::text from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace where ns.nspname = 'public' and p.prosrc ~* 'not\s+is_staff\(\)'
union all select 'profiles (owner / staff)', count(*)::text from profiles where role in ('owner','staff');
