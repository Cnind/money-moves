-- =====================================================================
--  Money Moves – clear wrong "Money or maths changed without playing" marks
--  Paste ALL of this into Supabase > SQL Editor > New query, then Run.
--  You do NOT need to change anything in it. It is safe to run again.
--
--  Why: before 17 Dec 2026 this check could also mark a real click when a
--  slow computer froze for a moment (Sv and saxon, 15 Dec). The check was
--  fixed on 17 Dec. This clears every such mark made before the fix.
--  (The game and the results page also ignore these old marks now.)
-- =====================================================================
update public.mm_saves
   set flags = flags - 'console'
 where flags ? 'console'
   and not (flags ? 'hack')
   and public.mm_num(flags->'console') < 1797469200000;   -- 17 Dec 2026, 9:00 am Perth

-- shows who still has this mark (should be nobody)
select name_key, flags from public.mm_saves where flags ? 'console';
