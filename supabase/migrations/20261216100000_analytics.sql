-- 2Raw website analytics: first-party, stored in this project only.
-- The website adds events (no names, emails or IP addresses; a random device id instead);
-- only admins can read them, through admin_analytics().
-- Safe to run more than once.

create table if not exists public.events (
  id bigserial primary key,
  at timestamptz not null default now(),
  visitor text not null check (visitor ~ '^[a-z0-9]{8,32}$'),
  session text not null check (session ~ '^[a-z0-9]{8,32}$'),
  user_id uuid,
  type text not null check (type in ('page_view', 'section', 'story_open', 'podcast_play', 'radio_play', 'listen', 'game_start', 'game_end',
                                      'share', 'whatsapp', 'plan_click', 'plan_request', 'signup', 'login', 'install', 'notify_on')),
  item text check (item is null or char_length(item) <= 60),
  title text check (title is null or char_length(title) <= 160),
  value integer check (value is null or value between 0 and 21600),
  device text check (device is null or device in ('mobile', 'tablet', 'desktop')),
  referrer text check (referrer is null or char_length(referrer) <= 80),
  tz text check (tz is null or char_length(tz) <= 40),
  app boolean not null default false
);
create index if not exists events_at_idx on public.events (at desc);
create index if not exists events_type_at_idx on public.events (type, at desc);

alter table public.events enable row level security;
-- Anyone can add events (the user_id, if any, must be their own); nobody can read them directly.
drop policy if exists "events add" on public.events;
create policy "events add" on public.events for insert to anon, authenticated
  with check (at > now() - interval '5 minutes' and at < now() + interval '5 minutes' and (user_id is null or user_id = auth.uid()));
drop policy if exists "events admin read" on public.events;
create policy "events admin read" on public.events for select to authenticated using (public.is_admin());
grant insert on public.events to anon, authenticated;
grant usage on sequence public.events_id_seq to anon, authenticated;

-- One report for the back end. p_days: 1, 7, 30, 90 or 365. Times are shown in Harare/Lusaka time (UTC+2).
create or replace function public.admin_analytics(p_days integer default 7)
returns json language plpgsql stable security definer set search_path = public as $$
declare
  v_days int := least(greatest(coalesce(p_days, 7), 1), 365);
  v_from timestamptz := now() - make_interval(days => v_days);
  v_prev timestamptz := now() - make_interval(days => v_days * 2);
  v_res json;
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  with e as (select * from public.events where at >= v_from),
       p as (select * from public.events where at >= v_prev and at < v_from),
       days as (select generate_series((v_from at time zone 'Africa/Harare')::date, (now() at time zone 'Africa/Harare')::date, interval '1 day')::date d)
  select json_build_object(
    'days', v_days,
    'live_now', (select count(distinct visitor) from public.events where at >= now() - interval '5 minutes'),
    'totals', json_build_object(
      'visitors', (select count(distinct visitor) from e),
      'sessions', (select count(distinct session) from e),
      'page_views', (select count(*) from e where type in ('page_view', 'section')),
      'listen_seconds', (select coalesce(sum(value), 0) from e where type = 'listen'),
      'avg_session_seconds', (select coalesce(round(avg(s)), 0) from (select extract(epoch from max(at) - min(at)) s from e group by session) x),
      'signups', (select count(*) from e where type = 'signup'),
      'plan_requests', (select count(*) from e where type = 'plan_request'),
      'games', (select count(*) from e where type = 'game_start'),
      'shares', (select count(*) from e where type in ('share', 'whatsapp')),
      'installs', (select count(*) from e where type = 'install'),
      'app_visitors', (select count(distinct visitor) from e where app)),
    'previous', json_build_object(
      'visitors', (select count(distinct visitor) from p),
      'listen_seconds', (select coalesce(sum(value), 0) from p where type = 'listen'),
      'page_views', (select count(*) from p where type in ('page_view', 'section')),
      'signups', (select count(*) from p where type = 'signup')),
    'daily', (select coalesce(json_agg(json_build_object('d', d, 'visitors', coalesce(v, 0), 'listen', coalesce(l, 0)) order by d), '[]')
              from days left join (select (at at time zone 'Africa/Harare')::date dd, count(distinct visitor) v, sum(value) filter (where type = 'listen') l from e group by 1) x on x.dd = days.d),
    'hours', (select coalesce(json_agg(json_build_object('h', h, 'listen', coalesce(l, 0)) order by h), '[]')
              from generate_series(0, 23) h left join (select extract(hour from at at time zone 'Africa/Harare')::int hh, sum(value) l from e where type = 'listen' group by 1) x on x.hh = h),
    'sections', (select coalesce(json_agg(json_build_object('k', item, 'n', n) order by n desc), '[]') from (select item, count(*) n from e where type = 'section' and item is not null group by item) x),
    'stories', (select coalesce(json_agg(json_build_object('k', item, 't', t, 'n', n, 'listen', l) order by n desc), '[]') from (
                 select item, max(title) t, count(*) filter (where type = 'story_open') n, coalesce(sum(value) filter (where type = 'listen'), 0) l
                 from e where (type = 'story_open') or (type = 'listen' and item like 'news:%') group by item having count(*) filter (where type = 'story_open') > 0 order by 3 desc limit 10) x),
    'podcasts', (select coalesce(json_agg(json_build_object('k', item, 't', t, 'n', n, 'listen', l) order by l desc, n desc), '[]') from (
                 select replace(item, 'podcast:', '') item, max(title) t, count(*) filter (where type = 'podcast_play') n, coalesce(sum(value) filter (where type = 'listen'), 0) l
                 from e where type = 'podcast_play' or (type = 'listen' and item like 'podcast:%') group by replace(item, 'podcast:', '') order by 4 desc, 3 desc limit 10) x),
    'listen_split', (select coalesce(json_agg(json_build_object('k', k, 'seconds', s) order by s desc), '[]') from (select split_part(item, ':', 1) k, sum(value) s from e where type = 'listen' group by 1) x),
    'devices', (select coalesce(json_agg(json_build_object('k', device, 'n', n) order by n desc), '[]') from (select coalesce(device, 'desktop') device, count(distinct visitor) n from e group by 1) x),
    'referrers', (select coalesce(json_agg(json_build_object('k', referrer, 'n', n) order by n desc), '[]') from (select referrer, count(distinct visitor) n from e where type = 'page_view' and referrer is not null group by 1 order by 2 desc limit 8) x),
    'places', (select coalesce(json_agg(json_build_object('k', tz, 'n', n) order by n desc), '[]') from (select tz, count(distinct visitor) n from e where tz is not null group by 1 order by 2 desc limit 8) x),
    'plans', (select coalesce(json_agg(json_build_object('k', item, 'clicks', c, 'requests', r) order by c desc), '[]') from (select item, count(*) filter (where type = 'plan_click') c, count(*) filter (where type = 'plan_request') r from e where type in ('plan_click', 'plan_request') group by item) x),
    'game', json_build_object('plays', (select count(*) from e where type = 'game_start'), 'players', (select count(distinct visitor) from e where type = 'game_start'),
                              'avg_score', (select coalesce(round(avg(value)), 0) from e where type = 'game_end'), 'top_score', (select coalesce(max(value), 0) from e where type = 'game_end'),
                              'boss', (select count(*) from e where type = 'game_end' and item = 'boss')),
    'shares', (select coalesce(json_agg(json_build_object('k', type, 'n', n)), '[]') from (select type, count(*) n from e where type in ('share', 'whatsapp') group by type) x)
  ) into v_res;
  return v_res;
end; $$;

revoke all on function public.admin_analytics(integer) from public;
grant execute on function public.admin_analytics(integer) to authenticated;
