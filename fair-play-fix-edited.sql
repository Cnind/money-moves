-- Money Moves: clear the wrong "Save was changed outside the game" marks.
-- Run this in Supabase (SQL Editor) AFTER the game update is live.
--
-- Why: the online save server re-orders the inside of each save (Postgres jsonb sorts keys), so a game
-- loaded from online saves no longer matched its seal and was marked "changed outside the game".
-- The game is fixed; this removes the marks it already made. Other marks (console, maths, noinvest, jump) stay.
-- A game that was really edited after the fix (it has fpFix1 and its own 'edited' mark) keeps its mark.
update public.mm_saves
set flags = coalesce(flags, '{}'::jsonb) - 'edited',
    data  = case when jsonb_typeof(data->'fp') = 'object' then jsonb_set(data, '{fp}', (data->'fp') - 'edited') else data end
where (coalesce(flags, '{}'::jsonb) ? 'edited' or coalesce(data->'fp' ? 'edited', false))
  and not (data ? 'fpFix1' and coalesce(data->'fp' ? 'edited', false));
