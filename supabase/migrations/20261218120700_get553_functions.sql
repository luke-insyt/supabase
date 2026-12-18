-- GET-553 (social discovery, sub-ticket A): the write paths, as SQL functions (feature.md §2, §3.1).
--
-- Why SQL: a 150-player pool can't be written with per-player round trips inside the 240 s search,
-- the partial unique indexes need ON CONFLICT … WHERE (supabase-js can't express it), and merge /
-- removal must move rows under new unique keys in ONE transaction. jsonb appears only as an
-- argument format (R5), like social_search_save_area.
--
-- Concurrency rules (S5-AC3):
--   * player_create_or_get takes transaction advisory locks on the name key and every identifier,
--     in hash order (no lock cycles), so two calls can't create the same player or claim the same
--     handle under different names.
--   * player_persist_batch locks all its players FOR NO KEY UPDATE in id order first; later FK
--     inserts only take FOR KEY SHARE, so two batches sharing a player queue instead of
--     deadlocking. Every input array is deduped per conflict key before its upsert (no "ON CONFLICT
--     DO UPDATE command cannot affect row a second time"), and rows go in key order.
--   * Values outside a column check are SKIPPED, never raised: one bad value can't fail a batch.
-- Advisory locks use the two-key form with class 553, so they never collide with other features'.
--
-- Every function: invoker rights, search_path pinned, EXECUTE revoked from public, anon and
-- authenticated, granted to service_role only (R3). All are create-or-replace (re-runnable).

-- ============================================================================
-- 0. Small helpers
-- ============================================================================

-- The player a merged id now lives on (itself when not merged); null = no such player.
create or replace function public.player_survivor(p_id uuid)
returns uuid
language sql
stable
set search_path = public
as $$
  with recursive chain (id, merged_into, depth) as (
    select id, merged_into, 0 from public.players where id = p_id
    union all
    select p.id, p.merged_into, c.depth + 1
      from chain c join public.players p on p.id = c.merged_into
     where c.depth < 20
  )
  select id from chain where merged_into is null order by depth limit 1
$$;

-- A lenient timestamptz parse: null instead of an error.
create or replace function public.player_try_timestamptz(p_value text)
returns timestamptz
language plpgsql
stable
set search_path = public
as $$
begin
  if p_value is null or btrim(p_value) = '' then
    return null;
  end if;
  return p_value::timestamptz;
exception when others then
  return null;
end;
$$;

-- An account that must never be stored for a player: a removed person's (S5-AC5) or one the area
-- blocks (S8-AC3). Identifier kinds map to the area's platforms.
create or replace function public.player_identifier_blocked(p_area text, p_kind text, p_value text)
returns boolean
language sql
stable
set search_path = public
as $$
  select exists (select 1 from public.player_removal_identifiers r where r.kind = p_kind and r.value = p_value)
      or exists (
        select 1 from public.area_blocked_accounts b
         where b.area_id = p_area
           and lower(b.handle) = p_value
           and b.platform = case p_kind
                              when 'youtube_channel' then 'youtube'
                              when 'youtube_handle' then 'youtube'
                              else p_kind
                            end)
$$;

-- ============================================================================
-- 1. player_create_or_get (feature.md §2.3)
-- ============================================================================
-- p_identifiers: 'kind:value' strings (value lowercased, '@' stripped here too).
-- p_link_to: the matcher's fuzzy link (score ≥ 0.85, possibly another name key).
-- Returns one row: (player_id, created, blocked). blocked = a removal tombstone matches (S5-AC5):
-- player_id is null and nothing was written.
create or replace function public.player_create_or_get(
  p_area text,
  p_name_key text,
  p_display_name text,
  p_birth_year integer default null,
  p_birth_date date default null,
  p_position text default null,
  p_club text default null,
  p_nationality text default null,
  p_foot text default null,
  p_identifiers text[] default null,
  p_link_to uuid default null,
  p_seen_at timestamptz default null
)
returns table (player_id uuid, created boolean, blocked boolean)
language plpgsql
set search_path = public
as $$
#variable_conflict use_column
declare
  v_id      uuid;
  v_created boolean := false;
  v_by      smallint := case when p_birth_year between 1950 and 2030 then p_birth_year::smallint end;
  v_seen    timestamptz := coalesce(p_seen_at, now());
  v_kinds   text[];
  v_values  text[];
  h         integer;
begin
  if p_area is null or p_area !~ '^[a-z0-9-]{1,40}$' then
    raise exception 'invalid area' using errcode = '22023';
  end if;
  if p_name_key is null or char_length(p_name_key) not between 1 and 200 then
    raise exception 'invalid name key' using errcode = '22023';
  end if;

  -- valid identifiers, normalised, without the ones this area blocks
  select coalesce(array_agg(k order by k, v), '{}'), coalesce(array_agg(v order by k, v), '{}')
    into v_kinds, v_values
    from (
      select distinct lower(btrim(split_part(x, ':', 1))) as k,
                      lower(ltrim(btrim(substr(x, strpos(x, ':') + 1)), '@')) as v
        from unnest(coalesce(p_identifiers, '{}')) as x
       where strpos(x, ':') > 1
    ) i
   where k ~ '^[a-z0-9_-]{1,30}$' and char_length(v) between 1 and 200;

  -- 1. locks: the name key and every identifier, in hash order
  for h in
    select distinct hashtext(key) as hk
      from (select 'n:' || p_area || ':' || p_name_key as key
            union all
            select 'i:' || k || ':' || v from unnest(v_kinds, v_values) as t (k, v)) keys
     order by hk
  loop
    perform pg_advisory_xact_lock(553, h);
  end loop;

  -- 2. removal tombstones (S5-AC5): a removed identifier, or the same area + name key with a
  --    compatible birth year (equal, or either unknown). Over-blocking namesakes is accepted.
  if exists (select 1 from player_removal_identifiers r join unnest(v_kinds, v_values) as t (k, v)
                     on r.kind = t.k and r.value = t.v)
     or exists (select 1 from player_removals r
                 where r.area_id = p_area and r.name_key = p_name_key
                   and (r.birth_year is null or v_by is null or r.birth_year = v_by)) then
    return query select null::uuid, false, true;
    return;
  end if;

  -- 3. the matcher's fuzzy link → its survivor
  if p_link_to is not null then
    v_id := player_survivor(p_link_to);
    -- only within the area: a link into another area (or to a removed player) is ignored
    if v_id is not null and not exists (select 1 from players where id = v_id and area = p_area) then
      v_id := null;
    end if;
  end if;

  -- 4. an identifier already owned by a player of this area, without a birth-year veto
  if v_id is null and cardinality(v_kinds) > 0 then
    select p.id into v_id
      from player_identifiers pi
      join unnest(v_kinds, v_values) as t (k, v) on pi.kind = t.k and pi.value = t.v
      join players p on p.id = player_survivor(pi.player_id)
     where p.area = p_area
       and (p.birth_year is null or v_by is null or p.birth_year = v_by)
     order by p.first_seen_at, p.id
     limit 1;
  end if;

  -- 5. same area, same name key, compatible birth year
  if v_id is null then
    select p.id into v_id
      from players p
     where p.area = p_area and p.name_key = p_name_key and p.merged_into is null
       and (p.birth_year is null or v_by is null or p.birth_year = v_by)
     order by p.first_seen_at, p.id
     limit 1;
  end if;

  -- 6. a new player (values outside the column checks are left empty)
  if v_id is null then
    insert into players (area, name_key, display_name, birth_date, birth_year, position, club, nationality, foot,
                         first_seen_at, last_seen_at)
    values (p_area, p_name_key,
            left(coalesce(nullif(btrim(p_display_name), ''), p_name_key), 200),
            p_birth_date, v_by,
            left(nullif(btrim(p_position), ''), 200),
            left(nullif(btrim(p_club), ''), 200),
            left(nullif(btrim(p_nationality), ''), 200),
            case when lower(btrim(p_foot)) in ('left', 'right', 'both') then lower(btrim(p_foot)) end,
            v_seen, v_seen)
    returning id into v_id;
    v_created := true;
  else
    update players set last_seen_at = greatest(last_seen_at, v_seen) where id = v_id;
  end if;

  -- the identifiers belong to this player now, unless someone owns them already (first owner
  -- wins), so a parallel call with the same handle under another name finds this player
  insert into player_identifiers (kind, value, player_id)
  select t.k, t.v, v_id
    from unnest(v_kinds, v_values) as t (k, v)
   where not player_identifier_blocked(p_area, t.k, t.v)
   order by t.k, t.v
  on conflict (kind, value) do nothing;

  return query select v_id, v_created, false;
end;
$$;

-- ============================================================================
-- 2. player_refresh_summary (feature.md §1.3, §2.5; S5-AC2)
-- ============================================================================
-- players.club / position / foot / height_cm / nationality / birth_year become a summary of the
-- post facts: the newest first-hand 'ok' fact per field, else the newest second-hand one, else the
-- old value. A value the column check would reject (foot 'weak', height 250) is skipped, so the
-- next candidate (or the old value) wins. A value that only a held or wrong fact still carries is
-- cleared (S4-AC5, S4-AC8). Data-source facts (GET-348) keep their own read path.
-- Returns the number of players updated.
create or replace function public.player_refresh_summary(p_player_ids uuid[])
returns integer
language plpgsql
set search_path = public
as $$
declare
  n integer;
begin
  with v as (
    select f.player_id, f.field, f.first_hand, f.fetched_at, f.state,
           case f.field
             when 'foot' then case when lower(btrim(f.value)) in ('left', 'right', 'both') then lower(btrim(f.value)) end
             when 'height' then case when btrim(f.value) ~ '^\d{3}$' and btrim(f.value)::integer between 140 and 220 then btrim(f.value) end
             when 'birth_year' then case when btrim(f.value) ~ '^\d{4}$' and btrim(f.value)::integer between 1950 and 2030 then btrim(f.value) end
             else nullif(left(btrim(f.value), 200), '')
           end as val
      from player_facts f
     where f.player_id = any(p_player_ids)
       and f.source_kind = 'post' and f.kind = 'fact'
       and f.field in ('club', 'position', 'foot', 'height', 'nationality', 'birth_year')
  ), ranked as (
    select v.*,
           row_number() over (partition by player_id, field, (state = 'ok' and val is not null)
                              order by first_hand desc, fetched_at desc) = 1
             and state = 'ok' and val is not null as is_best
      from v
  ), piv as (
    -- *_bad: values only held/wrong facts carry; a summary showing one of them is cleared
    select player_id,
           max(val) filter (where field = 'club' and is_best) as club,
           array_agg(val) filter (where field = 'club' and state <> 'ok') as club_bad,
           max(val) filter (where field = 'position' and is_best) as position,
           array_agg(val) filter (where field = 'position' and state <> 'ok') as position_bad,
           max(val) filter (where field = 'foot' and is_best) as foot,
           array_agg(val) filter (where field = 'foot' and state <> 'ok') as foot_bad,
           max(val) filter (where field = 'height' and is_best) as height,
           array_agg(val) filter (where field = 'height' and state <> 'ok') as height_bad,
           max(val) filter (where field = 'nationality' and is_best) as nationality,
           array_agg(val) filter (where field = 'nationality' and state <> 'ok') as nationality_bad,
           max(val) filter (where field = 'birth_year' and is_best) as birth_year,
           array_agg(val) filter (where field = 'birth_year' and state <> 'ok') as birth_year_bad
      from ranked
     group by player_id
  )
  update players p
     set club        = coalesce(piv.club, case when p.club = any(piv.club_bad) then null else p.club end),
         position    = coalesce(piv.position, case when p.position = any(piv.position_bad) then null else p.position end),
         foot        = coalesce(piv.foot, case when p.foot = any(piv.foot_bad) then null else p.foot end),
         height_cm   = coalesce(piv.height::smallint, case when p.height_cm::text = any(piv.height_bad) then null else p.height_cm end),
         nationality = coalesce(piv.nationality, case when p.nationality = any(piv.nationality_bad) then null else p.nationality end),
         birth_year  = coalesce(piv.birth_year::smallint, case when p.birth_year::text = any(piv.birth_year_bad) then null else p.birth_year end),
         updated_at  = now()
    from piv
   where p.id = piv.player_id;
  get diagnostics n = row_count;
  return n;
end;
$$;

-- ============================================================================
-- 3. player_persist_batch (feature.md §2.3; S5-AC1..AC3, S5-AC6)
-- ============================================================================
-- One transaction per batch of ≤ 25 players (the ids player_create_or_get returned). Arrays
-- (camelCase keys; rows reference posts by their canonical url, players by id):
--   p_posts       [{ url, platform, kind, authorKind?, authorHandle?, title?, brief?, publishedAt?, durationS?,
--                    thumbnailUrl?, linkOk?, linkCheckedAt?, apiFetchedAt?, existsCheckedAt?, seenAt? }]
--   p_links       [{ url, playerId, role }]
--   p_facts       [{ url, playerId, field, value, quote, firstHand, asOf?, fetchedAt? }]
--   p_identifiers [{ playerId, kind, value }]
--   p_candidates  [{ playerId, kind, value, url?, score? }]
--   p_metrics     [{ url, source, views?, likes?, comments?, shares?, saves?, checkedAt? }]
-- Links, facts, candidates' source posts and metrics only reference posts of the same batch.
-- Returns the counts written, e.g. {"posts": 3, "links": 4, …}.
create or replace function public.player_persist_batch(
  p_search_id uuid,
  p_run_id uuid,
  p_area text,
  p_player_ids uuid[],
  p_posts jsonb default '[]',
  p_links jsonb default '[]',
  p_facts jsonb default '[]',
  p_identifiers jsonb default '[]',
  p_candidates jsonb default '[]',
  p_metrics jsonb default '[]'
)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  v_lock     uuid[];
  v_more     uuid[];
  v_in       uuid[];
  v_out      uuid[];
  v_urls     text[];
  v_post_ids uuid[];
  n_posts    integer := 0;
  n_links    integer := 0;
  n_facts    integer := 0;
  n_idents   integer := 0;
  n_cands    integer := 0;
  n_metrics  integer := 0;
begin
  if p_area is null or p_area !~ '^[a-z0-9-]{1,40}$' then
    raise exception 'invalid area' using errcode = '22023';
  end if;
  if p_run_id is null then
    raise exception 'run id is required' using errcode = '22004';
  end if;

  -- 0. lock every batch player (and the survivor of any merged since) in id order
  select coalesce(array_agg(distinct x order by x), '{}') into v_lock
    from (select u as x from unnest(coalesce(p_player_ids, '{}')) u
          union
          select player_survivor(u) from unnest(coalesce(p_player_ids, '{}')) u) s
   where x is not null;
  perform 1 from players where id = any(v_lock) order by id for no key update;
  -- a merge that committed between resolving and locking moves a survivor: lock the new one too
  -- (bounded; whatever still moves after that is reported back as `dropped`)
  for i in 1..3 loop
    select coalesce(array_agg(distinct s order by s), '{}') into v_more
      from (select player_survivor(u) as s from unnest(coalesce(p_player_ids, '{}')) u) m
     where s is not null and not (s = any(v_lock));
    exit when cardinality(v_more) = 0;
    perform 1 from players where id = any(v_more) order by id for no key update;
    v_lock := array(select distinct x from unnest(v_lock || v_more) x order by x);
  end loop;

  -- input id → the live (locked) player; removed players drop out here (reported as `dropped`)
  select coalesce(array_agg(u), '{}'), coalesce(array_agg(s), '{}') into v_in, v_out
    from (select u, player_survivor(u) as s from unnest(coalesce(p_player_ids, '{}')) u) m
   where s = any(v_lock);

  -- 1+2. posts: deduped per url (latest sighting wins), valid rows only, in url order
  with parsed as (
    select btrim(e ->> 'url') as url,
           e ->> 'platform' as platform,
           coalesce(e ->> 'kind', 'post') as kind,
           coalesce(nullif(e ->> 'authorKind', ''), 'unknown') as author_kind,
           left(nullif(btrim(e ->> 'authorHandle'), ''), 100) as author_handle,
           left(nullif(btrim(e ->> 'title'), ''), 300) as title,
           left(nullif(btrim(e ->> 'brief'), ''), 300) as brief,
           player_try_timestamptz(e ->> 'publishedAt') as published_at,
           case when e ->> 'durationS' ~ '^\d{1,9}$' then (e ->> 'durationS')::integer end as duration_s,
           case when char_length(e ->> 'thumbnailUrl') between 1 and 1000 then e ->> 'thumbnailUrl' end as thumbnail_url,
           case when e ->> 'linkOk' in ('true', 'false') then (e ->> 'linkOk')::boolean end as link_ok,
           player_try_timestamptz(e ->> 'linkCheckedAt') as link_checked_at,
           player_try_timestamptz(e ->> 'apiFetchedAt') as api_fetched_at,
           player_try_timestamptz(e ->> 'existsCheckedAt') as exists_checked_at,
           coalesce(player_try_timestamptz(e ->> 'seenAt'), now()) as seen_at
      from jsonb_array_elements(coalesce(p_posts, '[]')) as e
  ), valid as (
    select distinct on (url) *
      from parsed
     where char_length(url) between 8 and 1000
       and platform in ('youtube', 'x', 'instagram', 'bluesky', 'linkedin', 'web')
       and kind in ('video', 'short', 'profile', 'post', 'article', 'cv')
       and author_kind in ('self', 'club', 'agency', 'scout', 'fan', 'media', 'unknown')
     order by url, seen_at desc
  ), ins as (
    insert into player_posts as pp (area_id, platform, url, kind, author_kind, author_handle, title, brief, published_at,
                                    duration_s, thumbnail_url, first_search_id, first_seen_at, last_seen_at, link_ok,
                                    link_checked_at, api_fetched_at, exists_checked_at)
    select p_area, platform, url, kind, author_kind, author_handle, title, brief, published_at,
           duration_s, thumbnail_url, p_search_id, seen_at, seen_at, link_ok,
           case when link_ok is not null then coalesce(link_checked_at, seen_at) end, api_fetched_at, exists_checked_at
      from valid
     order by url
    on conflict (url) do update set
      last_seen_at      = greatest(pp.last_seen_at, excluded.last_seen_at),
      title             = coalesce(pp.title, excluded.title),
      brief             = coalesce(pp.brief, excluded.brief),
      published_at      = coalesce(pp.published_at, excluded.published_at),
      duration_s        = coalesce(pp.duration_s, excluded.duration_s),
      author_handle     = coalesce(pp.author_handle, excluded.author_handle),
      author_kind       = case when pp.author_kind = 'unknown' then excluded.author_kind else pp.author_kind end,
      thumbnail_url     = coalesce(excluded.thumbnail_url, pp.thumbnail_url),
      link_ok           = case when excluded.link_checked_at is not null
                                and (pp.link_checked_at is null or excluded.link_checked_at > pp.link_checked_at)
                               then excluded.link_ok else pp.link_ok end,
      link_checked_at   = greatest(pp.link_checked_at, excluded.link_checked_at),
      api_fetched_at    = greatest(pp.api_fetched_at, excluded.api_fetched_at),
      exists_checked_at = greatest(pp.exists_checked_at, excluded.exists_checked_at)
    returning pp.id, pp.url
  )
  select coalesce(array_agg(url), '{}'), coalesce(array_agg(id), '{}') into v_urls, v_post_ids from ins;
  n_posts := cardinality(v_urls);

  -- 3. links: strongest role per (post, player); a role only upgrades (subject > squad > mentioned)
  with parsed as (
    select btrim(e ->> 'url') as url, e ->> 'playerId' as pid, e ->> 'role' as role
      from jsonb_array_elements(coalesce(p_links, '[]')) as e
  ), mapped as (
    select pm.post_id, pl.player_id, x.role,
           case x.role when 'subject' then 3 when 'squad' then 2 else 1 end as rank
      from parsed x
      join unnest(v_urls, v_post_ids) as pm (url, post_id) on pm.url = x.url
      join unnest(v_in, v_out) as pl (in_id, player_id) on pl.in_id::text = x.pid
     where x.role in ('subject', 'mentioned', 'squad')
  ), best as (
    select distinct on (post_id, player_id) post_id, player_id, role
      from mapped
     order by post_id, player_id, rank desc
  ), ins as (
    insert into player_post_links as l (post_id, player_id, role, first_search_id)
    select post_id, player_id, role, p_search_id from best order by post_id, player_id
    on conflict (post_id, player_id) do update set role = excluded.role
      where (case excluded.role when 'subject' then 3 when 'squad' then 2 else 1 end)
          > (case l.role when 'subject' then 3 when 'squad' then 2 else 1 end)
    returning 1
  )
  select count(*) into n_links from ins;

  -- 4. facts: never overwritten (a 'wrong' one can't come back); contact only for a player
  --    confirmed 18+ (S5-AC6); first-hand wins inside the batch
  with parsed as (
    select btrim(e ->> 'url') as url, e ->> 'playerId' as pid, e ->> 'field' as field,
           btrim(e ->> 'value') as value,
           left(coalesce(btrim(e ->> 'quote'), ''), 300) as quote,
           coalesce(e ->> 'firstHand' = 'true', false) as first_hand,
           case when char_length(e ->> 'asOf') between 1 and 20 then e ->> 'asOf' end as as_of,
           coalesce(player_try_timestamptz(e ->> 'fetchedAt'), now()) as fetched_at
      from jsonb_array_elements(coalesce(p_facts, '[]')) as e
  ), mapped as (
    select pm.post_id, pm.url, pl.player_id, p.name_key, p.birth_year, x.field, x.value, x.quote, x.first_hand,
           x.as_of, x.fetched_at
      from parsed x
      join unnest(v_urls, v_post_ids) as pm (url, post_id) on pm.url = x.url
      join unnest(v_in, v_out) as pl (in_id, player_id) on pl.in_id::text = x.pid
      join players p on p.id = pl.player_id
     where x.field in ('age', 'club', 'position', 'foot', 'league', 'nationality', 'gender', 'minutes', 'appearances',
                       'goals', 'assists', 'birth_year', 'height', 'honours', 'event', 'academy', 'agency',
                       'open_to_offers', 'contact')
       and char_length(x.value) between 1 and 200
       and char_length(p.name_key) between 1 and 200
       and (x.field <> 'contact'
            or coalesce(p.birth_date <= current_date - interval '18 years',
                        p.birth_year <= extract(year from current_date)::integer - 19,
                        false))
  ), best as (
    select distinct on (post_id, player_id, field) *
      from mapped
     order by post_id, player_id, field, first_hand desc, fetched_at desc
  ), ins as (
    insert into player_facts (area_id, kind, source_kind, source_id, name_key, birth_year, player_id, field, value,
                              as_of, source_url, fetched_at, post_id, quote, first_hand)
    select p_area, 'fact', 'post', post_id::text, name_key, birth_year, player_id, field, value,
           as_of, url, fetched_at, post_id, quote, first_hand
      from best b
     order by b.post_id, b.player_id, b.field
    on conflict (post_id, player_id, field) where source_kind = 'post' do nothing
    returning 1
  )
  select count(*) into n_facts from ins;

  -- 5. identifiers: first owner wins; removed and blocked accounts skipped
  with parsed as (
    select e.val ->> 'playerId' as pid, lower(btrim(e.val ->> 'kind')) as kind,
           lower(ltrim(btrim(e.val ->> 'value'), '@')) as value, e.ord
      from jsonb_array_elements(coalesce(p_identifiers, '[]')) with ordinality as e (val, ord)
  ), best as (
    -- the same account for two players in one batch: the first in the input wins
    select distinct on (x.kind, x.value) x.kind, x.value, pl.player_id
      from parsed x
      join unnest(v_in, v_out) as pl (in_id, player_id) on pl.in_id::text = x.pid
     where x.kind ~ '^[a-z0-9_-]{1,30}$' and char_length(x.value) between 1 and 200
       and not player_identifier_blocked(p_area, x.kind, x.value)
     order by x.kind, x.value, x.ord
  ), ins as (
    insert into player_identifiers (kind, value, player_id)
    select kind, value, player_id from best order by kind, value
    on conflict (kind, value) do nothing
    returning 1
  )
  select count(*) into n_idents from ins;

  -- 6. candidate accounts (S4-AC4)
  with parsed as (
    select e ->> 'playerId' as pid, lower(btrim(e ->> 'kind')) as kind,
           lower(ltrim(btrim(e ->> 'value'), '@')) as value, btrim(e ->> 'url') as url,
           case when e ->> 'score' ~ '^-?\d+(\.\d+)?$' then round(least(greatest((e ->> 'score')::numeric, 0), 1), 3) end as score
      from jsonb_array_elements(coalesce(p_candidates, '[]')) as e
  ), best as (
    select distinct on (pl.player_id, x.kind, x.value) pl.player_id, x.kind, x.value, pm.post_id, x.score
      from parsed x
      join unnest(v_in, v_out) as pl (in_id, player_id) on pl.in_id::text = x.pid
      left join unnest(v_urls, v_post_ids) as pm (url, post_id) on pm.url = x.url
     where x.kind ~ '^[a-z0-9_-]{1,30}$' and char_length(x.value) between 1 and 200
       and not player_identifier_blocked(p_area, x.kind, x.value)
     order by pl.player_id, x.kind, x.value, x.score desc nulls last
  ), ins as (
    insert into player_identifier_candidates (player_id, kind, value, source_post_id, score)
    select player_id, kind, value, post_id, score from best order by player_id, kind, value
    on conflict (player_id, kind, value) do nothing
    returning 1
  )
  select count(*) into n_cands from ins;

  -- 7. one metric check per post per run (S5-AC3), then 8. the post's latest counts
  with parsed as (
    select btrim(e ->> 'url') as url, e ->> 'source' as source,
           case when e ->> 'views' ~ '^\d{1,18}$' then (e ->> 'views')::bigint end as views,
           case when e ->> 'likes' ~ '^\d{1,18}$' then (e ->> 'likes')::bigint end as likes,
           case when e ->> 'comments' ~ '^\d{1,18}$' then (e ->> 'comments')::bigint end as comments,
           case when e ->> 'shares' ~ '^\d{1,18}$' then (e ->> 'shares')::bigint end as shares,
           case when e ->> 'saves' ~ '^\d{1,18}$' then (e ->> 'saves')::bigint end as saves,
           coalesce(player_try_timestamptz(e ->> 'checkedAt'), now()) as checked_at
      from jsonb_array_elements(coalesce(p_metrics, '[]')) as e
  ), best as (
    select distinct on (pm.post_id) pm.post_id, x.*
      from parsed x
      join unnest(v_urls, v_post_ids) as pm (url, post_id) on pm.url = x.url
     where x.source in ('api', 'search_text')
     order by pm.post_id, x.checked_at desc
  ), ins as (
    insert into post_metric_checks (post_id, run_id, search_id, checked_at, views, likes, comments, shares, saves, source)
    select post_id, p_run_id, p_search_id, checked_at, views, likes, comments, shares, saves, source
      from best order by post_id
    on conflict (post_id, run_id) do nothing
    returning post_id, checked_at, views, likes, comments, shares, source
  ), upd as (
    update player_posts p
       set views              = coalesce(i.views, p.views),
           likes              = coalesce(i.likes, p.likes),
           comments           = coalesce(i.comments, p.comments),
           shares             = coalesce(i.shares, p.shares),
           metrics_checked_at = i.checked_at,
           metrics_source     = i.source
      from ins i
     where p.id = i.post_id
       and (p.metrics_checked_at is null or p.metrics_checked_at < i.checked_at)
    returning 1
  )
  select (select count(*) from ins) into n_metrics;

  -- 9. the players' summary columns
  perform player_refresh_summary(v_lock);

  return jsonb_build_object('players', cardinality(v_in), 'posts', n_posts, 'links', n_links, 'facts', n_facts,
                            'identifiers', n_idents, 'candidates', n_cands, 'metrics', n_metrics,
                            'dropped', to_jsonb(array(select distinct u from unnest(coalesce(p_player_ids, '{}')) u
                                                       where u is not null and not (u = any(v_in)) order by u)));
end;
$$;

-- ============================================================================
-- 4. player_insyts_link (feature.md §2.3a; S4-AC3)
-- ============================================================================
-- p_rows: [{ player_id, insyt_id }] (playerId / insytId accepted too). Unknown players and bad ids
-- are skipped; idempotent. Returns the number of new links.
create or replace function public.player_insyts_link(p_search_id uuid, p_rows jsonb, p_matched_by text default 'name')
returns integer
language plpgsql
set search_path = public
as $$
declare
  n integer;
begin
  with parsed as (
    select coalesce(e ->> 'player_id', e ->> 'playerId') as pid,
           btrim(coalesce(e ->> 'insyt_id', e ->> 'insytId')) as iid
      from jsonb_array_elements(coalesce(p_rows, '[]')) as e
  ), valid as (
    select distinct player_survivor(p.id) as player_id, x.iid
      from parsed x
      join players p on p.id::text = x.pid
     where char_length(x.iid) between 1 and 64
  ), ins as (
    insert into player_insyts (player_id, insyt_id, matched_by, search_id)
    select player_id, iid, coalesce(p_matched_by, 'name'), p_search_id
      from valid where player_id is not null
     order by player_id, iid
    on conflict (player_id, insyt_id) do nothing
    returning 1
  )
  select count(*) into n from ins;
  return n;
end;
$$;

-- ============================================================================
-- 5. player_merge (feature.md §2.8; S4-AC7)
-- ============================================================================
-- Folds p_from into p_into's survivor in one transaction, moving everything under the new unique
-- keys. Returns false for a self-merge; raises 22023 across areas and P0002 for an unknown player
-- (the server maps them to 400 / 404, as mergePlayers() did).
create or replace function public.player_merge(p_from uuid, p_into uuid, p_by text default null)
returns boolean
language plpgsql
set search_path = public
as $$
declare
  v_into      uuid;
  v_area_a    text;
  v_area_b    text;
  v_old_facts uuid[];
  v_new_facts uuid[];
begin
  if p_from is null or p_into is null then
    raise exception 'both players are required' using errcode = '22004';
  end if;
  if p_from = p_into then
    return false;
  end if;
  v_into := player_survivor(p_into);
  if v_into is null then
    raise exception 'player not found' using errcode = 'P0002';
  end if;
  if v_into = p_from then
    return false;
  end if;

  -- 2. both players, in id order
  perform 1 from players where id in (p_from, v_into) order by id for no key update;
  select area into v_area_a from players where id = p_from;
  select area into v_area_b from players where id = v_into;
  if v_area_a is null or v_area_b is null then
    raise exception 'player not found' using errcode = 'P0002';
  end if;
  if v_area_a <> v_area_b then
    raise exception 'Players of different search areas can’t be the same person here' using errcode = '22023';
  end if;

  -- sightings and profile ids (PK (kind, value): no conflict)
  update player_sightings set player_id = v_into where player_id = p_from;
  update player_sightings set candidate_id = v_into where candidate_id = p_from;
  update player_identifiers set player_id = v_into where player_id = p_from;

  -- candidate accounts: union, then drop the ones the survivor now owns
  insert into player_identifier_candidates (player_id, kind, value, source_post_id, score, status, created_at, decided_at, decided_by)
  select v_into, kind, value, source_post_id, score, status, created_at, decided_at, decided_by
    from player_identifier_candidates where player_id = p_from
   order by kind, value
  on conflict (player_id, kind, value) do nothing;
  delete from player_identifier_candidates where player_id = p_from;
  delete from player_identifier_candidates c
   where c.player_id = v_into and c.status = 'open'
     and exists (select 1 from player_identifiers i where i.kind = c.kind and i.value = c.value and i.player_id = v_into);

  -- post links: the stronger role wins
  insert into player_post_links as l (post_id, player_id, role, first_search_id, created_at)
  select post_id, v_into, role, first_search_id, created_at
    from player_post_links where player_id = p_from
   order by post_id
  on conflict (post_id, player_id) do update set
    role = case when (case excluded.role when 'subject' then 3 when 'squad' then 2 else 1 end)
                   > (case l.role when 'subject' then 3 when 'squad' then 2 else 1 end)
                then excluded.role else l.role end;
  delete from player_post_links where player_id = p_from;

  -- post facts: one per (post, survivor, field); the worse state wins (wrong > held > ok)
  insert into player_facts as f (area_id, kind, source_kind, source_id, name_key, birth_year, player_id, field, value, as_of,
                                 ref, source_url, fetched_at, valid_until, review_id, post_id, quote, first_hand, state,
                                 state_changed_at, state_changed_by)
  select area_id, kind, source_kind, source_id, name_key, birth_year, v_into, field, value, as_of,
         ref, source_url, fetched_at, valid_until, review_id, post_id, quote, first_hand, state,
         state_changed_at, state_changed_by
    from player_facts
   where player_id = p_from and source_kind = 'post'
   order by post_id, field
  on conflict (post_id, player_id, field) where source_kind = 'post' do update set
    state            = case when (case excluded.state when 'wrong' then 3 when 'held' then 2 else 1 end)
                              > (case f.state when 'wrong' then 3 when 'held' then 2 else 1 end)
                            then excluded.state else f.state end,
    state_changed_at = case when (case excluded.state when 'wrong' then 3 when 'held' then 2 else 1 end)
                              > (case f.state when 'wrong' then 3 when 'held' then 2 else 1 end)
                            then excluded.state_changed_at else f.state_changed_at end,
    state_changed_by = case when (case excluded.state when 'wrong' then 3 when 'held' then 2 else 1 end)
                              > (case f.state when 'wrong' then 3 when 'held' then 2 else 1 end)
                            then excluded.state_changed_by else f.state_changed_by end;

  -- reviews on the duplicate's post facts → the survivor's fact; a user who reported both keeps
  -- the newer report
  select coalesce(array_agg(o.id order by o.id), '{}'), coalesce(array_agg(n.id order by o.id), '{}')
    into v_old_facts, v_new_facts
    from player_facts o
    join player_facts n on n.post_id = o.post_id and n.field = o.field and n.player_id = v_into and n.source_kind = 'post'
   where o.player_id = p_from and o.source_kind = 'post';

  delete from social_search_reviews r
   using unnest(v_old_facts, v_new_facts) as m (old_id, new_id), social_search_reviews r2
   where r.target_kind = 'fact_report' and r2.target_kind = 'fact_report'
     and r.auth_user_id = r2.auth_user_id
     and ((r.fact_id = m.old_id and r2.fact_id = m.new_id) or (r.fact_id = m.new_id and r2.fact_id = m.old_id))
     and (r.updated_at, r.id) < (r2.updated_at, r2.id);
  update social_search_reviews r
     set fact_id = m.new_id,
         target_id = case when r.target_kind = 'fact_report' then m.new_id::text else r.target_id end,
         player_id = v_into
    from unnest(v_old_facts, v_new_facts) as m (old_id, new_id)
   where r.fact_id = m.old_id;
  delete from player_facts where player_id = p_from and source_kind = 'post';

  -- data-source facts and eval cases (today's moveFacts)
  update player_facts set player_id = v_into where player_id = p_from;
  update fact_eval_cases set player_id = v_into where player_id = p_from;

  -- Insyts tab
  insert into player_insyts (player_id, insyt_id, matched_by, search_id, created_at)
  select v_into, insyt_id, matched_by, search_id, created_at from player_insyts where player_id = p_from
   order by insyt_id
  on conflict (player_id, insyt_id) do nothing;
  delete from player_insyts where player_id = p_from;

  -- saved players: a user who saved both keeps the survivor's row (+ the duplicate's note)
  update social_search_saved_players s
     set note = left(concat_ws(E'\n', s.note, d.note), 1000), updated_at = now()
    from social_search_saved_players d
   where d.player_id = p_from and s.player_id = v_into and s.auth_user_id = d.auth_user_id
     and d.note is not null and d.note is distinct from s.note;
  delete from social_search_saved_players d
   where d.player_id = p_from
     and exists (select 1 from social_search_saved_players s where s.player_id = v_into and s.auth_user_id = d.auth_user_id);
  update social_search_saved_players set player_id = v_into, updated_at = now() where player_id = p_from;

  -- reviews: match suggestions and fit votes keep the newer of a clashing pair
  delete from social_search_reviews r
   using social_search_reviews r2
   where r.target_kind = 'match_suggestion' and r2.target_kind = 'match_suggestion'
     and r.auth_user_id = r2.auth_user_id and r.target_id = r2.target_id
     and r.player_id in (p_from, v_into) and r2.player_id in (p_from, v_into) and r.player_id <> r2.player_id
     and (r.updated_at, r.id) < (r2.updated_at, r2.id);
  delete from social_search_reviews r
   using social_search_reviews r2
   where r.target_kind = 'fit' and r2.target_kind = 'fit'
     and r.auth_user_id = r2.auth_user_id and r.search_id = r2.search_id
     and r.target_id in (p_from::text, v_into::text) and r2.target_id in (p_from::text, v_into::text)
     and r.target_id <> r2.target_id
     and (r.updated_at, r.id) < (r2.updated_at, r2.id);
  update social_search_reviews
     set target_id = v_into::text, player_id = v_into
   where target_kind = 'fit' and (target_id = p_from::text or player_id = p_from);
  update social_search_reviews set player_id = v_into where player_id = p_from;

  -- monthly social numbers: summed, followers = the larger
  insert into player_social_monthly as m (player_id, month, platform, posts, views, likes, comments, shares, followers_end, updated_at)
  select v_into, month, platform, posts, views, likes, comments, shares, followers_end, now()
    from player_social_monthly where player_id = p_from
   order by month, platform
  on conflict (player_id, month, platform) do update set
    posts         = m.posts + excluded.posts,
    views         = case when m.views is null and excluded.views is null then null else coalesce(m.views, 0) + coalesce(excluded.views, 0) end,
    likes         = case when m.likes is null and excluded.likes is null then null else coalesce(m.likes, 0) + coalesce(excluded.likes, 0) end,
    comments      = case when m.comments is null and excluded.comments is null then null else coalesce(m.comments, 0) + coalesce(excluded.comments, 0) end,
    shares        = case when m.shares is null and excluded.shares is null then null else coalesce(m.shares, 0) + coalesce(excluded.shares, 0) end,
    followers_end = greatest(m.followers_end, excluded.followers_end),
    updated_at    = now();
  delete from player_social_monthly where player_id = p_from;

  -- 4. the pointer (and any older duplicates of the duplicate), counts, summary
  update players set merged_into = v_into, updated_at = now() where merged_into = p_from;
  update players set merged_into = v_into, merged_at = now(), merged_by = left(nullif(btrim(p_by), ''), 320), updated_at = now()
   where id = p_from;
  update players
     set sightings = (select count(*) from player_sightings where player_id = v_into), updated_at = now()
   where id = v_into;
  perform player_refresh_summary(array[v_into]);
  return true;
end;
$$;

-- ============================================================================
-- 6. player_remove (feature.md §2.9; S5-AC5)
-- ============================================================================
-- Removes a person (and every duplicate merged into them) and leaves tombstones so no later
-- search brings them back. Returns the removal id; null = no such player.
create or replace function public.player_remove(p_player_id uuid, p_reason text, p_requested_at timestamptz, p_by text)
returns uuid
language plpgsql
set search_path = public
as $$
declare
  v_root  uuid;
  v_ids   uuid[];
  v_posts uuid[];
  v_rid   uuid;
begin
  if p_reason is null or char_length(btrim(p_reason)) not between 1 and 500 then
    raise exception 'reason must be 1-500 characters' using errcode = '22023';
  end if;
  if p_requested_at is null or p_by is null or char_length(btrim(p_by)) not between 1 and 320 then
    raise exception 'request date and admin are required' using errcode = '22004';
  end if;
  v_root := player_survivor(p_player_id);
  if v_root is null then
    return null;
  end if;

  -- 1. the player and everything merged into them, locked in id order
  with recursive tree (id) as (
    select v_root
    union
    select p.id from players p join tree t on p.merged_into = t.id
  )
  select array_agg(id order by id) into v_ids from tree;
  perform 1 from players where id = any(v_ids) order by id for update;

  -- 2. their posts, locked in URL order — the order player_persist_batch upserts them in, so a
  --    parallel batch sharing ≥ 2 of these posts waits instead of deadlocking (40P01)
  select coalesce(array_agg(distinct post_id order by post_id), '{}') into v_posts
    from player_post_links where player_id = any(v_ids);
  perform 1 from player_posts where id = any(v_posts) order by url for update;

  -- 3. tombstones: the person, each other name a duplicate carried, every profile id
  insert into player_removals (area_id, name_key, birth_year, reason, requested_at, removed_by)
  select area, name_key, birth_year, btrim(p_reason), p_requested_at, btrim(p_by)
    from players where id = v_root and char_length(name_key) between 1 and 200
  returning id into v_rid;
  if v_rid is null then
    raise exception 'player has no name key' using errcode = '22023';
  end if;
  insert into player_removals (area_id, name_key, birth_year, reason, requested_at, removed_by)
  select distinct p.area, p.name_key, p.birth_year, btrim(p_reason), p_requested_at, btrim(p_by)
    from players p
   where p.id = any(v_ids) and p.id <> v_root and char_length(p.name_key) between 1 and 200
     and not exists (select 1 from players r where r.id = v_root and r.area = p.area and r.name_key = p.name_key
                        and r.birth_year is not distinct from p.birth_year);
  insert into player_removal_identifiers (removal_id, kind, value)
  select v_rid, kind, value from player_identifiers where player_id = any(v_ids) order by kind, value
  on conflict (kind, value) do nothing;

  -- 4. their data (today's deletePlayer + deleteFactsFor rules), then the players
  delete from player_facts where player_id = any(v_ids);
  delete from player_facts f using player_identifiers i
   where i.player_id = any(v_ids) and f.source_kind = i.kind and f.source_id = i.value;
  delete from fact_eval_cases where player_id = any(v_ids);
  delete from fact_eval_cases e using players p
   where p.id = any(v_ids) and e.player_id is null and e.area_id = p.area and lower(e.player_name) = lower(p.display_name);
  delete from player_identifier_candidates c using player_identifiers i
   where i.player_id = any(v_ids) and c.kind = i.kind and c.value = i.value;
  delete from player_sightings where player_id = any(v_ids);
  update player_sightings set candidate_id = null, match_method = 'pending' where candidate_id = any(v_ids);
  delete from social_search_saved_players s using players p
   where p.id = any(v_ids) and (s.player_id = p.id or (s.player_id is null and s.area = p.area and s.name_key = p.name_key));
  delete from player_post_links where player_id = any(v_ids);
  -- identifiers, candidates, facts, insyts, reviews, monthly rows cascade
  delete from players where id = any(v_ids);

  -- 5. their posts nobody else is linked to (a post another batch linked meanwhile is kept)
  delete from player_posts p
   where p.id = any(v_posts)
     and not exists (select 1 from player_post_links l where l.post_id = p.id);

  return v_rid;
end;
$$;

-- ============================================================================
-- 7. Quotas (feature.md §3.1; S10-AC3, S10-AC5, R6)
-- ============================================================================
-- Reserve before a paid call, settle after it with what was really used. The row lock queues
-- concurrent reserves, so the sum granted never passes the cap. A crash between the two leaves
-- the units reserved until the period ends (fails safe).
create or replace function public.quota_reserve(p_quota text, p_period date, p_cap numeric, p_units numeric)
returns numeric
language plpgsql
set search_path = public
as $$
declare
  granted numeric;
begin
  if p_units is null or p_units <= 0 then
    return 0;
  end if;
  insert into quota_counters (quota, period_start, cap) values (p_quota, p_period, greatest(coalesce(p_cap, 0), 0))
    on conflict (quota, period_start) do update set cap = excluded.cap;
  select least(p_units, greatest(cap - used - reserved, 0)) into granted
    from quota_counters where quota = p_quota and period_start = p_period
     for update;
  update quota_counters set reserved = reserved + granted, updated_at = now()
   where quota = p_quota and period_start = p_period;
  return granted;
end;
$$;

-- Returns the period's used units after the settle.
create or replace function public.quota_settle(p_quota text, p_period date, p_reserved numeric, p_used numeric)
returns numeric
language plpgsql
set search_path = public
as $$
declare
  v_used numeric;
begin
  insert into quota_counters as q (quota, period_start, cap, reserved, used)
  values (p_quota, p_period, 0, 0, greatest(coalesce(p_used, 0), 0))
  on conflict (quota, period_start) do update set
    reserved   = greatest(q.reserved - greatest(coalesce(p_reserved, 0), 0), 0),
    used       = q.used + greatest(coalesce(p_used, 0), 0),
    updated_at = now()
  returning used into v_used;
  return v_used;
end;
$$;

-- Instagram Hashtag Search: at most p_cap distinct hashtags per rolling 7 days. A tag first used
-- within the window is free to reuse; true = the call may run.
create or replace function public.ig_hashtag_reserve(p_tag text, p_cap integer)
returns boolean
language plpgsql
set search_path = public
as $$
declare
  v_tag text := lower(ltrim(btrim(p_tag), '#'));
  n     integer;
begin
  if v_tag is null or v_tag !~ '^[a-z0-9_]{1,100}$' then
    return false;
  end if;
  perform pg_advisory_xact_lock(553, hashtext('ig_hashtags'));
  if exists (select 1 from ig_hashtag_slots where hashtag = v_tag and first_used_at > now() - interval '7 days') then
    update ig_hashtag_slots set last_used_at = now() where hashtag = v_tag;
    return true;
  end if;
  select count(*) into n from ig_hashtag_slots where first_used_at > now() - interval '7 days';
  if n >= coalesce(p_cap, 30) then
    return false;
  end if;
  insert into ig_hashtag_slots (hashtag, first_used_at, last_used_at) values (v_tag, now(), now())
  on conflict (hashtag) do update set first_used_at = now(), last_used_at = now();
  return true;
end;
$$;

-- ============================================================================
-- 8. Feedback (feature.md §2.6; S1-AC6, S3-AC6, S4-AC4, S4-AC5)
-- ============================================================================
-- One row per user and target, upserted on the kind's unique index (updated_at = now() on every
-- write). p_kind: 'search' (alias 'list', the list stars) · 'fit' · 'request' · 'fact_report' ·
-- 'match_suggestion'. A third distinct reporter of an 'ok' fact (since its last release) holds it,
-- in the same transaction. Returns {"id": …, "held": bool}.
create or replace function public.social_search_feedback_upsert(
  p_kind text,
  p_auth_user_id uuid,
  p_user_email text,
  p_search_id uuid,
  p_start_id uuid,
  p_player_id uuid,
  p_fact_id uuid,
  p_post_id uuid,
  p_target_id text,
  p_rating integer
)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  v_kind    text := case when p_kind = 'list' then 'search' else p_kind end;
  v_target  text;
  v_id      uuid;
  v_held    boolean := false;
  f_state   text;
  f_changed timestamptz;
  f_player  uuid;
  n         integer;
begin
  if p_auth_user_id is null then
    raise exception 'user is required' using errcode = '22004';
  end if;
  v_target := case v_kind
                when 'search' then p_search_id::text
                when 'fit' then p_player_id::text
                when 'fact_report' then p_fact_id::text
                else p_target_id
              end;
  if v_target is null or char_length(v_target) > 200 then
    raise exception 'invalid target' using errcode = '22023';
  end if;

  if v_kind = 'fact_report' then
    -- serialises reports on one fact
    select state, state_changed_at, player_id into f_state, f_changed, f_player
      from player_facts where id = p_fact_id for update;
    if not found or f_player is distinct from p_player_id then
      raise exception 'fact does not belong to the player' using errcode = '22023';
    end if;
    insert into social_search_reviews as r (search_id, auth_user_id, user_email, target_kind, target_id, rating,
                                            player_id, fact_id, post_id, start_id)
    values (p_search_id, p_auth_user_id, p_user_email, 'fact_report', v_target, p_rating, p_player_id, p_fact_id,
            p_post_id, p_start_id)
    on conflict (auth_user_id, fact_id) where target_kind = 'fact_report' do update set
      rating = excluded.rating, updated_at = now(), user_email = coalesce(excluded.user_email, r.user_email)
    returning id into v_id;

    -- reports (or re-reports) since the last release
    select count(distinct auth_user_id) into n
      from social_search_reviews
     where target_kind = 'fact_report' and fact_id = p_fact_id
       and updated_at > coalesce(f_changed, '-infinity'::timestamptz);
    if f_state = 'ok' and n >= 3 then
      update player_facts set state = 'held', state_changed_at = now(), state_changed_by = 'reports' where id = p_fact_id;
      perform player_refresh_summary(array[p_player_id]);
      v_held := true;
    end if;
  elsif v_kind = 'match_suggestion' then
    insert into social_search_reviews as r (search_id, auth_user_id, user_email, target_kind, target_id, rating,
                                            player_id, post_id, start_id)
    values (p_search_id, p_auth_user_id, p_user_email, 'match_suggestion', v_target, p_rating, p_player_id,
            p_post_id, p_start_id)
    on conflict (auth_user_id, player_id, target_id) where target_kind = 'match_suggestion' do update set
      rating = excluded.rating, updated_at = now(), user_email = coalesce(excluded.user_email, r.user_email)
    returning id into v_id;
  elsif v_kind = 'request' and p_start_id is not null then
    insert into social_search_reviews as r (search_id, auth_user_id, user_email, target_kind, target_id, rating, start_id)
    values (p_search_id, p_auth_user_id, p_user_email, 'request', v_target, p_rating, p_start_id)
    on conflict (start_id, auth_user_id, target_id) where target_kind = 'request' and start_id is not null do update set
      rating = excluded.rating, updated_at = now(), search_id = coalesce(r.search_id, excluded.search_id),
      user_email = coalesce(excluded.user_email, r.user_email)
    returning id into v_id;
  elsif v_kind in ('search', 'fit', 'request') then
    if p_search_id is null then
      raise exception 'search is required' using errcode = '22004';
    end if;
    insert into social_search_reviews as r (search_id, auth_user_id, user_email, target_kind, target_id, rating,
                                            player_id, post_id, start_id)
    values (p_search_id, p_auth_user_id, p_user_email, v_kind, v_target, p_rating,
            case when v_kind = 'fit' then p_player_id end, p_post_id, p_start_id)
    on conflict (search_id, auth_user_id, target_kind, target_id) do update set
      rating = excluded.rating, updated_at = now(), user_email = coalesce(excluded.user_email, r.user_email),
      player_id = coalesce(excluded.player_id, r.player_id)
    returning id into v_id;
  else
    raise exception 'unknown feedback kind %', p_kind using errcode = '22023';
  end if;

  return jsonb_build_object('id', v_id, 'held', v_held);
end;
$$;

-- An admin decision on a fact (S4-AC8): 'ok' = release (a fresh state_changed_at, so earlier
-- reports no longer count), 'wrong' = removed from the player but kept, so a re-read of the same
-- post can't bring it back. false = no such fact.
create or replace function public.player_fact_set_state(p_fact_id uuid, p_state text, p_by text)
returns boolean
language plpgsql
set search_path = public
as $$
declare
  v_player uuid;
begin
  if p_state not in ('ok', 'held', 'wrong') then
    raise exception 'invalid state' using errcode = '22023';
  end if;
  update player_facts
     set state = p_state, state_changed_at = now(), state_changed_by = left(p_by, 320)
   where id = p_fact_id
  returning player_id into v_player;
  if not found then
    return false;
  end if;
  if v_player is not null then
    perform player_refresh_summary(array[v_player]);
  end if;
  return true;
end;
$$;

-- ============================================================================
-- 9. Follow-up persistence claim (feature.md §2.4; S5-AC7)
-- ============================================================================
-- Claims up to p_limit discovery searches whose persistence is pending, or stuck 'running' for
-- more than 10 minutes (a crash mid-persist), skipping rows another worker holds.
create or replace function public.social_discovery_persist_claim(p_limit integer default 5)
returns setof uuid
language sql
set search_path = public
as $$
  update social_searches
     set persist_state = 'running', persist_claimed_at = now(), persist_attempts = persist_attempts + 1
   where id in (
     select id from social_searches
      where engine = 'discovery'
        and (persist_state = 'pending'
             or (persist_state = 'running' and persist_claimed_at < now() - interval '10 minutes'))
        and persist_attempts < 5
      order by created_at
      for update skip locked
      limit greatest(least(coalesce(p_limit, 5), 50), 1))
  returning id
$$;

-- ============================================================================
-- 10. Setups (feature.md §1.4; S1-AC5, S7-AC8)
-- ============================================================================
-- Creates a setup with its version-1 items under a per-user lock, so two parallel creates can't
-- pass the 20-setup cap. Raises P0001 'setup_limit' at the cap; a name the user already has
-- (case-insensitive, any area) raises 23505 from search_setups_name_one.
-- p_items: [{ field, op, value, platform? }] (order = sort_order).
create or replace function public.search_setup_create(p_auth_user_id uuid, p_area_id text, p_name text, p_items jsonb default '[]')
returns uuid
language plpgsql
set search_path = public
as $$
declare
  v_id uuid;
begin
  if p_auth_user_id is null then
    raise exception 'user is required' using errcode = '22004';
  end if;
  perform pg_advisory_xact_lock(553, hashtext('setup:' || p_auth_user_id::text));
  if (select count(*) from search_setups where auth_user_id = p_auth_user_id and deleted_at is null) >= 20 then
    raise exception 'setup_limit' using errcode = 'P0001', hint = 'A user can keep 20 setups.';
  end if;
  insert into search_setups (auth_user_id, area_id, name) values (p_auth_user_id, p_area_id, btrim(p_name))
  returning id into v_id;
  insert into search_setup_items (setup_id, version, field, op, value, platform, sort_order)
  select v_id, 1, e.val ->> 'field', e.val ->> 'op', e.val ->> 'value', nullif(e.val ->> 'platform', ''), e.ord - 1
    from jsonb_array_elements(coalesce(p_items, '[]')) with ordinality as e (val, ord);
  return v_id;
end;
$$;

-- An edit is a NEW version (S7-AC7b): compare-and-set on p_base_version, bump the version and
-- write that version's items in one transaction. Raises:
--   GS409 'setup_version_conflict' — p_base_version is not the current version (someone saved
--         in between): the route answers 409 and the client reloads;
--   P0002 'setup not found'        — no live setup of this user with that id;
--   23505 (search_setups_name_one) — the new name clashes with another live setup of the user.
-- p_name null = keep the name. p_items: same shape and checks as search_setup_create.
-- Returns the new version.
create or replace function public.search_setup_update(p_auth_user_id uuid, p_id uuid, p_base_version integer,
                                                      p_name text default null, p_items jsonb default '[]')
returns integer
language plpgsql
set search_path = public
as $$
declare
  v_version integer;
begin
  if p_auth_user_id is null or p_id is null or p_base_version is null then
    raise exception 'user, setup and base version are required' using errcode = '22004';
  end if;
  if not exists (select 1 from search_setups where id = p_id and auth_user_id = p_auth_user_id and deleted_at is null) then
    raise exception 'setup not found' using errcode = 'P0002';
  end if;
  update search_setups
     set version = version + 1,
         name = coalesce(btrim(p_name), name),
         updated_at = now()
   where id = p_id and auth_user_id = p_auth_user_id and deleted_at is null and version = p_base_version
  returning version into v_version;
  if v_version is null then
    raise exception 'setup_version_conflict' using errcode = 'GS409',
      hint = 'The setup was saved elsewhere; reload it and try again.';
  end if;
  insert into search_setup_items (setup_id, version, field, op, value, platform, sort_order)
  select p_id, v_version, e.val ->> 'field', e.val ->> 'op', e.val ->> 'value', nullif(e.val ->> 'platform', ''), e.ord - 1
    from jsonb_array_elements(coalesce(p_items, '[]')) with ordinality as e (val, ord);
  return v_version;
end;
$$;

-- ============================================================================
-- 11. Classic save across the saved-players change (feature.md §1.3; S5-AC4)
-- ============================================================================
-- Under a lock on (user, area, name key): exactly one row linked to a player and none unlinked →
-- update that linked row's snapshot (a classic re-save of a backfilled player); else the unlinked
-- row if there is one; else insert. A re-save never creates a second row, so the classic
-- `.maybeSingle()` lookup can't hit PGRST116. Never relies on ON CONFLICT, so it works before and
-- after phase 2 drops the old unique. The note is never touched (a re-save keeps it).
-- p_row: { searchId?, localId?, name, age?, position?, foot?, club?, nationality?, matchPct?, playerId? }.
-- Returns the row id.
create or replace function public.saved_player_upsert_snapshot(p_auth_user_id uuid, p_area text, p_name_key text, p_row jsonb)
returns uuid
language plpgsql
set search_path = public
as $$
declare
  v_id       uuid;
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

  if cardinality(v_linked) = 1 and v_unlinked is null then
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
           updated_at  = now()
     where id = v_id;
    return v_id;
  end if;

  insert into social_search_saved_players (auth_user_id, area, search_id, local_id, name, name_key, age, position, foot,
                                           club, nationality, match_pct, player_id)
  values (p_auth_user_id, p_area, v_search, left(p_row ->> 'localId', 200),
          left(coalesce(nullif(btrim(p_row ->> 'name'), ''), p_name_key), 200), p_name_key,
          left(p_row ->> 'age', 200), left(p_row ->> 'position', 200), left(p_row ->> 'foot', 200),
          left(p_row ->> 'club', 200), left(p_row ->> 'nationality', 200), v_match,
          case when v_player is not null
                and not exists (select 1 from social_search_saved_players
                                 where auth_user_id = p_auth_user_id and player_id = v_player)
               then v_player end)
  returning id into v_id;
  return v_id;
end;
$$;

-- ============================================================================
-- 12. Access (R3): service role only
-- ============================================================================
revoke execute on function public.player_survivor(uuid) from public, anon, authenticated;
revoke execute on function public.player_try_timestamptz(text) from public, anon, authenticated;
revoke execute on function public.player_identifier_blocked(text, text, text) from public, anon, authenticated;
revoke execute on function public.player_create_or_get(text, text, text, integer, date, text, text, text, text, text[], uuid, timestamptz) from public, anon, authenticated;
revoke execute on function public.player_refresh_summary(uuid[]) from public, anon, authenticated;
revoke execute on function public.player_persist_batch(uuid, uuid, text, uuid[], jsonb, jsonb, jsonb, jsonb, jsonb, jsonb) from public, anon, authenticated;
revoke execute on function public.player_insyts_link(uuid, jsonb, text) from public, anon, authenticated;
revoke execute on function public.player_merge(uuid, uuid, text) from public, anon, authenticated;
revoke execute on function public.player_remove(uuid, text, timestamptz, text) from public, anon, authenticated;
revoke execute on function public.quota_reserve(text, date, numeric, numeric) from public, anon, authenticated;
revoke execute on function public.quota_settle(text, date, numeric, numeric) from public, anon, authenticated;
revoke execute on function public.ig_hashtag_reserve(text, integer) from public, anon, authenticated;
revoke execute on function public.social_search_feedback_upsert(text, uuid, text, uuid, uuid, uuid, uuid, uuid, text, integer) from public, anon, authenticated;
revoke execute on function public.player_fact_set_state(uuid, text, text) from public, anon, authenticated;
revoke execute on function public.social_discovery_persist_claim(integer) from public, anon, authenticated;
revoke execute on function public.search_setup_create(uuid, text, text, jsonb) from public, anon, authenticated;
revoke execute on function public.search_setup_update(uuid, uuid, integer, text, jsonb) from public, anon, authenticated;
revoke execute on function public.saved_player_upsert_snapshot(uuid, text, text, jsonb) from public, anon, authenticated;

grant execute on function public.player_survivor(uuid) to service_role;
grant execute on function public.player_try_timestamptz(text) to service_role;
grant execute on function public.player_identifier_blocked(text, text, text) to service_role;
grant execute on function public.player_create_or_get(text, text, text, integer, date, text, text, text, text, text[], uuid, timestamptz) to service_role;
grant execute on function public.player_refresh_summary(uuid[]) to service_role;
grant execute on function public.player_persist_batch(uuid, uuid, text, uuid[], jsonb, jsonb, jsonb, jsonb, jsonb, jsonb) to service_role;
grant execute on function public.player_insyts_link(uuid, jsonb, text) to service_role;
grant execute on function public.player_merge(uuid, uuid, text) to service_role;
grant execute on function public.player_remove(uuid, text, timestamptz, text) to service_role;
grant execute on function public.quota_reserve(text, date, numeric, numeric) to service_role;
grant execute on function public.quota_settle(text, date, numeric, numeric) to service_role;
grant execute on function public.ig_hashtag_reserve(text, integer) to service_role;
grant execute on function public.social_search_feedback_upsert(text, uuid, text, uuid, uuid, uuid, uuid, uuid, text, integer) to service_role;
grant execute on function public.player_fact_set_state(uuid, text, text) to service_role;
grant execute on function public.social_discovery_persist_claim(integer) to service_role;
grant execute on function public.search_setup_create(uuid, text, text, jsonb) to service_role;
grant execute on function public.search_setup_update(uuid, uuid, integer, text, jsonb) to service_role;
grant execute on function public.saved_player_upsert_snapshot(uuid, text, text, jsonb) to service_role;
