-- GET-559 · social discovery G: the monthly roll-up of social activity
-- (webflow-app-documentation features/social-search/social_discovery/feature.md §7.2; S6-AC3).
--
-- player_social_monthly (GET-553, 20261218120000 §7) gets its writer: one row per player, month and platform with
--   posts                          = posts with a check in that month,
--   views/likes/comments/shares    = Σ over those posts of each post's LATEST check of the month (null when no
--                                    post gives the number — "—", never 0),
--   followers_end                  = Σ over the player's own accounts on that platform of the last
--                                    account_metric_checks row of the month.
-- Months rebuilt per call: the recent ones (this month and the p_recent_months before it) and any month that has
-- checks but no monthly row yet (the first run, a late check, a month about to fold that was never rolled). A
-- rebuilt month is replaced as a whole (delete + insert), so a re-run writes the same rows (idempotent).
-- Fold: checks of months older than 24 months (counted from the start of this month) are deleted AFTER the
-- rebuild above, so their history stays in player_social_monthly. A month older than 24 months that already has
-- monthly rows is NEVER rebuilt: those rows may hold history a merge (player_merge) summed into a survivor, which
-- the remaining checks can no longer reproduce.
-- Merged players (merged_into set) get no new rows: their posts and accounts belong to the survivor.
--
-- Additive: one function and two indexes. Invoker rights, search_path pinned, EXECUTE for service_role only (R3).
-- Serialised by a transaction-level advisory lock, so two overlapping scheduler calls never interleave.

create index if not exists post_metric_checks_checked_at_idx on public.post_metric_checks (checked_at);
create index if not exists account_metric_checks_checked_at_idx on public.account_metric_checks (checked_at);

create or replace function public.player_social_rollup(p_now timestamptz default now(), p_recent_months integer default 1)
returns table (months_rolled integer, rows_written integer, checks_folded integer, account_checks_folded integer)
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_this   date := date_trunc('month', p_now at time zone 'UTC')::date;
  v_recent date := (date_trunc('month', p_now at time zone 'UTC') - make_interval(months => greatest(coalesce(p_recent_months, 1), 0)))::date;
  v_fold   date := (date_trunc('month', p_now at time zone 'UTC') - interval '24 months')::date;
  v_months date[];
  n_rows   integer := 0;
  n_posts  integer := 0;
  n_accs   integer := 0;
begin
  perform pg_advisory_xact_lock(hashtext('public.player_social_rollup'));

  select coalesce(array_agg(m order by m), '{}') into v_months
    from (
      select date_trunc('month', checked_at at time zone 'UTC')::date as m from post_metric_checks
      union
      select date_trunc('month', checked_at at time zone 'UTC')::date from account_metric_checks
    ) s
   where s.m <= v_this
     and ((s.m >= v_recent and s.m >= v_fold)
          or not exists (select 1 from player_social_monthly x where x.month = s.m));

  if cardinality(v_months) > 0 then
    delete from player_social_monthly where month = any (v_months);

    with checks as (
      select distinct on (c.post_id, c.mo) c.post_id, c.mo as month, c.views, c.likes, c.comments, c.shares
        from (select pc.*, date_trunc('month', pc.checked_at at time zone 'UTC')::date as mo from post_metric_checks pc) c
       where c.mo = any (v_months)
       order by c.post_id, c.mo, c.checked_at desc, c.id
    ), post_months as (
      select l.player_id, x.month, p.platform,
             count(*)::integer as posts,
             sum(x.views) as views, sum(x.likes) as likes, sum(x.comments) as comments, sum(x.shares) as shares
        from checks x
        join player_posts p on p.id = x.post_id
        join player_post_links l on l.post_id = x.post_id
        join players pl on pl.id = l.player_id and pl.merged_into is null
       group by l.player_id, x.month, p.platform
    ), acc_checks as (
      select distinct on (a.identifier_kind, a.identifier_value, a.mo)
             a.identifier_kind, a.identifier_value, a.mo as month, a.followers
        from (select ac.*, date_trunc('month', ac.checked_at at time zone 'UTC')::date as mo from account_metric_checks ac) a
       where a.mo = any (v_months)
       order by a.identifier_kind, a.identifier_value, a.mo, a.checked_at desc, a.id
    ), acc_months as (
      select i.player_id, a.month,
             case when i.kind in ('youtube', 'youtube_handle', 'youtube_channel') then 'youtube' else i.kind end as platform,
             sum(a.followers) as followers_end
        from acc_checks a
        join player_identifiers i on i.kind = a.identifier_kind and i.value = a.identifier_value
        join players pl on pl.id = i.player_id and pl.merged_into is null
       where i.kind in ('youtube', 'youtube_handle', 'youtube_channel', 'x', 'instagram', 'bluesky', 'linkedin')
       group by i.player_id, a.month, 3
    ), ins as (
      insert into player_social_monthly as m (player_id, month, platform, posts, views, likes, comments, shares, followers_end, updated_at)
      select coalesce(p.player_id, a.player_id), coalesce(p.month, a.month), coalesce(p.platform, a.platform),
             coalesce(p.posts, 0), p.views, p.likes, p.comments, p.shares, a.followers_end, now()
        from post_months p
        full join acc_months a on a.player_id = p.player_id and a.month = p.month and a.platform = p.platform
       order by 1, 2, 3
      on conflict (player_id, month, platform) do update set
        posts = excluded.posts, views = excluded.views, likes = excluded.likes, comments = excluded.comments,
        shares = excluded.shares, followers_end = excluded.followers_end, updated_at = now()
      returning 1
    )
    select count(*)::integer into n_rows from ins;
  end if;

  -- the fold (S6-AC3): whole months older than 24 months, after they were rebuilt above
  delete from post_metric_checks where checked_at < (v_fold::timestamp at time zone 'UTC');
  get diagnostics n_posts = row_count;
  delete from account_metric_checks where checked_at < (v_fold::timestamp at time zone 'UTC');
  get diagnostics n_accs = row_count;

  return query select cardinality(v_months), n_rows, n_posts, n_accs;
end;
$$;

revoke execute on function public.player_social_rollup(timestamptz, integer) from public, anon, authenticated;
grant execute on function public.player_social_rollup(timestamptz, integer) to service_role;
