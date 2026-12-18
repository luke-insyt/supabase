-- GET-553 (social discovery, sub-ticket A): new review kinds and saved players by players.id
-- (feature.md §1.3, §1.6; S1-AC6, S3-AC6, S4-AC4, S4-AC5, S5-AC4).
--
-- Reviews: a row no longer needs a search (a "Wrong?" report on a profile, a request detail
-- removed on the Start screen before any search). The target-kind list only grows (today's four
-- first, verified against staging pg_constraint on 2026-12-18), and every existing row (all four
-- kinds, search_id set) passes the new shape check.
--
-- Saved players, PHASE 1: a row can point at players.id. The old unique (auth_user_id, area,
-- name_key) STAYS, so classic savePlayer()'s `onConflict: 'auth_user_id,area,name_key'` keeps
-- working (prod order: DDL first, then Cloud Run). Phase 2 (drop it, add the partial snapshot
-- index) ships after the B0 server is live, in 20261218121000_get554_… — not here.
-- Re-runnable.

-- ============================================================================
-- 1. social_search_reviews
-- ============================================================================
alter table public.social_search_reviews alter column search_id drop not null;
alter table public.social_search_reviews
  add column if not exists player_id uuid references public.players (id) on delete cascade,
  add column if not exists fact_id   uuid references public.player_facts (id) on delete cascade,
  add column if not exists post_id   uuid references public.player_posts (id) on delete set null,
  add column if not exists start_id  uuid;

alter table public.social_search_reviews drop constraint if exists social_search_reviews_target_kind_check;
alter table public.social_search_reviews add constraint social_search_reviews_target_kind_check check (target_kind in
  ('search', 'player', 'fact', 'insyt', 'fit', 'request', 'fact_report', 'match_suggestion'));

alter table public.social_search_reviews drop constraint if exists social_search_reviews_target_shape;
alter table public.social_search_reviews add constraint social_search_reviews_target_shape check (
     (target_kind in ('search', 'player', 'fact', 'insyt') and search_id is not null)
  or (target_kind = 'fit'              and search_id is not null and player_id is not null)
  or (target_kind = 'request'          and (start_id is not null or search_id is not null))
  or (target_kind = 'fact_report'      and fact_id is not null and player_id is not null)
  or (target_kind = 'match_suggestion' and player_id is not null));

-- fit keeps using social_search_reviews_one_per_target (search_id, auth_user_id, target_kind, target_id)
create unique index if not exists social_search_reviews_fact_report_one
  on public.social_search_reviews (auth_user_id, fact_id) where target_kind = 'fact_report';
create unique index if not exists social_search_reviews_match_one
  on public.social_search_reviews (auth_user_id, player_id, target_id) where target_kind = 'match_suggestion';
create unique index if not exists social_search_reviews_request_one
  on public.social_search_reviews (start_id, auth_user_id, target_id) where target_kind = 'request' and start_id is not null;
create index if not exists social_search_reviews_fact_idx on public.social_search_reviews (fact_id) where fact_id is not null;
create index if not exists social_search_reviews_player_idx on public.social_search_reviews (player_id) where player_id is not null;

-- ============================================================================
-- 2. social_search_saved_players, phase 1
-- ============================================================================
-- on delete cascade: a removal deletes that person's saved rows (S5-AC5); a merge moves them.
alter table public.social_search_saved_players
  add column if not exists player_id uuid references public.players (id) on delete cascade;
-- a save by players.id has no result-file local id (name / name_key stay NOT NULL: filled from the player)
alter table public.social_search_saved_players alter column local_id drop not null;

create unique index if not exists social_search_saved_players_player_one
  on public.social_search_saved_players (auth_user_id, player_id) where player_id is not null;
create index if not exists social_search_saved_players_player_idx on public.social_search_saved_players (player_id);

-- Backfill: link a saved row when exactly one live player of its area has its name key.
-- Staging 2026-12-18: 5 of 5 rows link. Only unlinked rows are touched, so a re-run is a no-op.
update public.social_search_saved_players s set player_id = m.id
  from (select s2.id as saved_id, min(p.id::text)::uuid as id
          from public.social_search_saved_players s2
          join public.players p on p.name_key = s2.name_key and p.area = s2.area and p.merged_into is null
         where s2.player_id is null
         group by s2.id having count(*) = 1) m
 where s.id = m.saved_id
   and s.player_id is null
   -- a user who already has a row linked to that player keeps it (the partial unique above)
   and not exists (select 1 from public.social_search_saved_players o
                    where o.auth_user_id = s.auth_user_id and o.player_id = m.id);
