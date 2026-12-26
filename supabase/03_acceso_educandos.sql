-- ScoutPath · Acceso de los educandos
-- SIN APLICAR en la base real. Va después de permisos_definitivos y ANTES de publicar la app
-- que lo usa: la app guarda la columna «ver_educandos», que se crea aquí.
--
--   1. Código personal de cada educando, de un solo uso, desde la rama Rangers («scouts»).
--      La cuenta llega unida a su ficha y Jefatura la acepta. En Rangers y Pioneros, solo
--      si confirma que tiene la autorización de la familia; queda guardada la fecha.
--   2. Jefatura puede quitar el acceso.
--   3. Un educando solo ve los avisos marcados para educandos: los de su rama y los de todo el grupo.
--   4. Un único chat de educandos por rama, «coord_<rama>:educandos», que exige tener ficha.
--   5. Los educandos no leen el reparto de cargos del Kraal.
--   6. La estructura de su rama: compañeros con su patrulla y cargo, y nombres de sus responsables.
--
-- Va en una transacción: si algo falla, no se aplica nada.

begin;

-- ===== 1. Código y alta =====

create table public.codigos_educando (
  educando_id    text primary key references public.educandos(id) on delete cascade,
  grupo_id       uuid not null references public.grupos(id),
  codigo         text not null unique,
  creado         timestamptz not null default now(),
  -- Quién lo ha usado. Si Jefatura rechaza la cuenta, se borra también el código
  usuario_id     uuid unique references public.usuarios_perfiles(id) on delete cascade,
  autorizado_en  timestamptz,
  autorizado_por uuid references public.usuarios_perfiles(id) on delete set null
);
alter table public.codigos_educando enable row level security;
revoke all on public.codigos_educando from anon, authenticated;
grant select on public.codigos_educando to authenticated;
-- La coordinación saca los códigos con codigo_educando(); la tabla solo la lee Jefatura
create policy codigos_educando_ver on public.codigos_educando for select to authenticated
  using (grupo_id = mi_grupo() and es_jefatura());

create function public.codigo_educando(p_educando text, p_regenerar boolean default false) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare
  e educandos%rowtype;
  c codigos_educando%rowtype;
  v text; n int := 0;
  alfabeto constant text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
begin
  select * into e from educandos where id = p_educando and grupo_id = mi_grupo();
  if not found or not coalesce(puede_gestionar_rama(e.rama), false) then raise exception 'Sin permiso'; end if;
  if e.rama not in ('scouts', 'pioneros', 'rutas') then
    raise exception 'Las cuentas de educando empiezan en Rangers';
  end if;
  if e.usuario_id is not null then raise exception 'Este educando ya tiene cuenta'; end if;
  select * into c from codigos_educando where educando_id = e.id;
  if c.usuario_id is not null then raise exception 'Ya ha usado su código: falta que Jefatura acepte la cuenta'; end if;
  if c.codigo is not null and not coalesce(p_regenerar, false) then return c.codigo; end if;
  loop
    select string_agg(substr(alfabeto, 1 + get_byte(gen_random_bytes(1), 0) % length(alfabeto), 1), '')
      into v from generate_series(1, 8);
    v := substr(v, 1, 4) || '-' || substr(v, 5, 4);
    begin
      insert into codigos_educando (educando_id, grupo_id, codigo) values (e.id, e.grupo_id, v)
      on conflict (educando_id) do update set codigo = excluded.codigo, creado = now();
      return v;
    exception when unique_violation then
      n := n + 1;
      if n > 10 then raise exception 'No se pudo generar un código'; end if;
    end;
  end loop;
end $$;

-- El nombre sale de la ficha: nadie puede entrar en el chat con el nombre de otra persona
create function public.unirse_como_educando(p_codigo text) returns text
language plpgsql security definer set search_path = public as $$
declare
  v_yo uuid := auth.uid();
  v_int codigo_intentos%rowtype;
  v_cod codigos_educando%rowtype;
begin
  if v_yo is null then raise exception 'no autenticado'; end if;
  if exists (select 1 from usuarios_perfiles where id = v_yo and grupo_id is not null) then return 'ya_registrado'; end if;

  select * into v_int from codigo_intentos where usuario_id = v_yo;
  if found and v_int.fallos >= 5 and v_int.ultimo > now() - interval '15 minutes' then return 'bloqueado'; end if;

  -- Bloquea la fila: dos cuentas a la vez no pueden usar el mismo código
  select * into v_cod from codigos_educando
   where replace(codigo, '-', '') = upper(regexp_replace(coalesce(p_codigo, ''), '[^A-Za-z0-9]', '', 'g'))
     and usuario_id is null
   for update;
  if not found then
    insert into codigo_intentos (usuario_id, fallos, ultimo) values (v_yo, 1, now())
    on conflict (usuario_id) do update set
      fallos = case when codigo_intentos.ultimo < now() - interval '15 minutes' then 1 else codigo_intentos.fallos + 1 end,
      ultimo = now();
    return 'codigo_incorrecto';
  end if;
  delete from codigo_intentos where usuario_id = v_yo;

  insert into usuarios_perfiles (id, nombre_pedagogico, grupo_id, rol, estado, rama_id)
  select v_yo, e.nombre, e.grupo_id, 'educando', 'pendiente', e.rama from educandos e where e.id = v_cod.educando_id
  on conflict (id) do update
    set nombre_pedagogico = excluded.nombre_pedagogico, grupo_id = excluded.grupo_id,
        rol = excluded.rol, estado = excluded.estado, rama_id = excluded.rama_id
    where usuarios_perfiles.grupo_id is null;
  update codigos_educando set usuario_id = v_yo where educando_id = v_cod.educando_id;
  return 'ok';
end $$;

create function public.aceptar_educando(p_usuario uuid, p_autorizado boolean default false) returns void
language plpgsql security definer set search_path = public as $$
declare v_educando text; v_rama text;
begin
  if not es_jefatura() then raise exception 'Solo Jefatura puede dar acceso a un educando'; end if;
  select c.educando_id, e.rama into v_educando, v_rama
  from codigos_educando c join educandos e on e.id = c.educando_id
  where c.usuario_id = p_usuario and c.grupo_id = mi_grupo();
  if not found then raise exception 'La solicitud ya no existe'; end if;
  if v_rama <> 'rutas' and not coalesce(p_autorizado, false) then
    raise exception 'Falta la autorización de la familia';
  end if;
  perform vincular_educando(p_usuario, v_educando);
  if p_autorizado then
    update codigos_educando set autorizado_en = now(), autorizado_por = auth.uid() where educando_id = v_educando;
  end if;
end $$;

-- ===== 2. Quitar el acceso =====
-- La cuenta se queda sin grupo y el código deja de servir. Sus mensajes se conservan.

create function public.quitar_acceso_educando(p_educando text) returns void
language plpgsql security definer set search_path = public as $$
declare v_usuario uuid;
begin
  if not es_jefatura() then raise exception 'Solo Jefatura puede quitar el acceso'; end if;
  select usuario_id into v_usuario from educandos where id = p_educando and grupo_id = mi_grupo();
  if v_usuario is null then raise exception 'Este educando no tiene cuenta'; end if;
  update educandos set usuario_id = null where id = p_educando;
  delete from codigos_educando where educando_id = p_educando;
  delete from usuarios_perfiles where id = v_usuario and rol = 'educando' and grupo_id = mi_grupo();
end $$;

revoke all on function public.codigo_educando(text, boolean), public.unirse_como_educando(text),
  public.aceptar_educando(uuid, boolean), public.quitar_acceso_educando(text) from public, anon;
grant execute on function public.codigo_educando(text, boolean), public.unirse_como_educando(text),
  public.aceptar_educando(uuid, boolean), public.quitar_acceso_educando(text) to authenticated;

-- ===== 3. Avisos marcados para educandos =====

alter table public.notas add column ver_educandos boolean not null default false;
drop policy educando_ve_avisos on public.notas;
create policy educando_ve_avisos on public.notas for select to authenticated
  using (grupo_id = mi_grupo() and mi_ficha() is not null and ver_educandos
    and destino in ('grupo', 'rama:' || mi_rama()) and tipo in ('aviso', 'evento', 'actividad'));

-- ===== 4. Un solo chat de educandos por rama =====
-- Antes un educando entraba también en el canal «educandos» de tipo rama, aunque su ficha se
-- hubiera borrado. Es la función que había, sin esa línea. Esos canales están vacíos y no se borran.

create or replace function public.puede_ver_chat(p_chat uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from chats c where c.id = p_chat and (
    (c.tipo = 'rama' and c.grupo_id = mi_grupo() and es_miembro() and (
       es_jefatura() or es_resp_de(c.rama_id)
       or (c.rama_id = mi_rama() and (
            mi_rol() in ('monitor', 'coordinador')
            or (mi_rol() in ('padre', 'padres') and c.subtipo = 'padres')))))
    or (c.tipo = 'zona' and c.grupo_id = mi_grupo() and (es_jefatura() or tiene_cargo(c.zona)))
    or (c.tipo = 'directo' and exists (select 1 from chat_participantes p
        where p.chat_id = c.id and p.usuario_id = auth.uid()))))
$$;

-- ===== 5. Cargos =====

create policy educandos_sin_cargos on public.cargos_asignados as restrictive for select to authenticated
  using (mi_rol() is distinct from 'educando');

-- ===== 6. La rama del educando =====
-- mis_companeros() devolvía nombre, foto y patrulla; ahora también el cargo dentro de ella

drop function public.mis_companeros();
create function public.mis_companeros()
returns table (id text, nombre text, foto text, grupo text, patrulla text, cargos text[])
language sql stable security definer set search_path = public as $$
  select e.id, e.nombre, e.foto, p.grupo, p.patrulla, p.cargos
  from educandos yo
  join educandos e on e.grupo_id = yo.grupo_id and e.rama = yo.rama
  left join lateral (
    select pt.patrulla as grupo, coalesce(max(nullif(pt.alias, '')), pt.patrulla) as patrulla, array_agg(pt.cargo) as cargos
    from patrullas pt where pt.grupo_id = e.grupo_id and pt.rama = e.rama and pt.educando_id = e.id
    group by pt.patrulla order by pt.patrulla limit 1) p on true
  where yo.id = mi_ficha()
$$;

-- Solo el nombre y quién coordina
create function public.mis_responsables() returns table (nombre text, es_coord boolean)
language sql stable security definer set search_path = public as $$
  select m.nombre, coalesce(m.es_coord, false)
  from educandos yo join espacio_miembros m on m.grupo_id = yo.grupo_id and m.zona = 'coord_' || yo.rama
  where yo.id = mi_ficha()
  order by 2 desc, 1
$$;
revoke all on function public.mis_companeros(), public.mis_responsables() from public, anon;
grant execute on function public.mis_companeros(), public.mis_responsables() to authenticated;

commit;

-- Para deshacerlo (antes, volver a la versión anterior de la app):
--   drop function public.mis_responsables(), public.mis_companeros();
--   y volver a crear mis_companeros() como está en permisos_ajuste_3.sql, con sus permisos
--   drop policy educandos_sin_cargos on public.cargos_asignados;
--   drop policy educando_ve_avisos on public.notas;
--   create policy educando_ve_avisos on public.notas for select to authenticated
--     using (grupo_id = mi_grupo() and mi_ficha() is not null and destino = 'rama:' || mi_rama()
--       and tipo in ('aviso', 'evento', 'actividad'));
--   alter table public.notas drop column ver_educandos;
--   drop function public.codigo_educando(text, boolean), public.unirse_como_educando(text),
--     public.aceptar_educando(uuid, boolean), public.quitar_acceso_educando(text);
--   drop table public.codigos_educando;
--   puede_ver_chat: añadir tras la línea de 'monitor', 'coordinador':
--     or (mi_rol() = 'educando' and c.subtipo = 'educandos')
