-- ScoutPath · Acceso de familias · PASO 2: tablas, reglas y funciones
-- NO está aplicado. Ejecuta antes 01_diagnostico_familias.sql y revisa el resultado.
--
-- Qué hace:
--   · Cada educando tiene un código. La familia lo usa para crear su cuenta y queda
--     vinculada a ese educando. Dos familiares pueden usar el mismo código.
--   · Una cuenta de familia no puede leer ni escribir directamente ninguna tabla de la app.
--     Solo recibe lo que devuelve mi_familia(), que filtra por sus propios hijos.
--   · No cambia lo que ya pueden hacer el Kraal y la Jefatura.
--
-- Todo va en una transacción: si algo falla, no se aplica nada.

begin;

-- 0) Comprobaciones. Si algo no es como se espera, se para aquí.
do $$
declare t text;
begin
  foreach t in array array['usuarios_perfiles','educandos','notas','misiones','perfiles',
                           'espacio_miembros','chats','chat_participantes','mensajes'] loop
    if to_regclass('public.'||t) is null then
      raise exception 'Falta la tabla public.%. Revisa el diagnóstico.', t;
    end if;
    if not (select relrowsecurity from pg_class where oid = to_regclass('public.'||t)) then
      raise exception 'La tabla public.% no tiene RLS activado, así que cualquiera podría leerla. Hay que resolverlo antes.', t;
    end if;
  end loop;
  if exists (select 1 from pg_proc where pronamespace = 'public'::regnamespace
             and proname in ('codigo_familia','unirse_con_codigo_familia','mi_familia',
                             'familias_vinculadas','desvincular_familia','es_familia')) then
    raise exception 'Ya existe alguna función de familias en la base. No se sobrescribe: compárala antes con este archivo.';
  end if;
end $$;

-- 1) Tablas nuevas. Nadie las toca directamente: solo las funciones de abajo.
create table public.familia_codigos (
  educando_id text primary key references public.educandos(id) on delete cascade,
  codigo      text not null unique,
  creado_por  uuid not null references auth.users(id) on delete cascade,
  creado_en   timestamptz not null default now()
);
create table public.familia_educandos (
  usuario_id  uuid not null references auth.users(id) on delete cascade,
  educando_id text not null references public.educandos(id) on delete cascade,
  creado_en   timestamptz not null default now(),
  primary key (usuario_id, educando_id)
);
create table public.familia_intentos (
  usuario_id uuid not null references auth.users(id) on delete cascade,
  momento    timestamptz not null default now()
);
create index on public.familia_educandos (educando_id);
create index on public.familia_intentos (usuario_id, momento);

alter table public.familia_codigos   enable row level security;
alter table public.familia_educandos enable row level security;
alter table public.familia_intentos  enable row level security;
revoke all on public.familia_codigos, public.familia_educandos, public.familia_intentos
  from public, anon, authenticated;

-- 2) ¿La cuenta que pregunta es de familia?
create function public.es_familia() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.usuarios_perfiles
                 where id = (select auth.uid()) and rol::text in ('padre','padres'));
$$;

-- 3) Reglas que cierran las tablas a las familias.
--    Son RESTRICTIVE: se suman a las que ya existen y nunca dan permisos nuevos a nadie.
do $$
declare t text;
begin
  foreach t in array array['educandos','notas','misiones','perfiles',
                           'espacio_miembros','chats','chat_participantes','mensajes'] loop
    execute format('create policy familias_sin_acceso on public.%I as restrictive for all to authenticated
                    using (not (select public.es_familia()))
                    with check (not (select public.es_familia()))', t);
  end loop;
end $$;

-- De los perfiles de usuario, una familia solo lee el suyo y no puede cambiarlo.
create policy familias_solo_su_perfil on public.usuarios_perfiles as restrictive
  for select to authenticated
  using (id = (select auth.uid()) or not (select public.es_familia()));
create policy familias_no_crean on public.usuarios_perfiles as restrictive
  for insert to authenticated with check (not (select public.es_familia()));
create policy familias_no_editan on public.usuarios_perfiles as restrictive
  for update to authenticated
  using (not (select public.es_familia())) with check (not (select public.es_familia()));
create policy familias_no_borran on public.usuarios_perfiles as restrictive
  for delete to authenticated using (not (select public.es_familia()));

-- 4) Jefatura: obtener o regenerar el código de un educando.
create function public.codigo_familia(p_educando text, p_regenerar boolean default false)
returns text language plpgsql security definer set search_path = '' as $$
declare
  -- 32 símbolos, sin los que se confunden al leerlos (0/O, 1/I)
  letras constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  bytes bytea;
  v text;
begin
  if not exists (select 1 from public.usuarios_perfiles
                 where id = auth.uid() and rol::text = 'jefatura' and estado::text = 'activo') then
    raise exception 'Solo Jefatura puede ver los códigos de familia';
  end if;
  if not exists (select 1 from public.educandos where id = p_educando) then
    raise exception 'Ese educando no está guardado en la nube';
  end if;

  if not coalesce(p_regenerar, false) then
    select codigo into v from public.familia_codigos where educando_id = p_educando;
    if found then return v; end if;
  end if;

  -- 4 bytes de cada uno de dos uuid aleatorios, de la parte sin bits fijos
  bytes := decode(replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''), 'hex');
  v := '';
  for i in 0..3 loop v := v || substr(letras, get_byte(bytes, i) % 32 + 1, 1); end loop;
  for i in 16..19 loop v := v || substr(letras, get_byte(bytes, i) % 32 + 1, 1); end loop;

  insert into public.familia_codigos (educando_id, codigo, creado_por) values (p_educando, v, auth.uid())
  on conflict (educando_id) do update
    set codigo = excluded.codigo, creado_por = excluded.creado_por, creado_en = now();
  return v;
end $$;

-- 5) Familia: crear el perfil con el código, o añadir otro hijo a una cuenta que ya existe.
create function public.unirse_con_codigo_familia(p_codigo text, p_nombre text)
returns text language plpgsql security definer set search_path = '' as $$
declare
  yo uuid := auth.uid();
  v_nombre text := btrim(regexp_replace(coalesce(p_nombre, ''), '\s+', ' ', 'g'));
  v_codigo text := upper(regexp_replace(coalesce(p_codigo, ''), '[^A-Za-z0-9]', '', 'g'));
  v_perfil public.usuarios_perfiles%rowtype;
  v_educando text;
  v_grupo public.usuarios_perfiles.grupo_id%type;
begin
  if yo is null then return 'sin_sesion'; end if;
  -- Un intento a la vez por cuenta, para que el límite no se pueda esquivar en paralelo
  perform pg_advisory_xact_lock(hashtextextended(yo::text, 0));

  select * into v_perfil from public.usuarios_perfiles where id = yo;
  if found and v_perfil.grupo_id is not null
     and not (v_perfil.rol::text in ('padre','padres') and v_perfil.estado::text = 'activo') then
    return 'cuenta_no_familia';
  end if;
  if v_perfil.grupo_id is null and char_length(v_nombre) not between 2 and 40 then
    return 'nombre_invalido';
  end if;

  delete from public.familia_intentos where momento < now() - interval '1 day';
  if (select count(*) from public.familia_intentos
      where usuario_id = yo and momento > now() - interval '15 minutes') >= 5 then
    return 'bloqueado';
  end if;

  -- El grupo es el de la persona de Jefatura que generó el código
  select c.educando_id, u.grupo_id into v_educando, v_grupo
  from public.familia_codigos c join public.usuarios_perfiles u on u.id = c.creado_por
  where c.codigo = v_codigo;
  if v_educando is null or v_grupo is null then
    insert into public.familia_intentos (usuario_id) values (yo);
    return 'codigo_incorrecto';
  end if;

  if v_perfil.grupo_id is null then
    insert into public.usuarios_perfiles (id, nombre_pedagogico, rol, estado, grupo_id)
    values (yo, v_nombre, 'padre', 'activo', v_grupo)
    on conflict (id) do update
      set nombre_pedagogico = excluded.nombre_pedagogico, rol = excluded.rol,
          estado = excluded.estado, grupo_id = excluded.grupo_id;
  end if;
  insert into public.familia_educandos (usuario_id, educando_id) values (yo, v_educando)
  on conflict do nothing;
  return 'ok';
end $$;

-- 6) Familia: todo lo que ve, y nada más.
--    Datos y ficha de cada hijo, sus misiones (personales o de toda su rama) y las notas para Padres.
--    No se envían el campo «contacto» ni quién más está vinculado.
create function public.mi_familia() returns jsonb
language sql stable security definer set search_path = '' as $$
  with hijos as (
    select e.id, e.nombre, e.rama::text as rama, e.responsable
    from public.familia_educandos f
    join public.usuarios_perfiles u on u.id = f.usuario_id
    join public.educandos e on e.id = f.educando_id
    where f.usuario_id = (select auth.uid())
      and u.rol::text in ('padre','padres') and u.estado::text = 'activo'
  ),
  avisos as (
    select to_jsonb(n) as j from public.notas n where n.ver_padres
  )
  select jsonb_build_object(
    'hijos', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', h.id, 'nombre', h.nombre, 'rama', h.rama, 'responsable', h.responsable,
        'insignias', coalesce((select to_jsonb(p) -> 'insignias' from public.perfiles p
                               where p.key = 'e:' || h.id), '[]'::jsonb),
        'puntos', coalesce((select to_jsonb(p) -> 'puntos' from public.perfiles p
                            where p.key = 'e:' || h.id), '{}'::jsonb),
        'foto', (select to_jsonb(p) -> 'foto' from public.perfiles p where p.key = 'e:' || h.id),
        'misiones', coalesce((
          select jsonb_agg(jsonb_build_object(
            'id', m.j->'id', 'titulo', m.j->'titulo', 'descripcion', m.j->'descripcion',
            'fecha_fin', m.j->'fecha_fin',
            'aprobada', coalesce(m.j->'aprobadas' @> to_jsonb('e:' || h.id), false)
          ) order by m.j->>'fecha_fin')
          from (select to_jsonb(x) as j from public.misiones x) m
          where (m.j->>'alcance_tipo' = 'personal' and m.j->>'alcance_id' = 'e:' || h.id)
             or (m.j->>'alcance_tipo' = 'rama' and m.j->>'alcance_id' = h.rama)), '[]'::jsonb)
      ) order by h.nombre) from hijos h), '[]'::jsonb),
    'notas', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', j->'id', 'tipo', j->'tipo', 'titulo', j->'titulo', 'mensaje', j->'mensaje',
        'destino', j->'destino', 'rama', j->'rama', 'lugar', j->'lugar', 'fecha', j->'fecha',
        'hora', j->'hora', 'creada', j->'creada',
        'fecha_limite_confirmacion', j->'fecha_limite_confirmacion'
      ) order by j->>'creada' desc)
      from avisos
      where exists (select 1 from hijos)
        and (j->>'destino' not like 'rama:%'
             or substr(j->>'destino', 6) in (select rama from hijos))
        and (coalesce(j->>'rama', '') = '' or j->>'rama' in (select rama from hijos))
    ), '[]'::jsonb)
  );
$$;

-- 7) Jefatura: ver qué cuentas están vinculadas y quitar un vínculo.
create function public.familias_vinculadas()
returns table (educando_id text, usuario_id uuid, nombre text)
language sql stable security definer set search_path = '' as $$
  select f.educando_id, f.usuario_id, u.nombre_pedagogico::text
  from public.familia_educandos f
  join public.usuarios_perfiles u on u.id = f.usuario_id
  where exists (select 1 from public.usuarios_perfiles yo
                where yo.id = (select auth.uid()) and yo.rol::text = 'jefatura' and yo.estado::text = 'activo')
  order by u.nombre_pedagogico;
$$;

create function public.desvincular_familia(p_usuario uuid, p_educando text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if not exists (select 1 from public.usuarios_perfiles
                 where id = auth.uid() and rol::text = 'jefatura' and estado::text = 'activo') then
    raise exception 'Solo Jefatura puede desvincular familias';
  end if;
  delete from public.familia_educandos where usuario_id = p_usuario and educando_id = p_educando;
  -- El código que ya conocían deja de servir; si no, podrían volver a vincularse
  delete from public.familia_codigos where educando_id = p_educando;
end $$;

-- 8) Solo pueden llamarlas personas con sesión iniciada.
revoke all on function public.es_familia(), public.codigo_familia(text, boolean),
  public.unirse_con_codigo_familia(text, text), public.mi_familia(),
  public.familias_vinculadas(), public.desvincular_familia(uuid, text) from public, anon;
grant execute on function public.es_familia(), public.codigo_familia(text, boolean),
  public.unirse_con_codigo_familia(text, text), public.mi_familia(),
  public.familias_vinculadas(), public.desvincular_familia(uuid, text) to authenticated;

commit;

-- Para deshacerlo todo (borra también los vínculos y los códigos):
--   begin;
--   do $$ declare p record; begin
--     for p in select tablename, policyname from pg_policies
--              where schemaname = 'public' and policyname like 'familias\_%' loop
--       execute format('drop policy %I on public.%I', p.policyname, p.tablename);
--     end loop; end $$;
--   drop function public.mi_familia(), public.familias_vinculadas(), public.desvincular_familia(uuid, text),
--     public.unirse_con_codigo_familia(text, text), public.codigo_familia(text, boolean), public.es_familia();
--   drop table public.familia_codigos, public.familia_educandos, public.familia_intentos;
--   commit;
