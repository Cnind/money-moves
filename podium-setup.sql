-- =====================================================================
--  Money Moves – podium pictures on the class results page
--  Paste ALL of this into Supabase > SQL Editor > New query, then Run.
--  You do NOT need to change anything in it. It uses the teacher code
--  you already set up. It is safe to run again.
--
--  It adds one new function, mm_teacher_podium. When the teacher picks
--  the 1st, 2nd and 3rd students for the podium, the results page calls it
--  with the teacher code and those 3 names. If the code is right it sends
--  back what is needed to draw them: their avatar, cars, homes, boats,
--  bikes and other things they bought, plus net worth and level.
--  It never sends the students' 2-digit codes. At most 3 students at a time.
--  A wrong teacher code gets nothing, and after 5 wrong tries it locks for
--  a while (the same lock as everywhere else).
-- =====================================================================

create or replace function public.mm_teacher_podium(p_teacher text, p_keys text[])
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
  if p_keys is null or coalesce(array_length(p_keys, 1), 0) > 3 then
    return jsonb_build_object('status', 'bad');
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
      'key',       m.name_key,
      'name',      left(coalesce(nullif(btrim(m.data->>'name'), ''), m.name_key), 30),
      'netWorth',  coalesce(public.mm_num(m.data->'nwNow'), public.mm_num(m.data->'nwHist'->-1)),
      'show',      jsonb_build_object(
                     'avatar',    m.data->'avatar',
                     'cars',      m.data->'cars',
                     'houses',    m.data->'houses',
                     'stuff',     m.data->'stuff',
                     'display',   m.data->'display',
                     'biz',       m.data->'biz',
                     'trips',     m.data->'trips',
                     'level',     m.data->'level',
                     'month',     m.data->'month',
                     'happiness', m.data->'happiness')
    )), '[]'::jsonb) into rows
  from public.mm_saves m where m.name_key = any(p_keys);
  return jsonb_build_object('status', 'ok', 'rows', rows);
end $$;

revoke all on function public.mm_teacher_podium(text, text[]) from public, anon, authenticated;
grant execute on function public.mm_teacher_podium(text, text[]) to anon, authenticated;
