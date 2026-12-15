-- =====================================================================
--  Money Moves – stop wrong "Save was changed outside the game" marks
--  Paste ALL of this into Supabase > SQL Editor > New query, then Run.
--  You do NOT need to change anything in it. It is safe to run again.
--
--  Why: a game tab left open from before an update (or an old copy of the
--  page kept by the browser) still ran the old game, which wrongly marked
--  saves as "changed outside the game" (Palash and Minh, Dec 2026).
--  This:
--   * Remembers which version of the game made each save (column 'ver').
--   * Only accepts a "changed outside the game" mark from the new game
--     (version 2 or later). Old game tabs can still save, but their mark
--     is ignored.
--   * The results page ignores that mark inside saves made by old versions.
--   * Clears the wrong marks already there (all made by old versions).
--  All other marks (console, maths, noinvest, jump) work exactly as before.
-- =====================================================================

-- 1. Which version of the game made the last save.
alter table public.mm_saves add column if not exists ver int;

-- 2. Saving: same as before, plus p_ver (the game's version). Old games don't send it.
drop function if exists public.mm_save(text, text, jsonb, bigint, boolean);
create or replace function public.mm_save(p_name text, p_code text, p_data jsonb, p_base bigint default null, p_force boolean default false, p_ver int default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare k text := lower(btrim(p_name)); r public.mm_saves; cloud_at bigint; fp jsonb;
begin
  if p_code !~ '^\d{2}$' or length(k) < 2 or length(k) > 20 or jsonb_typeof(p_data) <> 'object'
     or coalesce(p_data->>'teacher', 'false') = 'true' or pg_column_size(p_data) > 2000000 then
    return jsonb_build_object('status', 'bad');
  end if;
  fp := case when jsonb_typeof(p_data->'fp') = 'object' then p_data->'fp' else '{}'::jsonb end;
  -- an old version of the game: its "changed outside the game" mark is not trusted
  if coalesce(p_ver, 0) < 2 then fp := fp - 'edited'; end if;
  select * into r from public.mm_saves where name_key = k for update;
  if not found then
    if exists(select 1 from public.mm_removed d where d.name_key = k
              and d.created is not distinct from public.mm_num(p_data->'created')::bigint) then
      return jsonb_build_object('status', 'removed');
    end if;
    if (select count(*) from public.mm_saves) >= 5000 then return jsonb_build_object('status', 'full'); end if;
    insert into public.mm_saves(name_key, code_hash, data, flags, ver) values (k, crypt(p_code, gen_salt('bf', 6)), p_data, public.mm_fair(null, p_data) || fp, p_ver);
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
  update public.mm_saves set data = p_data, saved_at = now(), fails = 0, locked_until = null, ver = p_ver,
    flags = public.mm_fair(r.data, p_data) || fp || coalesce(r.flags, '{}'::jsonb) where name_key = k;
  return jsonb_build_object('status', 'ok');
end $$;

-- 3. The results page (needs classes-setup.sql run first): same as before, but a save made by an old version doesn't show its "changed outside the game" mark.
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
      'cls',         coalesce(public.mm_cls(m.cls_set), public.mm_cls(m.data->>'cls')),
      'netWorth',    coalesce(public.mm_num(m.data->'nwNow'), public.mm_num(m.data->'nwHist'->-1)),
      'invested',    public.mm_num(m.data->'invNow'),
      'cash',        public.mm_num(m.data->'cash'),
      'level',       public.mm_num(m.data->'level'),
      'months',      public.mm_num(m.data->'month'),
      'career',      left(m.data->'job'->>'career', 30),
      'mathsRight',  public.mm_num(m.data->'stats'->'mathsRight'),
      'mathsTotal',  public.mm_num(m.data->'stats'->'mathsTotal'),
      'bestStreak',  public.mm_num(m.data->'stats'->'bestStreak'),
      'packs',       public.mm_num(m.data->'packs'->'n'),
      'bestItem',    left(m.data->'packs'->'best'->>'name', 60),
      'bestPrice',   public.mm_num(m.data->'packs'->'best'->'price'),
      'started',     public.mm_num(m.data->'created'),
      'lastPlayed',  (extract(epoch from m.saved_at) * 1000)::bigint,
      'fp',          coalesce(m.flags, '{}'::jsonb) || case when jsonb_typeof(m.data->'fp') <> 'object' then '{}'::jsonb
                       when coalesce(m.ver, 0) >= 2 then m.data->'fp' else (m.data->'fp') - 'edited' end
    ) as x
    from public.mm_saves m
  ) t;
  return jsonb_build_object('status', 'ok', 'rows', rows);
end $$;

-- 4. Clear the wrong marks already there (every one so far came from an old version of the game).
update public.mm_saves set flags = flags - 'edited' where coalesce(ver, 0) < 2 and flags ? 'edited';

revoke all on function public.mm_teacher_results(text), public.mm_save(text, text, jsonb, bigint, boolean, int) from public, anon, authenticated;
grant execute on function public.mm_teacher_results(text), public.mm_save(text, text, jsonb, bigint, boolean, int) to anon, authenticated;

-- 5. Tell the website's database link about the new save function straight away.
notify pgrst, 'reload schema';
