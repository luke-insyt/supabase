-- GET-553 / GET-554 (social discovery): saved players, PHASE 2 (feature.md §1.3; S5-AC4).
--
-- Phase 1 (20261218120500) kept the old unique (auth_user_id, area, name_key) so classic
-- savePlayer()'s `onConflict: 'auth_user_id,area,name_key'` kept working while the old server ran.
-- The B0 server writes every snapshot through saved_player_upsert_snapshot() (an advisory lock +
-- read-then-update/insert, never `on conflict`), so the old unique can go: a user may now hold one
-- linked row per player (social_search_saved_players_player_one) plus at most ONE unlinked snapshot
-- per (area, name_key) — the partial index below.
--
-- Merge ONLY after the B0 server is live (staging, then prod after the B0 Cloud Run deploy): an
-- older server's plain upsert on (auth_user_id, area, name_key) fails with 42P10 without the
-- constraint.
--
-- The constraint's name differs per database (staging: …_auth_user_id_sport_name_key_key, from
-- the column's old name; a fresh replay: …_auth_user_id_area_name_key_key), so it is looked up in
-- pg_constraint by its columns, not by name. Re-runnable: a second run finds nothing to drop.
--
-- Order: the partial index first, while the old unique still guarantees there are no duplicates
-- to trip it; then the drop. Both run in this migration's one transaction.

create unique index if not exists social_search_saved_players_snapshot_one
  on public.social_search_saved_players (auth_user_id, area, name_key)
  where player_id is null;

do $$
declare
  v_name text;
begin
  for v_name in
    select c.conname
      from pg_constraint c
     where c.conrelid = 'public.social_search_saved_players'::regclass
       and c.contype = 'u'
       and (select array_agg(a.attname::text order by a.attname)
              from unnest(c.conkey) as k(attnum)
              join pg_attribute a on a.attrelid = c.conrelid and a.attnum = k.attnum)
           = array['area', 'auth_user_id', 'name_key']
  loop
    execute format('alter table public.social_search_saved_players drop constraint if exists %I', v_name);
  end loop;
end;
$$;
