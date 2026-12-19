-- Squishy Workshop online: groups, weekly contests and the Trading Post.
-- Paste into Supabase: SQL Editor > New query > Run. Safe to run more than once.
-- Needs: Authentication > Sign In / Providers > "Allow anonymous sign-ins" turned ON.
-- Safety rules built in: no free text from players (names come from a fixed list,
-- squishy names are stripped), group data only visible to that group.

-- Only the fields that describe how a squishy looks are kept. Anything else (like a typed name) is dropped.
create or replace function public.clean_squishy(q jsonb) returns jsonb language sql immutable as $$
  select coalesce(jsonb_object_agg(k, v), '{}'::jsonb)
  from jsonb_each(q) as e(k, v)
  where k in ('shape','c1','c2','pattern','type','extras','eyes','mouth','acc','outfit','pet','smell','tone','tex')
    and (jsonb_typeof(v) = 'string' and length(v #>> '{}') <= 24
         or (k = 'extras' and jsonb_typeof(v) = 'array' and jsonb_array_length(v) <= 3));
$$;

-- Player names are picked from lists in the game: "<first> <second>", e.g. "Captain Wobble".
create or replace function public.ok_name(n text) returns boolean language sql immutable as $$
  select n ~ '^[A-Z][a-z]{1,11} [A-Z][a-z]{1,11}$';
$$;

create table if not exists public.groups (
  id uuid primary key default gen_random_uuid(),
  code text unique not null,
  owner uuid not null default auth.uid(),
  created_at timestamptz not null default now()
);

create table if not exists public.members (
  id uuid primary key default gen_random_uuid(),
  group_id uuid not null references public.groups(id) on delete cascade,
  uid uuid not null default auth.uid(),
  local_id text not null,                  -- the player on that device
  name text not null check (public.ok_name(name)),
  removed boolean not null default false,
  created_at timestamptz not null default now(),
  unique (group_id, uid, local_id)
);

create or replace function public.in_group(g uuid) returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from members where group_id = g and uid = auth.uid() and not removed);
$$;

-- Weekly contests. The brief is worked out from the week number in the game, so it isn't stored.
create table if not exists public.entries (
  id uuid primary key default gen_random_uuid(),
  group_id uuid not null references public.groups(id) on delete cascade,
  member_id uuid not null references public.members(id) on delete cascade,
  week int not null,
  squishy jsonb not null,
  judges int[] not null check (array_length(judges,1) = 3),
  created_at timestamptz not null default now(),
  unique (member_id, week)
);

create table if not exists public.votes (
  entry_id uuid not null references public.entries(id) on delete cascade,
  voter_id uuid not null references public.members(id) on delete cascade,
  score int not null check (score between 1 and 10),
  primary key (entry_id, voter_id)
);

-- The Trading Post: open to everyone, but only squishies and wishes travel. No names, no chat.
create table if not exists public.listings (
  id uuid primary key default gen_random_uuid(),
  seller uuid not null default auth.uid(),
  squishy jsonb not null,
  wants jsonb not null default '{}',      -- e.g. {"shape":"cat"} or {"c1":"pink"}; {} means anything
  status text not null default 'open' check (status in ('open','done','cancelled')),
  buyer uuid,
  paid jsonb,                              -- the squishy the buyer gave, waiting for the seller to collect
  collected boolean not null default false,
  created_at timestamptz not null default now()
);

alter table public.groups enable row level security;
alter table public.members enable row level security;
alter table public.entries enable row level security;
alter table public.votes enable row level security;
alter table public.listings enable row level security;

drop policy if exists "see own groups" on public.groups;
create policy "see own groups" on public.groups for select using (public.in_group(id) or owner = auth.uid());
drop policy if exists "see group members" on public.members;
create policy "see group members" on public.members for select using (public.in_group(group_id));
drop policy if exists "see group entries" on public.entries;
create policy "see group entries" on public.entries for select using (public.in_group(group_id));
drop policy if exists "see group votes" on public.votes;
create policy "see group votes" on public.votes for select using (exists (select 1 from entries e where e.id = entry_id and public.in_group(e.group_id)));
drop policy if exists "see open listings" on public.listings;
create policy "see open listings" on public.listings for select using (status = 'open' or seller = auth.uid() or buyer = auth.uid());
-- Every write goes through the functions below, which check the rules.

-- A grown-up makes a group and gets a 6-letter code to share.
create or replace function public.create_group() returns text language plpgsql security definer set search_path = public, extensions as $$
declare c text;
begin
  loop
    c := upper(substr(translate(encode(gen_random_bytes(6),'base64'),'+/=0O1IL','ABCDEFGH'),1,6));
    exit when not exists (select 1 from groups where code = c);
  end loop;
  insert into groups(code) values (c);
  return c;
end $$;

create or replace function public.join_group(p_code text, p_local text, p_name text) returns uuid language plpgsql security definer set search_path = public as $$
declare g uuid; m uuid;
begin
  if not ok_name(p_name) then raise exception 'bad name'; end if;
  select id into g from groups where code = upper(p_code);
  if g is null then raise exception 'no such group'; end if;
  insert into members(group_id, uid, local_id, name) values (g, auth.uid(), p_local, p_name)
    on conflict (group_id, uid, local_id) do update set name = excluded.name
    returning id into m;
  if (select removed from members where id = m) then raise exception 'removed'; end if;
  return m;
end $$;

-- The group's grown-up can remove a player.
create or replace function public.remove_member(p_member uuid) returns void language sql security definer set search_path = public as $$
  update members set removed = true where id = p_member and group_id in (select id from groups where owner = auth.uid());
$$;

create or replace function public.enter_contest(p_member uuid, p_week int, p_squishy jsonb, p_judges int[]) returns uuid language plpgsql security definer set search_path = public as $$
declare g uuid; e uuid;
begin
  select group_id into g from members where id = p_member and uid = auth.uid() and not removed;
  if g is null then raise exception 'not your player'; end if;
  if p_week < (extract(epoch from now())/604800)::int - 3 then raise exception 'that contest has closed'; end if;
  insert into entries(group_id, member_id, week, squishy, judges)
    values (g, p_member, p_week, clean_squishy(p_squishy), array(select least(10, greatest(1, x)) from unnest(p_judges) x))
    on conflict (member_id, week) do update set squishy = excluded.squishy, judges = excluded.judges
    returning id into e;
  return e;
end $$;

create or replace function public.vote(p_voter uuid, p_entry uuid, p_score int) returns void language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from members m join entries e on e.group_id = m.group_id
                 where m.id = p_voter and m.uid = auth.uid() and not m.removed and e.id = p_entry and e.member_id <> p_voter)
    then raise exception 'cannot vote on that'; end if;
  insert into votes(entry_id, voter_id, score) values (p_entry, p_voter, least(10, greatest(1, p_score)))
    on conflict (entry_id, voter_id) do update set score = excluded.score;
end $$;

create or replace function public.list_squishy(p_squishy jsonb, p_wants jsonb) returns uuid language plpgsql security definer set search_path = public as $$
declare l uuid;
begin
  if (select count(*) from listings where seller = auth.uid() and status = 'open') >= 6 then raise exception 'too many listings'; end if;
  insert into listings(squishy, wants) values (clean_squishy(p_squishy), clean_squishy(p_wants)) returning id into l;
  return l;
end $$;

-- Take a listing: the buyer's squishy must match what the seller wants. Happens once, for one buyer only.
create or replace function public.take_listing(p_listing uuid, p_squishy jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare l listings; q jsonb := clean_squishy(p_squishy); k text; v jsonb;
begin
  select * into l from listings where id = p_listing and status = 'open' for update;
  if l.id is null then raise exception 'already gone'; end if;
  if l.seller = auth.uid() then raise exception 'that is yours'; end if;
  for k, v in select * from jsonb_each(l.wants) loop
    if q -> k is distinct from v then raise exception 'does not match'; end if;
  end loop;
  update listings set status = 'done', buyer = auth.uid(), paid = q where id = l.id;
  return l.squishy;
end $$;

create or replace function public.cancel_listing(p_listing uuid) returns jsonb language plpgsql security definer set search_path = public as $$
declare q jsonb;
begin
  update listings set status = 'cancelled' where id = p_listing and seller = auth.uid() and status = 'open' returning squishy into q;
  return q;
end $$;

-- The seller collects what they were paid, once.
create or replace function public.collect_trades() returns jsonb language plpgsql security definer set search_path = public as $$
declare out jsonb;
begin
  with c as (update listings set collected = true where seller = auth.uid() and status = 'done' and not collected returning paid)
  select coalesce(jsonb_agg(paid), '[]'::jsonb) into out from c;
  return out;
end $$;

revoke all on function public.remove_member, public.create_group, public.join_group, public.enter_contest, public.vote,
  public.list_squishy, public.take_listing, public.cancel_listing, public.collect_trades from anon;
grant execute on function public.remove_member, public.create_group, public.join_group, public.enter_contest, public.vote,
  public.list_squishy, public.take_listing, public.cancel_listing, public.collect_trades to authenticated;
