-- ScoutPath · Eventos, comisiones, tareas y patrullas compartidos
--
-- Cómo aplicarlo: Supabase → SQL Editor → pegar todo → Run.
-- Aplicar ANTES de publicar la versión de index.html que lo usa.
-- Se apoya en lo que ya existe (mi_grupo, es_jefatura, es_kraal, mi_rol, norm_nombre,
-- puede_espacio, espacio_miembros). Crea cuatro tablas y una función, y añade reglas a la
-- tabla patrullas, que ya existía. No borra ni modifica nada de lo que hay.
-- Va en una transacción: si algo falla, no se aplica nada.
--
-- Quién puede hacer qué (siempre dentro de su propio grupo y con la cuenta activa):
--   · Jefatura: todo.
--   · Coordinador: ver y cambiar las tareas de todas las comisiones de los eventos en los que participa.
--   · Miembro y monitor: ver y cambiar las tareas de los espacios de los que son miembros.
--   · Patrullas: las ve todo el kraal; las cambian Jefatura y los responsables de esa rama.
--   · Eventos y comisiones: los ve todo el kraal; los crea, cambia y borra solo Jefatura.
--   · Educandos, familias y cuentas pendientes: nada.

begin;

create table public.espacio_eventos (
  grupo_id  uuid not null default public.mi_grupo() references public.grupos(id),
  id        text not null,
  nombre    text not null,
  sub       text not null default '',
  icono     text not null default '📌' check (char_length(icono) <= 8),
  creado_en timestamptz not null default clock_timestamp(),
  primary key (grupo_id, id)
);

create table public.espacio_comisiones (
  grupo_id  uuid not null default public.mi_grupo() references public.grupos(id),
  id        text not null,
  evento    text not null,
  nombre    text not null,
  creado_en timestamptz not null default clock_timestamp(),
  primary key (grupo_id, id)
);

-- zona = espacio al que pertenece la tarea, igual que en espacio_miembros
create table public.espacio_tareas (
  grupo_id  uuid not null default public.mi_grupo() references public.grupos(id),
  id        text not null,
  zona      text not null,
  titulo    text not null,
  resp      text not null default '',
  prio      text not null default 'media' check (prio in ('alta','media','baja')),
  prog      integer not null default 0 check (prog between 0 and 100),
  fecha     date,
  x         integer not null default 30,
  y         integer not null default 30,
  creado_en timestamptz not null default clock_timestamp(),
  primary key (grupo_id, id)
);

-- Flechas del flujo: la tarea «a» va después de la tarea «de»
create table public.espacio_enlaces (
  grupo_id  uuid not null default public.mi_grupo() references public.grupos(id),
  id        text not null,
  zona      text not null,
  de        text not null,
  a         text not null,
  creado_en timestamptz not null default clock_timestamp(),
  primary key (grupo_id, id)
);

-- ¿Puede el usuario conectado trabajar en las tareas de este espacio?
-- Amplía puede_espacio (que mira cargos_asignados) con espacio_miembros, que es lo que usa la app.
-- Las plazas sin cuenta vinculada se comparan por nombre, como hace la app.
create function public.espacio_tengo_acceso(p_zona text) returns boolean
language sql stable security definer set search_path = 'public' as $$
  with mias as (
    select m.zona, m.evento from espacio_miembros m
    where m.grupo_id = mi_grupo()
      and (m.usuario_id = auth.uid()
        or (m.usuario_id is null and norm_nombre(m.nombre) = (
              select norm_nombre(p.nombre_pedagogico) from usuarios_perfiles p
              where p.id = auth.uid() and norm_nombre(p.nombre_pedagogico) <> '')))
  ), eventos as (
    -- a qué evento pertenece cada comisión
    select zona, evento from espacio_miembros where grupo_id = mi_grupo() and evento <> ''
    union
    select id, evento from espacio_comisiones where grupo_id = mi_grupo()
  )
  select puede_espacio(p_zona)
    or (es_kraal() and exists (select 1 from mias where zona = p_zona))
    or (es_kraal() and mi_rol() = 'coordinador' and exists (
          select 1 from mias
          join eventos mio on mio.zona = mias.zona
          join eventos esta on esta.evento = mio.evento
          where esta.zona = p_zona));
$$;
revoke all on function public.espacio_tengo_acceso(text) from public, anon;
grant execute on function public.espacio_tengo_acceso(text) to authenticated;

do $$
declare
  t text; escribe text;
  kraal constant text := 'grupo_id = (select public.mi_grupo()) and (select public.es_kraal())';
  ve text;
begin
  foreach t in array array['espacio_eventos','espacio_comisiones','espacio_tareas','espacio_enlaces'] loop
    if t in ('espacio_eventos','espacio_comisiones') then
      ve := kraal;
      escribe := kraal || ' and (select public.es_jefatura())';
    else
      ve := kraal || ' and public.espacio_tengo_acceso(zona)';
      escribe := ve;
    end if;
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
    execute format('create policy ver on public.%I for select to authenticated using (%s)', t, ve);
    execute format('create policy crear on public.%I for insert to authenticated with check (%s)', t, escribe);
    execute format('create policy cambiar on public.%I for update to authenticated using (%s) with check (%s)', t, escribe, escribe);
    execute format('create policy borrar on public.%I for delete to authenticated using (%s)', t, escribe);
  end loop;
end $$;

-- patrullas ya tiene la regla «kraal_todo» (todo el kraal lee y escribe). Estas son restrictivas:
-- se suman a ella y dejan los cambios solo a Jefatura y a los responsables de la rama.
create policy espacio_crear on public.patrullas as restrictive for insert to authenticated
  with check (public.espacio_tengo_acceso('coord_' || rama));
create policy espacio_cambiar on public.patrullas as restrictive for update to authenticated
  using (public.espacio_tengo_acceso('coord_' || rama)) with check (public.espacio_tengo_acceso('coord_' || rama));
create policy espacio_borrar on public.patrullas as restrictive for delete to authenticated
  using (public.espacio_tengo_acceso('coord_' || rama));

commit;

-- Para deshacerlo todo (borra los datos de las cuatro tablas nuevas; patrullas se conserva):
--   drop policy espacio_crear on public.patrullas;
--   drop policy espacio_cambiar on public.patrullas;
--   drop policy espacio_borrar on public.patrullas;
--   drop table public.espacio_eventos, public.espacio_comisiones, public.espacio_tareas, public.espacio_enlaces;
--   drop function public.espacio_tengo_acceso(text);
