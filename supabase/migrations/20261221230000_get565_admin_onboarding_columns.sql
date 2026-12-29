-- GET-565 (admin follow-up, Lukas 2026-12-21): every onboarding answer is visible in the
-- admin Users table. Appends to admin_user_crm_v, keeping every existing column in place:
--   acquisition_detail          the step-1 follow-up ("Who was it?" / "Who sent it?" / …)
--   pref_provide_content_types  step 2 "I can provide" content types
--   about_roles / about_employer / about_years_experience / about_organization  step 3
-- View-only: no table or data changes.

create or replace view public.admin_user_crm_v as
 select u.auth_user_id,
    u.email,
    u.display_name,
    u.username,
    u.roles,
    u.location,
    u.created_at,
    u.last_logged_in_at,
        case
            when u.is_creator then 'Insyter'::text
            else 'Reader'::text
        end as user_type,
    p.sports as pref_sports,
    p.content_types as pref_content_types,
    p.interests as pref_interests,
    p.intent as pref_intent,
    p.interest_note as pref_interest_note,
    (coalesce(( select count(distinct a.day) as count
           from user_activity_days a
          where ((a.user_id = u.auth_user_id) and (a.day >= (((now() at time zone 'utc'::text))::date - 29)))), (0)::bigint))::integer as active_days_30d,
    coalesce(c.organization, nullif(btrim((u.organization)::text), ''::text)) as organization,
        case
            when (c.organization is not null) then 'crm'::text
            when (nullif(btrim((u.organization)::text), ''::text) is not null) then 'user'::text
            else null::text
        end as organization_source,
    nullif(btrim((u.organization)::text), ''::text) as profile_organization,
    u.creator_terms_accepted_at as agreement_accepted_at,
    u.agreement_version,
    (( select count(*) as count
           from admin_user_notes n
          where (n.user_id = u.auth_user_id)))::integer as notes_count,
    ln.body as latest_note,
    ln.author_name as latest_note_author,
    ln.created_at as latest_note_at,
    ( select string_agg(n.body, ' '::text) as string_agg
           from admin_user_notes n
          where (n.user_id = u.auth_user_id)) as notes_search,
    d.club_name as derived_club,
    d.league_name as derived_league,
    d.league_tier as derived_league_tier,
    d.country as derived_country,
    d.derived_interests,
    d.confidence as derived_confidence,
    d.computed_at as derived_computed_at,
    d.role as derived_role,
    d.organization_name as derived_organization,
    d.is_agent as derived_is_agent,
    u.deleted_at,                                                         -- GET-520
    ( select case
               when a.completed_at is not null then null
               when a.auth_error is not null then 'auth_failed'
               when a.db_done_at is not null then 'incomplete'
               else null
             end
        from user_deletion_audit a
       where a.user_id = u.auth_user_id ) as deletion_status,              -- GET-520
    ua.acquisition_source,                                                -- GET-565
        case ua.acquisition_source
            when 'friend' then 'A friend or someone they know'
            when 'link' then 'A link someone sent'
            when 'linkedin' then 'LinkedIn'
            when 'reddit' then 'Reddit'
            when 'social' then 'Instagram or X'
            when 'community' then 'A community or group'
            when 'search' then 'Google or search'
            when 'ai' then 'ChatGPT, Claude or another AI'
            when 'newsletter' then 'Newsletter, podcast or YouTube'
            when 'event' then 'An event or club'
            when 'press' then 'Press or an article'
            when 'other' then 'Something else'
            when 'declined' then 'Didn''t want to say'
            else 'Not answered yet'                                       -- no row or legacy 'skipped'
        end as acquisition_label,                                         -- GET-565
    coalesce(m.market_sports, '{}'::text[]) as market_sports,             -- GET-565
    coalesce(m.market_countries, '{}'::text[]) as market_countries,       -- GET-565
    coalesce(m.market_leagues, '{}'::text[]) as market_leagues,           -- GET-565
    coalesce(m.market_tiers, '{}'::smallint[]) as market_tiers,           -- GET-565
    coalesce(m.market_sides, '{}'::text[]) as market_sides,               -- GET-565
    m.markets_label,                                                      -- GET-565
    ua.acquisition_detail,                                                -- GET-565 admin: "Who was it?" etc.
    coalesce(p.provide_content_types, '{}'::text[]) as pref_provide_content_types, -- GET-565 admin
    coalesce(pd.roles, '{}'::text[]) as about_roles,                      -- GET-565 admin: "I'm a"
    pd.employer as about_employer,                                        -- GET-565 admin: "I work for"
    pd.years_experience as about_years_experience,                        -- GET-565 admin
    pd.organization as about_organization                                 -- GET-565 admin: "Club or organisation"
   from ((((((users u
     left join user_content_preferences p on ((p.user_id = u.auth_user_id)))
     left join admin_user_crm c on ((c.user_id = u.auth_user_id)))
     left join crm_derived_attributes d on ((d.user_id = u.auth_user_id)))
     left join user_acquisition ua on ((ua.user_id = u.auth_user_id)))
     left join user_profile_details pd on ((pd.user_id = u.auth_user_id)))
     left join lateral ( select n.body,
            n.author_name,
            n.created_at
           from admin_user_notes n
          where (n.user_id = u.auth_user_id)
          order by n.created_at desc, n.id desc
         limit 1) ln on (true))
     left join lateral ( select
            array_agg(distinct um.sport) filter (where um.sport is not null) as market_sports,
            ( select array_agg(distinct ctry)
                from user_markets um2, unnest(um2.countries) as ctry
               where um2.user_id = u.auth_user_id ) as market_countries,
            array_agg(distinct um.league) filter (where um.league is not null) as market_leagues,
            array_agg(distinct um.league_tier) filter (where um.league_tier is not null) as market_tiers,
            array_agg(distinct um.side) as market_sides,
            -- "Germany · Regionalliga Bayern (4) · provides"; pairs joined with "; "
            string_agg(
              coalesce(um.region, 'Any region')
                || ' · ' || coalesce(um.league || coalesce(' (' || um.league_tier || ')', ''), 'All leagues')
                || ' · ' || case um.side when 'provide' then 'provides' else 'reads' end,
              '; ' order by um.side desc, um.created_at, um.id) as markets_label
           from user_markets um
          where (um.user_id = u.auth_user_id)) m on (true);

-- The CRM view stays service-role only (GET-454 decision); re-assert after the replace.
-- The CRM view stays service-role only (GET-454 decision); re-assert after the replace.
revoke all on public.admin_user_crm_v from anon, authenticated;
