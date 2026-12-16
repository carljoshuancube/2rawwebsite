-- 2Raw video podcasts (TikTok): count plays in analytics and report the top videos.
-- The list of videos itself lives in public.settings (key 'videos'), edited in /admin.
-- Safe to run more than once. Needs 20261216100000_analytics.sql first.

alter table public.events drop constraint if exists events_type_check;
alter table public.events add constraint events_type_check check (type in (
  'page_view', 'section', 'story_open', 'podcast_play', 'radio_play', 'listen', 'game_start', 'game_end',
  'share', 'whatsapp', 'plan_click', 'plan_request', 'signup', 'login', 'install', 'notify_on', 'video_play'));

create or replace function public.admin_video_stats(p_days integer default 7)
returns table (item text, title text, plays bigint, viewers bigint)
language sql stable security definer set search_path = public as $$
  select e.item, max(e.title), count(*), count(distinct e.visitor)
  from public.events e
  where public.is_admin() and e.type = 'video_play'
    and e.at >= now() - make_interval(days => least(greatest(coalesce(p_days, 7), 1), 365))
  group by e.item order by 3 desc limit 10;
$$;
revoke all on function public.admin_video_stats(integer) from public;
grant execute on function public.admin_video_stats(integer) to authenticated;
