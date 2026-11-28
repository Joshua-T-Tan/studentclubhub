-- ============================================================
-- privacy_2026_11.sql — the server enforces what the site and the
-- Privacy Policy promise (migration name: privacy_enforcement).
--
--  * Club chat: readable only by that club's members (and admins).
--  * Club rosters (club_members): readable only by that club's members,
--    plus your own membership rows. Everyone else gets member COUNTS from
--    club_member_counts(), and a person's public club list from
--    member_clubs() (empty when their profile is private).
--  * Private clubs: the clubs table no longer hands them to non-members.
--    A share link (?club=CODE) opens one through club_preview(code),
--    which leaves out the roster and the ban list.
--  * Private club reviews: members only (public clubs' reviews stay public).
--  * Private profiles: save_my_profile stores no headline/bio/details.
--  * The legacy roster copy inside the club JSON is archived + removed,
--    and can't be written back (club_members is the source of truth).
-- Samples stay as they were (display-only demo data).
-- ============================================================

-- ---------- helpers (SECURITY DEFINER so policies/triggers can see past RLS) ----------
create or replace function public.club_is_hidden(cid text) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select data->>'recruitment' in ('Private', 'Application Required')
                          and coalesce(data->>'sample', 'false') <> 'true'
                   from clubs where id = cid), false)
$$;

create or replace function public.is_banned_from_club(cid text, mid text) returns boolean
language sql stable security definer set search_path = public as $$
  select mid is not null and exists (
    select 1 from clubs where id = cid and coalesce(data->'banned_members', '[]'::jsonb) ? mid)
$$;

-- ---------- read policies ----------
drop policy if exists "clubs read" on public.clubs;
create policy "clubs read" on public.clubs for select using (
  coalesce(data->>'recruitment', '') not in ('Private', 'Application Required')
  or coalesce(data->>'sample', 'false') = 'true'
  or (my_member_id() is not null and data->>'verifiedOwner' = my_member_id())   -- the creator, incl. on insert
  or is_club_member(id)
  or is_admin());

drop policy if exists "cm read" on public.club_members;
create policy "cm read" on public.club_members for select using (
  member_id = my_member_id() or is_club_member(club_id) or is_admin());

drop policy if exists "cc read" on public.club_chat;
create policy "cc read" on public.club_chat for select using (
  is_club_member(club_id) or is_admin());

drop policy if exists "cr read" on public.club_reviews;
create policy "cr read" on public.club_reviews for select using (
  not club_is_hidden(club_id) or is_club_member(club_id) or is_admin());

-- ---------- what non-members may still see ----------
-- A club opened from its share link: everything but the roster and the ban list
-- (the ban list shrinks to "am I banned?"), plus the member count.
create or replace function public.club_preview(p_code text) returns jsonb
language sql stable security definer set search_path = public as $$
  select (c.data - 'roster' - 'banned_members' - 'inviteCode' - 'memberCount')
         || jsonb_build_object(
              'banned_members', case when is_banned_from_club(c.id, my_member_id())
                                     then jsonb_build_array(my_member_id()) else '[]'::jsonb end,
              'memberCount', (select count(*) from club_members m where m.club_id = c.id))
  from clubs c
  where length(trim(coalesce(p_code, ''))) = 6
    and upper(c.data->>'clubId') = upper(trim(p_code))
  limit 1
$$;

-- Member counts for Browse cards, Top Clubs and stats (private clubs only for their members).
create or replace function public.club_member_counts() returns table (club_id text, members int)
language sql stable security definer set search_path = public as $$
  select s.club_id, s.n from (
    select m.club_id, count(*)::int n from club_members m group by m.club_id
  ) s
  where not club_is_hidden(s.club_id) or is_club_member(s.club_id) or is_admin()
$$;

-- A person's clubs for their profile page: nothing when their profile is private
-- (unless it's you or an admin), and private clubs only if you're in them too.
create or replace function public.member_clubs(p_member text) returns table (club_id text, role text)
language sql stable security definer set search_path = public as $$
  select m.club_id, m.role from club_members m
  where m.member_id = p_member
    and (p_member = my_member_id() or is_admin()
         or not coalesce((select pr.private from profiles pr where pr.member_id = p_member limit 1), false))
    and (not club_is_hidden(m.club_id) or is_club_member(m.club_id) or is_admin())
$$;

revoke all on function public.club_preview(text) from public;
revoke all on function public.club_member_counts() from public;
revoke all on function public.member_clubs(text) from public;
grant execute on function public.club_preview(text) to anon, authenticated;
grant execute on function public.club_member_counts() to anon, authenticated;
grant execute on function public.member_clubs(text) to anon, authenticated;

-- ---------- the join guard reads the ban list through the helper ----------
-- (a non-member can no longer read a private club's row, so a plain lookup would miss a ban)
create or replace function public.trg_club_members_guard() returns trigger
language plpgsql set search_path = public as $function$
begin
  if not is_end_user() or is_admin() or legacy_writes_on() then return new; end if;
  if tg_op = 'INSERT' then
    if new.member_id = my_member_id() then
      if is_banned_from_club(new.club_id, new.member_id) then raise exception 'You''ve been banned from this club.'; end if;
      if coalesce(new.role, 'Member') <> 'Member' and not is_club_owner(new.club_id) then new.role := 'Member'; end if;
      new.name := coalesce((select name from profiles where member_id = new.member_id limit 1), new.name);
    end if;
    return new;
  end if;
  if new.club_id is distinct from old.club_id or new.member_id is distinct from old.member_id then raise exception 'Not allowed.'; end if;
  if new.role is distinct from old.role and not is_club_owner(old.club_id) then raise exception 'Only the President can change roles.'; end if;
  if new.role = 'President' and old.role is distinct from 'President' then
    raise exception 'To make someone President, use “Make President” (it hands the club over).';
  end if;
  return new;
end $function$;

-- ---------- private profiles keep nothing public ----------
create or replace function public.save_my_profile(p_member_id text, p_name text, p_private boolean, p_type text,
  p_headline text, p_bio text, p_details jsonb) returns text
language plpgsql security definer set search_path = public as $function$
declare mine text; priv boolean := coalesce(p_private, false);
begin
  if auth.uid() is null then raise exception 'Please log in again.'; end if;
  if priv then p_headline := null; p_bio := null; p_details := '{}'::jsonb; end if;
  select pr.member_id into mine from profiles pr where pr.user_id = auth.uid() limit 1;
  if mine is null then
    update profiles pr set user_id = auth.uid()
     where pr.user_id is null and lower(pr.email) = lower(auth.email())
     returning pr.member_id into mine;
  end if;
  if mine is null then
    insert into profiles (member_id, user_id, email, name, private, profile_type, headline, bio, details, updated_at)
    values (p_member_id, auth.uid(), lower(auth.email()), p_name, priv, coalesce(p_type, 'student'),
            p_headline, p_bio, coalesce(p_details, '{}'::jsonb), now());
    mine := p_member_id;
  else
    update profiles set name = p_name, private = priv, profile_type = coalesce(p_type, 'student'),
      headline = p_headline, bio = p_bio, details = coalesce(p_details, '{}'::jsonb), updated_at = now()
     where profiles.member_id = mine;
  end if;
  return mine;
end $function$;

-- ---------- the club JSON never carries a roster copy ----------
create or replace function public.trg_club_strip_roster() returns trigger
language plpgsql set search_path = public as $$
begin
  if is_end_user() or coalesce(new.data->>'sample', 'false') <> 'true' then
    new.data := new.data - 'roster' - 'memberCount';
  end if;
  return new;
end $$;
drop trigger if exists club_strip_roster on public.clubs;
create trigger club_strip_roster before insert or update on public.clubs
  for each row execute function public.trg_club_strip_roster();

create table if not exists public.archive_club_blob_roster (
  club_id text, roster jsonb, member_count jsonb, archived_at timestamptz default now());
alter table public.archive_club_blob_roster enable row level security;   -- no policies: admins via the dashboard only
insert into public.archive_club_blob_roster (club_id, roster, member_count)
  select id, data->'roster', data->'memberCount' from public.clubs
   where (data ? 'roster' or data ? 'memberCount') and coalesce(data->>'sample', 'false') <> 'true';
update public.clubs set data = data - 'roster' - 'memberCount'
 where (data ? 'roster' or data ? 'memberCount') and coalesce(data->>'sample', 'false') <> 'true';

-- ---------- follow-up (migration privacy_ban_check_self_only) ----------
-- The ban check only answers about YOURSELF, and only signed-in users may call it
-- (club_preview and the join guard are its only users).
create or replace function public.is_banned_from_club(cid text, mid text) returns boolean
language sql stable security definer set search_path = public as $$
  select mid is not null and mid = my_member_id() and exists (
    select 1 from clubs where id = cid and coalesce(data->'banned_members', '[]'::jsonb) ? mid)
$$;
revoke all on function public.is_banned_from_club(text, text) from public, anon;
grant execute on function public.is_banned_from_club(text, text) to authenticated;
