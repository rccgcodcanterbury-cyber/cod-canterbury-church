-- Three church office areas: the main church (admin) sees everything, while the
-- Audacious and CITIYOUTHS admins see only what came from their own website.
-- Prayer requests stay with the main church administrator wherever they came from.
alter table private.staff_roles drop constraint if exists staff_roles_role_check;
alter table private.staff_roles add constraint staff_roles_role_check
  check (role in ('admin', 'audacious_admin', 'youth_admin', 'testimony_reviewer', 'pastoral_contact', 'media_editor', 'viewer'));

-- The website a staff member is limited to: null means the whole church.
create or replace function private.caller_site()
returns text language sql stable security definer set search_path = ''
as $$
  select case
    when private.has_staff_role(array['admin']) then null
    when private.has_staff_role(array['audacious_admin']) then 'audacious'
    when private.has_staff_role(array['youth_admin']) then 'youth'
  end
$$;
revoke all on function private.caller_site() from public, anon, authenticated;

-- Enquiries: ministry admins see their own site's, never prayer requests.
drop policy if exists "Staff read enquiries; prayer is admin only" on public.contact_enquiries;
drop policy if exists "Staff update enquiries; prayer is admin only" on public.contact_enquiries;
drop policy if exists "Church office reads enquiries" on public.contact_enquiries;
drop policy if exists "Church office updates enquiries" on public.contact_enquiries;

create policy "Church office reads enquiries" on public.contact_enquiries
  for select to authenticated using (
    private.has_staff_role(array['admin'])
    or (topic <> 'prayer' and (
      private.has_staff_role(array['pastoral_contact'])
      or (private.has_staff_role(array['audacious_admin']) and source = 'audacious')
      or (private.has_staff_role(array['youth_admin']) and source = 'youth')
    ))
  );

create policy "Church office updates enquiries" on public.contact_enquiries
  for update to authenticated
  using (
    private.has_staff_role(array['admin'])
    or (topic <> 'prayer' and (
      private.has_staff_role(array['pastoral_contact'])
      or (private.has_staff_role(array['audacious_admin']) and source = 'audacious')
      or (private.has_staff_role(array['youth_admin']) and source = 'youth')
    ))
  )
  with check (
    private.has_staff_role(array['admin'])
    or (topic <> 'prayer' and (
      private.has_staff_role(array['pastoral_contact'])
      or (private.has_staff_role(array['audacious_admin']) and source = 'audacious')
      or (private.has_staff_role(array['youth_admin']) and source = 'youth')
    ))
  );

-- Replies carry the site they belong to, so a ministry admin only sees their own.
alter table public.intake_replies add column if not exists source text;
grant insert (reply_key, record_kind, record_id, sent_by, sent_by_email, body, source)
  on public.intake_replies to authenticated;

drop policy if exists "Administrators read replies" on public.intake_replies;
drop policy if exists "Administrators record their own replies" on public.intake_replies;
drop policy if exists "Church office reads replies" on public.intake_replies;
drop policy if exists "Church office records its own replies" on public.intake_replies;

create policy "Church office reads replies" on public.intake_replies
  for select to authenticated using (
    private.has_staff_role(array['admin'])
    or (record_kind = 'contact' and (
      (private.has_staff_role(array['audacious_admin']) and source = 'audacious')
      or (private.has_staff_role(array['youth_admin']) and source = 'youth')
    ))
  );

create policy "Church office records its own replies" on public.intake_replies
  for insert to authenticated with check (
    sent_by = (select auth.uid())
    and (
      private.has_staff_role(array['admin'])
      or (record_kind = 'contact' and (
        (private.has_staff_role(array['audacious_admin']) and source = 'audacious')
        or (private.has_staff_role(array['youth_admin']) and source = 'youth')
      ))
    )
  );

-- Website figures, limited to the caller's own site unless they are the administrator.
drop function if exists private.site_totals(date, date);
create or replace function private.site_totals(p_from date, p_to date, p_site text)
returns jsonb language sql stable set search_path = ''
as $$
  with e as (
    select event, site, path, visitor, (created_at at time zone 'Europe/London')::date as day
    from public.site_events
    where created_at >= (p_from::timestamp at time zone 'Europe/London')
      and created_at < ((p_to + 1)::timestamp at time zone 'Europe/London')
      and (p_site is null or site = p_site)
  )
  select jsonb_build_object(
    'pageviews', count(*) filter (where event = 'pageview'),
    'visitors', (select count(*) from (select distinct day, visitor from e where visitor is not null) v),
    'give_page_views', count(*) filter (where event = 'pageview' and site = 'main' and path like '/give/%'),
    'give_clicks', count(*) filter (where event = 'give_click'),
    'visit_clicks', count(*) filter (where event = 'visit_click'),
    'directions_clicks', count(*) filter (where event = 'directions_click'),
    'sermon_plays', count(*) filter (where event = 'sermon_play'),
    'form_submits', count(*) filter (where event = 'form_submit'),
    'social_clicks', count(*) filter (where event = 'social_click')
  )
  from e;
$$;
revoke all on function private.site_totals(date, date, text) from public, anon, authenticated;

create or replace function public.site_traffic_report(p_days integer default 30)
returns jsonb language plpgsql stable security definer set search_path = ''
as $$
declare
  v_days integer := least(greatest(coalesce(p_days, 30), 1), 400);
  v_to date := (now() at time zone 'Europe/London')::date;
  v_from date := v_to - (least(greatest(coalesce(p_days, 30), 1), 400) - 1);
  v_site text;
  v_sites text[];
  result jsonb;
begin
  if (select auth.uid()) is null
    or not private.has_staff_role(array['admin', 'audacious_admin', 'youth_admin']) then
    raise exception 'Not authorised to view website traffic' using errcode = '42501';
  end if;
  v_site := private.caller_site();
  v_sites := case when v_site is null then array['main', 'audacious', 'youth'] else array[v_site] end;

  with e as (
    select event, site, path, label, referrer_host, device, country, visitor,
      (created_at at time zone 'Europe/London')::date as day
    from public.site_events
    where created_at >= (v_from::timestamp at time zone 'Europe/London')
      and created_at < ((v_to + 1)::timestamp at time zone 'Europe/London')
      and (v_site is null or site = v_site)
  )
  select jsonb_build_object(
    'from', v_from,
    'to', v_to,
    'scope', coalesce(v_site, 'all'),
    'totals', private.site_totals(v_from, v_to, v_site),
    'previous', private.site_totals(v_from - v_days, v_from - 1, v_site),
    'daily', coalesce((
      select jsonb_agg(jsonb_build_object('day', d.day::date, 'site', s.site,
        'pageviews', coalesce(a.pageviews, 0), 'visitors', coalesce(a.visitors, 0), 'give_clicks', coalesce(a.give_clicks, 0))
        order by d.day, s.site)
      from generate_series(v_from, v_to, interval '1 day') as d(day)
      cross join unnest(v_sites) as s(site)
      left join (
        select day, site, count(*) filter (where event = 'pageview') pageviews,
          count(distinct visitor) visitors, count(*) filter (where event = 'give_click') give_clicks
        from e group by day, site
      ) a on a.day = d.day::date and a.site = s.site
    ), '[]'::jsonb),
    'sites', (
      select jsonb_object_agg(s.site, jsonb_build_object('pageviews', coalesce(x.pageviews, 0), 'visitors', coalesce(x.visitors, 0)))
      from unnest(v_sites) as s(site)
      left join (select site, count(*) filter (where event = 'pageview') pageviews,
              count(distinct (day, visitor)) filter (where visitor is not null) visitors
            from e group by site) x on x.site = s.site
    ),
    'pages', coalesce((
      select jsonb_agg(jsonb_build_object('site', site, 'path', path, 'pageviews', amount) order by amount desc, site, path)
      from (select site, path, count(*) amount from e where event = 'pageview'
            group by site, path order by amount desc, site, path limit 10) p
    ), '[]'::jsonb),
    'referrers', coalesce((
      select jsonb_agg(jsonb_build_object('host', host, 'visits', amount) order by amount desc, host)
      from (select coalesce(referrer_host, 'direct') host, count(*) amount from e where event = 'pageview'
            group by 1 order by amount desc, 1 limit 8) r
    ), '[]'::jsonb),
    'devices', coalesce((
      select jsonb_object_agg(device, amount)
      from (select device, count(*) amount from e where event = 'pageview' group by device) d
    ), '{}'::jsonb),
    'countries', coalesce((
      select jsonb_agg(jsonb_build_object('country', country, 'pageviews', amount) order by amount desc, country)
      from (select country, count(*) amount from e where event = 'pageview' and country is not null
            group by country order by amount desc, country limit 6) c
    ), '[]'::jsonb),
    'clicks', coalesce((
      select jsonb_agg(jsonb_build_object('event', event, 'label', label, 'site', site, 'count', amount) order by amount desc, event)
      from (select event, label, site, count(*) amount from e where event <> 'pageview'
            group by event, label, site order by amount desc, event limit 25) k
    ), '[]'::jsonb)
  ) into result;
  return result;
end;
$$;
revoke all on function public.site_traffic_report(integer) from public, anon;
grant execute on function public.site_traffic_report(integer) to authenticated;
