-- =====================================================================
--  Money Moves – online saves (Supabase)
--  Paste ALL of this into Supabase > SQL Editor > New query, then Run.
--  Before running, change TEACHER-CODE-HERE (near the bottom) to your teacher code.
--  It is safe to run again later (for example to change the teacher code).
--
--  What is stored for each game: the avatar name, a scrambled copy of the
--  2-digit code, and the game itself (money, avatar, items). No emails,
--  no passwords, no real names unless a student types one as their avatar name.
--  The website can only use the five functions below. It cannot read or
--  list the table directly, so nobody can download everyone's games.
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

create table if not exists public.mm_saves (
  name_key     text primary key,                 -- avatar name, lower case
  code_hash    text not null,                    -- scrambled 2-digit code
  data         jsonb not null,                   -- the saved game
  saved_at     timestamptz not null default now(),
  fails        int not null default 0,           -- wrong codes in a row
  locked_until timestamptz
);

create table if not exists public.mm_settings (
  id           int primary key default 1 check (id = 1),
  teacher_hash text not null,
  fails        int not null default 0,
  locked_until timestamptz
);

-- Nobody can touch the tables directly from the website, only through the functions below.
alter table public.mm_saves    enable row level security;
alter table public.mm_settings enable row level security;
revoke all on public.mm_saves, public.mm_settings from anon, authenticated;

-- Codes ignore capitals, spaces and dashes (same as the game).
create or replace function public.mm_norm(p text) returns text
language sql immutable set search_path = '' as $$
  select upper(regexp_replace(coalesce(p, ''), '[^A-Za-z0-9]', '', 'g'));
$$;

-- After 3 wrong codes the game locks for 30s, then 1, 2, 4… minutes (max 15).
create or replace function public.mm_lock_for(n int) returns interval
language sql immutable set search_path = '' as $$
  select case when n < 3 then interval '0' else least(interval '15 minutes', interval '30 seconds' * power(2, n - 3)) end;
$$;

-- Is this avatar name already used online?
create or replace function public.mm_name_taken(p_name text) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists(select 1 from public.mm_saves where name_key = lower(btrim(p_name)));
$$;

-- Save a game. Creates it the first time; after that the 2-digit code must match.
-- p_base = the "savedAt" of the copy this computer started from. If the online copy
-- is newer (played on another computer since), the save is refused with 'newer'
-- unless p_force is true.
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

-- Load a game with its avatar name and 2-digit code.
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
  update public.mm_saves set fails = 0, locked_until = null where name_key = k;
  return jsonb_build_object('status', 'ok', 'data', r.data);
end $$;

-- Teacher opens any student's game (e.g. a forgotten code). After 5 wrong teacher codes it locks for a while.
create or replace function public.mm_teacher_load(p_name text, p_teacher text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare k text := lower(btrim(p_name)); s public.mm_settings; r public.mm_saves;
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
  select * into r from public.mm_saves where name_key = k;
  if not found then return jsonb_build_object('status', 'none'); end if;
  update public.mm_saves set fails = 0, locked_until = null where name_key = k;
  return jsonb_build_object('status', 'ok', 'data', r.data);
end $$;

-- Only these functions can be used from the website (mm_teacher_results is granted further down).
revoke all on function public.mm_name_taken(text), public.mm_save(text, text, jsonb, bigint, boolean),
  public.mm_load(text, text), public.mm_teacher_load(text, text),
  public.mm_norm(text), public.mm_lock_for(int) from public, anon, authenticated;
grant execute on function public.mm_name_taken(text), public.mm_save(text, text, jsonb, bigint, boolean),
  public.mm_load(text, text), public.mm_teacher_load(text, text) to anon, authenticated;

-- Teacher results page: the teacher code shows every student's scores (never their codes).

-- Reads a number out of a saved game safely (anything odd becomes empty).
create or replace function public.mm_num(v jsonb) returns numeric
language sql immutable set search_path = '' as $$
  select case when jsonb_typeof(v) = 'number' then (v #>> '{}')::numeric end;
$$;

create or replace function public.mm_teacher_results(p_teacher text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare s public.mm_settings; rows jsonb;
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

  select coalesce(jsonb_agg(x order by x->>'name'), '[]'::jsonb) into rows from (
    select jsonb_build_object(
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

-- The website can use mm_teacher_results; mm_num stays private.
revoke all on function public.mm_num(jsonb), public.mm_teacher_results(text) from public, anon, authenticated;
grant execute on function public.mm_teacher_results(text) to anon, authenticated;

-- Remove students (results page): hide from the scoreboard, or remove a game.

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

-- ---------------------------------------------------------------------
--  Teacher code (used to unlock a student's online game).
--  Change TEACHER-CODE-HERE to your teacher code, keep the quote marks.
-- ---------------------------------------------------------------------
insert into public.mm_settings(id, teacher_hash)
values (1, extensions.crypt(public.mm_norm('TEACHER-CODE-HERE'), extensions.gen_salt('bf', 8)))
on conflict (id) do update set teacher_hash = excluded.teacher_hash, fails = 0, locked_until = null;
