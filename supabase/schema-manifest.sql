\pset tuples_only on
\pset format unaligned
SELECT jsonb_pretty(jsonb_build_object(
 'tables', (
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
   'schema',n.nspname,'name',c.relname,'rls',c.relrowsecurity,'force_rls',c.relforcerowsecurity
  ) ORDER BY n.nspname,c.relname),'[]'::jsonb)
  FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
  WHERE c.relkind IN ('r','p') AND n.nspname IN ('public')
 ),
 'columns', (
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
   'schema',table_schema,'table',table_name,'name',column_name,'ordinal',ordinal_position,
   'type',udt_schema||'.'||udt_name,'formatted_type',format_type(a.atttypid,a.atttypmod),
   'nullable',is_nullable,'default',column_default,'identity',identity_generation,'generated',generation_expression
  ) ORDER BY table_schema,table_name,ordinal_position),'[]'::jsonb)
  FROM information_schema.columns i
  JOIN pg_namespace n ON n.nspname=i.table_schema
  JOIN pg_class c ON c.relnamespace=n.oid AND c.relname=i.table_name
  JOIN pg_attribute a ON a.attrelid=c.oid AND a.attname=i.column_name AND a.attnum>0 AND NOT a.attisdropped
  WHERE i.table_schema='public'
 ),
 'constraints', (
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
   'schema',n.nspname,'table',c.relname,'name',con.conname,'type',con.contype,
   'definition',pg_get_constraintdef(con.oid,true)
  ) ORDER BY n.nspname,c.relname,con.conname),'[]'::jsonb)
  FROM pg_constraint con JOIN pg_class c ON c.oid=con.conrelid
  JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public'
 ),
 'indexes', (
  SELECT COALESCE(jsonb_agg(jsonb_build_object('schema',schemaname,'table',tablename,'name',indexname,'definition',indexdef)
   ORDER BY schemaname,tablename,indexname),'[]'::jsonb)
  FROM pg_indexes WHERE schemaname='public'
 ),
 'enums', (
  SELECT COALESCE(jsonb_agg(jsonb_build_object('schema',n.nspname,'name',t.typname,
   'labels',(SELECT jsonb_agg(e.enumlabel ORDER BY e.enumsortorder) FROM pg_enum e WHERE e.enumtypid=t.oid))
   ORDER BY n.nspname,t.typname),'[]'::jsonb)
  FROM pg_type t JOIN pg_namespace n ON n.oid=t.typnamespace
  WHERE t.typtype='e' AND n.nspname='public'
 ),
 'extensions', (
  SELECT COALESCE(jsonb_agg(jsonb_build_object('name',e.extname,'version',e.extversion,'schema',n.nspname)
   ORDER BY e.extname),'[]'::jsonb)
  FROM pg_extension e JOIN pg_namespace n ON n.oid=e.extnamespace
  WHERE e.extname NOT IN ('pg_graphql','pg_net')
 ),
 'platform_extensions', (
  SELECT COALESCE(jsonb_agg(jsonb_build_object('name',e.extname,'version',e.extversion,'schema',n.nspname)
   ORDER BY e.extname),'[]'::jsonb)
  FROM pg_extension e JOIN pg_namespace n ON n.oid=e.extnamespace
  WHERE e.extname IN ('pg_graphql','pg_net')
 ),
 'functions', (
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
   'schema',n.nspname,'signature',p.oid::regprocedure::text,'owner',owner_role.rolname,'language',l.lanname,
   'volatility',p.provolatile,'security_definer',p.prosecdef,'strict',p.proisstrict,
   'returns_set',p.proretset,'config',p.proconfig,
   'acl', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
     'grantee',CASE WHEN x.grantee=0 THEN 'PUBLIC' ELSE gr.rolname END,
     'privilege',x.privilege_type,'grantable',x.is_grantable
   ) ORDER BY CASE WHEN x.grantee=0 THEN 'PUBLIC' ELSE gr.rolname END,x.privilege_type),'[]'::jsonb)
   FROM aclexplode(COALESCE(p.proacl, acldefault('f',p.proowner))) x
   LEFT JOIN pg_roles gr ON gr.oid=x.grantee),
   'definition',pg_get_functiondef(p.oid)
  ) ORDER BY n.nspname,p.oid::regprocedure::text),'[]'::jsonb)
  FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
  JOIN pg_language l ON l.oid=p.prolang
  JOIN pg_roles owner_role ON owner_role.oid=p.proowner
  WHERE n.nspname='public' AND p.prokind='f'
 ),
 'default_function_acl', (
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
   'owner',r.rolname,'schema',n.nspname,'acl',d.defaclacl
  ) ORDER BY r.rolname,COALESCE(n.nspname,'')),'[]'::jsonb)
  FROM pg_default_acl d
  JOIN pg_roles r ON r.oid=d.defaclrole
  LEFT JOIN pg_namespace n ON n.oid=d.defaclnamespace
  WHERE d.defaclobjtype='f' AND n.nspname='public'
 ),
 'triggers', (
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
   'schema',n.nspname,'table',c.relname,'name',t.tgname,'definition',pg_get_triggerdef(t.oid,true)
  ) ORDER BY n.nspname,c.relname,t.tgname),'[]'::jsonb)
  FROM pg_trigger t JOIN pg_class c ON c.oid=t.tgrelid
  JOIN pg_namespace n ON n.oid=c.relnamespace
  WHERE n.nspname='public' AND NOT t.tgisinternal
 ),
 'policies', (
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
   'schema',n.nspname,'table',c.relname,'name',p.polname,'command',p.polcmd,
   'permissive',p.polpermissive,
   'roles',(SELECT COALESCE(jsonb_agg(CASE WHEN role_oid=0 THEN 'PUBLIC' ELSE r.rolname END ORDER BY CASE WHEN role_oid=0 THEN 'PUBLIC' ELSE r.rolname END),'[]'::jsonb)
     FROM unnest(p.polroles) role_oid LEFT JOIN pg_roles r ON r.oid=role_oid),
   'using',pg_get_expr(p.polqual,p.polrelid),'check',pg_get_expr(p.polwithcheck,p.polrelid)
  ) ORDER BY n.nspname,c.relname,p.polname),'[]'::jsonb)
  FROM pg_policy p JOIN pg_class c ON c.oid=p.polrelid
  JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public'
 ),
 'storage_buckets', (
  SELECT COALESCE(jsonb_agg(jsonb_build_object('id',id,'name',name,'public',public,
    'file_size_limit',file_size_limit,'allowed_mime_types',allowed_mime_types) ORDER BY id),'[]'::jsonb)
  FROM storage.buckets
 ),
 'storage_policies', (
  SELECT COALESCE(jsonb_agg(jsonb_build_object('name',p.polname,'command',p.polcmd,
   'roles',(SELECT COALESCE(jsonb_agg(CASE WHEN role_oid=0 THEN 'PUBLIC' ELSE r.rolname END ORDER BY CASE WHEN role_oid=0 THEN 'PUBLIC' ELSE r.rolname END),'[]'::jsonb)
     FROM unnest(p.polroles) role_oid LEFT JOIN pg_roles r ON r.oid=role_oid),
   'using',pg_get_expr(p.polqual,p.polrelid),'check',pg_get_expr(p.polwithcheck,p.polrelid)
  ) ORDER BY p.polname),'[]'::jsonb)
  FROM pg_policy p WHERE p.polrelid='storage.objects'::regclass
 )
));
