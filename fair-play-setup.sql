-- =====================================================================
--  Money Moves – fair play marks on the class results page
--  Paste ALL of this into Supabase > SQL Editor > New query, then Run.
--  You do NOT need to change anything in it. It is safe to run again.
--
--  The game now puts a mark on a saved game when it looks like it was
--  cheated (the save was edited outside the game, money or maths changed
--  without playing, or more maths answers than the game allows).
--  This adds:
--   * A "flags" box for each game that only ever grows. If a student
--     deletes the mark from their own copy, the online one keeps it.
--   * The server checks every save itself too, so a student who sends a
--     fake save straight to the internet is still caught: impossible maths
--     (more than 2 correct a month),
--     nothing ever invested, or money jumping up more than the game allows.
--   * The marks are sent to the teacher results page (with the teacher
--     code only), which shows those students in red.
--   * A student you removed from the scoreboard comes back on it the
--     next time they log in to their game.
-- =====================================================================

-- 1. The sticky marks for each game.
alter table public.mm_saves add column if not exists flags jsonb not null default '{}'::jsonb;

-- 2. The server's own checks. o = the game saved last time (or null), n = the new save.
create or replace function public.mm_fair(o jsonb, n jsonb) returns jsonb
language plpgsql set search_path = public, extensions as $$
declare f jsonb := '{}'::jsonb; t bigint := (extract(epoch from now()) * 1000)::bigint;
  nm numeric := coalesce(public.mm_num(n->'month'), 0); om numeric;
  nv numeric; ov numeric; oinv numeric; sal numeric; cap numeric;
begin
  -- more correct Money Maths answers than the game allows: at most 2 a month (older games could do 6 a month
  -- before the limit, so months before 'mcapFrom' allow 7)
  cap := least(nm + 1, greatest(0, coalesce(public.mm_num(n->'mcapFrom'), nm + 1)));
  if coalesce(public.mm_num(n->'stats'->'mathsRight'), 0) > 7 * cap + 3 * (nm + 1 - cap) then f := f || jsonb_build_object('maths', t); end if;
  -- nothing invested at all, never sold anything, after 2+ months (the game makes you invest every month)
  if nm >= 2 and coalesce(public.mm_num(n->'invNow'), 0) < 1 and (n->'holdings' is null or n->'holdings' = '{}'::jsonb)
     and n->'lastSellM' is null and coalesce(public.mm_num(n->'stats'->'realised'), 0) = 0 then f := f || jsonb_build_object('noinvest', t); end if;
  -- money jumped up more than the game allows since the last save of the same game
  if o is not null and public.mm_num(o->'created') is not distinct from public.mm_num(n->'created') then
    om := coalesce(public.mm_num(o->'month'), 0);
    ov := greatest(coalesce(public.mm_num(o->'nwNow'), 0), 0);
    oinv := greatest(coalesce(public.mm_num(o->'invNow'), 0), 0);
    nv := greatest(coalesce(public.mm_num(n->'nwNow'), 0), coalesce(public.mm_num(n->'cash'), 0) + coalesce(public.mm_num(n->'invNow'), 0));
    sal := greatest(coalesce(public.mm_num(n->'salNow'), 0), coalesce(public.mm_num(o->'salNow'), 0), coalesce(public.mm_num(n->'last'->'annual'), 0), 0);
    if (nm = om and nv > ov + 0.3 * oinv + 1.5 * sal + 100000)
       or (nm = om + 1 and nv > 4 * ov + 3 * sal + 200000) then f := f || jsonb_build_object('jump', t); end if;
  end if;
  return f;
end $$;

-- 3. Saving: exactly the same as before, plus any marks in the game are
--    added to the sticky marks (they are never taken away by a save).
create or replace function public.mm_save(p_name text, p_code text, p_data jsonb, p_base bigint default null, p_force boolean default false)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare k text := lower(btrim(p_name)); r public.mm_saves; cloud_at bigint; fp jsonb;
begin
  if p_code !~ '^\d{2}$' or length(k) < 2 or length(k) > 20 or jsonb_typeof(p_data) <> 'object'
     or coalesce(p_data->>'teacher', 'false') = 'true' or pg_column_size(p_data) > 2000000 then
    return jsonb_build_object('status', 'bad');
  end if;
  fp := case when jsonb_typeof(p_data->'fp') = 'object' then p_data->'fp' else '{}'::jsonb end;
  select * into r from public.mm_saves where name_key = k for update;
  if not found then
    if exists(select 1 from public.mm_removed d where d.name_key = k
              and d.created is not distinct from public.mm_num(p_data->'created')::bigint) then
      return jsonb_build_object('status', 'removed');
    end if;
    if (select count(*) from public.mm_saves) >= 5000 then return jsonb_build_object('status', 'full'); end if;
    insert into public.mm_saves(name_key, code_hash, data, flags) values (k, crypt(p_code, gen_salt('bf', 6)), p_data, public.mm_fair(null, p_data) || fp);
    return jsonb_build_object('status', 'ok');
  end if;
  if r.locked_until > now() then
    return jsonb_build_object('status', 'locked', 'wait', ceil(extract(epoch from r.locked_until - now()) * 1000));
  end if;
  if crypt(p_code, r.code_hash) <> r.code_hash then
    update public.mm_saves set fails = fails + 1, locked_until = now() + public.mm_lock_for(fails + 1) where name_key = k;
    return jsonb_build_object('status', 'wrong_code');
  end if;
  cloud_at := coalesce((r.data->>'savedAt')::bigint, 0);
  if not p_force and cloud_at > coalesce(p_base, 0) then
    update public.mm_saves set fails = 0, locked_until = null where name_key = k;
    return jsonb_build_object('status', 'newer', 'savedAt', cloud_at);
  end if;
  -- a different game (same name, new start time) starts with no marks
  if public.mm_num(r.data->'created') is distinct from public.mm_num(p_data->'created') then r.flags := '{}'::jsonb; end if;
  update public.mm_saves set data = p_data, saved_at = now(), fails = 0, locked_until = null,
    flags = public.mm_fair(r.data, p_data) || fp || coalesce(r.flags, '{}'::jsonb) where name_key = k;
  return jsonb_build_object('status', 'ok');
end $$;

-- 4. The results page: same as before, plus each student's marks ('fp').
create or replace function public.mm_teacher_results(p_teacher text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare bad jsonb; rows jsonb;
begin
  bad := public.mm_teacher_check(p_teacher);
  if bad is not null then return bad; end if;
  select coalesce(jsonb_agg(x order by x->>'name'), '[]'::jsonb) into rows from (
    select jsonb_build_object(
      'key',         m.name_key,
      'hidden',      m.hidden,
      'name',        left(coalesce(nullif(btrim(m.data->>'name'), ''), m.name_key), 30),
      'netWorth',    coalesce(public.mm_num(m.data->'nwNow'), public.mm_num(m.data->'nwHist'->-1)),
      'invested',    public.mm_num(m.data->'invNow'),
      'cash',        public.mm_num(m.data->'cash'),
      'level',       public.mm_num(m.data->'level'),
      'months',      public.mm_num(m.data->'month'),
      'career',      left(m.data->'job'->>'career', 30),
      'mathsRight',  public.mm_num(m.data->'stats'->'mathsRight'),
      'mathsTotal',  public.mm_num(m.data->'stats'->'mathsTotal'),
      'bestStreak',  public.mm_num(m.data->'stats'->'bestStreak'),
      'started',     public.mm_num(m.data->'created'),
      'lastPlayed',  (extract(epoch from m.saved_at) * 1000)::bigint,
      'fp',          coalesce(m.flags, '{}'::jsonb) || case when jsonb_typeof(m.data->'fp') = 'object' then m.data->'fp' else '{}'::jsonb end
    ) as x
    from public.mm_saves m
  ) t;
  return jsonb_build_object('status', 'ok', 'rows', rows);
end $$;

-- 5. Loading a game with the student's name and code: same as before, plus it puts
--    the student back on the scoreboard if the teacher had removed them from it.
create or replace function public.mm_load(p_name text, p_code text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare k text := lower(btrim(p_name)); r public.mm_saves;
begin
  select * into r from public.mm_saves where name_key = k for update;
  if not found then return jsonb_build_object('status', 'none'); end if;
  if r.locked_until > now() then
    return jsonb_build_object('status', 'locked', 'wait', ceil(extract(epoch from r.locked_until - now()) * 1000));
  end if;
  if coalesce(p_code, '') !~ '^\d{2}$' or crypt(p_code, r.code_hash) <> r.code_hash then
    update public.mm_saves set fails = fails + 1, locked_until = now() + public.mm_lock_for(fails + 1) where name_key = k;
    return jsonb_build_object('status', 'wrong_code');
  end if;
  update public.mm_saves set fails = 0, locked_until = null, hidden = false where name_key = k;
  return jsonb_build_object('status', 'ok', 'data', r.data);
end $$;

revoke all on function public.mm_fair(jsonb, jsonb) from public, anon, authenticated;
revoke all on function public.mm_load(text, text), public.mm_teacher_results(text), public.mm_save(text, text, jsonb, bigint, boolean) from public, anon, authenticated;
grant execute on function public.mm_load(text, text), public.mm_teacher_results(text), public.mm_save(text, text, jsonb, bigint, boolean) to anon, authenticated;
