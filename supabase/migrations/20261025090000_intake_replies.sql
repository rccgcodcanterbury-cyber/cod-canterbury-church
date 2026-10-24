-- Replies sent from the church office to someone who filled in a form.
-- record_kind is stored on the row so access can be checked without a join:
-- prayer replies stay administrator-only, exactly like the prayer requests.
create table if not exists public.intake_replies (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  reply_key uuid not null unique,
  record_kind text not null check (record_kind in ('contact', 'prayer', 'first_time_visitor', 'testimony')),
  record_id uuid not null,
  sent_by uuid references auth.users(id) on delete set null,
  sent_by_email text check (sent_by_email is null or char_length(sent_by_email) <= 254),
  body text not null check (char_length(trim(body)) between 1 and 5000)
);
create index if not exists intake_replies_record_idx
  on public.intake_replies (record_kind, record_id, created_at);

alter table public.intake_replies enable row level security;
revoke all on public.intake_replies from public, anon, authenticated;
grant select, insert on public.intake_replies to authenticated;
grant all on public.intake_replies to service_role;

-- Administrators only. If other church office roles are added later, widen these
-- two policies rather than opening the table up.
-- Dropped first so this script can be run again safely.
drop policy if exists "Administrators read replies" on public.intake_replies;
drop policy if exists "Administrators record their own replies" on public.intake_replies;

create policy "Administrators read replies" on public.intake_replies
  for select to authenticated using (private.has_staff_role(array['admin']));

create policy "Administrators record their own replies" on public.intake_replies
  for insert to authenticated with check (
    sent_by = (select auth.uid()) and private.has_staff_role(array['admin'])
  );
