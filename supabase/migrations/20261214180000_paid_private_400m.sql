begin;
create function public.activate_paid_private_400m(
  p_athlete uuid, p_display_name text, p_age integer, p_university text, p_objective text
) returns uuid language plpgsql security invoker set search_path = pg_catalog, public as $$
declare a public.athletes; pid uuid;
begin
  if not exists (select 1 from public.admin_profiles where user_id=auth.uid()) then
    raise exception 'Coach sign-in required' using errcode='42501';
  end if;
  select * into strict a from public.athletes where id=p_athlete for update;
  if a.access_status is distinct from 'pending' or a.athlete_type is distinct from 'school'
    or a.athlete_user_id is null or a.parent_user_id is not null or a.programme_id is not null
    or a.cohort_id is not null or a.organization_id is not null then
    raise exception 'Select a pending linked school athlete without an assignment';
  end if;
  if coalesce(length(btrim(p_display_name)),0) not between 1 and 100
    or p_age is null or p_age not between 1 and 100
    or coalesce(length(btrim(p_university)),0) not between 1 and 200
    or coalesce(length(btrim(p_objective)),0) not between 1 and 200 then
    raise exception 'Complete the athlete details';
  end if;
  insert into public.programmes(name,duration_weeks,event_focus,status)
    values(a.full_name || ' — 400m Performance Development',4,'400m','live') returning id into pid;
  insert into public.programme_weeks(programme_id,week_number,phase,status)
    values(pid,1,'Aerobic Foundation','draft');
  update public.athletes set display_name=btrim(p_display_name), athlete_type='private',
    access_status='active', access_reason='manual_payment', payment_status='manually_confirmed',
    paid=true, programme_id=pid, current_week=1, current_phase='Aerobic Foundation', events=array['400m'],
    admin_notes=concat_ws(E'\n',nullif(a.admin_notes,''),format('Age %s · %s · %s',p_age,btrim(p_university),btrim(p_objective))),
    updated_at=now() where id=a.id;
  return pid;
end $$;
revoke all on function public.activate_paid_private_400m(uuid,text,integer,text,text) from public,anon,service_role;
grant execute on function public.activate_paid_private_400m(uuid,text,integer,text,text) to authenticated;
commit;
