-- GET-553 (social discovery, sub-ticket A): removal requests (S5-AC5, feature.md §1.2, §2.9).
--
-- A removed person is deleted (player_remove, 20261218120700); these tombstones keep them from
-- coming back: player_create_or_get refuses a player with a removed identifier, or with the same
-- area + name key and a compatible birth year, and player_persist_batch skips removed accounts.
-- No FK to players (the player row is gone). Over-blocking a namesake is accepted (privacy
-- first); an admin can delete a tombstone by hand.
-- Server-only (R3): RLS on, no policies, no anon/authenticated grants. Re-runnable.

create table if not exists public.player_removals (
  id           uuid primary key default gen_random_uuid(),
  area_id      text not null,
  name_key     text not null,
  birth_year   smallint,
  reason       text not null,
  requested_at timestamptz not null,
  removed_at   timestamptz not null default now(),
  removed_by   text not null
);

alter table public.player_removals drop constraint if exists player_removals_area_id_check;
alter table public.player_removals add constraint player_removals_area_id_check check (area_id ~ '^[a-z0-9-]{1,40}$');
alter table public.player_removals drop constraint if exists player_removals_name_key_check;
alter table public.player_removals add constraint player_removals_name_key_check check (char_length(name_key) between 1 and 200);
alter table public.player_removals drop constraint if exists player_removals_birth_year_check;
alter table public.player_removals add constraint player_removals_birth_year_check check (birth_year between 1950 and 2030);
alter table public.player_removals drop constraint if exists player_removals_reason_check;
alter table public.player_removals add constraint player_removals_reason_check check (char_length(reason) between 1 and 500);
alter table public.player_removals drop constraint if exists player_removals_removed_by_check;
alter table public.player_removals add constraint player_removals_removed_by_check check (char_length(removed_by) between 1 and 320);
create index if not exists player_removals_name_idx on public.player_removals (area_id, name_key);

create table if not exists public.player_removal_identifiers (
  removal_id uuid not null references public.player_removals (id) on delete cascade,
  kind       text not null,
  value      text not null,
  primary key (kind, value)
);

alter table public.player_removal_identifiers drop constraint if exists player_removal_identifiers_kind_check;
alter table public.player_removal_identifiers add constraint player_removal_identifiers_kind_check check (kind ~ '^[a-z0-9_-]{1,30}$');
alter table public.player_removal_identifiers drop constraint if exists player_removal_identifiers_value_check;
alter table public.player_removal_identifiers add constraint player_removal_identifiers_value_check check (char_length(value) between 1 and 200);
create index if not exists player_removal_identifiers_removal_idx on public.player_removal_identifiers (removal_id);

alter table public.player_removals enable row level security;
alter table public.player_removal_identifiers enable row level security;
revoke all on table public.player_removals, public.player_removal_identifiers from anon, authenticated;

-- ============================================================================
-- players.merged_at / merged_by: who folded a duplicate in (player_merge's p_by), for the audit
-- ============================================================================
alter table public.players add column if not exists merged_at timestamptz;
alter table public.players add column if not exists merged_by text;
alter table public.players drop constraint if exists players_merged_by_len;
alter table public.players add constraint players_merged_by_len
  check (merged_by is null or char_length(merged_by) between 1 and 320);
