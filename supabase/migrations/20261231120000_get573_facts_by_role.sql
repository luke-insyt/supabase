-- GET-573 follow-up: searchable facts only for Insyters we switch on.
--
-- Searchable facts (alpha) become a per-user feature: the 'fact-extraction' role in public.users.roles,
-- given or taken on Admin → Users (server lib/roles.ts). The server only extracts facts for insyts of
-- Insyters with the role (an admin's re-run aside); this makes search agree: insyt_search.match() only
-- matches the live facts of insyts whose Insyter has the role. Taking the role away stops their facts
-- matching at once, without deleting them (ticking it again brings them back).
--
-- The function is otherwise unchanged from 20261230120000 (same signature, grants re-stated).

create or replace function insyt_search.match(
  p_names text[],
  p_terms text[],
  p_sports text[],
  p_max integer default 40,
  p_words text[] default '{}',
  p_facts boolean default true
)
returns table (
  insyt_id text,
  title text,
  abstract text,
  sport text,
  content_type text,
  tags text[],
  published_at timestamptz,
  price_eur integer,
  rating_avg numeric,
  rating_count integer,
  creator_id uuid,
  creator_display_name text,
  creator_avatar text,
  matched_player text,
  matched_on text
)
language sql
stable
security definer
set search_path = ''
as $$
  with
  args as (
    select least(greatest(coalesce(p_max, 40), 0), 40) as n,
           array(select pg_catalog.lower(s) from pg_catalog.unnest(coalesce(p_sports, '{}'::text[])) as s
                  where s is not null and pg_catalog.length(s) <= 60) as sports
  ),
  names as (
    select pg_catalog.btrim(x.n) as name, x.i
      from pg_catalog.unnest(coalesce(p_names, '{}'::text[])) with ordinality as x (n, i)
     where x.i <= 20 and pg_catalog.length(pg_catalog.btrim(x.n)) between 2 and 60
  ),
  strong_terms as (
    select pg_catalog.btrim(x.t) as t, pg_catalog.plainto_tsquery('simple', pg_catalog.btrim(x.t)) as q
      from pg_catalog.unnest(coalesce(p_terms, '{}'::text[])) with ordinality as x (t, i)
     where x.i <= 20 and pg_catalog.length(pg_catalog.btrim(x.t)) between 2 and 60
  ),
  word_terms as (
    select pg_catalog.btrim(x.t) as t
      from pg_catalog.unnest(coalesce(p_words, '{}'::text[])) with ordinality as x (t, i)
     where x.i <= 10 and pg_catalog.length(pg_catalog.btrim(x.t)) between 2 and 60
  ),
  q as (
    select
      -- OR of each term's plainto_tsquery (its text form is safe tsquery syntax); NULL when none
      (select pg_catalog.string_agg('(' || s.q::text || ')', ' | ')
         from strong_terms s where pg_catalog.numnode(s.q) > 0)::pg_catalog.tsquery as strong_q,
      (select pg_catalog.string_agg('(' || s.q::text || ')', ' | ')
         from (select pg_catalog.plainto_tsquery('simple', t) as q from word_terms) s
        where pg_catalog.numnode(s.q) > 0)::pg_catalog.tsquery as words_q,
      -- an Insyter is matched only by a term that is their whole (multi-word) display name
      array(select pg_catalog.lower(t) from (select t from strong_terms union select t from word_terms) a
             where pg_catalog.array_length(pg_catalog.regexp_split_to_array(t, '\s+'), 1) >= 2) as insyter_terms,
      -- what a fact may equal, normalised (never p_words), BY KIND: a player fact only a found player's name
      -- (buyers can't type a name in as a club/event term to ask whether a paid report covers that player);
      -- club / league / country / position / age-group facts only a strong request term
      array(select pg_catalog.btrim(pg_catalog.regexp_replace(pg_catalog.lower(name), '[^[:alnum:]]+', ' ', 'g'))
              from names) as name_probes,
      array(select pg_catalog.btrim(pg_catalog.regexp_replace(pg_catalog.lower(t), '[^[:alnum:]]+', ' ', 'g'))
              from strong_terms) as term_probes
  ),
  -- live facts: not removed, the insyt's switch on, the Insyter's account switch on, and the Insyter has the
  -- 'fact-extraction' role (switched on per user in Admin → Users); one row per fact
  live_facts as (
    select f.insyt_id as row_id, f.kind,
           pg_catalog.btrim(pg_catalog.regexp_replace(pg_catalog.lower(f.value), '[^[:alnum:]]+', ' ', 'g')) as nv
      from public.insyt_search_facts f
      join public.insyts i on i.id = f.insyt_id
      left join public.insyt_search_fact_state st on st.insyt_id = f.insyt_id
      join public.users u on u.auth_user_id = i.creator_auth_user_id
      left join public.insyter_search_fact_settings se on se.user_id = i.creator_auth_user_id
     where coalesce(p_facts, true)
       and 'fact-extraction' = any (coalesce(u.roles, '{}'::text[]))
       and f.removed_by_insyter = false
       and coalesce(st.facts_enabled, true)
       and coalesce(se.facts_enabled, true)
  ),
  docs as (
    select e.*,
           pg_catalog.to_tsvector('simple',
             e.title || ' ' || pg_catalog.array_to_string(e.tags, ' ') || ' ' || coalesce(e.abstract, '') || ' ' ||
             case when pg_catalog.lower(coalesce(e.content_type, '')) in ('', 'other') then '' else e.content_type end || ' ' ||
             coalesce(e.derived_club, '') || ' ' || coalesce(e.derived_league, '') || ' ' || coalesce(e.derived_country, '')
           ) as doc
      from insyt_search.eligible e
      cross join args
     where pg_catalog.lower(e.sport) = any (args.sports)
  ),
  tiered as (
    select d.insyt_id, d.title, d.abstract, d.sport, d.content_type, d.tags, d.published_at, d.price_eur,
           d.rating_avg, d.rating_count, d.creator_id, d.creator_display_name, d.creator_avatar,
           pm.name as matched_player,
           sc.n as strong_hits,
           case
             when pm.name is not null then 1
             when sc.n > 0 then 2
             when (q.words_q is not null and d.doc @@ q.words_q)
                  or pg_catalog.lower(coalesce(d.creator_display_name, '')) = any (q.insyter_terms) then 3
             when exists (
                    select 1 from live_facts lf
                     where lf.row_id = d.row_id
                       and case when lf.kind = 'player' then lf.nv = any (q.name_probes) else lf.nv = any (q.term_probes) end
                  ) then 4
           end as tier
      from docs d
      cross join q
      left join lateral (
        select nm.name from names nm
         where d.doc @@ pg_catalog.phraseto_tsquery('simple', nm.name)
         order by nm.i
         limit 1
      ) pm on true
      cross join lateral (
        select count(*)::int as n from strong_terms s where pg_catalog.numnode(s.q) > 0 and d.doc @@ s.q
      ) sc
  ),
  ranked as (
    select t.*,
           pg_catalog.row_number() over (
             partition by (t.tier = 4)
             order by t.tier, t.strong_hits desc, t.rating_avg desc nulls last, t.published_at desc nulls last
           ) as k
      from tiered t
     where t.tier is not null
  ),
  fact_n as (
    select least(5, (select count(*) from ranked where tier = 4), (select n from args))::int as m
  )
  select r.insyt_id, r.title, r.abstract, r.sport, r.content_type, r.tags, r.published_at, r.price_eur,
         r.rating_avg, r.rating_count, r.creator_id, r.creator_display_name, r.creator_avatar,
         r.matched_player,
         case r.tier when 1 then 'player' when 4 then 'facts' else 'request' end as matched_on
    from ranked r, fact_n, args
   where (r.tier < 4 and r.k <= args.n - fact_n.m)
      or (r.tier = 4 and r.k <= fact_n.m)
   order by r.tier, r.k
$$;

revoke all on function insyt_search.match(text[], text[], text[], integer, text[], boolean) from public, anon, authenticated;
grant execute on function insyt_search.match(text[], text[], text[], integer, text[], boolean) to insyt_search_reader;

-- Lukas keeps the feature on (staging and prod): the one account it starts switched on for. Idempotent; no-op if
-- the account doesn't exist. Every other account is switched on by hand on Admin → Users.
update public.users
   set roles = array_append(coalesce(roles, '{}'::text[]), 'fact-extraction')
 where lower(email) = 'lukas.lampe@ll-endeavors.com'
   and not ('fact-extraction' = any (coalesce(roles, '{}'::text[])));
