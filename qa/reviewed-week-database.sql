-- Disposable CI database only. No application data or network credentials.
\set ON_ERROR_STOP on
create schema auth;
create role anon;
create role authenticated;
create role service_role bypassrls;
create function auth.uid() returns uuid language sql stable as $$select nullif(current_setting('request.jwt.claim.sub',true),'')::uuid$$;
create table admin_profiles(user_id uuid primary key);
create table programmes(id uuid primary key,status text);
create table athletes(id uuid primary key,programme_id uuid,current_week integer,cohort_id uuid,access_status text,parent_user_id uuid,athlete_user_id uuid,access_reason text,payment_status text,exercise_substitutions jsonb,current_phase text,updated_at timestamptz);
create table cohorts(id uuid primary key,programme_id uuid,current_week integer,tier text,status text,current_phase text,updated_at timestamptz);
create table programme_tiers(id uuid primary key,programme_id uuid,name text);
create table programme_weeks(id uuid primary key default gen_random_uuid(),programme_id uuid,tier_id uuid,week_number integer,phase text,weekly_objective text,running_focus text,strength_focus text,event_focus text,athlete_education text,status text,verification_status text,published_at timestamptz,updated_at timestamptz);
create table training_days(id uuid primary key default gen_random_uuid(),programme_week_id uuid,day_key text,title text,intensity text,objective text,duration text,sort_order integer,playlist_id text,playlist_url text);
create table session_blocks(id uuid primary key default gen_random_uuid(),training_day_id uuid,block_type text,title text,sort_order integer,saved_block_id uuid,content jsonb,athlete_note text,staff_note text,admin_note text);
create table exercises(id uuid default gen_random_uuid(),code text,name text,active boolean,video_id text,video_url text);
create table weekly_checkin_holds(athlete_id uuid,released_at timestamptz);
create table programme_versions(id uuid primary key default gen_random_uuid(),programme_week_id uuid,snapshot jsonb,change_note text,changed_by uuid);
create function admin_publish_programme_week(uuid,text,uuid) returns void language sql as $$select$$;
CREATE OR REPLACE FUNCTION public.admin_replace_training_day_blocks(p_training_day_id uuid, p_blocks jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
declare
  v_count integer := 0;
  v_week_id uuid;
  v_snapshot jsonb;
begin
  if not exists (
    select 1 from public.admin_profiles ap
    where ap.user_id = (select auth.uid())
  ) then
    raise exception 'Admin access required';
  end if;

  if p_training_day_id is null then
    raise exception 'Training day is required';
  end if;

  select td.programme_week_id into v_week_id
  from public.training_days td
  where td.id = p_training_day_id;

  if v_week_id is null then
    raise exception 'Training day not found';
  end if;

  if p_blocks is null or jsonb_typeof(p_blocks) <> 'array' then
    raise exception 'Blocks must be a JSON array';
  end if;

  select jsonb_build_object(
    'training_day', to_jsonb(td),
    'session_blocks', coalesce(jsonb_agg(to_jsonb(sb) order by sb.sort_order) filter (where sb.id is not null), '[]'::jsonb)
  )
  into v_snapshot
  from public.training_days td
  left join public.session_blocks sb on sb.training_day_id = td.id
  where td.id = p_training_day_id
  group by td.id;

  insert into public.programme_versions(programme_week_id,snapshot,change_note,changed_by)
  values (
    v_week_id,
    jsonb_build_object('type','training_day_snapshot','data',v_snapshot),
    'Automatic snapshot before Quick Write replacement',
    (select auth.uid())
  );

  delete from public.session_blocks
  where training_day_id = p_training_day_id;

  insert into public.session_blocks (
    training_day_id,
    block_type,
    title,
    sort_order,
    content,
    athlete_note,
    staff_note,
    admin_note
  )
  select
    p_training_day_id,
    coalesce(nullif(b.value->>'block_type',''), 'workout'),
    nullif(b.value->>'title',''),
    b.ordinality::integer,
    coalesce(b.value->'content', '{}'::jsonb),
    nullif(b.value->>'athlete_note',''),
    nullif(b.value->>'staff_note',''),
    nullif(b.value->>'admin_note','')
  from jsonb_array_elements(p_blocks) with ordinality as b(value, ordinality);

  get diagnostics v_count = row_count;

  return jsonb_build_object(
    'ok', true,
    'training_day_id', p_training_day_id,
    'blocks_written', v_count,
    'snapshot_created', true
  );
end;
$function$
;
\ir ../supabase/migrations/20261201000100_reviewed_week_delivery.sql
do $$
declare coach uuid:=gen_random_uuid(); athlete uuid:=gen_random_uuid(); pid uuid:=gen_random_uuid(); w uuid; day uuid; receipt uuid; reviewed jsonb; result jsonb; school uuid:=gen_random_uuid(); tier uuid:=gen_random_uuid(); sw uuid;
begin
 insert into admin_profiles values(coach);
 insert into programmes values(pid,'live');
 insert into athletes(id,programme_id,current_week,access_status,athlete_user_id,access_reason,payment_status) values(athlete,pid,1,'active',athlete,'complimentary','not_required');
 insert into programme_weeks(programme_id,week_number,status) values(pid,2,'draft') returning id into w;
 insert into training_days(programme_week_id,day_key,sort_order) values(w,'Monday',1) returning id into day;
 insert into session_blocks(training_day_id,title,sort_order,content) values(day,'Run',1,'{"prescriptions":[{"instruction":"4 × 60 m, walk back"}]}');
 begin perform admin_review_week('athlete',athlete,2); raise exception 'unauthorized review succeeded'; exception when insufficient_privilege then null; end;
 perform set_config('request.jwt.claim.sub',coach::text,true);
 reviewed:=admin_review_week('athlete',athlete,2);
 assert reviewed->'issues'='[]' and reviewed->>'week_id'=w::text, reviewed::text;
 insert into weekly_checkin_holds values(athlete,null);
 begin perform admin_commit_week('athlete',athlete,2,w,reviewed->>'revision'); raise exception 'unexpected publish'; exception when raise_exception then if sqlerrm not like '%hold%' then raise; end if; end;
 assert (select current_week=1 from athletes where id=athlete);
 update weekly_checkin_holds set released_at=now() where athlete_id=athlete;
 update session_blocks set content='{"prescriptions":[{"exerciseCode":"QA","dosage":"2 × 4"}]}' where training_day_id=day;
 insert into exercises(code,name,active,video_url) values('QA','Exercise',true,'https://www.youtube.com/playlist?list=fixture');
 assert admin_review_week('athlete',athlete,2)->'issues'->>0 like 'Monday · Run: Prescription 1%';
 update exercises set video_url='https://youtu.be/abcdefghijk';
 begin perform admin_commit_week('athlete',athlete,2,w,reviewed->>'revision'); raise exception 'unexpected publish'; exception when raise_exception then if sqlerrm not like 'Draft, assignment%' then raise; end if; end;
 assert (select current_week=1 from athletes where id=athlete);
 reviewed:=admin_review_week('athlete',athlete,2);
 result:=admin_commit_week('athlete',athlete,2,w,reviewed->>'revision');
 receipt:=(result->>'receipt_id')::uuid;
 assert receipt is not null and result->>'verified_at' is null;
 assert (admin_commit_week('athlete',athlete,2,w,reviewed->>'revision')->>'receipt_id')::uuid=receipt;
 assert (select count(*)=1 from week_delivery_receipts);
 perform finish_week_readback(receipt,reviewed->>'revision');
 assert (select verified_at is not null from week_delivery_receipts where id=receipt);
 perform admin_recover_week_draft(receipt,3);
 reviewed:=admin_review_week('athlete',athlete,3);
 perform admin_save_week_notepad('athlete',athlete,3,(reviewed->>'week_id')::uuid,reviewed->>'revision',
 '[{"day":"Tuesday","blocks":[{"title":"Session","block_type":"workout","content":{"prescriptions":[{"instruction":"6 × 80 m, walk back"}]}}]}]',false);
 assert exists(select from training_days d join session_blocks b on b.training_day_id=d.id where d.day_key='Tuesday' and b.content#>>'{prescriptions,0,instruction}'='6 × 80 m, walk back');
 assert (select count(*)=1 from programme_weeks where week_number=3 and status='draft');
 insert into programme_tiers values(tier,pid,'Foundation');
 insert into cohorts(id,programme_id,current_week,tier,status) values(school,pid,1,'Foundation','live');
 insert into programme_weeks(programme_id,week_number,tier_id,status) values(pid,2,tier,'draft') returning id into sw;
 insert into training_days(programme_week_id,day_key,sort_order) values(sw,'Friday',1) returning id into day;
 insert into session_blocks(training_day_id,title,sort_order,content) values(day,'Run',1,'{"items":["Run 4 x 60 m"]}');
 reviewed:=admin_review_week('cohort',school,2);
 assert reviewed->>'week_id'=sw::text and reviewed->'issues'='[]';
 perform admin_commit_week('cohort',school,2,sw,reviewed->>'revision');
 assert (select current_week=2 from cohorts where id=school);
 assert not has_function_privilege('authenticated','finish_week_readback(uuid,text)','EXECUTE');
 assert not has_function_privilege('anon','admin_commit_week(text,uuid,integer,uuid,text)','EXECUTE');
 assert not has_table_privilege('authenticated','week_delivery_receipts','INSERT');
end $$;
