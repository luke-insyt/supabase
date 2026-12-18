-- GET-553 (social discovery, sub-ticket A): facts read from posts (feature.md §1.3).
--
-- A post fact is a player_facts row with source_kind 'post', keyed by (post, player, field): a
-- re-read of the same post never adds or overwrites it (player_persist_batch upserts DO NOTHING),
-- so a fact an admin marked 'wrong' (S4-AC8) can't come back. 'held' hides it from the profile
-- after three users reported it (S4-AC5). Existing data-source rows are kept unchanged (S5-AC8):
-- the two check lists below only grow (today's values first, verified against staging
-- pg_constraint on 2026-12-18), and the new columns are nullable or defaulted.
-- Re-runnable.

alter table public.player_facts drop constraint if exists player_facts_source_kind_check;
alter table public.player_facts add constraint player_facts_source_kind_check
  check (source_kind in ('wikidata', 'api-football', 'sportmonks', 'fupa', 'transfermarkt', 'post'));

alter table public.player_facts drop constraint if exists player_facts_field_check;
alter table public.player_facts add constraint player_facts_field_check check (field in (
  'age', 'club', 'position', 'foot', 'league', 'nationality', 'gender', 'minutes', 'appearances', 'goals', 'assists',
  'birth_year', 'height', 'honours', 'event', 'academy', 'agency', 'open_to_offers', 'contact'));

alter table public.player_facts
  add column if not exists post_id          uuid references public.player_posts (id) on delete cascade,
  add column if not exists quote            text,
  add column if not exists first_hand       boolean,
  add column if not exists state            text not null default 'ok',
  add column if not exists state_changed_at timestamptz,
  add column if not exists state_changed_by text;

alter table public.player_facts drop constraint if exists player_facts_quote_len;
alter table public.player_facts add constraint player_facts_quote_len check (char_length(quote) <= 300);
alter table public.player_facts drop constraint if exists player_facts_state_check;
alter table public.player_facts add constraint player_facts_state_check check (state in ('ok', 'held', 'wrong'));
alter table public.player_facts drop constraint if exists player_facts_state_changed_by_check;
alter table public.player_facts add constraint player_facts_state_changed_by_check check (char_length(state_changed_by) <= 320);
alter table public.player_facts drop constraint if exists player_facts_post_shape;
alter table public.player_facts add constraint player_facts_post_shape check (
  source_kind <> 'post' or (post_id is not null and player_id is not null and quote is not null and first_hand is not null));

create unique index if not exists player_facts_post_one
  on public.player_facts (post_id, player_id, field) where source_kind = 'post';
create index if not exists player_facts_player_field_idx
  on public.player_facts (player_id, field, fetched_at desc) where state = 'ok';
create index if not exists player_facts_held_idx
  on public.player_facts (state_changed_at desc) where state = 'held';

-- Retention: superseded data-source rows older than 12 months (GET-348). Post facts are kept
-- indefinitely (R2) and never ranked here: a post naming two players shares one
-- (source_kind, source_id, field, kind) partition, so one of them would be pruned after a year.
create or replace function public.player_facts_prune()
returns integer
language sql
security definer
set search_path = public
as $$
  with ranked as (
    select id, fetched_at,
           row_number() over (partition by source_kind, source_id, field, kind order by fetched_at desc) as rn
    from public.player_facts
    where source_kind <> 'post'
  ), gone as (
    delete from public.player_facts f
    using ranked r
    where f.id = r.id and r.rn > 1 and r.fetched_at < now() - interval '12 months'
    returning 1
  )
  select count(*)::integer from gone
$$;

revoke execute on function public.player_facts_prune() from public, anon, authenticated;
grant execute on function public.player_facts_prune() to service_role;
