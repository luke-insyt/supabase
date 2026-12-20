-- GET-554 · saved_player_upsert_snapshot: a save BY PLAYER ID matches on player_id first
-- (webflow-app-documentation features/social-search/social_discovery/feature.md §1.3; S5-AC4, S6).
--
-- The GET-553 version (20261218120700 §11) matched only on (user, area, name_key). A save by
-- players.id for a namesake of an already-saved player therefore overwrote the namesake's row
-- (exactly one linked row → "the backfilled player") or took the unlinked row without linking it:
-- the new player was never saved and could not be unsaved by its id.
--
-- Rule now, when p_row carries a playerId:
--   1. the caller's row linked to that player (any area) → update its snapshot;
--   2. else, when NO row of that (user, area, name_key) is linked to any player, the unlinked row
--      (the classic save of that name) → update it and link it to this player;
--   3. else insert a new row linked to this player. Two namesakes are two rows: that needs phase 2
--      (20261218121000 drops the old (user, area, name_key) unique). Before it, the insert raises
--      23505 'namesake_saved' (the server answers 409), never a wrong row; only that constraint is
--      renamed so, every other unique violation is re-raised as it is.
-- Without a playerId (the classic save) the behaviour is unchanged: exactly one linked row and no
-- unlinked → that row; else the unlinked row; else insert (the classic .maybeSingle() lookup
-- stays safe). The note is never touched. Returns the row id.
create or replace function public.saved_player_upsert_snapshot(p_auth_user_id uuid, p_area text, p_name_key text, p_row jsonb)
returns uuid
language plpgsql
set search_path = public
as $$
declare
  v_id       uuid;
  v_link     boolean := false;
  v_con      text;
  v_linked   uuid[];
  v_unlinked uuid;
  v_search   uuid := case when p_row ->> 'searchId' ~* '^[0-9a-f-]{36}$' then (p_row ->> 'searchId')::uuid end;
  v_player   uuid := case when p_row ->> 'playerId' ~* '^[0-9a-f-]{36}$' then (p_row ->> 'playerId')::uuid end;
  v_match    smallint := case when p_row ->> 'matchPct' ~ '^-?\d+(\.\d+)?$'
                              then least(greatest(round((p_row ->> 'matchPct')::numeric), 0), 100)::smallint end;
begin
  if p_auth_user_id is null or p_area is null or p_name_key is null then
    raise exception 'user, area and name key are required' using errcode = '22004';
  end if;
  perform pg_advisory_xact_lock(553, hashtext('saved:' || p_auth_user_id::text || ':' || p_area || ':' || p_name_key));

  select coalesce(array_agg(id order by updated_at desc) filter (where player_id is not null), '{}'),
         (array_agg(id order by updated_at desc) filter (where player_id is null))[1]
    into v_linked, v_unlinked
    from social_search_saved_players
   where auth_user_id = p_auth_user_id and area = p_area and name_key = p_name_key;

  if v_player is not null then
    select id into v_id
      from social_search_saved_players
     where auth_user_id = p_auth_user_id and player_id = v_player;
    if v_id is null and cardinality(v_linked) = 0 and v_unlinked is not null then
      v_id := v_unlinked;
      v_link := true;
    end if;
  elsif cardinality(v_linked) = 1 and v_unlinked is null then
    v_id := v_linked[1];
  else
    v_id := v_unlinked;
  end if;

  if v_id is not null then
    update social_search_saved_players
       set search_id   = coalesce(v_search, search_id),
           local_id    = left(coalesce(p_row ->> 'localId', local_id), 200),
           name        = left(coalesce(nullif(btrim(p_row ->> 'name'), ''), name), 200),
           age         = left(p_row ->> 'age', 200),
           position    = left(p_row ->> 'position', 200),
           foot        = left(p_row ->> 'foot', 200),
           club        = left(p_row ->> 'club', 200),
           nationality = left(p_row ->> 'nationality', 200),
           match_pct   = v_match,
           player_id   = case when v_link then v_player else player_id end,
           updated_at  = now()
     where id = v_id;
    return v_id;
  end if;

  begin
    insert into social_search_saved_players (auth_user_id, area, search_id, local_id, name, name_key, age, position, foot,
                                             club, nationality, match_pct, player_id)
    values (p_auth_user_id, p_area, v_search, left(p_row ->> 'localId', 200),
            left(coalesce(nullif(btrim(p_row ->> 'name'), ''), p_name_key), 200), p_name_key,
            left(p_row ->> 'age', 200), left(p_row ->> 'position', 200), left(p_row ->> 'foot', 200),
            left(p_row ->> 'club', 200), left(p_row ->> 'nationality', 200), v_match, v_player)
    returning id into v_id;
  exception when unique_violation then
    -- Only the OLD (auth_user_id, area, name_key) unique is renamed (a playerId save before phase 2: a
    -- namesake already holds the name). Found by its columns, like 20261218121000 does: its name differs
    -- per database. Any other unique violation is re-raised unchanged.
    get stacked diagnostics v_con = constraint_name;
    if exists (
      select 1
        from pg_constraint c
       where c.conrelid = 'public.social_search_saved_players'::regclass
         and c.contype = 'u'
         and c.conname = v_con
         and (select array_agg(a.attname::text order by a.attname)
                from unnest(c.conkey) as k(attnum)
                join pg_attribute a on a.attrelid = c.conrelid and a.attnum = k.attnum)
             = array['area', 'auth_user_id', 'name_key']
    ) then
      raise exception 'namesake_saved' using errcode = '23505',
        detail = 'Another player with this name is already saved (needs the saved-players phase 2 migration).';
    end if;
    raise;
  end;
  return v_id;
end;
$$;

revoke execute on function public.saved_player_upsert_snapshot(uuid, text, text, jsonb) from public, anon, authenticated;
grant execute on function public.saved_player_upsert_snapshot(uuid, text, text, jsonb) to service_role;
