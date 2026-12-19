-- 2Raw Online Radio back end
-- Content edits (articles, podcasts, plans), subscribers and loyalty points,
-- messages, subscription requests and the public media folder.
-- Safe to run more than once.

-- ---------- admins ----------
create table if not exists public.admins (
  email text primary key check (email = lower(email))
);
alter table public.admins enable row level security;
-- No policies on purpose: the list is only changed from the Supabase dashboard (SQL Editor or Table Editor).

create or replace function public.is_admin()
returns boolean
language sql stable security definer
set search_path = public
as $$
  select exists (
    select 1 from public.admins a
    where a.email = lower(coalesce(auth.jwt() ->> 'email', ''))
  );
$$;

-- ---------- updated_at helper ----------
create or replace function public.touch_updated_at()
returns trigger language plpgsql as $$
begin new.updated_at = now(); return new; end; $$;

-- ---------- articles, podcasts, settings ----------
-- Each row holds the edits for one item. key = a1..a36 / f1..f8 for built-in stories,
-- p1..p11 for built-in podcasts, x… for new items added in /admin. data is JSON.
create table if not exists public.articles (
  key text primary key check (key ~ '^[a-z][a-z0-9]{0,40}$'),
  data jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create table if not exists public.podcasts (
  key text primary key check (key ~ '^[a-z][a-z0-9]{0,40}$'),
  data jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create table if not exists public.settings (
  key text primary key,
  data jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);

-- ---------- subscribers ----------
create table if not exists public.members (
  code text primary key check (code ~ '^2RW-[A-Z0-9]{4,10}$'),
  name text not null check (char_length(name) between 1 and 60),
  phone text check (phone is null or char_length(phone) <= 20),
  email text check (email is null or char_length(email) <= 80),
  city text check (city is null or char_length(city) <= 40),
  plan text not null default 'Raw Listener',
  points integer not null default 0 check (points >= 0),
  status text not null default 'active' check (status in ('active', 'paused')),
  notes text check (notes is null or char_length(notes) <= 1000),
  joined timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- ---------- messages ----------
-- audience: 'all' or a plan name. to_code set = a private message to one subscriber.
create table if not exists public.messages (
  id text primary key default ('m' || replace(gen_random_uuid()::text, '-', '')),
  title text not null check (char_length(title) between 1 and 80),
  body text not null check (char_length(body) between 1 and 1500),
  audience text not null default 'all',
  to_code text references public.members(code) on delete cascade,
  notify boolean not null default true,
  created_at timestamptz not null default now()
);
create index if not exists messages_created_idx on public.messages (created_at desc);
create index if not exists messages_to_code_idx on public.messages (to_code);

-- ---------- subscription requests from the website ----------
create table if not exists public.requests (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(name) between 2 and 60),
  phone text not null check (char_length(phone) between 7 and 20),
  email text check (email is null or char_length(email) <= 80),
  city text check (city is null or char_length(city) <= 40),
  plan text not null check (char_length(plan) <= 40),
  price text check (price is null or char_length(price) <= 60),
  created_at timestamptz not null default now()
);

-- ---------- updated_at triggers ----------
drop trigger if exists articles_touch on public.articles;
create trigger articles_touch before update on public.articles for each row execute function public.touch_updated_at();
drop trigger if exists podcasts_touch on public.podcasts;
create trigger podcasts_touch before update on public.podcasts for each row execute function public.touch_updated_at();
drop trigger if exists settings_touch on public.settings;
create trigger settings_touch before update on public.settings for each row execute function public.touch_updated_at();
drop trigger if exists members_touch on public.members;
create trigger members_touch before update on public.members for each row execute function public.touch_updated_at();

-- ---------- row level security ----------
alter table public.articles enable row level security;
alter table public.podcasts enable row level security;
alter table public.settings enable row level security;
alter table public.members enable row level security;
alter table public.messages enable row level security;
alter table public.requests enable row level security;

-- Public content: everyone reads, only admins write.
drop policy if exists "articles read" on public.articles;
create policy "articles read" on public.articles for select to anon, authenticated using (true);
drop policy if exists "articles admin" on public.articles;
create policy "articles admin" on public.articles for all to authenticated using (public.is_admin()) with check (public.is_admin());

drop policy if exists "podcasts read" on public.podcasts;
create policy "podcasts read" on public.podcasts for select to anon, authenticated using (true);
drop policy if exists "podcasts admin" on public.podcasts;
create policy "podcasts admin" on public.podcasts for all to authenticated using (public.is_admin()) with check (public.is_admin());

drop policy if exists "settings read" on public.settings;
create policy "settings read" on public.settings for select to anon, authenticated using (true);
drop policy if exists "settings admin" on public.settings;
create policy "settings admin" on public.settings for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- Subscribers: admins only. Listeners see their own card through get_card() below.
drop policy if exists "members admin" on public.members;
create policy "members admin" on public.members for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- Messages: everyone reads messages to everyone or to a plan; private ones go through get_inbox().
drop policy if exists "messages read" on public.messages;
create policy "messages read" on public.messages for select to anon, authenticated using (to_code is null or public.is_admin());
drop policy if exists "messages admin" on public.messages;
create policy "messages admin" on public.messages for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- Requests: anyone can send one, only admins can read or delete them.
drop policy if exists "requests send" on public.requests;
create policy "requests send" on public.requests for insert to anon, authenticated with check (true);
drop policy if exists "requests admin" on public.requests;
create policy "requests admin" on public.requests for select to authenticated using (public.is_admin());
drop policy if exists "requests admin delete" on public.requests;
create policy "requests admin delete" on public.requests for delete to authenticated using (public.is_admin());

grant select on public.articles, public.podcasts, public.settings, public.messages to anon, authenticated;
grant insert on public.requests to anon, authenticated;
grant select, insert, update, delete on public.articles, public.podcasts, public.settings, public.members, public.messages to authenticated;
grant select, delete on public.requests to authenticated;

-- ---------- listener lookups by member code ----------
create or replace function public.get_card(p_code text)
returns table (code text, name text, plan text, points integer, status text)
language sql stable security definer
set search_path = public
as $$
  select m.code, m.name, m.plan, m.points, m.status
  from public.members m
  where m.code = upper(trim(p_code));
$$;

create or replace function public.get_inbox(p_code text)
returns table (id text, title text, body text, notify boolean, created_at timestamptz)
language sql stable security definer
set search_path = public
as $$
  select g.id, g.title, g.body, g.notify, g.created_at
  from public.messages g
  where g.to_code = upper(trim(p_code))
  order by g.created_at desc
  limit 30;
$$;

revoke all on function public.get_card(text), public.get_inbox(text), public.is_admin() from public;
grant execute on function public.get_card(text), public.get_inbox(text), public.is_admin() to anon, authenticated;

-- ---------- media folder (photos, covers, audio) ----------
insert into storage.buckets (id, name, public, file_size_limit)
values ('media', 'media', true, 52428800)
on conflict (id) do update set public = true, file_size_limit = 52428800;

drop policy if exists "media read" on storage.objects;
create policy "media read" on storage.objects for select to anon, authenticated using (bucket_id = 'media');
drop policy if exists "media admin insert" on storage.objects;
create policy "media admin insert" on storage.objects for insert to authenticated with check (bucket_id = 'media' and public.is_admin());
drop policy if exists "media admin update" on storage.objects;
create policy "media admin update" on storage.objects for update to authenticated using (bucket_id = 'media' and public.is_admin()) with check (bucket_id = 'media' and public.is_admin());
drop policy if exists "media admin delete" on storage.objects;
create policy "media admin delete" on storage.objects for delete to authenticated using (bucket_id = 'media' and public.is_admin());
