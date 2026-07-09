-- Fix knockout bracket auto-advancement.
--
-- `sync_knockout_fixtures()` fills each empty knockout slot with its teams,
-- kickoff time and provider_event_id from TheSportsDB's eventsday feed, keyed on
-- the event's `intRound`. The original mapping assumed the round code equalled
-- the number of teams ('32','16','8','4'), but TheSportsDB only does that for the
-- early rounds. From the quarter-finals on it uses special codes:
--   125 = Quarter-Final, 150 = Semi-Final, 160 = Playoff (3rd place), 200 = Final.
-- So R32/R16 advanced fine while the quarter-finals (and everything after) never
-- matched, leaving today's fixtures stuck as TBD and hidden from predictions.
--
-- This also extends coverage to the third-place play-off and the final, which the
-- previous version never populated. Assigning teams here (together with the
-- provider_event_id) is the only safe path: setting teams without a
-- provider_event_id makes `sync_matches_from_api()` guess the event by team name,
-- which can bind the wrong fixture.
create or replace function public.sync_knockout_fixtures()
 returns integer
 language plpgsql
 security definer
 set search_path to 'public', 'extensions'
as $function$
declare
  v_assigned integer := 0;
begin
  perform extensions.http_set_curlopt('CURLOPT_TIMEOUT_MS', '8000');

  with dates as (
    select to_char(d, 'YYYY-MM-DD') as d
    from generate_series(current_date, current_date + interval '12 days', interval '1 day') g(d)
  ),
  probe as (
    select (extensions.http_get(
      'https://www.thesportsdb.com/api/v1/json/3/eventsday.php?d=' || d || '&l=4429'
    )).content::jsonb as resp
    from dates
  ),
  api as (
    select
      e->>'idEvent' as event_id,
      nullif(e->>'strTimestamp','')::timestamptz as ts,
      (case e->>'intRound'
         when '32'  then 'round_of_32'
         when '16'  then 'round_of_16'
         when '8'   then 'quarter_final'
         when '125' then 'quarter_final'
         when '4'   then 'semi_final'
         when '150' then 'semi_final'
         when '160' then 'third_place'
         when '2'   then 'final'
         when '200' then 'final'
       end)::match_stage as stage,
      th.id as home_id,
      ta.id as away_id
    from probe, jsonb_array_elements(probe.resp->'events') e
    join public.teams th on coalesce(th.api_name, th.name) = e->>'strHomeTeam'
    join public.teams ta on coalesce(ta.api_name, ta.name) = e->>'strAwayTeam'
    where jsonb_typeof(probe.resp->'events') = 'array'
      and e->>'intRound' in ('32','16','8','125','4','150','160','2','200')
      and nullif(e->>'strTimestamp','') is not null
  ),
  api_ranked as (
    select a.*, row_number() over (partition by a.stage order by a.ts) as rn
    from api a
    where not exists (
      select 1 from public.matches m where m.provider_event_id = a.event_id
    )
  ),
  slots as (
    select id, stage, row_number() over (partition by stage order by start_time, id) as rn
    from public.matches
    where stage in ('round_of_32','round_of_16','quarter_final','semi_final','third_place','final')
      and home_team_id is null
      and provider_event_id is null
  ),
  pairs as (
    select s.id as match_id, a.event_id, a.ts, a.home_id, a.away_id
    from slots s
    join api_ranked a on a.stage = s.stage and a.rn = s.rn
  )
  update public.matches m
  set home_team_id      = p.home_id,
      away_team_id      = p.away_id,
      start_time        = p.ts,
      provider_event_id = p.event_id,
      status            = 'scheduled'
  from pairs p
  where m.id = p.match_id;

  get diagnostics v_assigned = row_count;
  return v_assigned;
end;
$function$;
