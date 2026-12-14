// Run against a disposable PostgreSQL database with PGlite.
import fs from 'node:fs';
import assert from 'node:assert/strict';
import {createRequire} from 'node:module';
const {PGlite}=createRequire(import.meta.url)('@electric-sql/pglite');
const db=new PGlite();
try {
  await db.exec(`
    create role anon; create role authenticated; create role service_role;
    create schema auth;
    create function auth.uid() returns uuid language sql stable as
      $$ select nullif(current_setting('app.uid',true),'')::uuid $$;
    create table admin_profiles(user_id uuid);
    create table athletes(id uuid primary key,full_name text,athlete_type text,athlete_user_id uuid,parent_user_id uuid,
      cohort_id uuid,organization_id uuid,programme_id uuid,access_status text,access_reason text,payment_status text,
      display_name text,admin_notes text,paid boolean,current_week integer,current_phase text,events text[],updated_at timestamptz);
    create table programmes(id uuid primary key default gen_random_uuid(),name text,duration_weeks int,event_focus text,status text);
    create table programme_weeks(programme_id uuid,week_number int,phase text,status text);
    insert into admin_profiles values('00000000-0000-4000-8000-000000000001');
    insert into athletes(id,athlete_user_id,athlete_type,access_status,full_name)
      values ('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000003','school','pending','Test Runner');
    grant usage on schema auth to authenticated;
    grant select on admin_profiles to authenticated;
    grant select,update on athletes to authenticated;
    grant select,insert on programme_weeks,programmes to authenticated;
    alter table athletes enable row level security;
    create policy coach_access on athletes to authenticated using(exists(select 1 from admin_profiles where user_id=auth.uid()));
  `);
  await db.exec(fs.readFileSync(new URL('../supabase/migrations/20261214180000_paid_private_400m.sql',import.meta.url),'utf8'));
  const call="select public.activate_paid_private_400m('00000000-0000-4000-8000-000000000002','Runner',20,'Test University','April Games')";
  await db.exec('set role anon');
  await assert.rejects(db.query(call),/permission denied/);
  await db.exec("reset role; set role authenticated; set app.uid='00000000-0000-4000-8000-000000000003'");
  await assert.rejects(db.query(call),/Coach sign-in required/);
  await db.exec("set app.uid='00000000-0000-4000-8000-000000000001'");
  await db.query(call);
  await assert.rejects(db.query(call),/pending linked school athlete/);
  const {rows:[r]}=await db.query('select *, (select count(*) from programmes)::int as count from athletes');
  assert.equal(r.paid,true);assert.equal(r.athlete_type,'private');assert.equal(r.payment_status,'manually_confirmed');
  assert.equal(r.athlete_user_id,'00000000-0000-4000-8000-000000000003');assert.equal(r.count,1);
  assert.deepEqual((await db.query('select week_number,status from programme_weeks')).rows,[{week_number:1,status:'draft'}]);
  console.log('Passed: anonymous and athlete denials, authenticated coach conversion, identity preservation, draft creation and retry protection.');
}finally{await db.close();}
