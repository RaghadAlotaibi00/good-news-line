-- The Good News Line: database setup for Supabase.
-- Paste this whole file into Supabase > SQL Editor > New query, then press Run.
-- Running it again is safe.

-- 1. Tables ---------------------------------------------------------------

create table if not exists public.news (
  id          uuid primary key default gen_random_uuid(),
  text        text not null check (char_length(btrim(text)) between 1 and 280),
  from_name   text not null default '' check (char_length(from_name) <= 30),
  place       text not null default '' check (char_length(place) <= 40),
  cc          text not null default '' check (cc = '' or cc ~ '^[A-Z]{2}$'),
  to_name     text not null default '' check (char_length(to_name) <= 30),
  to_key      text not null default '',
  reports     int  not null default 0,
  hidden      boolean not null default false,
  created_at  timestamptz not null default now()
);
create index if not exists news_to_key_idx  on public.news (to_key) where not hidden;
create index if not exists news_created_idx on public.news (created_at desc);

create table if not exists public.bad_words (word text primary key);
create table if not exists public.admins (user_id uuid primary key references auth.users on delete cascade);

-- 2. Helpers --------------------------------------------------------------

-- Lower-case, strip Arabic diacritics and tatweel, unify alef / ta marbuta / alef maqsura.
create or replace function public.gn_norm(t text) returns text
language sql immutable as $$
  select btrim(regexp_replace(
           translate(regexp_replace(lower(coalesce(t, '')), '[\u064B-\u065F\u0670\u0640]', '', 'g'),
                     'أإآٱةى', 'ااااهي'),
           '\s+', ' ', 'g'))
$$;

-- A bad word counts only as a whole word (optionally with a common Arabic prefix),
-- so "عكس" or "Scunthorpe" are not caught by a short word inside them.
create or replace function public.gn_is_clean(t text) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare
  n text := ' ' || gn_norm(t) || ' ';
  w text;
  l text := 'a-z0-9\u0620-\u064A';
begin
  for w in select gn_norm(word) from bad_words loop
    if w <> '' and n ~ ('(^|[^' || l || '])و?(ال|يا ?)?' || w || '($|[^' || l || '])') then
      return false;
    end if;
  end loop;
  return true;
end $$;

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from admins where user_id = auth.uid())
$$;

-- Every new message: fill server-side fields and check the words.
create or replace function public.gn_before_insert() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.text       := btrim(new.text);
  new.from_name  := btrim(coalesce(new.from_name, ''));
  new.place      := btrim(coalesce(new.place, ''));
  new.to_name    := btrim(coalesce(new.to_name, ''));
  new.to_key     := gn_norm(new.to_name);
  new.reports    := 0;
  new.hidden     := false;
  new.created_at := now();
  if not gn_is_clean(new.text || ' | ' || new.from_name || ' | ' || new.place || ' | ' || new.to_name) then
    raise exception 'bad_words' using errcode = 'P0001';
  end if;
  return new;
end $$;

drop trigger if exists gn_before_insert on public.news;
create trigger gn_before_insert before insert on public.news
  for each row execute function public.gn_before_insert();

-- 3. Who can do what (row level security) ---------------------------------

alter table public.news      enable row level security;
alter table public.bad_words enable row level security;
alter table public.admins    enable row level security;

-- Visitors can only add messages. They read through the functions below,
-- so nobody can download the whole table.
drop policy if exists "anyone sends"  on public.news;
create policy "anyone sends"  on public.news for insert to anon, authenticated with check (true);

drop policy if exists "admin reads"   on public.news;
drop policy if exists "admin updates" on public.news;
drop policy if exists "admin deletes" on public.news;
create policy "admin reads"   on public.news for select to authenticated using (is_admin());
create policy "admin updates" on public.news for update to authenticated using (is_admin()) with check (is_admin());
create policy "admin deletes" on public.news for delete to authenticated using (is_admin());

drop policy if exists "admin words" on public.bad_words;
create policy "admin words" on public.bad_words for all to authenticated using (is_admin()) with check (is_admin());

drop policy if exists "admin sees admins" on public.admins;
create policy "admin sees admins" on public.admins for select to authenticated using (is_admin());

-- 4. What the site calls --------------------------------------------------

-- A random message that was not sent to a name, skipping the ones this visitor heard or sent.
create or replace function public.random_call(p_exclude uuid[] default '{}')
returns table (id uuid, text text, from_name text, place text, cc text, to_name text, created_at timestamptz)
language sql volatile security definer set search_path = public as $$
  select n.id, n.text, n.from_name, n.place, n.cc, n.to_name, n.created_at
  from news n
  where not n.hidden and n.to_key = '' and not (n.id = any (coalesce(p_exclude, '{}')))
  order by random()
  limit 1
$$;

-- Messages sent to this name.
create or replace function public.calls_for(p_name text, p_exclude uuid[] default '{}')
returns table (id uuid, text text, from_name text, place text, cc text, to_name text, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select n.id, n.text, n.from_name, n.place, n.cc, n.to_name, n.created_at
  from news n
  where not n.hidden and gn_norm(p_name) <> '' and n.to_key = gn_norm(p_name)
    and not (n.id = any (coalesce(p_exclude, '{}')))
  order by n.created_at
  limit 50
$$;

-- Totals for the "calls from around the world" section.
create or replace function public.stats() returns json
language sql stable security definer set search_path = public as $$
  select json_build_object(
    'total', (select count(*) from news where not hidden),
    'countries', coalesce((
      select json_agg(json_build_object('cc', cc, 'n', n) order by n desc)
      from (select cc, count(*) n from news where not hidden and cc <> '' group by cc) x
    ), '[]'::json))
$$;

-- Report a message. After 3 reports it is hidden until the admin looks at it.
create or replace function public.report_news(p_id uuid) returns void
language sql volatile security definer set search_path = public as $$
  update news set reports = reports + 1, hidden = hidden or reports + 1 >= 3 where id = p_id
$$;

revoke execute on function public.gn_is_clean(text) from public, anon;
grant execute on function public.random_call(uuid[])        to anon, authenticated;
grant execute on function public.calls_for(text, uuid[])    to anon, authenticated;
grant execute on function public.stats()                    to anon, authenticated;
grant execute on function public.report_news(uuid)          to anon, authenticated;

-- Newer Supabase projects do not grant table access by default. The rules above still decide which rows.
grant usage on schema public to anon, authenticated;
grant insert on public.news to anon, authenticated;
grant select, update, delete on public.news to authenticated;
grant select, insert, update, delete on public.bad_words to authenticated;
grant select on public.admins to authenticated;
grant execute on function public.is_admin() to authenticated;

-- 5. Starter list of words that are not allowed (add or remove from the admin page) ----

insert into public.bad_words (word) values
  ('fuck'),('fucking'),('fucker'),('motherfucker'),('shit'),('bitch'),('cunt'),('asshole'),('dick'),
  ('pussy'),('whore'),('slut'),('bastard'),('nigger'),('nigga'),('faggot'),('retard'),('wanker'),
  ('شرموط'),('شرموطه'),('شرموطة'),('قحبه'),('قحبة'),('منيوك'),('منيوكه'),('متناك'),('عرص'),('خول'),
  ('كس'),('كسمك'),('كس امك'),('زب'),('طيز'),('نيك'),('انيك'),('ينيك'),('زق'),('خرا'),
  ('يا كلب'),('ياكلب'),('ابن الكلب'),('يا حمار'),('ياحمار'),('يا حيوان'),('ياحيوان'),('يلعن'),('الله يلعنك'),('حقير'),('ديوث'),('لوطي')
on conflict do nothing;

-- 6. Make yourself the admin ------------------------------------------------
-- First: Authentication > Users > Add user > Create new user (your email + a password).
-- Then change the email below to yours and run just this line:
--
-- insert into public.admins (user_id) select id from auth.users where email = 'YOUR-EMAIL@example.com';
