-- =====================================================================
--  Money Moves – teacher results page (add-on to online saves)
--  Paste ALL of this into Supabase > SQL Editor > New query, then Run.
--  You do NOT need to change anything in it. It uses the teacher code
--  you already set up. It is safe to run again.
--
--  It adds one new function, mm_teacher_results. The results page calls it
--  with the teacher code. If the code is right it sends back each student's
--  name and scores only (net worth, level, months played, maths, last played).
--  It never sends the students' 2-digit codes or their whole saved games.
--  A wrong teacher code gets nothing, and after 5 wrong tries it locks for a
--  while (the same lock as the teacher code in the game).
-- =====================================================================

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
