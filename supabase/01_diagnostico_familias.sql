-- ScoutPath · Acceso de familias · PASO 1: diagnóstico
-- Solo LEE la estructura de la base: no cambia nada ni muestra datos de personas.
-- Supabase → SQL Editor → pegar → Run. Copia el resultado (una sola celda) y pásalo
-- antes de ejecutar 02_acceso_familias.sql.

select jsonb_pretty(jsonb_build_object(
  'tablas', (
    select jsonb_agg(jsonb_build_object('tabla', c.relname, 'rls', c.relrowsecurity) order by c.relname)
    from pg_class c
    where c.relnamespace = 'public'::regnamespace and c.relkind in ('r','p')),
  'vistas', (
    select jsonb_agg(jsonb_build_object('vista', c.relname, 'opciones', c.reloptions) order by c.relname)
    from pg_class c
    where c.relnamespace = 'public'::regnamespace and c.relkind in ('v','m')),
  'columnas', (
    select jsonb_agg(table_name||'.'||column_name||' '||data_type
                     ||case when is_nullable = 'NO' then ' not null' else '' end
                     order by table_name, ordinal_position)
    from information_schema.columns where table_schema = 'public'),
  'restricciones', (
    select jsonb_agg(conrelid::regclass||': '||pg_get_constraintdef(oid) order by conrelid::regclass::text)
    from pg_constraint where connamespace = 'public'::regnamespace and conrelid <> 0),
  'politicas', (
    select jsonb_agg(jsonb_build_object('tabla', tablename, 'nombre', policyname, 'tipo', permissive,
                     'accion', cmd, 'using', qual, 'check', with_check) order by tablename, policyname)
    from pg_policies where schemaname = 'public'),
  'disparadores', (
    select jsonb_agg(pg_get_triggerdef(t.oid) order by t.tgname)
    from pg_trigger t join pg_class c on c.oid = t.tgrelid
    where c.relnamespace = 'public'::regnamespace and not t.tgisinternal),
  'funciones', (
    select jsonb_agg(pg_get_functiondef(p.oid) order by p.proname)
    from pg_proc p
    where p.pronamespace = 'public'::regnamespace and p.prokind = 'f')
)) as diagnostico;
