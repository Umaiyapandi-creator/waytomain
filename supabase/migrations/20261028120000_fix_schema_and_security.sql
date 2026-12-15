-- =====================================================================
-- Way to Dream: bring the database in line with what the app code uses,
-- and close privilege-escalation holes. Idempotent: safe to re-run.
-- =====================================================================

-- ---------- helpers ---------------------------------------------------
create or replace function public.is_staff(_user_id uuid)
returns boolean
language sql stable security definer set search_path = public
as $$
  select public.has_role(_user_id, 'admin'::app_role)
      or public.has_role(_user_id, 'founder'::app_role)
$$;
revoke execute on function public.is_staff(uuid) from public, anon;
grant execute on function public.is_staff(uuid) to authenticated, service_role;

-- ---------- profiles.approval_status (used by auth + founder approvals) -
alter table public.profiles
  add column if not exists approval_status text not null default 'pending';

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'profiles_approval_status_check') then
    alter table public.profiles
      add constraint profiles_approval_status_check
      check (approval_status in ('pending','approved','rejected'));
  end if;
end $$;

update public.profiles
   set approval_status = 'approved'
 where lower(email) in ('esakkimuthu01447@gmail.com','founderofwaytodream@gmail.com')
   and approval_status <> 'approved';

-- ---------- signup trigger: never trust client-supplied role -----------
create or replace function public.handle_new_user()
returns trigger
language plpgsql security definer set search_path = public
as $$
declare
  _role app_role;
  _requested text := new.raw_user_meta_data->>'role';
  _is_founder boolean := lower(new.email) = any (array['esakkimuthu01447@gmail.com','founderofwaytodream@gmail.com']);
begin
  insert into public.profiles (id, full_name, email, approval_status)
  values (
    new.id,
    coalesce(new.raw_user_meta_data->>'full_name', split_part(new.email, '@', 1)),
    new.email,
    case when _is_founder then 'approved' else 'pending' end
  )
  on conflict (id) do nothing;

  if _is_founder then
    _role := 'founder';
  elsif _requested in ('innovator','developer','investor') then
    _role := _requested::app_role;      -- admin / founder can never be self-assigned
  else
    _role := 'innovator';
  end if;

  insert into public.user_roles (user_id, role) values (new.id, _role)
  on conflict do nothing;

  return new;
end;
$$;
revoke execute on function public.handle_new_user() from public, anon, authenticated;

-- ---------- profiles: block self-service changes to privileged columns --
create or replace function public.protect_profile_columns()
returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  if auth.uid() is null or public.is_staff(auth.uid()) then
    return new;                          -- service role / SQL editor / staff
  end if;
  if new.plan is distinct from old.plan
     or new.plan_expires_at is distinct from old.plan_expires_at
     or new.approval_status is distinct from old.approval_status
     or new.email is distinct from old.email then
    raise exception 'Not allowed to change plan, approval status or email';
  end if;
  return new;
end;
$$;
revoke execute on function public.protect_profile_columns() from public, anon, authenticated;

drop trigger if exists profiles_protect on public.profiles;
create trigger profiles_protect before update on public.profiles
  for each row execute function public.protect_profile_columns();

drop policy if exists "Staff can update profiles" on public.profiles;
create policy "Staff can update profiles" on public.profiles
  for update to authenticated
  using (public.is_staff(auth.uid()))
  with check (public.is_staff(auth.uid()));

-- ---------- projects: staff moderation + protect moderation columns ----
drop policy if exists "Staff can update projects" on public.projects;
create policy "Staff can update projects" on public.projects
  for update to authenticated
  using (public.is_staff(auth.uid()))
  with check (public.is_staff(auth.uid()));

create or replace function public.protect_project_columns()
returns trigger
language plpgsql security definer set search_path = public
as $$
declare
  _premium boolean;
begin
  if auth.uid() is null or public.is_staff(auth.uid()) then
    return new;
  end if;

  if tg_op = 'INSERT' then
    select (p.plan = 'premium' and (p.plan_expires_at is null or p.plan_expires_at > now()))
      into _premium from public.profiles p where p.id = new.owner_id;
    new.status      := 'pending';
    new.is_featured := false;
    new.is_priority := coalesce(_premium, false);
  else
    if new.status is distinct from old.status
       or new.is_featured is distinct from old.is_featured
       or new.is_priority is distinct from old.is_priority then
      raise exception 'Not allowed to change status, featured or priority flags';
    end if;
  end if;
  return new;
end;
$$;
revoke execute on function public.protect_project_columns() from public, anon, authenticated;

drop trigger if exists projects_protect on public.projects;
create trigger projects_protect before insert or update on public.projects
  for each row execute function public.protect_project_columns();

-- ---------- storage buckets referenced by the app ----------------------
insert into storage.buckets (id, name, public) values
  ('avatars',             'avatars',             false),
  ('project-images',      'project-images',      false),
  ('project-docs',        'project-docs',        false),
  ('payment-screenshots', 'payment-screenshots', false)
on conflict (id) do nothing;

-- ---------- developer_profiles -----------------------------------------
create table if not exists public.developer_profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  full_name text,
  skills text[] not null default '{}',
  experience_level text,
  bio text,
  github_url text,
  portfolio_url text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
grant select, insert, update on public.developer_profiles to authenticated;
grant all on public.developer_profiles to service_role;
alter table public.developer_profiles enable row level security;

drop policy if exists "Authenticated view developer profiles" on public.developer_profiles;
create policy "Authenticated view developer profiles" on public.developer_profiles
  for select to authenticated using (true);
drop policy if exists "Developer inserts own profile" on public.developer_profiles;
create policy "Developer inserts own profile" on public.developer_profiles
  for insert to authenticated with check (auth.uid() = id);
drop policy if exists "Developer updates own profile" on public.developer_profiles;
create policy "Developer updates own profile" on public.developer_profiles
  for update to authenticated using (auth.uid() = id) with check (auth.uid() = id);

drop trigger if exists developer_profiles_touch on public.developer_profiles;
create trigger developer_profiles_touch before update on public.developer_profiles
  for each row execute function public.touch_updated_at();

-- ---------- project_access_requests (developer -> project) -------------
create table if not exists public.project_access_requests (
  id bigint generated always as identity primary key,
  project_id uuid not null references public.projects(id) on delete cascade,
  developer_id uuid not null references auth.users(id) on delete cascade,
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (project_id, developer_id)
);
grant select, insert, update on public.project_access_requests to authenticated;
grant all on public.project_access_requests to service_role;
alter table public.project_access_requests enable row level security;

drop policy if exists "PAR select" on public.project_access_requests;
create policy "PAR select" on public.project_access_requests
  for select to authenticated using (
    developer_id = auth.uid()
    or public.is_staff(auth.uid())
    or exists (select 1 from public.projects p where p.id = project_id and p.owner_id = auth.uid())
  );
drop policy if exists "PAR insert own" on public.project_access_requests;
create policy "PAR insert own" on public.project_access_requests
  for insert to authenticated
  with check (developer_id = auth.uid() and status = 'pending');
drop policy if exists "PAR owner or staff update" on public.project_access_requests;
create policy "PAR owner or staff update" on public.project_access_requests
  for update to authenticated
  using (
    public.is_staff(auth.uid())
    or exists (select 1 from public.projects p where p.id = project_id and p.owner_id = auth.uid())
  )
  with check (status in ('pending','approved','rejected'));

drop trigger if exists project_access_requests_touch on public.project_access_requests;
create trigger project_access_requests_touch before update on public.project_access_requests
  for each row execute function public.touch_updated_at();

-- approved developers (via project_access_requests) become project members
create or replace function public.is_project_member(_project_id uuid, _user_id uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.projects p where p.id = _project_id and p.owner_id = _user_id)
      or exists (select 1 from public.access_requests r
                  where r.project_id = _project_id and r.user_id = _user_id and r.status = 'approved')
      or exists (select 1 from public.project_access_requests r
                  where r.project_id = _project_id and r.developer_id = _user_id and r.status = 'approved')
      or public.has_role(_user_id, 'admin'::app_role);
$$;

-- ---------- collaboration_requests + messages (innovator <-> developer) -
create table if not exists public.collaboration_requests (
  id uuid primary key default gen_random_uuid(),
  innovator_id uuid not null references auth.users(id) on delete cascade,
  developer_id uuid not null references auth.users(id) on delete cascade,
  project_id uuid references public.projects(id) on delete set null,
  message text,
  status text not null default 'pending' check (status in ('pending','accepted','rejected')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
grant select, insert, update on public.collaboration_requests to authenticated;
grant all on public.collaboration_requests to service_role;
alter table public.collaboration_requests enable row level security;

drop policy if exists "Collab select participants" on public.collaboration_requests;
create policy "Collab select participants" on public.collaboration_requests
  for select to authenticated using (
    innovator_id = auth.uid() or developer_id = auth.uid() or public.is_staff(auth.uid())
  );
drop policy if exists "Collab insert as innovator" on public.collaboration_requests;
create policy "Collab insert as innovator" on public.collaboration_requests
  for insert to authenticated
  with check (innovator_id = auth.uid() and status = 'pending');
drop policy if exists "Collab developer responds" on public.collaboration_requests;
create policy "Collab developer responds" on public.collaboration_requests
  for update to authenticated
  using (developer_id = auth.uid())
  with check (developer_id = auth.uid());

drop trigger if exists collaboration_requests_touch on public.collaboration_requests;
create trigger collaboration_requests_touch before update on public.collaboration_requests
  for each row execute function public.touch_updated_at();

create table if not exists public.messages (
  id uuid primary key default gen_random_uuid(),
  collaboration_id uuid not null references public.collaboration_requests(id) on delete cascade,
  sender_id uuid not null references auth.users(id) on delete cascade,
  message text not null,
  created_at timestamptz not null default now()
);
grant select, insert on public.messages to authenticated;
grant all on public.messages to service_role;
alter table public.messages enable row level security;

drop policy if exists "Messages select participants" on public.messages;
create policy "Messages select participants" on public.messages
  for select to authenticated using (
    exists (select 1 from public.collaboration_requests c
             where c.id = collaboration_id
               and (c.innovator_id = auth.uid() or c.developer_id = auth.uid()))
  );
drop policy if exists "Messages insert participants" on public.messages;
create policy "Messages insert participants" on public.messages
  for insert to authenticated with check (
    sender_id = auth.uid()
    and exists (select 1 from public.collaboration_requests c
                 where c.id = collaboration_id and c.status = 'accepted'
                   and (c.innovator_id = auth.uid() or c.developer_id = auth.uid()))
  );

-- ---------- club_leaders / club_members (founder-managed) --------------
create table if not exists public.club_leaders (
  id uuid primary key default gen_random_uuid(),
  user_id uuid references auth.users(id) on delete set null,
  full_name text not null,
  email text not null,
  college text,
  department text,
  created_at timestamptz not null default now()
);
create table if not exists public.club_members (
  id uuid primary key default gen_random_uuid(),
  leader_id uuid not null references public.club_leaders(id) on delete cascade,
  full_name text not null,
  email text not null,
  college text,
  department text,
  created_at timestamptz not null default now()
);
grant select, insert, update, delete on public.club_leaders, public.club_members to authenticated;
grant all on public.club_leaders, public.club_members to service_role;
alter table public.club_leaders enable row level security;
alter table public.club_members enable row level security;

drop policy if exists "Club leaders view" on public.club_leaders;
create policy "Club leaders view" on public.club_leaders for select to authenticated using (true);
drop policy if exists "Club leaders founder write" on public.club_leaders;
create policy "Club leaders founder write" on public.club_leaders for all to authenticated
  using (public.has_role(auth.uid(), 'founder'::app_role))
  with check (public.has_role(auth.uid(), 'founder'::app_role));

drop policy if exists "Club members view" on public.club_members;
create policy "Club members view" on public.club_members for select to authenticated using (true);
drop policy if exists "Club members founder write" on public.club_members;
create policy "Club members founder write" on public.club_members for all to authenticated
  using (public.has_role(auth.uid(), 'founder'::app_role))
  with check (public.has_role(auth.uid(), 'founder'::app_role));

-- ---------- realtime ----------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array['messages','collaboration_requests'] loop
    if not exists (select 1 from pg_publication_tables
                    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;
