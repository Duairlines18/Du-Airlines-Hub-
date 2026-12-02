-- Deploy together with the Control Room and the receipt verifier.
begin;
create schema if not exists delivery_private;
revoke all on schema delivery_private from public, anon, authenticated;
create table public.week_delivery_receipts (
 id uuid primary key default gen_random_uuid(),
 programme_week_id uuid not null references public.programme_weeks(id),
 target_type text not null check (target_type in ('athlete','cohort')),
 target_id uuid not null,
 revision text not null,
 approved_by uuid not null,
 published_at timestamptz not null default now(),
 verified_at timestamptz,
 version_id uuid not null references public.programme_versions(id),
 unique (programme_week_id,target_type,target_id,revision)
);
alter table public.week_delivery_receipts enable row level security;
revoke all on public.week_delivery_receipts from public, anon, authenticated;
grant select on public.week_delivery_receipts to authenticated;
create policy coach_receipts on public.week_delivery_receipts for select to authenticated
 using (exists(select 1 from public.admin_profiles where user_id=(select auth.uid())));
grant select on public.week_delivery_receipts to service_role;

create function delivery_private.require_coach() returns void language plpgsql stable
set search_path = pg_catalog,public as $$
begin
 if not exists(select 1 from public.admin_profiles where user_id=auth.uid()) then
   raise exception 'Coach sign-in required' using errcode='42501';
 end if;
end $$;

create function delivery_private.week_snapshot(w public.programme_weeks) returns jsonb
language sql stable set search_path = pg_catalog,public as $$
 select jsonb_build_object('week',to_jsonb(w)-array['status','verification_status','published_at','updated_at'],
  'days',coalesce((select jsonb_agg(jsonb_build_object('day',to_jsonb(d),'blocks',
    coalesce((select jsonb_agg(to_jsonb(b) order by b.sort_order,b.id) from public.session_blocks b where b.training_day_id=d.id),'[]'::jsonb))
    order by d.sort_order,d.id) from public.training_days d where d.programme_week_id=w.id),'[]'::jsonb))
$$;

create function delivery_private.has_demo(e public.exercises) returns boolean
language sql immutable as $$
 select coalesce(e.active and case when nullif(trim(e.video_url),'') is null then e.video_id ~ '^[A-Za-z0-9_-]{11}$'
 else trim(e.video_url) ~* '^https://(((www\.|m\.)?youtube\.com|(www\.)?youtube-nocookie\.com)/(watch\?([^#]*&)?v=[A-Za-z0-9_-]{11}(&[^#]*)?|((shorts|embed)/[A-Za-z0-9_-]{11}/?)(\?[^#]*)?)|(www\.)?youtu\.be/[A-Za-z0-9_-]{11}/?(\?[^#]*)?)(#.*)?$' end,false)
$$;

create function delivery_private.block_issues(c jsonb) returns setof text
language plpgsql stable set search_path=pg_catalog,public as $$
declare k text; r record; v_code text; idx integer; e public.exercises; matched integer;
 items jsonb:=coalesce(c->'items','[]'); rx jsonb:=coalesce(c->'prescriptions','[]'); links jsonb:=coalesce(c->'video_links','[]');
begin
 foreach k in array array['items','prescriptions','video_links','exerciseCodes'] loop
  if c ? k and jsonb_typeof(c->k)<>'array' then return next k||' must be a list'; return; end if;
 end loop;
 if jsonb_array_length(items)+jsonb_array_length(rx)=0 and
   (jsonb_typeof(c->'instruction') is distinct from 'string' or coalesce(c->>'instruction','') !~ '[^[:space:]]') then return next 'Add workout content'; end if;
 for r in select value p,ordinality n from jsonb_array_elements(rx) with ordinality loop
  if nullif(r.p->>'exerciseCode','') is null then
   if jsonb_typeof(r.p->'instruction') is distinct from 'string' or coalesce(r.p->>'instruction','') !~ '[^[:space:]]' then return next format('Prescription %s: add an exercise or instruction',r.n); end if;
  elsif jsonb_typeof(r.p->'dosage') is distinct from 'string' or coalesce(r.p->>'dosage','') !~ '[^[:space:]]' then return next format('Prescription %s: enter dosage',r.n); end if;
  foreach k in array array['exerciseCode','alternativeExerciseCode'] loop
   v_code:=r.p->>k;
   if nullif(v_code,'') is not null and not exists(select 1 from public.exercises x where x.code=v_code and delivery_private.has_demo(x)) then
    return next format('Prescription %s: %s %s needs an active library demo',r.n,k,v_code);
   end if;
  end loop;
 end loop;
 for v_code in select jsonb_array_elements_text(c->'exerciseCodes') loop
  if not exists(select 1 from public.exercises x where x.code=v_code and delivery_private.has_demo(x)) then return next format('Exercise %s needs an active library demo',v_code); end if;
 end loop;
 for r in select value p,ordinality n from jsonb_array_elements(links) with ordinality loop
  if jsonb_typeof(r.p->'item_index') is distinct from 'number' or coalesce(r.p->>'item_index','') !~ '^[0-9]{1,8}$' then return next format('Demo %s: invalid row',r.n); continue; end if;
  idx:=(r.p->>'item_index')::integer;
  -- The production sync trigger emits prescription-indexed links on structured-only blocks.
  if (c ? 'items' and jsonb_typeof(items->idx) is distinct from 'string') or
     (not (c ? 'items') and nullif(rx->idx->>'exerciseCode','') is null) then return next format('Demo %s: row %s is missing',r.n,idx+1); continue; end if;
  select count(*) into matched from public.exercises x where x.name=r.p->>'exercise' and x.active;
  if matched<>1 then return next format('Demo %s: select one active library exercise',r.n); continue; end if;
  select * into e from public.exercises x where x.name=r.p->>'exercise' and x.active;
  if not delivery_private.has_demo(e) or (nullif(r.p->>'video_url','') is not null and nullif(e.video_url,'') is not null and r.p->>'video_url'<>e.video_url) then return next format('Demo %s: refresh library video for %s',r.n,e.code); end if;
  if (not (c ? 'items') or (c->'videoLinksAlignWithPrescriptions'='true'::jsonb and jsonb_array_length(items)=jsonb_array_length(rx))) and nullif(rx->idx->>'exerciseCode','') is not null and rx->idx->>'exerciseCode'<>e.code then return next format('Demo %s: wrong exercise for row %s',r.n,idx+1); end if;
 end loop;
 for r in select value p,ordinality n from jsonb_array_elements(items) with ordinality loop
  if jsonb_typeof(r.p)<>'string' or r.p#>>'{}' !~ '[^[:space:]]' then return next format('Instruction %s is empty',r.n); end if;
  if c->'requiresDemo'='true'::jsonb and not exists(select 1 from jsonb_array_elements(links) l where l->>'item_index'=(r.n-1)::text) then return next format('Instruction %s needs a reviewed demo',r.n); end if;
 end loop;
end $$;

create function delivery_private.review_week(p_target_type text,p_target_id uuid,p_week_number integer)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog,public as $$
declare a public.athletes; c public.cohorts; w public.programme_weeks; pid uuid; tid uuid; cur integer;
 issues text[]:='{}'; snap jsonb; d jsonb; b jsonb; issue text; n integer; rev text; lib text;
 audience uuid[]; recipient jsonb; selected_week uuid; source_weeks integer; rec public.week_delivery_receipts;
begin
 if p_target_type='athlete' then
  select * into a from public.athletes where id=p_target_id;
  pid:=a.programme_id; cur:=a.current_week; audience:=array[a.id];
  if a.parent_user_id is null and a.athlete_user_id is null then issues:=array_append(issues,'Link the intended recipient account before publishing a direct programme'); end if;
  if a.access_status is distinct from 'active' then issues:=array_append(issues,'Athlete access is inactive'); end if;
  if (a.parent_user_id is not null or a.athlete_user_id is not null) and not coalesce(
    (a.access_reason,a.payment_status) in (('stripe','paid'),('manual_payment','manually_confirmed'),('complimentary','not_required')),false)
    then issues:=array_append(issues,'Review the existing account entitlement'); end if;
  if pid is null then issues:=array_append(issues,'Select the assigned cohort to publish an inherited programme'); end if;
  if not exists(select 1 from public.programmes where id=pid and status='live') then issues:=array_append(issues,'The assigned programme must be live'); end if;
  recipient:=jsonb_build_array(a.id,pid,a.exercise_substitutions,a.access_status,a.parent_user_id,a.athlete_user_id,a.access_reason,a.payment_status);
 elsif p_target_type='cohort' then
  select * into c from public.cohorts where id=p_target_id;
  pid:=c.programme_id; cur:=c.current_week;
  if c.status is distinct from 'live' then issues:=array_append(issues,'The cohort is inactive'); end if;
  if nullif(c.tier,'') is not null then
   select count(*),(array_agg(id))[1] into n,tid from public.programme_tiers where programme_id=pid and name=c.tier;
   if n<>1 then issues:=array_append(issues,'Resolve the assigned school tier'); end if;
  end if;
  select array_agg(id order by id) into audience from public.athletes where cohort_id=c.id and programme_id is null and access_status='active';
  recipient:=jsonb_build_array(c.id,pid,tid,audience,c.status);
 else raise exception 'Select an athlete or cohort'; end if;
 if p_week_number is null or p_week_number<1 or cur is null or p_week_number not between cur and cur+1 then issues:=array_append(issues,'Select the current or immediately following week'); end if;
 if exists(select 1 from public.weekly_checkin_holds where athlete_id=any(audience) and released_at is null) then issues:=array_append(issues,'An assigned athlete has an open readiness hold. Review it in Check-ins'); end if;
 select count(*),(array_agg(id))[1] into source_weeks,selected_week from public.programme_weeks where programme_id=pid and tier_id is not distinct from tid and week_number=p_week_number;
 if source_weeks<>1 then return jsonb_build_object('issues',array_append(issues,case when source_weeks=0 then 'No draft for the assigned week and tier' else 'Multiple matching week records' end)); end if;
 select * into w from public.programme_weeks where id=selected_week;
 if w.status not in ('draft','scheduled','live','completed') then issues:=array_append(issues,'Week status does not permit publication'); end if;
 if w.published_at is null and (
    exists(select 1 from public.athletes x where w.tier_id is null and x.programme_id=pid and x.access_status='active' and x.current_week=p_week_number and not(p_target_type='athlete' and x.id=p_target_id))
    or exists(select 1 from public.cohorts x left join public.programme_tiers t on t.programme_id=x.programme_id and t.name=x.tier
      where x.programme_id=pid and x.status='live' and x.current_week=p_week_number and ((x.tier is null and w.tier_id is null) or t.id=w.tier_id)
      and not(p_target_type='cohort' and x.id=p_target_id))) then
   issues:=array_append(issues,'Another active recipient already points at this unpublished week. Reconcile the shared assignment before release');
 end if;
 snap:=delivery_private.week_snapshot(w);
 if jsonb_array_length(snap->'days')=0 then issues:=array_append(issues,'Add a training day'); end if;
 for d in select jsonb_array_elements(snap->'days') loop
  if jsonb_array_length(d->'blocks')=0 then issues:=array_append(issues,format('%s: add a block',d->'day'->>'day_key')); end if;
  for b in select jsonb_array_elements(d->'blocks') loop
   for issue in select * from delivery_private.block_issues(b->'content') loop
    issues:=array_append(issues,format('%s · %s: %s',d->'day'->>'day_key',coalesce(b->>'title','Workout'),issue));
   end loop;
  end loop;
 end loop;
 select md5(coalesce(jsonb_agg(jsonb_build_array(code,name,active,video_url,video_id) order by code,id)::text,'')) into lib from public.exercises;
 rev:=encode(sha256(convert_to(jsonb_build_array(snap,recipient,lib)::text,'UTF8')),'hex');
 select * into rec from public.week_delivery_receipts where target_type=p_target_type and target_id=p_target_id and programme_week_id=w.id and revision=rev;
 return jsonb_build_object('plan',(select coalesce(jsonb_agg(jsonb_build_object('day',dd->'day'->>'day_key','blocks',
  (select coalesce(jsonb_agg(jsonb_build_object('title',bb->>'title','lines',
   coalesce(bb->'content'->'items','[]'::jsonb) || coalesce((select jsonb_agg(concat_ws(' · ',p->>'exerciseCode',p->>'dosage',p->>'rest',p->>'cues',p->>'alternativeExerciseCode',p->>'instruction')) from jsonb_array_elements(case when jsonb_typeof(bb->'content'->'prescriptions')='array' then bb->'content'->'prescriptions' else '[]'::jsonb end) p),'[]'::jsonb) ||
   case when nullif(bb->'content'->>'instruction','') is null then '[]'::jsonb else jsonb_build_array(bb->'content'->>'instruction') end)), '[]') from jsonb_array_elements(dd->'blocks') bb))), '[]') from jsonb_array_elements(snap->'days') dd),
  'issues',issues,'week_id',w.id,'revision',rev,'current_week',cur,'week_number',w.week_number,'days',jsonb_array_length(snap->'days'),'receipt_id',rec.id,'verified_at',rec.verified_at);
end $$;

create function public.admin_review_week(p_target_type text,p_target_id uuid,p_week_number integer)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog,public as $$
begin
 perform delivery_private.require_coach();
 return delivery_private.review_week(p_target_type,p_target_id,p_week_number);
end $$;

create function public.admin_commit_week(p_target_type text,p_target_id uuid,p_week_number integer,p_week_id uuid,p_approved_revision text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,public as $$
declare review jsonb; w public.programme_weeks; receipt uuid; version uuid;
begin
 perform delivery_private.require_coach();
 -- Short writer transaction. Serialize competing releases and freeze child inserts,
 -- recipient changes, holds and library edits through receipt creation.
 perform pg_advisory_xact_lock(81234,718);
 lock table public.athletes, public.cohorts, public.programme_weeks in share row exclusive mode;
 lock table public.programmes, public.programme_tiers, public.training_days, public.session_blocks, public.exercises, public.weekly_checkin_holds in share mode;
 review:=public.admin_review_week(p_target_type,p_target_id,p_week_number);
 if jsonb_array_length(review->'issues')>0 then raise exception '%',array_to_string(array(select jsonb_array_elements_text(review->'issues')),E'\n'); end if;
 if p_week_id is null or p_week_id is distinct from (review->>'week_id')::uuid or p_approved_revision is distinct from review->>'revision' then raise exception 'Draft, assignment or library changed. Review the current version'; end if;
 receipt:=(review->>'receipt_id')::uuid;
 if receipt is not null then
  if (review->>'current_week')::int<>p_week_number then raise exception 'Receipt exists for an earlier assignment. Review recipient history'; end if;
  return review;
 end if;
 select * into strict w from public.programme_weeks where id=p_week_id;
 insert into public.programme_versions(programme_week_id,snapshot,change_note,changed_by)
 values(w.id,jsonb_build_object('type','approved_week','data',delivery_private.week_snapshot(w)),'Coach-approved publication',auth.uid()) returning id into version;
 insert into public.week_delivery_receipts(programme_week_id,target_type,target_id,revision,approved_by,version_id)
 values(w.id,p_target_type,p_target_id,p_approved_revision,auth.uid(),version) returning id into receipt;
 if p_target_type='athlete' then update public.athletes set current_week=w.week_number,current_phase=coalesce(w.phase,current_phase),updated_at=now() where id=p_target_id;
 else update public.cohorts set current_week=w.week_number,current_phase=coalesce(w.phase,current_phase),updated_at=now() where id=p_target_id; end if;
 update public.programme_weeks set status='live',verification_status='verified',published_at=coalesce(published_at,now()),updated_at=now() where id=w.id;
 return review||jsonb_build_object('receipt_id',receipt,'current_week',w.week_number);
end $$;

-- Old clients must obtain a review before a pointer can advance.
revoke execute on function public.admin_publish_programme_week(uuid,text,uuid) from public,anon,authenticated,service_role;
revoke all on function public.admin_review_week(text,uuid,integer), public.admin_commit_week(text,uuid,integer,uuid,text) from public,anon,service_role;
grant execute on function public.admin_review_week(text,uuid,integer), public.admin_commit_week(text,uuid,integer,uuid,text) to authenticated;
-- Only the server-side verifier records a successful delivery readback.
create function public.finish_week_readback(p_receipt uuid,p_revision text) returns timestamptz
language plpgsql security definer set search_path=pg_catalog,public as $$
declare r public.week_delivery_receipts; w public.programme_weeks; v jsonb; stamp timestamptz;
begin
 select * into strict r from public.week_delivery_receipts where id=p_receipt for update;
 select * into strict w from public.programme_weeks where id=r.programme_week_id;
 v:=delivery_private.review_week(r.target_type,r.target_id,w.week_number);
 if r.revision is distinct from p_revision or v->>'revision' is distinct from r.revision or (v->>'current_week')::int is distinct from w.week_number
 or jsonb_array_length(v->'issues')>0 or w.published_at is null or w.status not in ('live','completed') or w.verification_status<>'verified' then
  raise exception 'The recipient or reviewed content changed during verification'; end if;
 update public.week_delivery_receipts set verified_at=coalesce(verified_at,now()) where id=r.id returning verified_at into stamp;
 return stamp;
end $$;
revoke all on function public.finish_week_readback(uuid,text) from public,anon,authenticated;
grant execute on function public.finish_week_readback(uuid,text) to service_role;

create function public.admin_recover_week_draft(p_receipt uuid,p_new_week integer) returns uuid
language plpgsql security definer set search_path=pg_catalog,public as $$
declare snap jsonb; orig public.programme_weeks; target uuid; day uuid; d jsonb; b jsonb;
begin
 perform delivery_private.require_coach();
 select v.snapshot->'data' into strict snap from public.week_delivery_receipts r join public.programme_versions v on v.id=r.version_id where r.id=p_receipt;
 orig:=jsonb_populate_record(null::public.programme_weeks,snap->'week');
 perform 1 from public.programmes where id=orig.programme_id for update;
 if p_new_week is null or p_new_week not between orig.week_number+1 and 52 or exists(select 1 from public.programme_weeks where programme_id=orig.programme_id and tier_id is not distinct from orig.tier_id and week_number=p_new_week) then raise exception 'Choose an unused later week for the recovered draft'; end if;
 insert into public.programme_weeks(programme_id,tier_id,week_number,phase,weekly_objective,running_focus,strength_focus,event_focus,athlete_education,status,verification_status)
 values(orig.programme_id,orig.tier_id,p_new_week,orig.phase,orig.weekly_objective,orig.running_focus,orig.strength_focus,orig.event_focus,orig.athlete_education,'draft','needs_verification') returning id into target;
 -- Remap routine references after the new day IDs have been allocated.
 declare daymap jsonb:='{}'; body jsonb; ids jsonb;
 begin
 for d in select jsonb_array_elements(snap->'days') loop
  insert into public.training_days(programme_week_id,day_key,title,intensity,objective,duration,sort_order,playlist_id,playlist_url)
  select target,x.day_key,x.title,x.intensity,x.objective,x.duration,x.sort_order,x.playlist_id,x.playlist_url from jsonb_populate_record(null::public.training_days,d->'day') x returning id into day;
  daymap:=daymap||jsonb_build_object(d->'day'->>'id',day);
 end loop;
 for d in select jsonb_array_elements(snap->'days') loop
  for b in select jsonb_array_elements(d->'blocks') loop
   body:=b->'content';
   if jsonb_typeof(body#>'{preparation,routineIds}')='array' then
    select jsonb_agg(coalesce(daymap->k,to_jsonb(k)) order by n) into ids from jsonb_array_elements_text(body#>'{preparation,routineIds}') with ordinality v(k,n);
    body:=jsonb_set(body,'{preparation,routineIds}',coalesce(ids,'[]'));
   end if;
   insert into public.session_blocks(training_day_id,block_type,title,sort_order,saved_block_id,content,athlete_note,staff_note,admin_note)
   select (daymap->>(d->'day'->>'id'))::uuid,x.block_type,x.title,x.sort_order,x.saved_block_id,body,x.athlete_note,x.staff_note,x.admin_note from jsonb_populate_record(null::public.session_blocks,b) x;
  end loop;
 end loop;
 end;
 return target;
end $$;
revoke all on function public.admin_recover_week_draft(uuid,integer) from public,anon,service_role;
grant execute on function public.admin_recover_week_draft(uuid,integer) to authenticated;
-- The signed-in Control Room and coach-authorized integrations save the same draft.
create function public.admin_save_week_notepad(p_target_type text,p_target_id uuid,p_week_number integer,p_week_id uuid,
 p_expected_revision text,p_days jsonb,p_replace boolean default false)
returns uuid language plpgsql security definer set search_path=pg_catalog,public as $$
declare w public.programme_weeks; review jsonb; entry jsonb; day uuid; n integer; key text; seen text[]:='{}'; b jsonb;
begin
 perform delivery_private.require_coach();
 perform pg_advisory_xact_lock(81234,718);
 lock table public.programme_weeks in share row exclusive mode;
 lock table public.training_days,public.session_blocks in share row exclusive mode;
 select * into strict w from public.programme_weeks where id=p_week_id;
 review:=delivery_private.review_week(p_target_type,p_target_id,p_week_number);
 if (review->>'week_id')::uuid is distinct from w.id or p_expected_revision is null or review->>'revision' is distinct from p_expected_revision then raise exception 'Draft changed. Preview the latest week before saving'; end if;
 if w.status not in ('draft','scheduled') or w.published_at is not null then raise exception 'Open an unpublished draft week'; end if;
 if jsonb_typeof(p_days) is distinct from 'array' or jsonb_array_length(p_days) not between 1 and 7 then raise exception 'Supply one to seven training days'; end if;
 for entry in select jsonb_array_elements(p_days) loop
  key:=trim(entry->>'day');
  if nullif(key,'') is null or length(key)>80 or lower(key)=any(seen) then raise exception 'Select each training day once'; end if;
  seen:=array_append(seen,lower(key));
  if jsonb_typeof(entry->'blocks') is distinct from 'array' or jsonb_array_length(entry->'blocks')<1 then raise exception 'Add workout lines for %', key; end if;
  select count(*),(array_agg(id))[1] into n,day from public.training_days where programme_week_id=w.id and lower(trim(day_key))=lower(key);
  if n>1 then raise exception 'Ambiguous training day: %',key; end if;
  if day is null then
    insert into public.training_days(programme_week_id,day_key,title,sort_order)
    select w.id,key,coalesce(nullif(entry->>'title',''),key),coalesce(max(sort_order),0)+1 from public.training_days where programme_week_id=w.id returning id into day;
  elsif exists(select 1 from public.session_blocks where training_day_id=day) and p_replace is not true then
    raise exception '% already contains training. Confirm replacement first',key;
  end if;
  for b in select jsonb_array_elements(entry->'blocks') loop
    if jsonb_typeof(b->'content') is distinct from 'object' then raise exception '%: invalid workout block',key; end if;
    if exists(select from delivery_private.block_issues(b->'content')) then raise exception '% · %: %',key,b->>'title',(select string_agg(x,E'\n') from delivery_private.block_issues(b->'content') x); end if;
  end loop;
  perform public.admin_replace_training_day_blocks(day,entry->'blocks');
 end loop;
 return w.id;
end $$;
revoke all on function public.admin_save_week_notepad(text,uuid,integer,uuid,text,jsonb,boolean) from public,anon,service_role;
grant execute on function public.admin_save_week_notepad(text,uuid,integer,uuid,text,jsonb,boolean) to authenticated;
-- Existing assignments change current week only within a receipted publication.
create function delivery_private.guard_current_week() returns trigger language plpgsql security definer
set search_path=pg_catalog,public as $$
declare kind text:=case when tg_table_name='athletes' then 'athlete' else 'cohort' end;
begin
 if new.current_week is not distinct from old.current_week then return new; end if;
 if (kind='athlete' and to_jsonb(old)->>'access_status'='active') or
    (kind='cohort' and to_jsonb(old)->>'status'='live') then
  if not exists(select from public.week_delivery_receipts r join public.programme_weeks w on w.id=r.programme_week_id
    where r.target_type=kind and r.target_id=new.id and w.programme_id=new.programme_id and w.week_number=new.current_week
    and r.xmin=pg_current_xact_id()::text::xid) then raise exception 'Use reviewed publication to advance an active recipient'; end if;
 end if;
 return new;
end $$;
create trigger reviewed_athlete_week before update of current_week on public.athletes for each row execute function delivery_private.guard_current_week();
create trigger reviewed_cohort_week before update of current_week on public.cohorts for each row execute function delivery_private.guard_current_week();

create function public.admin_prepare_tier_drafts(p_cohort uuid,p_after_week integer,p_count integer)
returns jsonb language plpgsql security definer set search_path=pg_catalog,public as $$
declare c public.cohorts; tier uuid; n integer; added integer[]:='{}'; present integer[]:='{}'; total integer;
begin
 perform delivery_private.require_coach();
 select * into strict c from public.cohorts where id=p_cohort and status='live' for share;
 if c.tier is null or p_count is null or p_count not in (1,2,4) or p_after_week is null or p_after_week<c.current_week or p_after_week+p_count>52 then raise exception 'Choose upcoming weeks for the assigned live tier'; end if;
 perform 1 from public.programmes where id=c.programme_id for update;
 select id into strict tier from public.programme_tiers where programme_id=c.programme_id and name=c.tier;
 for n in p_after_week+1..p_after_week+p_count loop
  select count(*) into total from public.programme_weeks where programme_id=c.programme_id and tier_id=tier and week_number=n;
  if total>1 then raise exception 'Ambiguous week % for assigned tier',n; end if;
  if total=1 then present:=array_append(present,n);
  else
   insert into public.programme_weeks(programme_id,tier_id,week_number,phase,weekly_objective,status,verification_status)
   values(c.programme_id,tier,n,'Future training week','','draft','needs_verification');
   added:=array_append(added,n);
  end if;
 end loop;
 return jsonb_build_object('ok',true,'status','draft','published',false,'created',added,'existing',present);
end $$;
revoke all on function public.admin_prepare_tier_drafts(uuid,integer,integer) from public,anon,service_role;
grant execute on function public.admin_prepare_tier_drafts(uuid,integer,integer) to authenticated;
-- Existing single-day callers retain the same signature; the DB enforces draft-only replacement.
alter function public.admin_replace_training_day_blocks(uuid,jsonb) set schema delivery_private;
revoke all on function delivery_private.admin_replace_training_day_blocks(uuid,jsonb) from public,anon,authenticated,service_role;
create function public.admin_replace_training_day_blocks(p_training_day_id uuid,p_blocks jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,public as $$
declare w public.programme_weeks;
begin
 perform delivery_private.require_coach();
 perform pg_advisory_xact_lock(81234,718);
 select pw.* into strict w from public.programme_weeks pw join public.training_days d on d.programme_week_id=pw.id where d.id=p_training_day_id for update of pw,d;
 if w.published_at is not null or w.status not in ('draft','scheduled') then raise exception 'This day is published. Open a draft to replace it'; end if;
 return delivery_private.admin_replace_training_day_blocks(p_training_day_id,p_blocks);
end $$;
revoke all on function public.admin_replace_training_day_blocks(uuid,jsonb) from public,anon,service_role;
grant execute on function public.admin_replace_training_day_blocks(uuid,jsonb) to authenticated;
commit;
