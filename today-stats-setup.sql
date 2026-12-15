-- =====================================================================
--  Money Moves – "Today" button on the class results page
--  Paste ALL of this into Supabase > SQL Editor > New query, then Run.
--  You do NOT need to change anything in it. It is safe to run again.
--
--  The game now remembers where each student was when they first opened it
--  each day (Perth time). This updates mm_teacher_results so the results page
--  also gets those numbers, and can show money made, Money Maths answered and
--  months played TODAY. Everything else it sends back is the same as before.
-- =====================================================================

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
      'dayD',        case when (m.data->'day'->>'d') ~ '^\d{4}-\d\d-\d\d$' then m.data->'day'->>'d' end,
      'dayNw',       public.mm_num(m.data->'day'->'nw'),
      'dayMr',       public.mm_num(m.data->'day'->'mr'),
      'dayMt',       public.mm_num(m.data->'day'->'mt'),
      'dayMo',       public.mm_num(m.data->'day'->'mo'),
      'fp',          coalesce(m.flags, '{}'::jsonb) || case when jsonb_typeof(m.data->'fp') <> 'object' then '{}'::jsonb
                       when coalesce(m.ver, 0) >= 2 then m.data->'fp' else (m.data->'fp') - 'edited' end
    ) as x
    from public.mm_saves m
  ) t;
  return jsonb_build_object('status', 'ok', 'rows', rows);
end $$;

revoke all on function public.mm_teacher_results(text) from public, anon, authenticated;
grant execute on function public.mm_teacher_results(text) to anon, authenticated;
