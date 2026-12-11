-- Existing data is preserved. The constraint applies to new writes, including
-- updates to consent on an already-shared testimony.
alter table public.testimonies
  add constraint testimony_requires_online_sharing_consent
  check (status <> 'shared' or online_sharing_consent) not valid,
  add column last_status_review_event_id uuid;

revoke update on public.testimonies from public, anon, authenticated, service_role;
revoke update (status, closed_at) on public.testimonies from public, anon, authenticated, service_role;
revoke insert, update, delete, truncate on public.testimony_review_events from public, anon, authenticated, service_role;
revoke insert (testimony_id, review_key, reviewer_id, action, member_message, proposed_wording, member_confirmed_wording)
  on public.testimony_review_events from public, anon, authenticated, service_role;
drop policy "Testimony staff may add review history" on public.testimony_review_events;

create function private.testimony_review_action(p_status text)
returns text
language sql
immutable
set search_path = ''
as $$
  select case p_status when 'submitted' then 'reopened' when 'in_review' then 'review_started' else p_status end;
$$;
revoke all on function private.testimony_review_action(text) from public, anon, authenticated, service_role;

create function private.log_testimony_status_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  reviewer uuid := (select auth.uid());
begin
  if tg_op = 'INSERT' then
    if new.status is distinct from 'submitted' then
      raise exception 'A new testimony must start as submitted' using errcode = '23514';
    end if;
    return new;
  end if;

  if reviewer is null or not private.has_staff_role(array['admin', 'testimony_reviewer']) then
    raise exception 'Not authorised to change testimony status' using errcode = '42501';
  end if;
  if new.status = 'shared' and not new.online_sharing_consent then
    raise exception 'Online sharing consent is required before marking a testimony as shared' using errcode = '42501';
  end if;

  insert into public.testimony_review_events (testimony_id, review_key, reviewer_id, action)
  values (old.id, gen_random_uuid(), reviewer, private.testimony_review_action(new.status))
  returning id into new.last_status_review_event_id;

  new.closed_at := case when new.status in ('declined', 'delivered', 'shared') then now() else null end;
  return new;
end;
$$;
revoke all on function private.log_testimony_status_change() from public, anon, authenticated, service_role;

create trigger require_initial_testimony_status
  before insert on public.testimonies
  for each row execute function private.log_testimony_status_change();

create trigger log_testimony_status_change
  before update on public.testimonies
  for each row
  when (old.status is distinct from new.status)
  execute function private.log_testimony_status_change();

create or replace function public.record_testimony_review(
  p_testimony_id uuid,
  p_review_key uuid,
  p_status text,
  p_action text,
  p_member_message text default null,
  p_proposed_wording text default null,
  p_member_confirmed_wording boolean default false
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  reviewer uuid := (select auth.uid());
  testimony public.testimonies%rowtype;
  prior_review public.testimony_review_events%rowtype;
  event_id uuid;
  review_message text := nullif(trim(p_member_message), '');
  review_wording text := nullif(trim(p_proposed_wording), '');
  member_confirmed boolean := coalesce(p_member_confirmed_wording, false);
begin
  if reviewer is null or not private.has_staff_role(array['admin', 'testimony_reviewer']) then
    raise exception 'Not authorised to review testimonies' using errcode = '42501';
  end if;

  if p_review_key is null or p_status is null or p_action is null
    or p_status not in ('submitted', 'in_review', 'changes_requested', 'approved', 'declined', 'scheduled', 'delivered', 'shared') then
    raise exception 'Invalid testimony review action' using errcode = '22023';
  end if;
  if p_action <> private.testimony_review_action(p_status)
    and not (p_status = 'submitted' and p_action in ('assigned', 'revision_received')) then
    raise exception 'Review action must match the selected testimony status' using errcode = '22023';
  end if;

  select t.* into testimony from public.testimonies as t where t.id = p_testimony_id for update;
  if not found then
    raise exception 'Testimony not found' using errcode = 'P0002';
  end if;

  select e.* into prior_review from public.testimony_review_events as e where e.review_key = p_review_key;
  if found then
    if prior_review.testimony_id = p_testimony_id and prior_review.reviewer_id = reviewer then
      return;
    end if;
    raise exception 'Review key has already been used' using errcode = '23505';
  end if;

  if p_status = 'shared' and not testimony.online_sharing_consent then
    raise exception 'Online sharing consent is required before marking a testimony as shared' using errcode = '42501';
  end if;
  if p_status = 'approved' and review_wording is not null and not member_confirmed then
    raise exception 'The member must confirm proposed edited wording before approval' using errcode = '42501';
  end if;

  if testimony.status = p_status then
    insert into public.testimony_review_events
      (testimony_id, review_key, reviewer_id, action, member_message, proposed_wording, member_confirmed_wording)
    values
      (p_testimony_id, p_review_key, reviewer, p_action, review_message, review_wording, member_confirmed);
    return;
  end if;

  -- The trigger records the actual transition. Attach the submitted review
  -- details to that event before committing either write.
  update public.testimonies as t set status = p_status where t.id = p_testimony_id
  returning t.last_status_review_event_id into event_id;

  update public.testimony_review_events as e
  set review_key = p_review_key,
      member_message = review_message,
      proposed_wording = review_wording,
      member_confirmed_wording = member_confirmed
  where e.id = event_id;
  if not found then
    raise exception 'Testimony status change did not record a review event';
  end if;
end;
$$;

revoke all on function public.record_testimony_review(uuid, uuid, text, text, text, text, boolean)
  from public, anon, authenticated, service_role;
grant execute on function public.record_testimony_review(uuid, uuid, text, text, text, text, boolean) to authenticated;
