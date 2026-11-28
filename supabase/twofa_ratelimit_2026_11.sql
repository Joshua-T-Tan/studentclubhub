-- ============================================================
-- twofa_ratelimit_2026_11.sql (migrations: twofa_server_enforced,
-- rate_limits, twofa_pre_request)
--
-- 1) Two-step sign-in is enforced by the SERVER, not just the site.
--    The 2FA switch lives in account_security (users can't flip it with
--    their own metadata). For an account with 2FA on, a session only
--    counts once BOTH steps happened: the password (twofa_password_step,
--    called from a password session) and then the emailed code
--    (twofa_complete, called from the code session within 10 minutes).
--    Finished sessions are listed in twofa_sessions.
--    check_request() runs before every Data API request and refuses
--    anything else from an unfinished session; the identity helpers
--    (my_member_id, is_admin, owns_business, my_business_ids) also
--    return nothing for it, which covers Storage and Realtime.
--    Google sign-ins count as finished (Google runs its own 2-step).
-- 2) Rate limits: each account can only post so fast (chat, reviews,
--    reports, contact messages, join requests, partnership requests).
-- ============================================================

-- ---------- 1) 2FA ----------
create table if not exists public.account_security (
  user_id uuid primary key references auth.users (id) on delete cascade,
  twofa boolean not null default false,
  password_ok_at timestamptz
);
alter table public.account_security enable row level security;   -- no policies: functions only

create table if not exists public.twofa_sessions (
  session_id uuid primary key,
  user_id uuid not null references auth.users (id) on delete cascade,
  verified_at timestamptz not null default now()
);
alter table public.twofa_sessions enable row level security;     -- no policies: functions only

-- Did this session sign in with method m (optionally within the last `secs` seconds)?
create or replace function public._jwt_method(m text, secs int default null) returns boolean
language sql stable set search_path = public as $$
  select exists (
    select 1 from jsonb_array_elements(coalesce(auth.jwt()->'amr', '[]'::jsonb)) e
    where e->>'method' = m
      and (secs is null or coalesce((e->>'timestamp')::bigint, 0) > extract(epoch from now())::bigint - secs))
$$;

-- True unless this is an account with 2FA on whose session hasn't finished both steps.
create or replace function public.twofa_ok() returns boolean
language sql stable security definer set search_path = public as $$
  select auth.uid() is null
      or not coalesce((select s.twofa from account_security s where s.user_id = auth.uid()), false)
      or _jwt_method('oauth')
      or exists (select 1 from twofa_sessions t
                 where t.user_id = auth.uid() and t.session_id::text = coalesce(auth.jwt()->>'session_id', ''))
$$;

-- Step 1 (from the password session): does this account need the emailed code?
-- If so, remember that the password was right (good for 10 minutes).
create or replace function public.twofa_password_step() returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Please log in again.'; end if;
  if not coalesce((select twofa from account_security where user_id = auth.uid()), false) then return false; end if;
  if not _jwt_method('password', 600) then raise exception 'Please log in with your password again.'; end if;
  update account_security set password_ok_at = now() where user_id = auth.uid();
  return true;
end $$;

-- Step 2 (from the emailed-code session): finish two-step sign-in for THIS session.
create or replace function public.twofa_complete() returns boolean
language plpgsql security definer set search_path = public as $$
declare sid text := coalesce(auth.jwt()->>'session_id', '');
begin
  if auth.uid() is null or sid = '' then raise exception 'Please log in again.'; end if;
  if not coalesce((select twofa from account_security where user_id = auth.uid()), false) then return true; end if;
  if not _jwt_method('otp', 600) then raise exception 'Enter the code we emailed you.'; end if;
  if not exists (select 1 from account_security where user_id = auth.uid() and password_ok_at > now() - interval '10 minutes') then
    raise exception 'That took too long. Please log in with your password again.';
  end if;
  insert into twofa_sessions (session_id, user_id) values (sid::uuid, auth.uid()) on conflict (session_id) do nothing;
  update account_security set password_ok_at = null where user_id = auth.uid();
  delete from twofa_sessions where user_id = auth.uid() and verified_at < now() - interval '90 days';
  return true;
end $$;

-- Settings switch. Turning 2FA on keeps THIS session signed in; turning it off forgets finished sessions.
create or replace function public.set_twofa(p_on boolean) returns boolean
language plpgsql security definer set search_path = public as $$
declare sid text := coalesce(auth.jwt()->>'session_id', '');
begin
  if auth.uid() is null then raise exception 'Please log in again.'; end if;
  if not twofa_ok() then raise exception 'Finish signing in with the code we emailed you.'; end if;
  insert into account_security (user_id, twofa) values (auth.uid(), coalesce(p_on, false))
  on conflict (user_id) do update set twofa = excluded.twofa, password_ok_at = null;
  if p_on and sid <> '' then
    insert into twofa_sessions (session_id, user_id) values (sid::uuid, auth.uid()) on conflict (session_id) do nothing;
  elsif not p_on then
    delete from twofa_sessions where user_id = auth.uid();
  end if;
  return coalesce(p_on, false);
end $$;

create or replace function public.my_twofa() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select twofa from account_security where user_id = auth.uid()), false)
$$;

revoke all on function public.twofa_password_step() from public, anon;
revoke all on function public.twofa_complete() from public, anon;
revoke all on function public.set_twofa(boolean) from public, anon;
revoke all on function public.my_twofa() from public, anon;
grant execute on function public.twofa_password_step() to authenticated;
grant execute on function public.twofa_complete() to authenticated;
grant execute on function public.set_twofa(boolean) to authenticated;
grant execute on function public.my_twofa() to authenticated;

-- Identity helpers give an unfinished session no identity (covers Storage + Realtime too).
create or replace function public.my_member_id() returns text
language sql stable security definer set search_path = public as $$
  select member_id from profiles where user_id = auth.uid() and twofa_ok() limit 1
$$;
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select twofa_ok() and exists (select 1 from admins where lower(email) = lower(coalesce(auth.email(), '')))
$$;
create or replace function public.owns_business(bid text) returns boolean
language sql stable security definer set search_path = public as $$
  select twofa_ok() and exists (select 1 from businesses where id::text = bid and lower(owner_email) = lower(coalesce(auth.email(), '')))
$$;
create or replace function public.my_business_ids() returns setof uuid
language sql stable security definer set search_path = public as $$
  select id from businesses where twofa_ok() and lower(owner_email) = lower(coalesce(auth.email(), ''))
$$;

-- Runs before every Data API request (switched on in migration twofa_pre_request, below).
create or replace function public.check_request() returns void
language plpgsql security definer set search_path = public as $$
declare role_name text; path text;
begin
  begin
    role_name := nullif(current_setting('request.jwt.claims', true), '')::jsonb->>'role';
    path := coalesce(current_setting('request.path', true), '');
  exception when others then return;   -- never break a request over unreadable settings
  end;
  if role_name is distinct from 'authenticated' then return; end if;
  if twofa_ok() then return; end if;
  if path ~ 'rpc/(twofa_password_step|twofa_complete|my_twofa)$' then return; end if;
  raise sqlstate 'PGRST' using
    message = json_build_object('code', 'SCH2FA', 'message', 'Finish signing in with the code we emailed you.')::text,
    detail = json_build_object('status', 403)::text;
end $$;

-- ---------- 2) Rate limits ----------
-- How many rows of this kind did I (the caller) create in the window? Only ever counts your own.
create or replace function public._my_recent(tbl text, win interval) returns int
language plpgsql stable security definer set search_path = public as $$
declare mid text := my_member_id(); em text := lower(coalesce(auth.email(), '')); n int := 0; since timestamptz := now() - win;
begin
  if tbl = 'club_chat' then select count(*) into n from club_chat where sender_id = mid and created_at > since and not system;
  elsif tbl = 'club_reviews' then select count(*) into n from club_reviews where author_id = mid and created_at > since;
  elsif tbl = 'biz_reviews' then select count(*) into n from biz_reviews where author_id = mid and created_at > since;
  elsif tbl = 'site_reviews' then select count(*) into n from site_reviews where author_id = mid and created_at > since;
  elsif tbl = 'reports' then select count(*) into n from reports where (reporter_id = mid or lower(reporter_email) = em) and created_at > since;
  elsif tbl = 'contact_messages' then select count(*) into n from contact_messages where (member_id = mid or lower(sender_email) = em) and created_at > since;
  elsif tbl = 'club_join_requests' then select count(*) into n from club_join_requests where member_id = mid and created_at > since;
  elsif tbl = 'partner_agreements' then select count(*) into n from partner_agreements where created_at > since and owns_entity(a_type, a_id);
  end if;
  return coalesce(n, 0);
end $$;
revoke all on function public._my_recent(text, interval) from public, anon;
grant execute on function public._my_recent(text, interval) to authenticated;

-- trigger args: short window, max in it, long window, max in it, message
create or replace function public.trg_rate_limit() returns trigger
language plpgsql set search_path = public as $$
begin
  if not is_end_user() or is_admin() then return new; end if;
  if _my_recent(tg_table_name, tg_argv[0]::interval) >= tg_argv[1]::int
     or _my_recent(tg_table_name, tg_argv[2]::interval) >= tg_argv[3]::int then
    raise exception '%', tg_argv[4];
  end if;
  return new;
end $$;

drop trigger if exists rate_limit on public.club_chat;
create trigger rate_limit before insert on public.club_chat for each row
  execute function public.trg_rate_limit('1 minute', '15', '1 day', '500', 'You’re sending messages too fast. Wait a moment and try again.');
drop trigger if exists rate_limit on public.club_reviews;
create trigger rate_limit before insert on public.club_reviews for each row
  execute function public.trg_rate_limit('1 hour', '5', '1 day', '20', 'You’re doing that too often. Please wait a while and try again.');
drop trigger if exists rate_limit on public.biz_reviews;
create trigger rate_limit before insert on public.biz_reviews for each row
  execute function public.trg_rate_limit('1 hour', '5', '1 day', '20', 'You’re doing that too often. Please wait a while and try again.');
drop trigger if exists rate_limit on public.site_reviews;
create trigger rate_limit before insert on public.site_reviews for each row
  execute function public.trg_rate_limit('1 hour', '3', '1 day', '5', 'You’re doing that too often. Please wait a while and try again.');
drop trigger if exists rate_limit on public.reports;
create trigger rate_limit before insert on public.reports for each row
  execute function public.trg_rate_limit('1 hour', '5', '1 day', '20', 'You’re doing that too often. Please wait a while and try again.');
drop trigger if exists rate_limit on public.contact_messages;
create trigger rate_limit before insert on public.contact_messages for each row
  execute function public.trg_rate_limit('1 hour', '3', '1 day', '10', 'You’re doing that too often. Please wait a while and try again.');
drop trigger if exists rate_limit on public.club_join_requests;
create trigger rate_limit before insert on public.club_join_requests for each row
  execute function public.trg_rate_limit('1 hour', '10', '1 day', '30', 'You’re doing that too often. Please wait a while and try again.');
drop trigger if exists rate_limit on public.partner_agreements;
create trigger rate_limit before insert on public.partner_agreements for each row
  execute function public.trg_rate_limit('1 hour', '10', '1 day', '30', 'You’re doing that too often. Please wait a while and try again.');

create index if not exists club_chat_sender_time on public.club_chat (sender_id, created_at desc);

-- ---------- advisor hygiene: pin search_path ----------
alter function public.is_end_user() set search_path = public;
alter function public.trg_review_guard() set search_path = public;
alter function public.trg_biz_review_reply_guard() set search_path = public;
alter function public.trg_club_review_reply_guard() set search_path = public;

-- ---------- migration twofa_pre_request: switch on check_request() ----------
-- To undo in an emergency:  alter role authenticator reset pgrst.db_pre_request; notify pgrst, 'reload config';
alter role authenticator set pgrst.db_pre_request = 'public.check_request';
notify pgrst, 'reload config';
