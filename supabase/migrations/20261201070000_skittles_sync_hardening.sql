-- Skittles sync hardening (2026-12-01) — additive, no data wipe.
-- Incident 30 Nov 2026: a phone's offline queue stuck behind a media upload for a card
-- that was not (or no longer) in match_cards. skittles_upsert_media raised 42501 → HTTP 401,
-- the scorer's flush loop stops on the first error, so every later card upsert on that
-- phone never left it (118 × 401 in API logs, 08:04–23:39).
--
-- Changes:
--  1. skittles_sync_log: audit of every RPC outcome (no PINs, no payloads).
--  2. skittles_upsert_media: card missing / not ours / bad kind → 200 {ok:false, skipped}
--     instead of raising, so a stale media job can never block a phone's queue again.
--  3. skittles_upsert_card: idempotent on card_key; refuses quick/try-out keys or payloads
--     server-side (200 {ok:false, skipped:'quick'}, nothing stored); clear error codes.
--  4. skittles_league_cards: also exclude card_key 'tryout-…' (was only checked on payload.key).
--  5. skittles_sync_report(): admin-only view of last N hours (not granted to anon).
-- PIN failures still raise (client shows the setup banner). Tables stay deny-all.

create table if not exists public.skittles_sync_log (
  id bigserial primary key,
  ts timestamptz not null default now(),
  fn text not null,
  card_key text,
  team_key text,
  revision bigint,
  ok boolean not null,
  outcome text,              -- 'upserted' | 'skipped:<reason>' | 'deleted' | ...
  payload_bytes int
);
create index if not exists skittles_sync_log_ts_idx on public.skittles_sync_log (ts desc);
create index if not exists skittles_sync_log_card_idx on public.skittles_sync_log (card_key, ts desc);
alter table public.skittles_sync_log enable row level security;
drop policy if exists skittles_sync_log_deny_all on public.skittles_sync_log;
create policy skittles_sync_log_deny_all on public.skittles_sync_log for all using (false) with check (false);
revoke all on public.skittles_sync_log from anon, authenticated;

-- ---------------------------------------------------------------------------
create or replace function public.skittles_upsert_card(
  p_team_key text,
  p_pin text,
  p_card_key text,
  p_home_team_key text,
  p_away_team_key text,
  p_payload jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  row public.match_cards;
  v_bytes int := octet_length(coalesce(p_payload::text, ''));
begin
  if not public.skittles_verify_pin(p_team_key, p_pin) then
    raise exception 'invalid team or PIN' using errcode = '42501';
  end if;

  if coalesce(p_card_key, '') = '' or p_payload is null then
    raise exception 'skittles: card_key and payload are required' using errcode = '22023';
  end if;

  -- Quick Match / Quick game try-out must never be stored, whatever an old app build sends.
  if p_card_key ~* '^(qm-|quick-|tg-|tryout-)'
     or coalesce(p_payload->>'quick', 'false') in ('true', '1')
     or coalesce(p_payload->>'tryout', 'false') in ('true', '1') then
    insert into public.skittles_sync_log (fn, card_key, team_key, ok, outcome, payload_bytes)
    values ('upsert_card', p_card_key, p_team_key, true, 'skipped:quick', v_bytes);
    return jsonb_build_object('ok', false, 'skipped', 'quick', 'card_key', p_card_key);
  end if;

  if p_team_key is distinct from p_home_team_key
     and p_team_key is distinct from p_away_team_key then
    raise exception 'skittles: team % is not home or away on card %', p_team_key, p_card_key
      using errcode = 'P0001', hint = 'not_participant';
  end if;

  insert into public.match_cards as mc (
    card_key, home_team_key, away_team_key, payload, updated_at, updated_by_team, revision
  ) values (
    p_card_key, p_home_team_key, p_away_team_key, p_payload, now(), p_team_key, 1
  )
  on conflict (card_key) do update set
    home_team_key = excluded.home_team_key,
    away_team_key = excluded.away_team_key,
    payload = excluded.payload,
    updated_at = now(),
    updated_by_team = excluded.updated_by_team,
    revision = mc.revision + 1
  where mc.home_team_key = p_team_key or mc.away_team_key = p_team_key
  returning * into row;

  if row.card_key is null then
    raise exception 'skittles: card % belongs to other teams', p_card_key
      using errcode = 'P0001', hint = 'denied';
  end if;

  insert into public.skittles_sync_log (fn, card_key, team_key, revision, ok, outcome, payload_bytes)
  values ('upsert_card', row.card_key, p_team_key, row.revision, true, 'upserted', v_bytes);

  return jsonb_build_object(
    'ok', true,
    'card_key', row.card_key,
    'updated_at', row.updated_at,
    'revision', row.revision
  );
end;
$$;

-- ---------------------------------------------------------------------------
create or replace function public.skittles_upsert_media(
  p_team_key text,
  p_pin text,
  p_card_key text,
  p_kind text,
  p_content_type text,
  p_data_base64 text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  ok boolean;
  v_reason text;
begin
  if not public.skittles_verify_pin(p_team_key, p_pin) then
    raise exception 'invalid team or PIN' using errcode = '42501';
  end if;

  if p_card_key ~* '^(qm-|quick-|tg-|tryout-)' then
    v_reason := 'quick';
  elsif p_kind is null or p_kind not in ('photo', 'sig_home', 'sig_away') then
    v_reason := 'bad_kind';
  else
    select exists (
      select 1 from public.match_cards c
      where c.card_key = p_card_key
        and (c.home_team_key = p_team_key or c.away_team_key = p_team_key)
    ) into ok;
    if not ok then v_reason := 'card_not_found'; end if;
  end if;

  if v_reason is not null then
    -- Never raise here: a stale media job must not block the phone's queue.
    insert into public.skittles_sync_log (fn, card_key, team_key, ok, outcome, payload_bytes)
    values ('upsert_media', p_card_key, p_team_key, false, 'skipped:' || v_reason,
            octet_length(coalesce(p_data_base64, '')));
    return jsonb_build_object('ok', false, 'skipped', v_reason, 'card_key', p_card_key, 'kind', p_kind);
  end if;

  insert into public.card_media (card_key, kind, content_type, data, updated_at)
  values (
    p_card_key,
    p_kind,
    coalesce(nullif(p_content_type, ''), 'application/octet-stream'),
    decode(p_data_base64, 'base64'),
    now()
  )
  on conflict (card_key, kind) do update set
    content_type = excluded.content_type,
    data = excluded.data,
    updated_at = now();

  insert into public.skittles_sync_log (fn, card_key, team_key, ok, outcome, payload_bytes)
  values ('upsert_media', p_card_key, p_team_key, true, 'stored:' || p_kind,
          octet_length(coalesce(p_data_base64, '')));

  return jsonb_build_object('ok', true, 'card_key', p_card_key, 'kind', p_kind);
end;
$$;

-- ---------------------------------------------------------------------------
create or replace function public.skittles_delete_card(
  p_team_key text,
  p_pin text,
  p_card_key text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  deleted_key text;
begin
  if not public.skittles_verify_pin(p_team_key, p_pin) then
    raise exception 'invalid team or PIN' using errcode = '42501';
  end if;

  delete from public.match_cards c
  where c.card_key = p_card_key
    and (c.home_team_key = p_team_key or c.away_team_key = p_team_key)
  returning c.card_key into deleted_key;

  insert into public.skittles_sync_log (fn, card_key, team_key, ok, outcome)
  values ('delete_card', p_card_key, p_team_key, true,
          case when deleted_key is null then 'already_gone' else 'deleted' end);

  return jsonb_build_object('card_key', p_card_key, 'deleted', deleted_key is not null);
end;
$$;

revoke all on function public.skittles_upsert_card(text, text, text, text, text, jsonb) from public;
revoke all on function public.skittles_upsert_media(text, text, text, text, text, text) from public;
revoke all on function public.skittles_delete_card(text, text, text) from public;
grant execute on function public.skittles_upsert_card(text, text, text, text, text, jsonb) to anon, authenticated;
grant execute on function public.skittles_upsert_media(text, text, text, text, text, text) to anon, authenticated;
grant execute on function public.skittles_delete_card(text, text, text) to anon, authenticated;

-- ---------------------------------------------------------------------------
-- Admin-only report (SQL editor). Not granted to anon/authenticated.
create or replace function public.skittles_sync_report(p_hours int default 24)
returns table (
  ts timestamptz, fn text, card_key text, team_key text, revision bigint,
  ok boolean, outcome text, payload_bytes int
)
language sql
stable
security definer
set search_path = public
as $$
  select l.ts, l.fn, l.card_key, l.team_key, l.revision, l.ok, l.outcome, l.payload_bytes
  from public.skittles_sync_log l
  where l.ts > now() - make_interval(hours => greatest(p_hours, 1))
  order by l.ts desc;
$$;
revoke all on function public.skittles_sync_report(int) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 4. League read: also drop card_key 'tryout-…' (unchanged otherwise).
create or replace function public.skittles_league_cards()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  with base as (
    select
      c.card_key,
      c.updated_at,
      c.payload,
      coalesce(
        case when c.payload->>'div' ~ '^[0-2]$' then (c.payload->>'div')::int end,
        case when c.card_key ~ '^[0-2]-[0-9]+-[0-9]+$' then split_part(c.card_key, '-', 1)::int end
      ) as div_index,
      coalesce(
        case when c.payload->>'week' ~ '^[0-9]+$' then (c.payload->>'week')::int end,
        case when c.card_key ~ '^[0-2]-[0-9]+-[0-9]+$' then split_part(c.card_key, '-', 2)::int end
      ) as week,
      coalesce(
        case when coalesce(c.payload->>'mi', c.payload->>'matchIndex') ~ '^[0-9]+$'
          then coalesce(c.payload->>'mi', c.payload->>'matchIndex')::int end,
        case when c.card_key ~ '^[0-2]-[0-9]+-[0-9]+$' then split_part(c.card_key, '-', 3)::int end
      ) as match_index,
      coalesce(
        case when coalesce(c.payload->>'home', c.payload->>'homeNum') ~ '^[0-9]+$'
          then coalesce(c.payload->>'home', c.payload->>'homeNum')::int end,
        case when split_part(c.home_team_key, '-', 2) ~ '^[0-9]+$'
          then split_part(c.home_team_key, '-', 2)::int end
      ) as home_num,
      coalesce(
        case when coalesce(c.payload->>'away', c.payload->>'awayNum') ~ '^[0-9]+$'
          then coalesce(c.payload->>'away', c.payload->>'awayNum')::int end,
        case when split_part(c.away_team_key, '-', 2) ~ '^[0-9]+$'
          then split_part(c.away_team_key, '-', 2)::int end
      ) as away_num,
      case
        when jsonb_typeof(c.payload->'players'->'home') = 'array' then c.payload->'players'->'home'
        else '[]'::jsonb
      end as home_players,
      case
        when jsonb_typeof(c.payload->'players'->'away') = 'array' then c.payload->'players'->'away'
        else '[]'::jsonb
      end as away_players
    from public.match_cards c
    where coalesce(c.payload->>'quick', 'false') not in ('true', '1')
      and coalesce(c.payload->>'tryout', 'false') not in ('true', '1')
      and c.card_key !~* '^(qm-|quick-|tg-|tryout-)'
      and coalesce(c.payload->>'key', '') !~ '^(qm-|quick-|tg-|tryout-)'
      and coalesce(nullif(c.payload->>'format', ''), 'league') = 'league'
  ),
  scored as (
    select b.*
    from base b
    where b.div_index is not null
      and b.week is not null
      and b.match_index is not null
      and b.home_num is not null
      and b.away_num is not null
      and exists (
        select 1
        from jsonb_array_elements(b.home_players || b.away_players) as p(player)
        cross join lateral jsonb_array_elements(coalesce(p.player->'boxes', '[]'::jsonb)) as box(value)
        where jsonb_typeof(box.value) = 'number'
      )
  )
  select coalesce(jsonb_agg(to_jsonb(card) order by card."divIndex", card.week, card."matchIndex"), '[]'::jsonb)
  from (
    select
      s.card_key as id,
      s.div_index as "divIndex",
      s.week,
      s.match_index as "matchIndex",
      s.home_num as "homeNum",
      s.away_num as "awayNum",
      'league'::text as format,
      false as quick,
      to_char(s.updated_at at time zone 'Europe/London', 'YYYY-MM-DD') as "savedAt",
      home.players as "homePlayers",
      away.players as "awayPlayers",
      home.total as "homeTotal",
      away.total as "awayTotal"
    from scored s
    cross join lateral (
      select
        coalesce(jsonb_agg(jsonb_build_object('name', named.name, 'pins', named.pins) order by named.ord), '[]'::jsonb) as players,
        coalesce(sum(named.pins), 0)::int as total
      from (
        select
          t.ord,
          trim(t.player->>'name') as name,
          (
            select coalesce(sum((box.value #>> '{}')::numeric), 0)::int
            from jsonb_array_elements(coalesce(t.player->'boxes', '[]'::jsonb)) as box(value)
            where jsonb_typeof(box.value) = 'number'
          ) as pins
        from jsonb_array_elements(s.home_players) with ordinality as t(player, ord)
        where coalesce(trim(t.player->>'name'), '') <> ''
      ) named
    ) home
    cross join lateral (
      select
        coalesce(jsonb_agg(jsonb_build_object('name', named.name, 'pins', named.pins) order by named.ord), '[]'::jsonb) as players,
        coalesce(sum(named.pins), 0)::int as total
      from (
        select
          t.ord,
          trim(t.player->>'name') as name,
          (
            select coalesce(sum((box.value #>> '{}')::numeric), 0)::int
            from jsonb_array_elements(coalesce(t.player->'boxes', '[]'::jsonb)) as box(value)
            where jsonb_typeof(box.value) = 'number'
          ) as pins
        from jsonb_array_elements(s.away_players) with ordinality as t(player, ord)
        where coalesce(trim(t.player->>'name'), '') <> ''
      ) named
    ) away
  ) card;
$$;

revoke all on function public.skittles_league_cards() from public;
grant execute on function public.skittles_league_cards() to anon, authenticated;
