-- ============================================================
-- join_requests_2026_11.sql — private clubs work like a private
-- Instagram account (migration name: private_club_join_requests).
--
--  * Private clubs show up in Browse for everyone, but a non-member gets
--    only a stub: id, share code and name (private_club_stubs(), and
--    club_preview() for a ?club=CODE link).
--  * Joining a private club takes a request (club_join_requests). The
--    President accepts (adds them as a Member) or deletes it (they can
--    ask again later) with decide_join_request(). The requester can
--    cancel their own request.
--  * Nobody can add themselves to a private club directly any more.
-- ============================================================

create table if not exists public.club_join_requests (
  id uuid primary key default gen_random_uuid(),
  club_id text not null references public.clubs (id) on delete cascade,
  member_id text not null references public.profiles (member_id) on delete cascade,
  name text,
  created_at timestamptz not null default now(),
  unique (club_id, member_id)
);
alter table public.club_join_requests enable row level security;

drop policy if exists "jr read" on public.club_join_requests;
create policy "jr read" on public.club_join_requests for select using (
  member_id = my_member_id() or is_club_owner(club_id) or is_admin());
drop policy if exists "jr insert" on public.club_join_requests;
create policy "jr insert" on public.club_join_requests for insert with check (
  member_id = my_member_id());
drop policy if exists "jr delete" on public.club_join_requests;
create policy "jr delete" on public.club_join_requests for delete using (
  member_id = my_member_id() or is_club_owner(club_id) or is_admin());
-- no update policy: a request is only ever created, accepted or deleted

-- Who is asking comes from the login; only private clubs take requests.
create or replace function public.trg_join_request_guard() returns trigger
language plpgsql set search_path = public as $function$
begin
  if not is_end_user() or is_admin() then return new; end if;
  new.member_id := my_member_id();
  if new.member_id is null then raise exception 'Please log in again.'; end if;
  if not club_is_hidden(new.club_id) then raise exception 'This club is public. You can join it directly.'; end if;
  if is_club_member(new.club_id) then raise exception 'You’re already in this club.'; end if;
  if is_banned_from_club(new.club_id, new.member_id) then raise exception 'You''ve been banned from this club.'; end if;
  new.name := coalesce((select name from profiles where member_id = new.member_id limit 1), new.name);
  new.created_at := now();
  return new;
end $function$;
drop trigger if exists join_request_guard on public.club_join_requests;
create trigger join_request_guard before insert on public.club_join_requests
  for each row execute function public.trg_join_request_guard();

-- The President accepts (→ Member) or deletes a request.
create or replace function public.decide_join_request(p_id uuid, p_accept boolean) returns void
language plpgsql security definer set search_path = public as $function$
declare r club_join_requests;
begin
  select * into r from club_join_requests where id = p_id;
  if r.id is null then raise exception 'That request was already handled.'; end if;
  if not (is_club_owner(r.club_id) or is_admin()) then raise exception 'Only the President can answer join requests.'; end if;
  if p_accept then
    if exists (select 1 from clubs where id = r.club_id and coalesce(data->'banned_members', '[]'::jsonb) ? r.member_id) then
      raise exception 'That person is banned from this club. Unban them first.';
    end if;
    insert into club_members (club_id, member_id, name, role)
    values (r.club_id, r.member_id, coalesce((select name from profiles where member_id = r.member_id limit 1), r.name), 'Member')
    on conflict (club_id, member_id) do nothing;
  end if;
  delete from club_join_requests where id = p_id;
end $function$;

-- Private clubs I'm not in, as name-only stubs for Browse.
create or replace function public.private_club_stubs() returns setof jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', c.id, 'clubId', c.data->>'clubId', 'name', c.data->>'name',
                            'recruitment', 'Private', 'locked', true,
                            'banned_members', case when is_banned_from_club(c.id, my_member_id())
                                                   then jsonb_build_array(my_member_id()) else '[]'::jsonb end)
  from clubs c
  where club_is_hidden(c.id) and not is_club_member(c.id) and not is_admin()
$$;

-- A ?club=CODE link: the full page for public clubs (and members), a stub otherwise.
create or replace function public.club_preview(p_code text) returns jsonb
language sql stable security definer set search_path = public as $$
  select case when club_is_hidden(c.id) and not is_club_member(c.id) and not is_admin()
    then jsonb_build_object('id', c.id, 'clubId', c.data->>'clubId', 'name', c.data->>'name',
                            'recruitment', 'Private', 'locked', true,
                            'banned_members', case when is_banned_from_club(c.id, my_member_id())
                                                   then jsonb_build_array(my_member_id()) else '[]'::jsonb end)
    else (c.data - 'roster' - 'banned_members' - 'inviteCode' - 'memberCount')
         || jsonb_build_object(
              'banned_members', case when is_banned_from_club(c.id, my_member_id())
                                     then jsonb_build_array(my_member_id()) else '[]'::jsonb end,
              'memberCount', (select count(*) from club_members m where m.club_id = c.id))
    end
  from clubs c
  where length(trim(coalesce(p_code, ''))) = 6
    and upper(c.data->>'clubId') = upper(trim(p_code))
  limit 1
$$;

revoke all on function public.decide_join_request(uuid, boolean) from public, anon;
grant execute on function public.decide_join_request(uuid, boolean) to authenticated;
revoke all on function public.private_club_stubs() from public;
grant execute on function public.private_club_stubs() to anon, authenticated;

-- Joining a private club directly is refused (its President, setting up the club, is the exception).
create or replace function public.trg_club_members_guard() returns trigger
language plpgsql set search_path = public as $function$
begin
  if not is_end_user() or is_admin() or legacy_writes_on() then return new; end if;
  if tg_op = 'INSERT' then
    if new.member_id = my_member_id() then
      if is_banned_from_club(new.club_id, new.member_id) then raise exception 'You''ve been banned from this club.'; end if;
      if club_is_hidden(new.club_id) and not is_club_owner(new.club_id)
         and not exists (select 1 from club_members where club_id = new.club_id and member_id = new.member_id) then
        raise exception 'This club is private. Send a request to join.';
      end if;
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

-- ---------- follow-up (migration private_club_stub_school) ----------
-- Stubs also carry the club's school, so students can find their school's private clubs
-- (the school filter and search). Same as above, plus 'school', c.data->>'school'
-- in both private_club_stubs() and the stub branch of club_preview().
