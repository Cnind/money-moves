-- =====================================================================
--  Money Moves – classes on the class results page
--  Paste ALL of this into Supabase > SQL Editor > New query, then Run.
--  You do NOT need to change anything in it. It uses the teacher code
--  you already set up. It is safe to run again.
--
--  Students now pick their class in the game (Year 7 to 10, class 1 to 12,
--  like 7.3). This makes the results page:
--   * show each student's class, so you can pick just your class, and
--   * let the teacher fix a student's class if they picked the wrong one
--     ("Change class" on the results page).
--  Everything else on the results page stays the same.
--  A wrong teacher code changes nothing, and after 5 wrong tries it locks
--  for a while (the same lock as everywhere else).
-- =====================================================================

-- 1. A class the teacher set (only used when the teacher fixes a class).
alter table public.mm_saves add column if not exists cls_set text;

-- 2. Is this a real class? (7.1 to 10.12)
create or replace function public.mm_cls(v text) returns text
language sql immutable set search_path = '' as $$
  select case when v ~ '^(7|8|9|10)\.([1-9]|1[0-2])$' then v end;
$$;

-- 3. The results page (same as before, plus each student's class).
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
      'fp',          coalesce(m.flags, '{}'::jsonb) || case when jsonb_typeof(m.data->'fp') = 'object' then m.data->'fp' else '{}'::jsonb end
    ) as x
    from public.mm_saves m
  ) t;
  return jsonb_build_object('status', 'ok', 'rows', rows);
end $$;

-- 4. The teacher fixes the class of one or more students.
create or replace function public.mm_teacher_set_class(p_teacher text, p_keys text[], p_cls text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare bad jsonb; n int;
begin
  if public.mm_cls(p_cls) is null or p_keys is null or cardinality(p_keys) = 0 or cardinality(p_keys) > 500 then
    return jsonb_build_object('status', 'bad');
  end if;
  bad := public.mm_teacher_check(p_teacher);
  if bad is not null then return bad; end if;
  update public.mm_saves set cls_set = p_cls where name_key = any(p_keys);
  get diagnostics n = row_count;
  return jsonb_build_object('status', 'ok', 'count', n);
end $$;

-- The website can use the two results functions; mm_cls stays private.
revoke all on function public.mm_cls(text), public.mm_teacher_results(text), public.mm_teacher_set_class(text, text[], text) from public, anon, authenticated;
grant execute on function public.mm_teacher_results(text), public.mm_teacher_set_class(text, text[], text) to anon, authenticated;
