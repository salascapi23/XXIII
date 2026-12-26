-- ScoutPath · Biblioteca: permisos, zona reservada, borrado definitivo y registro
--
-- Cómo aplicarlo: Supabase → SQL Editor → pegar todo → Run, ANTES de publicar el index.html que lo usa.
-- Se apoya en lo que ya existe (biblioteca_nodos, el almacén «biblioteca» y las funciones bib_*).
-- Va en una transacción: si algo falla, no se aplica nada. Para volver atrás: biblioteca_deshacer.sql.
--
-- Quién puede hacer qué (siempre dentro de su grupo y con la cuenta activa):
--   · Miembro: ve, sube, renombra y mueve en sus espacios. Manda a la papelera lo que subió.
--   · Coordinación del espacio y Jefatura: además, borran lo de cualquiera, vacían la papelera,
--     ven la zona reservada del espacio y consultan el registro.
--   · Documentos del grupo (espacio «kraal»): los lee todo el Kraal; los gestiona solo Jefatura.
--   · Familias, educandos y cuentas pendientes: nada.
-- La zona reservada de un espacio X es el espacio «res__X»: un archivo no puede pasar de uno a otro.

begin;

-- 1. Permisos -----------------------------------------------------------------
create function public.bib_espacio_valido(p_espacio text) returns boolean
language sql immutable set search_path to 'public' as $$
  select coalesce(p_espacio ~ '^[A-Za-z0-9_]{1,60}$' or p_espacio ~ '^pat_[a-z]{1,20}:[A-Za-z0-9_-]{1,40}$', false)
$$;

create function public.bib_coordina(p_espacio text) returns boolean
language sql stable security definer set search_path to 'public' as $$
  select coalesce(es_jefatura() or (es_kraal() and p_espacio <> 'kraal' and coordina_espacio(
    case when p_espacio like 'res\_\_%' then substr(p_espacio, 6)
         when p_espacio like 'pat\_%:%' then 'coord_' || split_part(substr(p_espacio, 5), ':', 1)
         else p_espacio end)), false)
$$;

create function public.bib_puede_ver(p_espacio text) returns boolean
language sql stable security definer set search_path to 'public' as $$
  select coalesce(case when p_espacio = 'kraal' then es_kraal()
    when p_espacio like 'res\_\_%' then bib_coordina(p_espacio)
    else puede_espacio(p_espacio) end, false)
$$;

create function public.bib_puede_subir(p_espacio text) returns boolean
language sql stable security definer set search_path to 'public' as $$
  select case when p_espacio = 'kraal' then es_jefatura() else bib_puede_ver(p_espacio) end
$$;

-- Lo que la pantalla necesita saber para enseñar u ocultar botones
create function public.bib_permisos(p_espacio text) returns jsonb
language sql stable security definer set search_path to 'public' as $$
  select jsonb_build_object('ver', bib_puede_ver(p_espacio), 'subir', bib_puede_subir(p_espacio),
                            'coordina', bib_coordina(p_espacio))
$$;

-- 2. Registro: solo lo escriben la base y sus funciones, nadie puede editarlo ----
create table public.biblioteca_registro (
  id            bigint generated always as identity primary key,
  grupo_id      uuid not null references public.grupos(id),
  espacio       text not null,
  nodo_id       uuid not null,
  nombre        text not null,
  accion        text not null check (accion in ('crear','renombrar','mover','papelera','restaurar','descargar','vaciar','eliminar')),
  quien         uuid,
  quien_nombre  text,
  cuando        timestamptz not null default now()
);
create index bib_registro_espacio on public.biblioteca_registro (grupo_id, espacio, cuando desc);
create index bib_registro_nodo on public.biblioteca_registro (nodo_id, quien, cuando desc);
alter table public.biblioteca_registro enable row level security;
revoke all on public.biblioteca_registro from public, anon, authenticated;
grant select on public.biblioteca_registro to authenticated;
create policy bib_registro_ver on public.biblioteca_registro for select to authenticated
  using (grupo_id = mi_grupo() and bib_coordina(espacio));

create function public.bib_anotar(n public.biblioteca_nodos, p_accion text) returns void
language sql security definer set search_path to 'public' as $$
  insert into biblioteca_registro (grupo_id, espacio, nodo_id, nombre, accion, quien, quien_nombre)
  values (n.grupo_id, n.espacio, n.id, n.nombre, p_accion, auth.uid(),
          (select nombre_pedagogico from usuarios_perfiles where id = auth.uid()))
$$;

create function public.bib_registrar_cambio() returns trigger
language plpgsql security definer set search_path to 'public' as $$
begin
  if tg_op = 'INSERT' then perform bib_anotar(new, 'crear');
  elsif tg_op = 'DELETE' then perform bib_anotar(old, 'eliminar');
  else
    if old.borrado is null and new.borrado is not null then perform bib_anotar(new, 'papelera');
    elsif old.borrado is not null and new.borrado is null then perform bib_anotar(new, 'restaurar');
    else
      if old.nombre is distinct from new.nombre then perform bib_anotar(new, 'renombrar'); end if;
      if old.padre_id is distinct from new.padre_id then perform bib_anotar(new, 'mover'); end if;
    end if;
  end if;
  return null;
end $$;
create trigger trg_bib_registro after insert or update or delete on public.biblioteca_nodos
  for each row execute function public.bib_registrar_cambio();

-- 3. Quién ve cada elemento y cada archivo -------------------------------------
-- La papelera la ven la coordinación, quien subió el elemento y quien lo borró
alter policy bib_ver on public.biblioteca_nodos
  using (grupo_id = mi_grupo() and bib_puede_ver(espacio)
         and (borrado is null or creado_por = auth.uid() or borrado_por = auth.uid() or bib_coordina(espacio)));

-- Un archivo reservado o en la papelera solo se entrega si la petición acaba de quedar en el registro
create function public.bib_objeto_visible(p_ruta text) returns boolean
language sql stable security definer set search_path to 'public' as $$
  select exists (
    select 1 from biblioteca_nodos n
    where n.ruta = p_ruta and n.grupo_id = mi_grupo() and bib_puede_ver(n.espacio)
      and case when n.borrado is null and n.espacio not like 'res\_\_%' then true
          else bib_coordina(n.espacio) and exists (
            select 1 from biblioteca_registro r
            where r.nodo_id = n.id and r.quien = auth.uid() and r.cuando > now() - interval '2 minutes'
              and r.accion = any(case when n.borrado is null then array['descargar','crear'] else array['vaciar'] end)) end)
$$;
create function public.bib_objeto_borrable(p_ruta text) returns boolean
language sql stable security definer set search_path to 'public' as $$
  select exists (select 1 from biblioteca_nodos n
    where n.ruta = p_ruta and n.grupo_id = mi_grupo() and n.borrado is not null and bib_coordina(n.espacio))
$$;
create function public.bib_objeto_subible(p_ruta text) returns boolean
language sql stable security definer set search_path to 'public' as $$
  select exists (select 1 from biblioteca_nodos n
    where n.ruta = p_ruta and n.grupo_id = mi_grupo() and n.borrado is null
      and n.creado_por = auth.uid() and bib_puede_subir(n.espacio))
$$;
alter policy biblioteca_ver on storage.objects
  using (bucket_id = 'biblioteca' and public.bib_objeto_visible(name));
alter policy biblioteca_subir on storage.objects
  with check (bucket_id = 'biblioteca' and public.bib_objeto_subible(name));
create policy biblioteca_borrar on storage.objects for delete to authenticated
  using (bucket_id = 'biblioteca' and public.bib_objeto_borrable(name));

-- 4. Funciones que ya existían, con los permisos nuevos --------------------------
alter function public.bib_limpiar_nombre(text) set search_path to 'public';

CREATE OR REPLACE FUNCTION public.bib_crear_carpeta(p_espacio text, p_padre uuid, p_nombre text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_g uuid := public.mi_grupo();
  v_nombre text := public.bib_limpiar_nombre(p_nombre);
  v_id uuid;
begin
  if v_g is null or not public.bib_espacio_valido(p_espacio) or not public.bib_puede_subir(p_espacio) then
    raise exception 'Sin permiso';
  end if;
  if char_length(v_nombre) < 1 or char_length(v_nombre) > 80 then raise exception 'Nombre no válido'; end if;
  perform public.bib_validar_padre(v_g, p_espacio, p_padre);
  insert into public.biblioteca_nodos (grupo_id, espacio, padre_id, tipo, nombre)
  values (v_g, p_espacio, p_padre, 'carpeta', v_nombre)
  returning id into v_id;
  return v_id;
exception when unique_violation then
  raise exception 'Ya existe algo con ese nombre aquí';
end $function$;

CREATE OR REPLACE FUNCTION public.bib_registrar_archivo(p_id uuid, p_espacio text, p_padre uuid, p_nombre text, p_mime text, p_tamano bigint)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_g uuid := public.mi_grupo();
  v_nombre text := public.bib_limpiar_nombre(p_nombre);
  v_ruta text;
  v_permitidos constant text[] := array[
    'application/pdf',
    'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    'application/vnd.openxmlformats-officedocument.presentationml.presentation',
    'application/msword', 'application/vnd.ms-excel', 'application/vnd.ms-powerpoint',
    'text/plain', 'text/csv', 'text/markdown',
    'image/png', 'image/jpeg', 'image/webp'];
begin
  if v_g is null or p_id is null or not public.bib_espacio_valido(p_espacio) or not public.bib_puede_subir(p_espacio) then
    raise exception 'Sin permiso';
  end if;
  if char_length(v_nombre) < 1 or char_length(v_nombre) > 80 then raise exception 'Nombre no válido'; end if;
  if p_mime is null or not (p_mime = any(v_permitidos)) then raise exception 'Tipo de archivo no permitido'; end if;
  if p_tamano is null or p_tamano < 0 or p_tamano > 10485760 then raise exception 'El archivo supera los 10 MB'; end if;
  perform public.bib_validar_padre(v_g, p_espacio, p_padre);

  v_ruta := v_g::text || '/' || p_espacio || '/' || p_id::text;
  insert into public.biblioteca_nodos (id, grupo_id, espacio, padre_id, tipo, nombre, ruta, mime, tamano)
  values (p_id, v_g, p_espacio, p_padre, 'archivo', v_nombre, v_ruta, p_mime, p_tamano);
  return v_ruta;
exception when unique_violation then
  raise exception 'Ya existe algo con ese nombre aquí';
end $function$;

CREATE OR REPLACE FUNCTION public.bib_renombrar(p_id uuid, p_nombre text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare n public.biblioteca_nodos%rowtype; v_nombre text := public.bib_limpiar_nombre(p_nombre);
begin
  select * into n from public.biblioteca_nodos where id = p_id;
  if not found or n.grupo_id is distinct from public.mi_grupo() or not public.bib_puede_subir(n.espacio) then
    raise exception 'Sin permiso';
  end if;
  if n.borrado is not null then raise exception 'Restaura el elemento antes de renombrarlo'; end if;
  if char_length(v_nombre) < 1 or char_length(v_nombre) > 80 then raise exception 'Nombre no válido'; end if;
  update public.biblioteca_nodos set nombre = v_nombre, modificado = now() where id = p_id;
exception when unique_violation then
  raise exception 'Ya existe algo con ese nombre aquí';
end $function$;

CREATE OR REPLACE FUNCTION public.bib_mover(p_id uuid, p_destino uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare n public.biblioteca_nodos%rowtype; v_alto int; v_ciclo boolean;
begin
  select * into n from public.biblioteca_nodos where id = p_id;
  if not found or n.grupo_id is distinct from public.mi_grupo() or not public.bib_puede_subir(n.espacio) then
    raise exception 'Sin permiso';
  end if;
  if n.borrado is not null then raise exception 'Restaura el elemento antes de moverlo'; end if;
  perform public.bib_validar_padre(n.grupo_id, n.espacio, p_destino);

  if n.tipo = 'carpeta' then
    with recursive sub as (
      select id, 1 as lvl from public.biblioteca_nodos where id = p_id
      union all
      select b.id, s.lvl + 1 from public.biblioteca_nodos b join sub s on b.padre_id = s.id where b.tipo = 'carpeta'
    )
    select max(lvl), coalesce(bool_or(id = p_destino), false) into v_alto, v_ciclo from sub;
    if v_ciclo then raise exception 'No puedes mover una carpeta dentro de sí misma'; end if;
    if public.bib_profundidad(p_destino) + v_alto > 6 then raise exception 'Máximo 6 niveles de carpetas'; end if;
  end if;

  update public.biblioteca_nodos set padre_id = p_destino, modificado = now() where id = p_id;
exception when unique_violation then
  raise exception 'Ya existe algo con ese nombre en esa carpeta';
end $function$;

CREATE OR REPLACE FUNCTION public.bib_papelera(p_id uuid, p_borrar boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare n public.biblioteca_nodos%rowtype; v_ts timestamptz;
begin
  select * into n from public.biblioteca_nodos where id = p_id;
  if not found or n.grupo_id is distinct from public.mi_grupo() or not public.bib_puede_subir(n.espacio) then
    raise exception 'Sin permiso';
  end if;

  if p_borrar then
    if n.borrado is not null then return; end if;
    if not public.bib_coordina(n.espacio) and exists (
      with recursive sub as (
        select id, creado_por from public.biblioteca_nodos where id = p_id
        union all
        select b.id, b.creado_por from public.biblioteca_nodos b join sub s on b.padre_id = s.id where b.borrado is null
      )
      select 1 from sub where creado_por is distinct from auth.uid()) then
      raise exception 'Solo puedes borrar lo que has subido tú';
    end if;
    with recursive sub as (
      select id from public.biblioteca_nodos where id = p_id
      union all
      select b.id from public.biblioteca_nodos b join sub s on b.padre_id = s.id
    )
    update public.biblioteca_nodos set borrado = now(), borrado_por = auth.uid()
     where id in (select id from sub) and borrado is null;
    return;
  end if;

  if n.borrado is null then return; end if;
  if not public.bib_coordina(n.espacio) and n.borrado_por is distinct from auth.uid() then
    raise exception 'Solo puede restaurarlo quien lo borró o la coordinación';
  end if;
  v_ts := n.borrado;
  -- si su carpeta sigue en la papelera, vuelve a la raíz del espacio
  if n.padre_id is not null and exists (
       select 1 from public.biblioteca_nodos where id = n.padre_id and borrado is not null) then
    update public.biblioteca_nodos set padre_id = null where id = p_id;
  end if;

  for i in 1..2 loop
    begin
      with recursive sub as (
        select id from public.biblioteca_nodos where id = p_id
        union all
        select b.id from public.biblioteca_nodos b join sub s on b.padre_id = s.id where b.borrado = v_ts
      )
      update public.biblioteca_nodos set borrado = null, borrado_por = null
       where id in (select id from sub) and borrado = v_ts;
      exit;
    exception when unique_violation then
      if i = 2 then raise exception 'Ya existe algo con ese nombre; renómbralo antes de restaurar'; end if;
      update public.biblioteca_nodos set nombre = left(nombre, 66) || ' (restaurado)' where id = p_id;
    end;
  end loop;
end $function$;

-- 5. Descargar y borrar para siempre ---------------------------------------------
-- Da la ruta del archivo. Las descargas de la zona reservada quedan en el registro.
create function public.bib_descargar(p_id uuid) returns text
language plpgsql security definer set search_path to 'public' as $$
declare n biblioteca_nodos%rowtype;
begin
  select * into n from biblioteca_nodos where id = p_id and tipo = 'archivo' and borrado is null;
  if not found or n.grupo_id is distinct from mi_grupo() or not bib_puede_ver(n.espacio) then
    raise exception 'Sin permiso';
  end if;
  if n.espacio like 'res\_\_%' then perform bib_anotar(n, 'descargar'); end if;
  return n.ruta;
end $$;

-- Paso 1 del borrado definitivo: devuelve las rutas que la app debe quitar del almacén
create function public.bib_vaciar(p_id uuid) returns text[]
language plpgsql security definer set search_path to 'public' as $$
declare n biblioteca_nodos%rowtype; x biblioteca_nodos%rowtype; v text[] := '{}';
begin
  select * into n from biblioteca_nodos where id = p_id;
  if not found or n.grupo_id is distinct from mi_grupo() or not bib_coordina(n.espacio) then
    raise exception 'Sin permiso';
  end if;
  if n.borrado is null then raise exception 'Antes hay que enviarlo a la papelera'; end if;
  for x in
    with recursive sub as (
      select id from biblioteca_nodos where id = p_id
      union all
      select b.id from biblioteca_nodos b join sub s on b.padre_id = s.id
    )
    select b.* from biblioteca_nodos b join sub using (id) where b.tipo = 'archivo'
  loop
    perform bib_anotar(x, 'vaciar');
    v := v || x.ruta;
  end loop;
  return v;
end $$;

-- Paso 2: quita la ficha, solo si ya no queda ningún archivo guardado.
-- También sirve para retirar una subida propia que no llegó a completarse.
create function public.bib_eliminar(p_id uuid) returns void
language plpgsql security definer set search_path to 'public' as $$
declare n biblioteca_nodos%rowtype;
begin
  select * into n from biblioteca_nodos where id = p_id;
  if not found or n.grupo_id is distinct from mi_grupo() or not (
       (n.borrado is not null and bib_coordina(n.espacio))
    or (n.borrado is null and n.tipo = 'archivo' and n.creado_por = auth.uid())) then
    raise exception 'Sin permiso';
  end if;
  if exists (
    with recursive sub as (
      select id, ruta from biblioteca_nodos where id = p_id
      union all
      select b.id, b.ruta from biblioteca_nodos b join sub s on b.padre_id = s.id
    )
    select 1 from sub join storage.objects o on o.bucket_id = 'biblioteca' and o.name = sub.ruta) then
    raise exception 'Todavía queda algún archivo guardado';
  end if;
  delete from biblioteca_nodos where id = p_id;
end $$;

-- Lo que lleva más de 30 días en la papelera y esta cuenta puede borrar. La app de coordinación y Jefatura
-- lo borra al abrirse, porque un archivo solo se puede quitar por la API del almacén, no desde la base.
create function public.bib_caducados() returns setof uuid
language sql stable security definer set search_path to 'public' as $$
  select n.id from biblioteca_nodos n
  left join biblioteca_nodos p on p.id = n.padre_id
  where n.grupo_id = mi_grupo() and n.borrado < now() - interval '30 days'
    and (p.id is null or p.borrado is null or p.borrado >= now() - interval '30 days')
    and bib_coordina(n.espacio)
  limit 200
$$;

-- 6. Quién puede llamar a cada cosa ------------------------------------------------
revoke all on public.biblioteca_nodos from public, anon, authenticated;
grant select on public.biblioteca_nodos to authenticated;
revoke execute on function
  public.bib_limpiar_nombre(text), public.bib_profundidad(uuid), public.bib_validar_padre(uuid, text, uuid),
  public.bib_anotar(public.biblioteca_nodos, text), public.bib_registrar_cambio(), public.bib_espacio_valido(text)
  from public, anon, authenticated;
revoke execute on function
  public.bib_coordina(text), public.bib_puede_ver(text), public.bib_puede_subir(text), public.bib_permisos(text),
  public.bib_objeto_visible(text), public.bib_objeto_borrable(text), public.bib_objeto_subible(text),
  public.bib_descargar(uuid), public.bib_vaciar(uuid), public.bib_eliminar(uuid), public.bib_caducados()
  from public, anon;
grant execute on function
  public.bib_coordina(text), public.bib_puede_ver(text), public.bib_puede_subir(text), public.bib_permisos(text),
  public.bib_objeto_visible(text), public.bib_objeto_borrable(text), public.bib_objeto_subible(text),
  public.bib_descargar(uuid), public.bib_vaciar(uuid), public.bib_eliminar(uuid), public.bib_caducados()
  to authenticated;

commit;
