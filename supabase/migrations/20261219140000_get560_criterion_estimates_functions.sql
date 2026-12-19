-- GET-560 (social discovery, sub-ticket H): the live "N of 10" estimates (feature.md §6.3, §7.2;
-- requirements S9-AC2, S9-AC3). The tables are GET-553's (20261218120600); this adds the three SQL
-- functions the RN server calls:
--
--   criterion_estimates_apply(p_limit)   the worker step: claims up to p_limit unprocessed
--       criterion_count_events FOR UPDATE SKIP LOCKED, sums them per stats key IN SQL, adds the sums
--       to criterion_stats with ON CONFLICT DO UPDATE SET x = criterion_stats.x + excluded.x, and
--       marks the claimed events processed — one statement, one transaction. A crash rolls the whole
--       batch back (nothing counted twice or lost); a second worker running at the same time skips
--       the locked rows, so two runs never process the same event (S9-AC2).
--   criterion_estimates_purge(p_days, p_limit)   deletes events processed more than p_days ago
--       (30 by default, S9-AC3), at most p_limit per call.
--   criterion_estimates_read(p_area, p_region, p_position_group, p_now, …)   the read side: per
--       criterion, the three fallback levels (region + position, region, all) as raw posts_seen plus
--       the recency-weighted sums wₘ·seen and wₘ·stated, with wₘ = 0.5^(age in months / half-life).
--       The server blends them with the probe prior (worth 50 posts) and picks the level (S9-AC3).
--       A level sums every stats row below it: (region, '') = that region with any position group,
--       ('', '') = the whole area. At most 3 rows per criterion, so the API's row cap never bites.
--
-- The stats month is the month the search ran (criterion_count_events.created_at, UTC).
-- Every function: invoker rights, search_path pinned, EXECUTE revoked from public, anon and
-- authenticated, granted to service_role only (R3). Create-or-replace (re-runnable). No new table,
-- no jsonb (R5).

create or replace function public.criterion_estimates_apply(p_limit integer default 5000)
returns table (events integer, stat_rows integer)
language sql
set search_path = public
as $$
  with claimed as materialized (
    select id, area_id, criterion, region, position_group, created_at,
           posts_seen, posts_stated, players_seen, players_stated, asked
      from criterion_count_events
     where processed_at is null
     order by id
     for update skip locked
     limit greatest(least(coalesce(p_limit, 5000), 20000), 1)
  ),
  sums as (
    select area_id, criterion, region, position_group,
           date_trunc('month', created_at at time zone 'UTC')::date as month,
           sum(posts_seen)::bigint     as posts_seen,
           sum(posts_stated)::bigint   as posts_stated,
           sum(players_seen)::bigint   as players_seen,
           sum(players_stated)::bigint as players_stated,
           sum(asked)::bigint          as asked_count
      from claimed
     group by 1, 2, 3, 4, 5
  ),
  added as (
    insert into criterion_stats as s
           (area_id, criterion, region, position_group, month,
            posts_seen, posts_stated, players_seen, players_stated, asked_count, updated_at)
    -- key order: two workers adding to the same keys lock them in the same order (no deadlock cycle)
    select area_id, criterion, region, position_group, month,
           posts_seen, posts_stated, players_seen, players_stated, asked_count, now()
      from sums
     order by area_id, criterion, region, position_group, month
    on conflict (area_id, criterion, region, position_group, month) do update
       set posts_seen     = s.posts_seen     + excluded.posts_seen,
           posts_stated   = s.posts_stated   + excluded.posts_stated,
           players_seen   = s.players_seen   + excluded.players_seen,
           players_stated = s.players_stated + excluded.players_stated,
           asked_count    = s.asked_count    + excluded.asked_count,
           updated_at     = now()
    returning 1
  ),
  marked as (
    update criterion_count_events e
       set processed_at = now()
      from claimed c
     where e.id = c.id
    returning 1
  )
  select (select count(*) from marked)::integer, (select count(*) from added)::integer
$$;

create or replace function public.criterion_estimates_purge(p_days integer default 30, p_limit integer default 50000)
returns integer
language sql
set search_path = public
as $$
  with gone as (
    delete from criterion_count_events
     where id in (
       select id from criterion_count_events
        where processed_at is not null
          and processed_at < now() - make_interval(days => greatest(coalesce(p_days, 30), 1))
        order by id
        limit greatest(least(coalesce(p_limit, 50000), 200000), 1))
    returning 1
  )
  select count(*)::integer from gone
$$;

create or replace function public.criterion_estimates_read(
  p_area text,
  p_region text default '',
  p_position_group text default '',
  p_now timestamptz default now(),
  p_half_life_months numeric default 6,
  p_months integer default 36
)
returns table (criterion text, level text, raw_posts bigint, w_seen double precision, w_stated double precision)
language sql
stable
set search_path = public
as $$
  with base as (
    select s.criterion, s.region, s.position_group, s.posts_seen, s.posts_stated,
           power(0.5::double precision,
                 greatest(
                   (extract(year from p_now at time zone 'UTC') * 12 + extract(month from p_now at time zone 'UTC'))
                   - (extract(year from s.month) * 12 + extract(month from s.month)), 0)::double precision
                 / greatest(coalesce(p_half_life_months, 6), 0.1)::double precision) as w
      from criterion_stats s
     where s.area_id = p_area
       and s.month >= (date_trunc('month', p_now at time zone 'UTC')
                       - make_interval(months => greatest(coalesce(p_months, 36), 1) - 1))::date
  ),
  levels as (
    select b.*, l.level
      from base b
      cross join lateral (values
        ('slice',  coalesce(p_region, '') <> '' and coalesce(p_position_group, '') <> ''
                   and b.region = p_region and b.position_group = p_position_group),
        ('region', coalesce(p_region, '') <> '' and b.region = p_region),
        ('all',    true)
      ) as l(level, hit)
     where l.hit
  )
  select criterion, level,
         sum(posts_seen)::bigint,
         sum(w * posts_seen)::double precision,
         sum(w * posts_stated)::double precision
    from levels
   group by criterion, level
   order by criterion, level
$$;

revoke execute on function public.criterion_estimates_apply(integer) from public, anon, authenticated;
revoke execute on function public.criterion_estimates_purge(integer, integer) from public, anon, authenticated;
revoke execute on function public.criterion_estimates_read(text, text, text, timestamptz, numeric, integer) from public, anon, authenticated;
grant execute on function public.criterion_estimates_apply(integer) to service_role;
grant execute on function public.criterion_estimates_purge(integer, integer) to service_role;
grant execute on function public.criterion_estimates_read(text, text, text, timestamptz, numeric, integer) to service_role;
