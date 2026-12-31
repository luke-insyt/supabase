-- GET-573 — "Searchable facts admin" (role `fact-admin`, Admin → Users). Together with `admin` it grants managing
-- every insyt's searchable facts and the Admin → Insyt facts page; admin + `fact-extraction` alone no longer does
-- (the gate is in the RN server, data/insyt-facts.ts isFactAdmin). Roles are free text in public.users.roles, so
-- this is a data step only: switch it on for Lukas, idempotently.
update public.users
set roles = array_append(coalesce(roles, '{}'::text[]), 'fact-admin')
where lower(email) = 'lukas.lampe@ll-endeavors.com'
  and not ('fact-admin' = any (coalesce(roles, '{}'::text[])));
