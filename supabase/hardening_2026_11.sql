-- ============================================================
-- hardening_2026_11.sql (migrations: admin_requires_2fa, advisor_cleanup,
-- fresh_login_for_danger)
--
-- A) Admin powers need two-step sign-in: is_admin() is true only for an
--    admin whose account has 2FA on (and whose session finished both steps),
--    or who signed in with Google. A stolen admin password alone gets nothing.
--    admin_needs_2fa() lets the site tell an admin why the tools are locked.
-- B) Advisor cleanups: save_club gets a fixed search_path, and
--    _consume_invite_code only runs from inside the club/business triggers
--    (a direct RPC call can't burn someone's invite code).
-- ============================================================

-- ---------- A) admins must use 2FA ----------
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select twofa_ok()
     and (_jwt_method('oauth') or coalesce((select s.twofa from account_security s where s.user_id = auth.uid()), false))
     and exists (select 1 from admins where lower(email) = lower(coalesce(auth.email(), '')))
$$;

-- Am I an admin who still needs to turn on 2FA (or finish signing in)? Only ever about the caller.
create or replace function public.admin_needs_2fa() returns boolean
language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and not is_admin()
     and exists (select 1 from admins where lower(email) = lower(coalesce(auth.email(), '')))
$$;
revoke all on function public.admin_needs_2fa() from public, anon;
grant execute on function public.admin_needs_2fa() to authenticated;

-- ---------- B) advisor cleanups ----------
alter function public.save_club(text, jsonb, text[]) set search_path = public;

create or replace function public._consume_invite_code(p_code text, p_kind text, p_id text, p_name text, p_public_id text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if pg_trigger_depth() = 0 then raise exception 'Invite codes are used by creating a club or business.'; end if;
  update invite_codes set used_kind = p_kind, used_id = p_id, used_name = p_name, used_public_id = p_public_id, used_by = my_member_id(), used_at = now()
   where upper(code) = upper(trim(coalesce(p_code, ''))) and active and used_at is null;
  if not found then raise exception 'That invite code isn''t valid (or it was already used).'; end if;
end $$;

-- ---------- C) fresh login for dangerous actions (migration fresh_login_for_danger) ----------
-- Deleting your account, deleting a club and handing off a presidency need a login from the
-- last 10 minutes: any sign-in method on this session, or a password re-check recorded by
-- confirm_reauth() (called by the site from a throwaway password session, so the real session
-- isn't replaced). A stolen session token alone can't do these.
alter table public.account_security add column if not exists reauth_at timestamptz;

create or replace function public._fresh_login(secs int default 600) returns boolean
language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and (
    _jwt_method('password', secs) or _jwt_method('otp', secs) or _jwt_method('oauth', secs)
    or exists (select 1 from account_security where user_id = auth.uid() and reauth_at > now() - make_interval(secs => secs)))
$$;
revoke all on function public._fresh_login(int) from public, anon, authenticated;

create or replace function public.confirm_reauth() returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not _jwt_method('password', 120) then raise exception 'Please enter your password again.'; end if;
  insert into account_security (user_id, reauth_at) values (auth.uid(), now())
  on conflict (user_id) do update set reauth_at = now();
  return true;
end $$;
revoke all on function public.confirm_reauth() from public, anon;
grant execute on function public.confirm_reauth() to authenticated;

-- confirm_reauth runs from a password-only session, which (for 2FA accounts) check_request would refuse.
create or replace function public.check_request() returns void
language plpgsql security definer set search_path = public as $$
declare role_name text; path text;
begin
  begin
    role_name := nullif(current_setting('request.jwt.claims', true), '')::jsonb->>'role';
    path := coalesce(current_setting('request.path', true), '');
  exception when others then return;
  end;
  if role_name is distinct from 'authenticated' then return; end if;
  if twofa_ok() then return; end if;
  if path ~ 'rpc/(twofa_password_step|twofa_complete|my_twofa|confirm_reauth)$' then return; end if;
  raise sqlstate 'PGRST' using
    message = json_build_object('code', 'SCH2FA', 'message', 'Finish signing in with the code we emailed you.')::text,
    detail = json_build_object('status', 403)::text;
end $$;

create or replace function public.delete_my_account() returns void
language plpgsql security definer set search_path = public, auth as $$
declare mid text := my_member_id();
begin
  if auth.uid() is null then raise exception 'Please log in again.'; end if;
  if not _fresh_login() then raise exception 'For your security, please confirm it’s you first.'; end if;
  if mid is not null and exists (select 1 from clubs where data->>'verifiedOwner' = mid) then
    raise exception 'Hand off the presidency or delete your clubs first.'; end if;
  if exists (select 1 from businesses where lower(owner_email) = lower(auth.email())) then
    raise exception 'Delete your business listing first.'; end if;
  if mid is not null then delete from club_members where member_id = mid; end if;
  delete from profiles where user_id = auth.uid();
  delete from auth.users where id = auth.uid();
end $$;

create or replace function public.delete_club(p_id text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not (is_club_owner(p_id) or is_admin()) then raise exception 'Only the President can delete this club.'; end if;
  if not _fresh_login() then raise exception 'For your security, please confirm it’s you first.'; end if;
  update partner_agreements set status = 'ended' where status in ('pending', 'launched')
    and ((a_type = 'club' and a_id = p_id) or (b_type = 'club' and b_id = p_id));
  delete from club_members where club_id = p_id;
  delete from club_chat where club_id = p_id;
  delete from club_reviews where club_id = p_id;
  delete from verification_requests where kind = 'club' and entity_id = p_id;
  delete from clubs where id = p_id;
end $$;

-- Clubs are deleted only through delete_club() (which checks the fresh login); admins may still delete directly.
drop policy if exists "clubs delete" on public.clubs;
create policy "clubs delete" on public.clubs for delete using (is_admin());

create or replace function public.transfer_presidency(p_club text, p_member text, p_leave boolean default false) returns void
language plpgsql security definer set search_path = public as $$
declare me text := my_member_id(); their_role text; their_name text; my_name text;
begin
  if me is null or not is_club_owner(p_club) then raise exception 'Only the President can hand off the club.'; end if;
  if not _fresh_login() then raise exception 'For your security, please confirm it’s you first.'; end if;
  if p_member is null or p_member = me then raise exception 'Pick another member to be President.'; end if;
  select role, name into their_role, their_name from club_members where club_id = p_club and member_id = p_member;
  if not found then raise exception 'That person isn’t a member of this club anymore.'; end if;
  select name into my_name from club_members where club_id = p_club and member_id = me;
  my_name := coalesce(my_name, (select name from profiles where member_id = me), 'The former President');
  their_role := coalesce(nullif(their_role, 'President'), 'Member');
  if p_leave then delete from club_members where club_id = p_club and member_id = me;
  else update club_members set role = their_role where club_id = p_club and member_id = me; end if;
  update club_members set role = 'President' where club_id = p_club and member_id = p_member;
  update clubs set updated_at = now(),
    data = jsonb_set(data, '{verifiedOwner}', to_jsonb(p_member)) || jsonb_build_object('leaders',
      (select coalesce(jsonb_agg(case when l->>'role' = 'President' then jsonb_set(l, '{name}', to_jsonb(their_name)) else l end), '[]'::jsonb)
         from jsonb_array_elements(case when jsonb_typeof(data->'leaders') = 'array' then data->'leaders' else '[]'::jsonb end) l))
   where id = p_club;
  insert into club_chat (club_id, sender_id, sender_name, system, text) values (p_club, me, 'System', true,
    case when p_leave then their_name || ' is now President; ' || my_name || ' left the club.'
         else their_name || ' is now President; ' || my_name || ' is now ' || their_role || '.' end);
end $$;
