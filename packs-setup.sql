-- =====================================================================
--  Money Moves – mystery packs
--  Paste ALL of this into Supabase > SQL Editor > New query, then Run.
--  You do NOT need to change anything in it. It is safe to run again.
--
--  This adds:
--   * Two new columns on the class results page: how many mystery packs
--     each student has opened, and the best vehicle they won from one.
--   * The fair-play money check now allows for lucky packs, so a student
--     who wins something big from a pack is NOT marked as cheating.
--  Everything else works exactly as before.
-- =====================================================================

-- 1. The server's own checks (same as before, plus lucky packs are allowed for).
create or replace function public.mm_fair(o jsonb, n jsonb) returns jsonb
language plpgsql set search_path = public, extensions as $$
declare f jsonb := '{}'::jsonb; t bigint := (extract(epoch from now()) * 1000)::bigint;
  nm numeric := coalesce(public.mm_num(n->'month'), 0); om numeric;
  nv numeric; ov numeric; oinv numeric; sal numeric; cap numeric; pk numeric;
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
    -- mystery packs: a lucky pack (for example a $150,000,000 Death Star from a $2,000,000 pack) is allowed for.
    -- The game adds how much each pack raised net worth to packs.gain; never more than the dearest vehicle ($150,000,000) per pack opened.
    pk := least(greatest(coalesce(public.mm_num(n->'packs'->'gain'), 0) - coalesce(public.mm_num(o->'packs'->'gain'), 0), 0),
                greatest(coalesce(public.mm_num(n->'packs'->'n'), 0) - coalesce(public.mm_num(o->'packs'->'n'), 0), 0) * 150000000);
    if (nm = om and nv > ov + 0.3 * oinv + 1.5 * sal + 100000 + pk)
       or (nm = om + 1 and nv > 4 * ov + 3 * sal + 200000 + pk) then f := f || jsonb_build_object('jump', t); end if;
  end if;
  return f;
end $$;

-- 2. The results page (same as before, plus packs opened and best item won).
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
