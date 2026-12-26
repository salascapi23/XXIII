-- Vuelve la biblioteca a como estaba antes de biblioteca.sql.
-- Volver también a la versión anterior de index.html. Se detiene si hay documentos
-- reservados, del grupo o de patrullas, porque las reglas antiguas no los protegen.
begin;
do $$ begin
  if exists (select 1 from public.biblioteca_nodos where espacio = 'kraal' or espacio like 'res\_\_%' or espacio like 'pat\_%') then
    raise exception 'Hay documentos reservados, del grupo o de patrullas: sácalos antes de deshacer';
  end if;
end $$;
drop policy biblioteca_borrar on storage.objects;
alter policy biblioteca_ver on storage.objects using ((bucket_id = 'biblioteca'::text) AND ((storage.foldername(name))[1] = (mi_grupo())::text) AND puede_espacio((storage.foldername(name))[2]) AND (EXISTS ( SELECT 1
   FROM biblioteca_nodos n
  WHERE ((n.ruta = objects.name) AND (n.borrado IS NULL)))));
alter policy biblioteca_subir on storage.objects with check ((bucket_id = 'biblioteca'::text) AND ((storage.foldername(name))[1] = (mi_grupo())::text) AND puede_espacio((storage.foldername(name))[2]) AND (EXISTS ( SELECT 1
   FROM biblioteca_nodos n
  WHERE ((n.ruta = objects.name) AND (n.creado_por = auth.uid()) AND (n.borrado IS NULL)))));
alter policy bib_ver on public.biblioteca_nodos using ((grupo_id = mi_grupo()) AND puede_espacio(espacio));
drop trigger trg_bib_registro on public.biblioteca_nodos;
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
  if v_g is null or p_espacio !~ '^[A-Za-z0-9_]{1,60}$' or not public.puede_espacio(p_espacio) then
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
  if v_g is null or p_id is null or p_espacio !~ '^[A-Za-z0-9_]{1,60}$' or not public.puede_espacio(p_espacio) then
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
  if not found or n.grupo_id is distinct from public.mi_grupo() or not public.puede_espacio(n.espacio) then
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
  if not found or n.grupo_id is distinct from public.mi_grupo() or not public.puede_espacio(n.espacio) then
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
  if not found or n.grupo_id is distinct from public.mi_grupo() or not public.puede_espacio(n.espacio) then
    raise exception 'Sin permiso';
  end if;

  if p_borrar then
    if n.borrado is not null then return; end if;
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

drop table public.biblioteca_registro;
drop function public.bib_caducados(), public.bib_eliminar(uuid), public.bib_vaciar(uuid), public.bib_descargar(uuid),
  public.bib_objeto_visible(text), public.bib_objeto_borrable(text), public.bib_objeto_subible(text),
  public.bib_registrar_cambio(), public.bib_anotar(public.biblioteca_nodos, text), public.bib_permisos(text),
  public.bib_puede_subir(text), public.bib_puede_ver(text), public.bib_coordina(text), public.bib_espacio_valido(text);
grant execute on function public.bib_limpiar_nombre(text), public.bib_profundidad(uuid), public.bib_validar_padre(uuid, text, uuid) to authenticated;
commit;
