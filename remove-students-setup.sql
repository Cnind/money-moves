-- =====================================================================
--  Money Moves – remove students from the class results page
--  Paste ALL of this into Supabase > SQL Editor > New query, then Run.
--  You do NOT need to change anything in it. It uses the teacher code
--  you already set up. It is safe to run again.
--
--  It lets the teacher (with the teacher code) do three things from the
--  results page:
--   * Remove from scoreboard: the student keeps playing and saving as
--     normal, but is hidden on the results page. They can be shown again.
--   * Show on scoreboard again: undoes the above.
--   * Remove from game: deletes the student's online game. Their game
--     sends them back to the home screen within about a minute, and the
--     copy on their computer is deleted too. This cannot be undone.
--  A wrong teacher code changes nothing, and after 5 wrong tries it locks
--  for a while (the same lock as everywhere else).
-- =====================================================================

-- 1. A "hidden from scoreboard" tick for each game.
alter table public.mm_saves add column if not exists hidden boolean not null default false;

-- 2. A list of games the teacher removed, so a removed game cannot sneak
--    back online. Only the avatar name and when the game was started are kept.
create table if not exists public.mm_removed (
  name_key   text primary key,
  created    bigint,                             -- when the removed game was started
  removed_at timestamptz not null default now()
);
alter table public.mm_removed enable row level security;
revoke all on public.mm_removed from anon, authenticated;

-- 3. Checks the teacher code. Gives back nothing if it is right, or the reason if not.
create or replace function public.mm_teacher_check(p_teacher text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare s public.mm_settings;
begin
  select * into s from public.mm_settings where id = 1 for update;
  if not found then return jsonb_build_object('status', 'no_teacher'); end if;
  if s.locked_until > now() then
    return jsonb_build_object('status', 'locked', 'wait', ceil(extract(epoch from s.locked_until - now()) * 1000));
  end if;
  if crypt(public.mm_norm(p_teacher), s.teacher_hash) <> s.teacher_hash then
    update public.mm_settings set fails = fails + 1,
      locked_until = case when fails + 1 >= 5 then now() + least(interval '15 minutes', interval '30 seconds' * power(2, fails + 1 - 5)) end
      where id = 1;
    return jsonb_build_object('status', 'wrong_teacher');
  end if;
  update public.mm_settings set fails = 0, locked_until = null where id = 1;
  return null;
end $$;

-- 4. The results page: same as before, plus each student's key and hidden tick.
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
      'lastPlayed',  (extract(epoch from m.saved_at) * 1000)::bigint
    ) as x
    from public.mm_saves m
  ) t;
  return jsonb_build_object('status', 'ok', 'rows', rows);
end $$;

-- 5. The teacher hides, shows or removes students. p_action is 'hide', 'show' or 'remove'.
create or replace function public.mm_teacher_remove(p_teacher text, p_keys text[], p_action text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare bad jsonb; n int;
begin
  if p_action not in ('hide', 'show', 'remove') or p_keys is null or cardinality(p_keys) = 0 or cardinality(p_keys) > 500 then
    return jsonb_build_object('status', 'bad');
  end if;
  bad := public.mm_teacher_check(p_teacher);
  if bad is not null then return bad; end if;
  if p_action = 'remove' then
    insert into public.mm_removed(name_key, created, removed_at)
      select m.name_key, public.mm_num(m.data->'created')::bigint, now() from public.mm_saves m where m.name_key = any(p_keys)
      on conflict (name_key) do update set created = excluded.created, removed_at = excluded.removed_at;
    delete from public.mm_saves where name_key = any(p_keys);
  else
    update public.mm_saves set hidden = (p_action = 'hide') where name_key = any(p_keys);
  end if;
  get diagnostics n = row_count;
  return jsonb_build_object('status', 'ok', 'count', n);
end $$;

-- 6. The game asks every so often: "has my game been removed by the teacher?"
--    It only answers yes or no, and only for the exact game (name + start time).
create or replace function public.mm_was_removed(p_name text, p_created bigint)
returns boolean language sql stable security definer set search_path = public, extensions as $$
  select exists(select 1 from public.mm_removed r
                where r.name_key = lower(btrim(p_name)) and r.created is not distinct from p_created)
     and not exists(select 1 from public.mm_saves m where m.name_key = lower(btrim(p_name))
                    and public.mm_num(m.data->'created')::bigint is not distinct from p_created);
$$;

-- 7. Saving: same as before, except a removed game is told 'removed' instead of
--    being saved again. A brand new game with the same name saves as normal.
create or replace function public.mm_save(p_name text, p_code text, p_data jsonb, p_base bigint default null, p_force boolean default false)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare k text := lower(btrim(p_name)); r public.mm_saves; cloud_at bigint;
begin
  if p_code !~ '^\d{2}$' or length(k) < 2 or length(k) > 20 or jsonb_typeof(p_data) <> 'object'
     or coalesce(p_data->>'teacher', 'false') = 'true' or pg_column_size(p_data) > 2000000 then
    return jsonb_build_object('status', 'bad');
  end if;
  select * into r from public.mm_saves where name_key = k for update;
  if not found then
    if exists(select 1 from public.mm_removed d where d.name_key = k
              and d.created is not distinct from public.mm_num(p_data->'created')::bigint) then
      return jsonb_build_object('status', 'removed');
    end if;
    if (select count(*) from public.mm_saves) >= 5000 then return jsonb_build_object('status', 'full'); end if;
    insert into public.mm_saves(name_key, code_hash, data) values (k, crypt(p_code, gen_salt('bf', 6)), p_data);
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
  update public.mm_saves set data = p_data, saved_at = now(), fails = 0, locked_until = null where name_key = k;
  return jsonb_build_object('status', 'ok');
end $$;

-- Only these can be used from the website; the helper and the removed list stay private.
revoke all on function public.mm_teacher_check(text), public.mm_teacher_results(text),
  public.mm_teacher_remove(text, text[], text), public.mm_was_removed(text, bigint),
  public.mm_save(text, text, jsonb, bigint, boolean) from public, anon, authenticated;
grant execute on function public.mm_teacher_results(text), public.mm_teacher_remove(text, text[], text),
  public.mm_was_removed(text, bigint), public.mm_save(text, text, jsonb, bigint, boolean) to anon, authenticated;
