-- 2Raw play and view counters.
-- content_counts() gives all-time totals per piece of content, so the website can show
-- "1.2K plays" on podcasts and videos and "3.4K views" on articles.
-- It returns totals only: no visitors, sessions or other details. Needs 20261216100000_analytics.sql first.
-- Safe to run more than once.

create index if not exists events_type_item_idx on public.events (type, item);

create or replace function public.content_counts()
returns table (item text, n bigint)
language sql stable security definer set search_path = public as $$
  select e.item, count(*)
  from public.events e
  where e.type in ('podcast_play', 'video_play', 'story_open')
    and e.item is not null
    and e.item ~ '^(podcast|video|news):[A-Za-z0-9_-]{1,40}$'
  group by e.item;
$$;
revoke all on function public.content_counts() from public;
grant execute on function public.content_counts() to anon, authenticated;
