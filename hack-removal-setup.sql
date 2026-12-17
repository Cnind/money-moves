-- =====================================================================
--  Money Moves – remove hackers automatically
--  Paste ALL of this into Supabase > SQL Editor > New query, then Run.
--  You do NOT need to change anything in it. It is safe to run again.
--
--  When the game catches money (or shares, maths answers, months, items
--  or job level) going up with no click, tap or key press, it removes the
--  game straight away, the same as "Remove from game" on the results page.
--  This file adds:
--   * mm_hack_remove: the game calls it to delete its own online save and
--     block it from coming back. It needs the student's own 2-digit code.
--   * A list of these removals with name, class, time, money, and the
--     IP address the request came from (the school's internet address).
--   * mm_teacher_hackers: the results page shows that list (teacher code).
--  Nothing is sent to IT. The list is only for the teacher to look at.
-- =====================================================================

-- 1. The list of games removed for hacking.
create table if not exists public.mm_hack_log (
  id       bigserial primary key,
  name_key text not null,
  name     text,
  cls      text,
  created  bigint,                 -- when the removed game was started
  at       timestamptz not null default now(),
  ip       text,                   -- where the request came from (a whole school often shares one)
  why      text,
  cash     numeric,
  months   numeric
);
alter table public.mm_hack_log enable row level security;
revoke all on public.mm_hack_log from anon, authenticated;

-- 2. The game removes itself. Only works with the right name + code (same lock as loading).
create or replace function public.mm_hack_remove(p_name text, p_code text, p_created bigint, p_why text default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare k text := lower(btrim(p_name)); r public.mm_saves; found_it boolean; ip text; d jsonb;
begin
  if p_code !~ '^\d{2}$' or length(k) < 2 or length(k) > 20 or p_created is null then
    return jsonb_build_object('status', 'bad');
  end if;
  select * into r from public.mm_saves where name_key = k for update;
  found_it := found;
  if found_it then
    if r.locked_until > now() then
      return jsonb_build_object('status', 'locked', 'wait', ceil(extract(epoch from r.locked_until - now()) * 1000));
    end if;
    if crypt(p_code, r.code_hash) <> r.code_hash then
      update public.mm_saves set fails = fails + 1, locked_until = now() + public.mm_lock_for(fails + 1) where name_key = k;
      return jsonb_build_object('status', 'wrong_code');
    end if;
  end if;
  begin
    ip := nullif(btrim(split_part(current_setting('request.headers', true)::json->>'x-forwarded-for', ',', 1)), '');
  exception when others then ip := null;
  end;
  d := case when found_it and public.mm_num(r.data->'created')::bigint is not distinct from p_created then r.data else null end;
  -- block this game (name + start time) from saving online again
  insert into public.mm_removed(name_key, created, removed_at) values (k, p_created, now())
    on conflict (name_key) do update set created = excluded.created, removed_at = excluded.removed_at;
  -- delete the online save, but only if it is the same game
  if d is not null then delete from public.mm_saves where name_key = k; end if;
  -- remember it for the teacher (once per game)
  if not exists(select 1 from public.mm_hack_log h where h.name_key = k and h.created is not distinct from p_created)
     and (select count(*) from public.mm_hack_log) < 5000 then
    insert into public.mm_hack_log(name_key, name, cls, created, ip, why, cash, months)
      values (k, left(btrim(p_name), 30),
              case when found_it then coalesce(public.mm_cls(r.cls_set), public.mm_cls(r.data->>'cls')) end,
              p_created, left(ip, 60), left(p_why, 200),
              public.mm_num(d->'cash'), public.mm_num(d->'month'));
  end if;
  return jsonb_build_object('status', 'ok');
end $$;

-- 3. The results page: the list of games removed for hacking (newest first).
create or replace function public.mm_teacher_hackers(p_teacher text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare bad jsonb; rows jsonb;
begin
  bad := public.mm_teacher_check(p_teacher);
  if bad is not null then return bad; end if;
  select coalesce(jsonb_agg(x order by (x->>'at')::bigint desc), '[]'::jsonb) into rows from (
    select jsonb_build_object('name', h.name, 'cls', h.cls, 'at', (extract(epoch from h.at) * 1000)::bigint,
                              'ip', h.ip, 'why', h.why, 'cash', h.cash, 'months', h.months) as x
    from public.mm_hack_log h order by h.at desc limit 300
  ) t;
  return jsonb_build_object('status', 'ok', 'rows', rows);
end $$;

revoke all on function public.mm_hack_remove(text, text, bigint, text), public.mm_teacher_hackers(text) from public, anon, authenticated;
grant execute on function public.mm_hack_remove(text, text, bigint, text), public.mm_teacher_hackers(text) to anon, authenticated;
