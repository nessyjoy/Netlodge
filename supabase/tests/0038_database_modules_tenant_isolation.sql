-- Netlodge cross-tenant behavioural security tests.
-- Runs only against the disposable local replay database. All synthetic users,
-- organisations, properties, tasks and notifications are rolled back.
-- No production account or data is created or modified.

BEGIN;

-- Two independent tenants and users. Auth's normal trigger creates profiles.
INSERT INTO auth.users(
  id,aud,role,email,email_confirmed_at,raw_user_meta_data,
  created_at,updated_at,is_sso_user,is_anonymous
) VALUES
(
  '00000000-0000-4000-8000-000000000101','authenticated','authenticated',
  'netlodge-ci-tenant-a@example.invalid',now(),
  '{"full_name":"Netlodge CI Tenant A"}'::jsonb,now(),now(),false,false
),
(
  '00000000-0000-4000-8000-000000000102','authenticated','authenticated',
  'netlodge-ci-tenant-b@example.invalid',now(),
  '{"full_name":"Netlodge CI Tenant B"}'::jsonb,now(),now(),false,false
);

INSERT INTO public.organizations(id,name,slug,created_by)
VALUES
('00000000-0000-4000-8000-000000000201','CI Tenant A','ci-netlodge-tenant-a','00000000-0000-4000-8000-000000000101'),
('00000000-0000-4000-8000-000000000202','CI Tenant B','ci-netlodge-tenant-b','00000000-0000-4000-8000-000000000102');

INSERT INTO public.organization_members(organization_id,user_id,role)
VALUES
('00000000-0000-4000-8000-000000000201','00000000-0000-4000-8000-000000000101','owner'),
('00000000-0000-4000-8000-000000000202','00000000-0000-4000-8000-000000000102','owner');

INSERT INTO public.properties(id,organization_id,name,slug,created_by)
VALUES
('00000000-0000-4000-8000-000000000301','00000000-0000-4000-8000-000000000201','CI Tenant A Property','ci-netlodge-property-a','00000000-0000-4000-8000-000000000101'),
('00000000-0000-4000-8000-000000000302','00000000-0000-4000-8000-000000000202','CI Tenant B Property','ci-netlodge-property-b','00000000-0000-4000-8000-000000000102');

-- Seed one notification per tenant as the trusted migration/test owner.
DO $$
DECLARE v_id uuid;
BEGIN
  INSERT INTO public.notifications(user_id,organization_id,notification_type,title,related_entity_type,related_entity_id)
  VALUES('00000000-0000-4000-8000-000000000101','00000000-0000-4000-8000-000000000201',
         'booking_created','Tenant A private notification','property','00000000-0000-4000-8000-000000000301')
  RETURNING id INTO v_id;
  PERFORM set_config('netlodge.test.notification_a',v_id::text,true);

  INSERT INTO public.notifications(user_id,organization_id,notification_type,title,related_entity_type,related_entity_id)
  VALUES('00000000-0000-4000-8000-000000000102','00000000-0000-4000-8000-000000000202',
         'booking_created','Tenant B private notification','property','00000000-0000-4000-8000-000000000302')
  RETURNING id INTO v_id;
  PERFORM set_config('netlodge.test.notification_b',v_id::text,true);
END;
$$;

-- Tenant A creates operational records through the same authenticated RPCs
-- used by the application.
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','00000000-0000-4000-8000-000000000101',true);
SELECT set_config('request.jwt.claims','{"sub":"00000000-0000-4000-8000-000000000101","role":"authenticated"}',true);

SELECT set_config(
  'netlodge.test.housekeeping_a',
  public.create_housekeeping_task(
    '00000000-0000-4000-8000-000000000301',NULL,'inspection','normal',NULL,NULL,
    'Tenant A CI housekeeping task'
  )::text,true
);

SELECT set_config(
  'netlodge.test.maintenance_a',
  public.report_maintenance_issue(
    '00000000-0000-4000-8000-000000000301',NULL,'plumbing','normal',
    'Tenant A CI maintenance issue'
  )::text,true
);

-- Switch identity without changing the database role. Tenant B owns its own
-- property but must not see, assign, or create records against Tenant A.
SELECT set_config('request.jwt.claim.sub','00000000-0000-4000-8000-000000000102',true);
SELECT set_config('request.jwt.claims','{"sub":"00000000-0000-4000-8000-000000000102","role":"authenticated"}',true);

DO $$
DECLARE v_count integer;
BEGIN
  SELECT count(*) INTO v_count FROM public.housekeeping_tasks
  WHERE property_id='00000000-0000-4000-8000-000000000301';
  IF v_count<>0 THEN RAISE EXCEPTION 'tenant B can read tenant A housekeeping tasks'; END IF;

  SELECT count(*) INTO v_count FROM public.maintenance_tasks
  WHERE property_id='00000000-0000-4000-8000-000000000301';
  IF v_count<>0 THEN RAISE EXCEPTION 'tenant B can read tenant A maintenance tasks'; END IF;

  SELECT count(*) INTO v_count FROM public.notifications;
  IF v_count<>1 THEN RAISE EXCEPTION 'tenant B notification isolation failed; visible count %',v_count; END IF;

  BEGIN
    PERFORM public.create_housekeeping_task(
      '00000000-0000-4000-8000-000000000301',NULL,'inspection','normal',NULL,NULL,
      'Cross-tenant write must fail'
    );
    RAISE EXCEPTION 'tenant B created a housekeeping task for tenant A';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;

  BEGIN
    PERFORM public.assign_housekeeping_task(
      current_setting('netlodge.test.housekeeping_a')::uuid,
      '00000000-0000-4000-8000-000000000102'
    );
    RAISE EXCEPTION 'tenant B assigned tenant A housekeeping task';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;

  BEGIN
    PERFORM public.report_maintenance_issue(
      '00000000-0000-4000-8000-000000000301',NULL,'plumbing','normal',
      'Cross-tenant maintenance write must fail'
    );
    RAISE EXCEPTION 'tenant B reported maintenance against tenant A property';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;

  BEGIN
    PERFORM public.assign_maintenance_task(
      current_setting('netlodge.test.maintenance_a')::uuid,
      '00000000-0000-4000-8000-000000000102'
    );
    RAISE EXCEPTION 'tenant B assigned tenant A maintenance task';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;

  BEGIN
    PERFORM public.mark_notification_read(
      current_setting('netlodge.test.notification_a')::uuid
    );
    RAISE EXCEPTION 'tenant B marked tenant A notification as read';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;
END;
$$;

-- Tenant B can create and read its own operational records.
SELECT set_config(
  'netlodge.test.housekeeping_b',
  public.create_housekeeping_task(
    '00000000-0000-4000-8000-000000000302',NULL,'inspection','normal',NULL,NULL,
    'Tenant B CI housekeeping task'
  )::text,true
);

SELECT set_config(
  'netlodge.test.maintenance_b',
  public.report_maintenance_issue(
    '00000000-0000-4000-8000-000000000302',NULL,'electrical','normal',
    'Tenant B CI maintenance issue'
  )::text,true
);

SELECT public.mark_notification_read(current_setting('netlodge.test.notification_b')::uuid);

DO $$
DECLARE v_count integer; v_read boolean;
BEGIN
  SELECT count(*) INTO v_count FROM public.housekeeping_tasks
  WHERE property_id='00000000-0000-4000-8000-000000000302';
  IF v_count<>1 THEN RAISE EXCEPTION 'tenant B cannot read its own housekeeping task'; END IF;

  SELECT count(*) INTO v_count FROM public.maintenance_tasks
  WHERE property_id='00000000-0000-4000-8000-000000000302';
  IF v_count<>1 THEN RAISE EXCEPTION 'tenant B cannot read its own maintenance task'; END IF;

  SELECT is_read INTO v_read FROM public.notifications
  WHERE id=current_setting('netlodge.test.notification_b')::uuid;
  IF v_read IS DISTINCT FROM true THEN RAISE EXCEPTION 'tenant B could not mark its own notification as read'; END IF;
END;
$$;

RESET ROLE;
ROLLBACK;
