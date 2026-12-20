-- GET-553 (social discovery, sub-ticket A): the tables behind the live "N of 10" estimates
-- (feature.md §1.2, §6.3; S9, written and read by GET-560 H).
--
-- criterion_count_events: one row per search per criterion slice (what that search saw).
-- criterion_stats: the monthly roll-up the estimate reads; the H worker claims unprocessed events,
-- aggregates per stats key and adds them in one transaction. region / position_group / platform
-- use '' for "any", so they can be part of the keys.
-- Scalar columns only (R5). Server-only (R3): RLS on, no policies, no anon/authenticated grants.
-- Re-runnable.

create table if not exists public.criterion_count_events (
  id             bigint generated always as identity primary key,
  search_id      uuid not null references public.social_searches (id) on delete cascade,
  area_id        text not null,
  criterion      text not null,
  region         text not null default '',
  position_group text not null default '',
  platform       text not null default '',
  posts_seen     integer not null default 0,
  posts_stated   integer not null default 0,
  players_seen   integer not null default 0,
  players_stated integer not null default 0,
  asked          smallint not null default 0,
  created_at     timestamptz not null default now(),
  processed_at   timestamptz
);

alter table public.criterion_count_events drop constraint if exists criterion_count_events_area_id_check;
alter table public.criterion_count_events add constraint criterion_count_events_area_id_check check (area_id ~ '^[a-z0-9-]{1,40}$');
alter table public.criterion_count_events drop constraint if exists criterion_count_events_criterion_check;
alter table public.criterion_count_events add constraint criterion_count_events_criterion_check check (char_length(criterion) between 1 and 60);
alter table public.criterion_count_events drop constraint if exists criterion_count_events_slices_check;
alter table public.criterion_count_events add constraint criterion_count_events_slices_check check (
  char_length(region) <= 60 and char_length(position_group) <= 40 and char_length(platform) <= 20);
alter table public.criterion_count_events drop constraint if exists criterion_count_events_numbers_check;
alter table public.criterion_count_events add constraint criterion_count_events_numbers_check check (
  posts_seen >= 0 and posts_stated >= 0 and players_seen >= 0 and players_stated >= 0 and asked in (0, 1));
alter table public.criterion_count_events drop constraint if exists criterion_count_events_one;
alter table public.criterion_count_events add constraint criterion_count_events_one
  unique (search_id, criterion, region, position_group, platform);
create index if not exists criterion_count_events_unprocessed_idx
  on public.criterion_count_events (created_at) where processed_at is null;

create table if not exists public.criterion_stats (
  area_id        text not null,
  criterion      text not null,
  region         text not null default '',
  position_group text not null default '',
  month          date not null,
  posts_seen     bigint not null default 0,
  posts_stated   bigint not null default 0,
  players_seen   bigint not null default 0,
  players_stated bigint not null default 0,
  asked_count    bigint not null default 0,
  updated_at     timestamptz not null default now(),
  primary key (area_id, criterion, region, position_group, month)
);

alter table public.criterion_stats drop constraint if exists criterion_stats_month_check;
alter table public.criterion_stats add constraint criterion_stats_month_check check (extract(day from month) = 1);
alter table public.criterion_stats drop constraint if exists criterion_stats_numbers_check;
alter table public.criterion_stats add constraint criterion_stats_numbers_check check (
  posts_seen >= 0 and posts_stated >= 0 and players_seen >= 0 and players_stated >= 0 and asked_count >= 0);

alter table public.criterion_count_events enable row level security;
alter table public.criterion_stats enable row level security;
revoke all on table public.criterion_count_events, public.criterion_stats from anon, authenticated;
