-- 2Raw listener accounts: registration, loyalty points, listening history, Note Invaders scores.
-- Points are worked out here on the server, so they can't be typed in from a phone.
-- Safe to run more than once. Needs 20261214160000_2raw_backend.sql first.
--
-- HOW LISTENERS EARN POINTS
--   Welcome bonus ............. 100 points when the account is created
--   Daily check-in ............   5 points for the first visit each day
--   Listening (radio, podcasts, news voice-overs), per play heard for at least 1 minute:
--     10 points, plus 1 point for every extra full minute, up to 60 points a play
--     +20 bonus for finishing a podcast episode (90% heard)
--     Raw Plus subscribers earn 2x, Raw VIP 3x
--     Daily listening cap: 400 points (x2 Raw Plus, x3 Raw VIP)
--   Note Invaders, per game:
--     1 point per 100 score (up to 30), +25 for beating the sponsor mothership,
--     +20 for a new personal best of 500 or more. Daily game cap: 150 points.
--   Points added by 2Raw in /admin (events, offers, competitions) count too.
--
-- CARD TIERS (by lifetime points)
--   Bronze 0 · Silver 1,000 · Gold 5,000 · Platinum 15,000 · Raw Legend 40,000

-- ---------- tables ----------
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  display_name text not null check (char_length(display_name) between 1 and 40),
  city text check (city is null or char_length(city) <= 40),
  member_code text references public.members(code) on delete set null,
  card_no text not null unique,
  last_checkin date,
  created_at timestamptz not null default now()
);

create table if not exists public.plays (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  kind text not null check (kind in ('radio', 'podcast', 'news')),
  item text not null check (char_length(item) <= 60),
  title text not null check (char_length(title) <= 160),
  seconds integer not null check (seconds between 0 and 21600),
  completed boolean not null default false,
  points integer not null default 0,
  started_at timestamptz not null,
  created_at timestamptz not null default now()
);
create index if not exists plays_user_idx on public.plays (user_id, created_at desc);

create table if not exists public.games (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  score integer not null check (score >= 0),
  boss_beaten boolean not null default false,
  points integer not null default 0,
  started_at timestamptz not null,
  created_at timestamptz not null default now()
);
create index if not exists games_user_idx on public.games (user_id, score desc);

create table if not exists public.points_ledger (
  id bigserial primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  delta integer not null,
  reason text not null check (reason in ('welcome', 'checkin', 'listen', 'game', 'admin')),
  note text check (note is null or char_length(note) <= 160),
  created_at timestamptz not null default now()
);
create index if not exists ledger_user_idx on public.points_ledger (user_id, created_at desc);

alter table public.profiles enable row level security;
alter table public.plays enable row level security;
alter table public.games enable row level security;
alter table public.points_ledger enable row level security;

-- Listeners read only their own rows; admins read everything. All writes go through the functions below.
drop policy if exists "profiles own" on public.profiles;
create policy "profiles own" on public.profiles for select to authenticated using (id = auth.uid() or public.is_admin());
drop policy if exists "plays own" on public.plays;
create policy "plays own" on public.plays for select to authenticated using (user_id = auth.uid() or public.is_admin());
drop policy if exists "games own" on public.games;
create policy "games own" on public.games for select to authenticated using (user_id = auth.uid() or public.is_admin());
drop policy if exists "ledger own" on public.points_ledger;
create policy "ledger own" on public.points_ledger for select to authenticated using (user_id = auth.uid() or public.is_admin());
revoke insert, update, delete on public.profiles, public.plays, public.games, public.points_ledger from anon, authenticated;
grant select on public.profiles, public.plays, public.games, public.points_ledger to authenticated;

-- ---------- new account: profile, card number, welcome bonus, auto-link to a subscriber with the same email ----------
create or replace function public.handle_new_listener()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_card text; v_name text; v_code text;
begin
  v_name := left(coalesce(nullif(trim(new.raw_user_meta_data ->> 'display_name'), ''), split_part(new.email, '@', 1), 'Listener'), 40);
  loop
    v_card := '2RW ' || lpad((floor(random() * 10000))::int::text, 4, '0') || ' ' || lpad((floor(random() * 10000))::int::text, 4, '0');
    exit when not exists (select 1 from public.profiles where card_no = v_card);
  end loop;
  select code into v_code from public.members where lower(email) = lower(new.email) limit 1;
  insert into public.profiles (id, display_name, member_code, card_no) values (new.id, v_name, v_code, v_card)
  on conflict (id) do nothing;
  insert into public.points_ledger (user_id, delta, reason, note) values (new.id, 100, 'welcome', 'Welcome to 2Raw');
  return new;
end; $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users for each row execute function public.handle_new_listener();

-- ---------- helpers ----------
-- 1 for no plan, 2 for the second plan (Raw Plus), 3 for the third (Raw VIP); follows plan renames made in /admin.
create or replace function public.listener_multiplier(p_user uuid)
returns integer language sql stable security definer set search_path = public as $$
  select coalesce((
    select case
      when m.plan = coalesce((select s.data -> 'plans' -> 2 ->> 'name' from public.settings s where s.key = 'tiers'), 'Raw VIP') then 3
      when m.plan = coalesce((select s.data -> 'plans' -> 1 ->> 'name' from public.settings s where s.key = 'tiers'), 'Raw Plus') then 2
      else 1 end
    from public.profiles p join public.members m on m.code = p.member_code
    where p.id = p_user and m.status = 'active'), 1);
$$;

create or replace function public.points_today(p_user uuid, p_reason text)
returns integer language sql stable security definer set search_path = public as $$
  select coalesce(sum(delta), 0)::int from public.points_ledger
  where user_id = p_user and reason = p_reason and delta > 0 and created_at >= date_trunc('day', now());
$$;

-- ---------- listening ----------
create or replace function public.log_play(p_kind text, p_item text, p_title text, p_seconds integer, p_started timestamptz, p_complete boolean default false)
returns json language plpgsql security definer set search_path = public as $$
declare
  v_user uuid := auth.uid(); v_secs int; v_base int; v_mult int; v_cap int; v_today int; v_pts int;
begin
  if v_user is null then raise exception 'Please log in to earn points'; end if;
  if p_kind not in ('radio', 'podcast', 'news') then raise exception 'Unknown play type'; end if;
  if p_started is null or p_started > now() + interval '1 minute' or p_started < now() - interval '7 hours' then
    return json_build_object('points', 0, 'reason', 'too_old');
  end if;
  -- never more time than has actually passed since the play started
  v_secs := greatest(0, least(coalesce(p_seconds, 0), floor(extract(epoch from (now() - p_started)))::int + 5, 21600));
  if v_secs < 30 then return json_build_object('points', 0, 'reason', 'too_short'); end if;
  -- the same time can't be claimed twice
  if exists (select 1 from public.plays where user_id = v_user and started_at = p_started and kind = p_kind and item = left(coalesce(p_item, ''), 60)) then
    return json_build_object('points', 0, 'reason', 'duplicate');
  end if;
  v_pts := 0;
  if v_secs >= 60 then
    v_base := least(60, 10 + (v_secs - 60) / 60) + case when p_kind = 'podcast' and p_complete then 20 else 0 end;
    v_mult := public.listener_multiplier(v_user);
    v_cap := 400 * v_mult;
    v_today := public.points_today(v_user, 'listen');
    v_pts := greatest(0, least(v_base * v_mult, v_cap - v_today));
  end if;
  insert into public.plays (user_id, kind, item, title, seconds, completed, points, started_at)
  values (v_user, p_kind, left(coalesce(p_item, ''), 60), left(coalesce(nullif(trim(p_title), ''), 'Untitled'), 160), v_secs, coalesce(p_complete, false) and p_kind = 'podcast', v_pts, p_started);
  if v_pts > 0 then
    insert into public.points_ledger (user_id, delta, reason, note) values (v_user, v_pts, 'listen', left(coalesce(p_title, ''), 160));
  end if;
  return json_build_object('points', v_pts, 'seconds', v_secs, 'reason', case when v_secs < 60 then 'under_a_minute' when v_pts = 0 then 'daily_cap' else 'ok' end);
end; $$;

-- ---------- Note Invaders ----------
create or replace function public.log_game(p_score integer, p_started timestamptz, p_boss boolean default false)
returns json language plpgsql security definer set search_path = public as $$
declare
  v_user uuid := auth.uid(); v_secs int; v_score int; v_prev int; v_pts int; v_best boolean;
begin
  if v_user is null then raise exception 'Please log in to save scores'; end if;
  if p_started is null or p_started > now() + interval '1 minute' or p_started < now() - interval '3 hours' then
    return json_build_object('points', 0, 'reason', 'too_old');
  end if;
  if exists (select 1 from public.games where user_id = v_user and started_at = p_started) then
    return json_build_object('points', 0, 'reason', 'duplicate');
  end if;
  v_secs := greatest(1, floor(extract(epoch from (now() - p_started)))::int);
  -- a score can't be higher than is possible in the time played
  v_score := greatest(0, least(coalesce(p_score, 0), v_secs * 25 + case when p_boss then 500 else 0 end));
  select coalesce(max(score), 0) into v_prev from public.games where user_id = v_user;
  v_best := v_score > v_prev and v_score >= 500;
  v_pts := least(30, v_score / 100) + case when p_boss then 25 else 0 end + case when v_best then 20 else 0 end;
  v_pts := greatest(0, least(v_pts, 150 - public.points_today(v_user, 'game')));
  insert into public.games (user_id, score, boss_beaten, points, started_at) values (v_user, v_score, coalesce(p_boss, false), v_pts, p_started);
  if v_pts > 0 then
    insert into public.points_ledger (user_id, delta, reason, note) values (v_user, v_pts, 'game', 'Note Invaders · ' || v_score);
  end if;
  return json_build_object('points', v_pts, 'score', v_score, 'best', v_best);
end; $$;

-- ---------- daily check-in ----------
create or replace function public.daily_checkin()
returns json language plpgsql security definer set search_path = public as $$
declare v_user uuid := auth.uid(); v_done int;
begin
  if v_user is null then return json_build_object('points', 0); end if;
  update public.profiles set last_checkin = current_date where id = v_user and (last_checkin is null or last_checkin < current_date);
  get diagnostics v_done = row_count;
  if v_done = 0 then return json_build_object('points', 0); end if;
  insert into public.points_ledger (user_id, delta, reason, note) values (v_user, 5, 'checkin', 'Daily check-in');
  return json_build_object('points', 5);
end; $$;

-- ---------- profile ----------
create or replace function public.update_profile(p_name text, p_city text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Please log in'; end if;
  if char_length(trim(coalesce(p_name, ''))) = 0 then raise exception 'Please enter a name'; end if;
  update public.profiles set display_name = left(trim(p_name), 40), city = nullif(left(trim(coalesce(p_city, '')), 40), '') where id = auth.uid();
end; $$;

create or replace function public.link_member(p_code text)
returns json language plpgsql security definer set search_path = public as $$
declare v_m public.members;
begin
  if auth.uid() is null then raise exception 'Please log in'; end if;
  select * into v_m from public.members where code = upper(trim(p_code));
  if not found then return json_build_object('ok', false); end if;
  update public.profiles set member_code = v_m.code where id = auth.uid();
  return json_build_object('ok', true, 'plan', v_m.plan, 'name', v_m.name);
end; $$;

-- ---------- dashboard ----------
create or replace function public.my_dashboard()
returns json language plpgsql stable security definer set search_path = public as $$
declare v_user uuid := auth.uid(); v_p public.profiles; v_m public.members; v_res json;
begin
  if v_user is null then return null; end if;
  select * into v_p from public.profiles where id = v_user;
  if not found then return null; end if;
  select * into v_m from public.members where code = v_p.member_code;
  select json_build_object(
    'name', v_p.display_name, 'city', v_p.city, 'card_no', v_p.card_no, 'since', v_p.created_at, 'member_code', v_p.member_code,
    'plan', v_m.plan, 'multiplier', public.listener_multiplier(v_user),
    'balance', coalesce((select sum(delta) from public.points_ledger where user_id = v_user), 0) + coalesce(v_m.points, 0),
    'lifetime', coalesce((select sum(delta) from public.points_ledger where user_id = v_user and delta > 0), 0) + coalesce(v_m.points, 0),
    'bonus', coalesce(v_m.points, 0),
    'today_listen', public.points_today(v_user, 'listen'), 'today_game', public.points_today(v_user, 'game'),
    'listen_month', coalesce((select sum(seconds) from public.plays where user_id = v_user and created_at >= date_trunc('month', now())), 0),
    'listen_all', coalesce((select sum(seconds) from public.plays where user_id = v_user), 0),
    'plays', (select count(*) from public.plays where user_id = v_user and seconds >= 60),
    'days_active', (select count(distinct created_at::date) from public.plays where user_id = v_user and created_at >= now() - interval '30 days'),
    'best', coalesce((select max(score) from public.games where user_id = v_user), 0),
    'games', (select count(*) from public.games where user_id = v_user),
    'rank', (select r from (select user_id, rank() over (order by max(score) desc) r from public.games group by user_id) x where x.user_id = v_user),
    'ranked', (select count(distinct user_id) from public.games),
    'history', coalesce((select json_agg(h) from (select kind, title, seconds, points, completed, created_at from public.plays where user_id = v_user order by created_at desc limit 25) h), '[]'::json),
    'ledger', coalesce((select json_agg(l) from (select delta, reason, note, created_at from public.points_ledger where user_id = v_user order by created_at desc limit 25) l), '[]'::json)
  ) into v_res;
  return v_res;
end; $$;

-- ---------- leaderboard (names and scores only) ----------
create or replace function public.leaderboard(p_limit integer default 10)
returns table (rank bigint, name text, best integer, is_me boolean)
language sql stable security definer set search_path = public as $$
  select rank() over (order by max(g.score) desc), min(p.display_name), max(g.score), bool_or(g.user_id = auth.uid())
  from public.games g join public.profiles p on p.id = g.user_id
  group by g.user_id order by max(g.score) desc limit least(greatest(coalesce(p_limit, 10), 1), 50);
$$;

-- ---------- admin ----------
create or replace function public.admin_listeners()
returns table (id uuid, name text, email text, city text, card_no text, member_code text, created_at timestamptz,
               balance bigint, lifetime bigint, listen_seconds bigint, plays bigint, best integer, last_active timestamptz)
language sql stable security definer set search_path = public as $$
  select p.id, p.display_name, u.email::text, p.city, p.card_no, p.member_code, p.created_at,
    coalesce((select sum(delta) from public.points_ledger l where l.user_id = p.id), 0) + coalesce(m.points, 0),
    coalesce((select sum(delta) from public.points_ledger l where l.user_id = p.id and delta > 0), 0) + coalesce(m.points, 0),
    coalesce((select sum(seconds) from public.plays y where y.user_id = p.id), 0),
    (select count(*) from public.plays y where y.user_id = p.id and y.seconds >= 60),
    coalesce((select max(score) from public.games g where g.user_id = p.id), 0),
    greatest((select max(created_at) from public.plays y where y.user_id = p.id), (select max(created_at) from public.games g where g.user_id = p.id))
  from public.profiles p join auth.users u on u.id = p.id left join public.members m on m.code = p.member_code
  where public.is_admin()
  order by p.created_at desc;
$$;

create or replace function public.admin_adjust_points(p_user uuid, p_delta integer, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  if p_delta = 0 or abs(p_delta) > 1000000 then raise exception 'Enter a points amount'; end if;
  insert into public.points_ledger (user_id, delta, reason, note) values (p_user, p_delta, 'admin', left(coalesce(nullif(trim(p_note), ''), 'Added by 2Raw'), 160));
end; $$;

revoke all on function public.log_play(text, text, text, integer, timestamptz, boolean), public.log_game(integer, timestamptz, boolean),
  public.daily_checkin(), public.update_profile(text, text), public.link_member(text), public.my_dashboard(),
  public.admin_listeners(), public.admin_adjust_points(uuid, integer, text), public.listener_multiplier(uuid), public.points_today(uuid, text),
  public.handle_new_listener() from public;
grant execute on function public.log_play(text, text, text, integer, timestamptz, boolean), public.log_game(integer, timestamptz, boolean),
  public.daily_checkin(), public.update_profile(text, text), public.link_member(text), public.my_dashboard(),
  public.admin_listeners(), public.admin_adjust_points(uuid, integer, text) to authenticated;
grant execute on function public.leaderboard(integer) to anon, authenticated;
