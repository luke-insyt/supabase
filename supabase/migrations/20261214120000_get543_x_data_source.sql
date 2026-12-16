-- GET-543: X (the X API v2) as a typed data source for the player search.
-- An area version may now list a data source of type 'x' (sources/x.ts in getinsyts-native).
-- X facts stay web evidence (origin 'web'): nothing from X is written to player_facts, so its
-- source_kind check is unchanged. Post text and profiles only go into the trace files.

alter table public.social_search_area_data_sources drop constraint if exists social_search_area_data_sources_type_check;
alter table public.social_search_area_data_sources
  add constraint social_search_area_data_sources_type_check
  check (type in ('wikidata', 'api-football', 'sportmonks', 'fupa', 'transfermarkt', 'x'));
