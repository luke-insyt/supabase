-- GET-573: Player search finds insyts that match the REQUEST (not only player names),
-- and can match an insyt on its "searchable facts" (alpha) without ever disclosing them.
-- https://linear.app/getinsyt/issue/GET-573
-- Plan: webflow-app-documentation/features/social-search/insyt_matching/implementation.md
--
-- GET-340's hard rule still holds and is still enforced HERE: the reader role
-- insyt_search_reader can EXECUTE match / by_ids and read nothing else. What changes:
--
--   1. insyt_search.eligible carries three more FREE fields (the GET-493 derived club /
--      league / country) and the internal row id — neither leaves through a RETURNS TABLE.
--   2. match() searches title · tags · abstract · content_type · derived club/league/country,
--      takes the request's strong terms (p_terms) and general words (p_words) apart, ranks
--      player > strong term (more strong terms first) > general term > fact-only, then
--      rating, then recency, and says why each row came back (matched_on). An Insyter's name matches only when a request
--      term IS their full display name (>= 2 words); player names never touch it.
--   3. Searchable facts (structured values extracted from body/attachments server-side, or
--      added by the Insyter) can make match() return an insyt — matched_on = 'facts',
--      matched_player NULL, ranked in a fixed tier with no text rank. A fact matches only by
--      EXACT equality with a found player's name or a strong request term, never by the
--      buyer's free words, so facts can't be probed. No returned column carries a fact.
--
-- New tables are server-only (RLS on, no policies, no anon/authenticated grants) and do NOT
-- touch public.insyts (the GET-73 touch trigger would bump updated_at on every write).
--
-- Additive and re-runnable. A server still calling the 4-argument match keeps working:
-- p_words / p_facts have defaults and the extra matched_on column is ignored by old callers.
-- Order: this migration reaches staging (supabase PR merge) before the server that calls the
-- 6-argument form.

-- ============================================================================
-- 1. Searchable facts — server-only tables
-- ============================================================================

-- One row per fact. value is a short structured value, never a sentence.
create table if not exists public.insyt_search_facts (
  id                 uuid primary key default gen_random_uuid(),
  insyt_id           uuid not null references public.insyts (id) on delete cascade,
  kind               text not null check (kind in ('player', 'club', 'league', 'country', 'position', 'age_group')),
  value              text not null check (char_length(btrim(value)) between 2 and 80),
  source             text not null check (source in ('extracted', 'added')),
  -- the Insyter's consent decision: a removed fact is never used and never revived
  removed_by_insyter boolean not null default false,
  content_hash       text,
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now()
);

create unique index if not exists insyt_search_facts_uniq
  on public.insyt_search_facts (insyt_id, kind, lower(btrim(value)));

alter table public.insyt_search_facts enable row level security;
revoke all on public.insyt_search_facts from public, anon, authenticated;

-- Per insyt: the Insyter's switch + the extraction bookkeeping (hash of what was read).
create table if not exists public.insyt_search_fact_state (
  insyt_id       uuid primary key references public.insyts (id) on delete cascade,
  facts_enabled  boolean not null default true,
  content_hash   text,
  -- cheap staleness pre-filter: insyts.content_rev / updated_at at extraction time (hash only when these moved)
  source_content_rev integer,
  source_updated_at  timestamptz,
  status         text check (status in ('ok', 'empty', 'failed', 'skipped')),
  error          text check (char_length(error) <= 300),
  model          text check (char_length(model) <= 60),
  input_tokens   integer,
  output_tokens  integer,
  attempts       integer not null default 0,
  extracted_at   timestamptz,
  updated_at     timestamptz not null default now()
);

alter table public.insyt_search_fact_state enable row level security;
revoke all on public.insyt_search_fact_state from public, anon, authenticated;

-- Per Insyter (auth user id): the account-wide switch + the one-time intro modal.
create table if not exists public.insyter_search_fact_settings (
  user_id        uuid primary key references auth.users (id) on delete cascade,
  facts_enabled  boolean not null default true,
  intro_seen_at  timestamptz,
  updated_at     timestamptz not null default now()
);

alter table public.insyter_search_fact_settings enable row level security;
revoke all on public.insyter_search_fact_settings from public, anon, authenticated;

-- Feedback on facts (thumbs per fact, or free text). Stored for review.
create table if not exists public.insyt_search_fact_feedback (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null references auth.users (id) on delete cascade,
  insyt_id    uuid references public.insyts (id) on delete cascade,
  fact_id     uuid references public.insyt_search_facts (id) on delete set null,
  verdict     text check (verdict in ('right', 'wrong')),
  comment     text check (char_length(comment) <= 2000),
  created_at  timestamptz not null default now(),
  constraint insyt_search_fact_feedback_something check (verdict is not null or comment is not null)
);

create index if not exists insyt_search_fact_feedback_insyt_idx on public.insyt_search_fact_feedback (insyt_id);

alter table public.insyt_search_fact_feedback enable row level security;
revoke all on public.insyt_search_fact_feedback from public, anon, authenticated;

-- Usage for later pricing: one row per (search, insyt) the Insyts tab showed BECAUSE of a fact.
-- Clicks/purchases that followed are joined server-side (purchases.buyer_email / insyt events);
-- the client never learns that a match came from a fact.
create table if not exists public.insyt_search_fact_hits (
  search_id    text not null check (char_length(search_id) <= 100),
  insyt_id     text not null check (char_length(insyt_id) <= 100),
  creator_id   uuid,
  searcher_id  uuid,
  created_at   timestamptz not null default now(),
  primary key (search_id, insyt_id)
);

create index if not exists insyt_search_fact_hits_creator_idx on public.insyt_search_fact_hits (creator_id, created_at);

alter table public.insyt_search_fact_hits enable row level security;
revoke all on public.insyt_search_fact_hits from public, anon, authenticated;

comment on table public.insyt_search_facts is
  'GET-573: searchable facts (players, clubs, leagues, countries, positions, age groups) per insyt, extracted server-side from body/attachments or added by the Insyter. Only the owning Insyter ever sees them; insyt_search.match() may return an insyt because of one but never returns the fact. Server-only.';
comment on table public.insyt_search_fact_state is
  'GET-573: per-insyt searchable-facts switch (facts_enabled) + extraction bookkeeping (content_hash of what was read). Server-only.';
comment on table public.insyter_search_fact_settings is
  'GET-573: per-Insyter account-wide searchable-facts switch + intro modal seen-state (server-side so it shows once across devices). Server-only.';
comment on table public.insyt_search_fact_hits is
  'GET-573: searches whose Insyts tab showed an insyt because of a fact (usage tracking for later pricing). Server-only.';

-- ============================================================================
-- 2. The allow-list view: + derived club/league/country (free) + internal row id
-- ============================================================================

-- create or replace may only APPEND columns; the GET-340 columns stay first, in order.
create or replace view insyt_search.eligible as
select distinct on (i.insyt_id)
       i.insyt_id::text              as insyt_id,
       i.title::text                 as title,
       i.abstract                    as abstract,
       i.sport::text                 as sport,
       i.content_type::text          as content_type,
       coalesce(i.tags, '{}')        as tags,
       i.published_at                as published_at,
       i.price_eur                   as price_eur,
       i.rating_avg                  as rating_avg,
       i.rating_count                as rating_count,
       i.creator_auth_user_id        as creator_id,
       i.creator_display_name::text  as creator_display_name,
       u.profile_image_url::text     as creator_avatar,
       -- GET-573 (internal to the definer functions; never in a RETURNS TABLE)
       i.id                          as row_id,
       a.club_name                   as derived_club,
       a.league_name                 as derived_league,
       a.country                     as derived_country
  from public.insyts i
  left join public.users u on u.auth_user_id = i.creator_auth_user_id
  left join public.insyt_derived_attributes a on a.insyt_id = i.id
 where i.status in ('live', 'published')
   and i.is_hidden = false
   and i.visibility = 'public'
   and i.insyt_id is not null
 order by i.insyt_id, i.published_at desc nulls last, i.updated_at desc nulls last;

revoke all on insyt_search.eligible from public, anon, authenticated, insyt_search_reader;

-- ============================================================================
-- 3. match — request terms, free fields, facts, matched_on
-- ============================================================================

drop function if exists insyt_search.match(text[], text[], text[], integer);
drop function if exists insyt_search.match(text[], text[], text[], integer, text[]);
drop function if exists insyt_search.match(text[], text[], text[], integer, text[], boolean);

-- Inputs: p_names (found players, <= 20), p_terms (strong request terms: position, region and
-- its countries, club, league, nationality, event, <= 20), p_words (general request words, <= 10),
-- each 2..60 chars; p_sports (the area's insyt sports); p_max <= 40; p_facts = false never
-- looks at facts (seeding: facts are never used to seed players).
-- No caller text is ever parsed as tsquery syntax (plainto/phraseto only).
--
-- Tiers: 1 a player named in a free field · 2 a strong term in a free field · 3 a general word or
-- the Insyter's full name · 4 fact-only. Tiers 2/3 order by how many strong terms matched, then
-- rating, then recency; tier 4 by rating and recency only (no score derived from paid content)
-- and keeps up to 5 slots of p_max so broad free matches can't crowd it out.
--
-- FACT MATCHING IS EXACT, KIND-AWARE, NEVER FREE TEXT: a player fact matches only when its whole
-- normalised value equals a FOUND player's name; any other fact only a strong request term
-- (lower-cased, punctuation → space).
-- p_words (what a buyer types freely) is never compared with facts, so facts can't be probed
-- word by word ("injury", "slow") to learn what a paid report says.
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
  -- live facts: not removed, the insyt's switch on, the Insyter's account switch on; one row per fact
  live_facts as (
    select f.insyt_id as row_id, f.kind,
           pg_catalog.btrim(pg_catalog.regexp_replace(pg_catalog.lower(f.value), '[^[:alnum:]]+', ' ', 'g')) as nv
      from public.insyt_search_facts f
      join public.insyts i on i.id = f.insyt_id
      left join public.insyt_search_fact_state st on st.insyt_id = f.insyt_id
      left join public.insyter_search_fact_settings se on se.user_id = i.creator_auth_user_id
     where coalesce(p_facts, true)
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

-- by_ids is unchanged in shape; recreated only because the view it reads was replaced.
create or replace function insyt_search.by_ids(p_ids text[])
returns table (
  insyt_id text,
  title text,
  sport text,
  content_type text,
  tags text[],
  published_at timestamptz,
  price_eur integer,
  rating_avg numeric,
  rating_count integer,
  creator_id uuid,
  creator_display_name text,
  creator_avatar text
)
language sql
stable
security definer
set search_path = ''
as $$
  select e.insyt_id, e.title, e.sport, e.content_type, e.tags, e.published_at, e.price_eur,
         e.rating_avg, e.rating_count, e.creator_id, e.creator_display_name, e.creator_avatar
    from insyt_search.eligible e
   where e.insyt_id = any (
     array(select x from pg_catalog.unnest(coalesce(p_ids, '{}'::text[])) with ordinality as u (x, i) where u.i <= 50)
   )
$$;

revoke all on function insyt_search.by_ids(text[]) from public, anon, authenticated;
grant execute on function insyt_search.by_ids(text[]) to insyt_search_reader;

-- ============================================================================
-- 4. Usage per Insyter (AC14) — for later pricing; server-only
-- ============================================================================

-- insyts_with_facts: published insyts with >= 1 live fact; fact_searches: searches whose
-- Insyts tab showed one of their insyts because of a fact; purchases_after: purchases of
-- such an insyt by that searcher within 30 days of the search (paid only, not refunded). Clicks come from PostHog
-- (social_search_insyt_opened joined on search_id + insyt_id with insyt_search_fact_hits).
-- security_invoker: the view runs with the caller's rights, so it is as closed as its tables.
create or replace view public.insyt_search_fact_usage
with (security_invoker = true) as
with facts_per as (
  select i.creator_auth_user_id as creator_id, count(distinct i.id) as insyts_with_facts
    from public.insyts i
    join public.insyt_search_facts f on f.insyt_id = i.id and f.removed_by_insyter = false
   where i.status in ('live', 'published')
   group by i.creator_auth_user_id
),
hits_per as (
  select h.creator_id,
         count(distinct h.search_id) as fact_searches,
         count(distinct p.buyer_email || ':' || p.insyt_id) as purchases_after
    from public.insyt_search_fact_hits h
    left join public.users u on u.auth_user_id = h.searcher_id
    left join public.purchases p
           on p.insyt_id = h.insyt_id
          and lower(p.buyer_email) = lower(u.email)
          and coalesce(p.purchased_at, p.created_at) between h.created_at and h.created_at + interval '30 days'
          and p.payment_status = 'paid'
   group by h.creator_id
)
select coalesce(f.creator_id, h.creator_id) as creator_id,
       coalesce(f.insyts_with_facts, 0) as insyts_with_facts,
       coalesce(h.fact_searches, 0) as fact_searches,
       coalesce(h.purchases_after, 0) as purchases_after
  from facts_per f
  full join hits_per h on h.creator_id = f.creator_id;

revoke all on public.insyt_search_fact_usage from public, anon, authenticated;
comment on view public.insyt_search_fact_usage is
  'GET-573 (AC14): searchable-facts usage per Insyter — insyts with facts, searches matched through a fact, purchases within 30 days after. Clicks: PostHog social_search_insyt_opened x insyt_search_fact_hits. Server-only.';
