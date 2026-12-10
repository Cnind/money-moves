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
--   * The marks are sent to the teacher results page (with the teacher
--     code only), which shows a ⚠️ next to those students.
-- =====================================================================

-- 1. The sticky marks for each game.
alter table public.mm_saves add column if not exists flags jsonb not null default '{}'::jsonb;

-- 2. Saving: exactly the same as before, plus any marks in the game are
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
    insert into public.mm_saves(name_key, code_hash, data, flags) values (k, crypt(p_code, gen_salt('bf', 6)), p_data, fp);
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
    flags = fp || coalesce(r.flags, '{}'::jsonb) where name_key = k;
  return jsonb_build_object('status', 'ok');
end $$;

-- 3. The results page: same as before, plus each student's marks ('fp').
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

revoke all on function public.mm_teacher_results(text), public.mm_save(text, text, jsonb, bigint, boolean) from public, anon, authenticated;
grant execute on function public.mm_teacher_results(text), public.mm_save(text, text, jsonb, bigint, boolean) to anon, authenticated;
