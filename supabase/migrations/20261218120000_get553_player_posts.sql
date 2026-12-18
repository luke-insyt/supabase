-- GET-553 (social discovery, sub-ticket A): posts and the player data built from them.
-- Spec: webflow-app-documentation features/social-search/social_discovery/feature.md §1.2.
--
-- player_posts holds one row per canonical post URL, shared by every player the post names
-- (player_post_links). Counts are the latest check; every check is its own post_metric_checks
-- row (one per post per run, S5-AC3). Accounts a post suggests but nobody confirmed wait in
-- player_identifier_candidates (S4-AC4). player_insyts is the Insyts tab (S4-AC3). The
-- account checks and monthly roll-up are written later by GET-559 (G).
--
-- Scalar columns only (R5). Server-only like every Search table (R3): RLS on, no policies, no
-- anon/authenticated grants (a table-level grant would override column revokes). Writes go
-- through the service role and the SQL functions of 20261218120700. Re-runnable.

-- ============================================================================
-- 1. player_posts
-- ============================================================================
create table if not exists public.player_posts (
  id                 uuid primary key default gen_random_uuid(),
  area_id            text not null,
  platform           text not null,
  url                text not null,
  kind               text not null,
  author_kind        text not null default 'unknown',
  author_handle      text,
  title              text,
  brief              text,
  published_at       timestamptz,
  duration_s         integer,
  thumbnail_url      text,
  views              bigint,
  likes              bigint,
  comments           bigint,
  shares             bigint,
  metrics_checked_at timestamptz,
  metrics_source     text,
  first_search_id    uuid references public.social_searches (id) on delete set null,
  first_seen_at      timestamptz not null default now(),
  last_seen_at       timestamptz not null default now(),
  link_ok            boolean,
  link_checked_at    timestamptz,
  api_fetched_at     timestamptz,
  exists_checked_at  timestamptz,
  created_at         timestamptz not null default now()
);

alter table public.player_posts drop constraint if exists player_posts_url_key;
alter table public.player_posts add constraint player_posts_url_key unique (url);
alter table public.player_posts drop constraint if exists player_posts_area_id_check;
alter table public.player_posts add constraint player_posts_area_id_check check (area_id ~ '^[a-z0-9-]{1,40}$');
-- no TikTok, Threads or Facebook (S11-AC4)
alter table public.player_posts drop constraint if exists player_posts_platform_check;
alter table public.player_posts add constraint player_posts_platform_check
  check (platform in ('youtube', 'x', 'instagram', 'bluesky', 'linkedin', 'web'));
alter table public.player_posts drop constraint if exists player_posts_url_check;
alter table public.player_posts add constraint player_posts_url_check check (char_length(url) between 8 and 1000);
alter table public.player_posts drop constraint if exists player_posts_kind_check;
alter table public.player_posts add constraint player_posts_kind_check
  check (kind in ('video', 'short', 'profile', 'post', 'article', 'cv'));
alter table public.player_posts drop constraint if exists player_posts_author_kind_check;
alter table public.player_posts add constraint player_posts_author_kind_check
  check (author_kind in ('self', 'club', 'agency', 'scout', 'fan', 'media', 'unknown'));
alter table public.player_posts drop constraint if exists player_posts_text_check;
alter table public.player_posts add constraint player_posts_text_check check (
  char_length(author_handle) <= 100 and char_length(title) <= 300 and char_length(brief) <= 300
  and char_length(thumbnail_url) <= 1000);
alter table public.player_posts drop constraint if exists player_posts_numbers_check;
alter table public.player_posts add constraint player_posts_numbers_check check (
  duration_s >= 0 and views >= 0 and likes >= 0 and comments >= 0 and shares >= 0);
alter table public.player_posts drop constraint if exists player_posts_metrics_source_check;
alter table public.player_posts add constraint player_posts_metrics_source_check
  check (metrics_source in ('api', 'search_text'));

create index if not exists player_posts_youtube_fetch_idx on public.player_posts (platform, api_fetched_at) where platform = 'youtube';
create index if not exists player_posts_x_exists_idx on public.player_posts (platform, exists_checked_at) where platform = 'x';
create index if not exists player_posts_published_idx on public.player_posts (published_at desc);

-- ============================================================================
-- 2. player_post_links: which players a post names, and how
-- ============================================================================
create table if not exists public.player_post_links (
  post_id         uuid not null references public.player_posts (id) on delete cascade,
  player_id       uuid not null references public.players (id) on delete cascade,
  role            text not null,
  first_search_id uuid references public.social_searches (id) on delete set null,
  created_at      timestamptz not null default now(),
  primary key (post_id, player_id)
);

alter table public.player_post_links drop constraint if exists player_post_links_role_check;
alter table public.player_post_links add constraint player_post_links_role_check check (role in ('subject', 'mentioned', 'squad'));
create index if not exists player_post_links_player_idx on public.player_post_links (player_id);

-- ============================================================================
-- 3. player_identifier_candidates: accounts a post suggests (S4-AC4)
-- ============================================================================
-- A confirmed row moves into player_identifiers (first owner wins).
create table if not exists public.player_identifier_candidates (
  player_id      uuid not null references public.players (id) on delete cascade,
  kind           text not null,
  value          text not null,
  source_post_id uuid references public.player_posts (id) on delete set null,
  score          numeric(4, 3),
  status         text not null default 'open',
  created_at     timestamptz not null default now(),
  decided_at     timestamptz,
  decided_by     text,
  primary key (player_id, kind, value)
);

alter table public.player_identifier_candidates drop constraint if exists player_identifier_candidates_kind_check;
alter table public.player_identifier_candidates add constraint player_identifier_candidates_kind_check check (kind ~ '^[a-z0-9_-]{1,30}$');
alter table public.player_identifier_candidates drop constraint if exists player_identifier_candidates_value_check;
alter table public.player_identifier_candidates add constraint player_identifier_candidates_value_check check (char_length(value) between 1 and 200);
alter table public.player_identifier_candidates drop constraint if exists player_identifier_candidates_status_check;
alter table public.player_identifier_candidates add constraint player_identifier_candidates_status_check check (status in ('open', 'confirmed', 'rejected'));
alter table public.player_identifier_candidates drop constraint if exists player_identifier_candidates_score_check;
alter table public.player_identifier_candidates add constraint player_identifier_candidates_score_check check (score between 0 and 1);
alter table public.player_identifier_candidates drop constraint if exists player_identifier_candidates_decided_by_check;
alter table public.player_identifier_candidates add constraint player_identifier_candidates_decided_by_check check (char_length(decided_by) <= 320);
create index if not exists player_identifier_candidates_open_idx on public.player_identifier_candidates (created_at desc) where status = 'open';
create index if not exists player_identifier_candidates_value_idx on public.player_identifier_candidates (kind, value);

-- ============================================================================
-- 4. player_insyts: the Insyts tab (S4-AC3)
-- ============================================================================
-- insyt_id is the GET-340 id space (insyts.insyt_id: a varchar, null on drafts, not unique), so
-- no FK. Read through insyt_search.by_ids: a deleted, unpublished or ineligible insyt drops out.
create table if not exists public.player_insyts (
  player_id  uuid not null references public.players (id) on delete cascade,
  insyt_id   text not null,
  matched_by text not null default 'name',
  search_id  uuid references public.social_searches (id) on delete set null,
  created_at timestamptz not null default now(),
  primary key (player_id, insyt_id)
);

alter table public.player_insyts drop constraint if exists player_insyts_insyt_id_check;
alter table public.player_insyts add constraint player_insyts_insyt_id_check check (char_length(insyt_id) between 1 and 64);
alter table public.player_insyts drop constraint if exists player_insyts_matched_by_check;
alter table public.player_insyts add constraint player_insyts_matched_by_check check (matched_by in ('name', 'admin'));

-- ============================================================================
-- 5. post_metric_checks: one set of counts per post per run (S6-AC1, S5-AC3)
-- ============================================================================
create table if not exists public.post_metric_checks (
  id         uuid primary key default gen_random_uuid(),
  post_id    uuid not null references public.player_posts (id) on delete cascade,
  -- the search id, or a worker run's id
  run_id     uuid not null,
  search_id  uuid references public.social_searches (id) on delete set null,
  checked_at timestamptz not null default now(),
  views      bigint,
  likes      bigint,
  comments   bigint,
  shares     bigint,
  saves      bigint,
  source     text not null
);

alter table public.post_metric_checks drop constraint if exists post_metric_checks_post_run_key;
alter table public.post_metric_checks add constraint post_metric_checks_post_run_key unique (post_id, run_id);
alter table public.post_metric_checks drop constraint if exists post_metric_checks_numbers_check;
alter table public.post_metric_checks add constraint post_metric_checks_numbers_check check (
  views >= 0 and likes >= 0 and comments >= 0 and shares >= 0 and saves >= 0);
alter table public.post_metric_checks drop constraint if exists post_metric_checks_source_check;
alter table public.post_metric_checks add constraint post_metric_checks_source_check check (source in ('api', 'search_text'));
create index if not exists post_metric_checks_post_idx on public.post_metric_checks (post_id, checked_at desc);

-- ============================================================================
-- 6. account_metric_checks (S6-AC2, written by G)
-- ============================================================================
create table if not exists public.account_metric_checks (
  id               uuid primary key default gen_random_uuid(),
  identifier_kind  text not null,
  identifier_value text not null,
  run_id           uuid not null,
  checked_at       timestamptz not null default now(),
  followers        bigint,
  posts_count      bigint,
  source           text not null,
  foreign key (identifier_kind, identifier_value) references public.player_identifiers (kind, value) on delete cascade on update cascade
);

alter table public.account_metric_checks drop constraint if exists account_metric_checks_run_key;
alter table public.account_metric_checks add constraint account_metric_checks_run_key unique (identifier_kind, identifier_value, run_id);
alter table public.account_metric_checks drop constraint if exists account_metric_checks_numbers_check;
alter table public.account_metric_checks add constraint account_metric_checks_numbers_check check (followers >= 0 and posts_count >= 0);
alter table public.account_metric_checks drop constraint if exists account_metric_checks_source_check;
alter table public.account_metric_checks add constraint account_metric_checks_source_check check (source in ('api', 'search_text'));
create index if not exists account_metric_checks_checked_idx on public.account_metric_checks (identifier_kind, identifier_value, checked_at desc);

-- ============================================================================
-- 7. player_social_monthly (S6-AC3, written by G)
-- ============================================================================
create table if not exists public.player_social_monthly (
  player_id     uuid not null references public.players (id) on delete cascade,
  month         date not null,
  platform      text not null,
  posts         integer not null default 0,
  views         bigint,
  likes         bigint,
  comments      bigint,
  shares        bigint,
  followers_end bigint,
  updated_at    timestamptz not null default now(),
  primary key (player_id, month, platform)
);

alter table public.player_social_monthly drop constraint if exists player_social_monthly_month_check;
alter table public.player_social_monthly add constraint player_social_monthly_month_check check (extract(day from month) = 1);
alter table public.player_social_monthly drop constraint if exists player_social_monthly_platform_check;
alter table public.player_social_monthly add constraint player_social_monthly_platform_check
  check (platform in ('youtube', 'x', 'instagram', 'bluesky', 'linkedin', 'web'));
alter table public.player_social_monthly drop constraint if exists player_social_monthly_numbers_check;
alter table public.player_social_monthly add constraint player_social_monthly_numbers_check check (
  posts >= 0 and views >= 0 and likes >= 0 and comments >= 0 and shares >= 0 and followers_end >= 0);

-- ============================================================================
-- 8. Access (R3)
-- ============================================================================
alter table public.player_posts enable row level security;
alter table public.player_post_links enable row level security;
alter table public.player_identifier_candidates enable row level security;
alter table public.player_insyts enable row level security;
alter table public.post_metric_checks enable row level security;
alter table public.account_metric_checks enable row level security;
alter table public.player_social_monthly enable row level security;
revoke all on table public.player_posts, public.player_post_links, public.player_identifier_candidates,
  public.player_insyts, public.post_metric_checks, public.account_metric_checks, public.player_social_monthly
  from anon, authenticated;
