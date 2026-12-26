-- ScoutPath · Eventos, comisiones, tareas y patrullas compartidos
--
-- Cómo aplicarlo: Supabase → SQL Editor → pegar todo → Run.
-- Aplicar ANTES de publicar la versión de index.html que lo usa.
-- Necesita las tablas usuarios_perfiles y espacio_miembros, que la app ya usa.
-- Solo crea cosas nuevas: no modifica ni borra ninguna tabla existente.
-- Va en una transacción: si algo falla, no se aplica nada.
--
-- Quién puede hacer qué (siempre dentro de su propio grupo y con la cuenta activa):
--   · Jefatura: todo.
--   · Coordinador: ver y cambiar las tareas de todas las comisiones de los eventos en los que participa.
--   · Miembro y monitor: ver y cambiar las tareas de los espacios de los que son miembros.
--   · Patrullas: las ve todo el kraal; las cambian Jefatura y los responsables de esa rama.
--   · Eventos y comisiones: los ve todo el kraal; los crea, cambia y borra solo Jefatura.
--   · Educandos, familias y cuentas pendientes: nada.
--
-- Ser «miembro de un espacio» se mira igual que en la app: el nombre pedagógico de la cuenta
-- tiene que coincidir con el que figura en espacio_miembros (sin contar mayúsculas ni tildes).

begin;

-- Grupo del usuario conectado, solo si es del kraal y está activo (si no, null)
create function public.espacio_mi_grupo() returns text
language sql stable security definer set search_path = '' as $$
  select p.grupo_id::text from public.usuarios_perfiles p
  where p.id = auth.uid() and p.estado = 'activo'
    and p.rol in ('monitor','miembro','coordinador','jefatura');
$$;

create function public.espacio_soy_jefatura() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.usuarios_perfiles p
    where p.id = auth.uid() and p.estado = 'activo' and p.rol = 'jefatura');
$$;

create function public.espacio_normaliza(t text) returns text
language sql immutable set search_path = '' as $$
  select lower(btrim(regexp_replace(normalize(coalesce(t, ''), NFD), '[\u0300-\u036f]', '', 'g')));
$$;

-- grupo_id lo pone la base de datos, no la app
create table public.espacio_eventos (
  grupo_id  text not null default public.espacio_mi_grupo(),
  id        text not null,
  nombre    text not null,
  sub       text not null default '',
  icono     text not null default '📌' check (char_length(icono) <= 8),
  creado_en timestamptz not null default clock_timestamp(),
  primary key (grupo_id, id)
);

create table public.espacio_comisiones (
  grupo_id  text not null default public.espacio_mi_grupo(),
  id        text not null,
  evento    text not null,
  nombre    text not null,
  creado_en timestamptz not null default clock_timestamp(),
  primary key (grupo_id, id)
);

-- zona = espacio al que pertenece la tarea (una comisión, un cargo, una rama…)
create table public.espacio_tareas (
  grupo_id  text not null default public.espacio_mi_grupo(),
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
  grupo_id  text not null default public.espacio_mi_grupo(),
  id        text not null,
  zona      text not null,
  de        text not null,
  a         text not null,
  creado_en timestamptz not null default clock_timestamp(),
  primary key (grupo_id, id)
);

-- id = rama:patrulla (por ejemplo scouts:p1); cargos = {"guia": "<id del educando>", …}
create table public.espacio_patrullas (
  grupo_id  text not null default public.espacio_mi_grupo(),
  id        text not null,
  alias     text not null default '',
  nslots    integer not null default 1,
  cargos    jsonb not null default '{}',
  creado_en timestamptz not null default clock_timestamp(),
  primary key (grupo_id, id)
);

-- ¿Puede el usuario conectado trabajar en este espacio?
create function public.espacio_tengo_acceso(p_zona text) returns boolean
language sql stable security definer set search_path = '' as $$
  with yo as (
    select p.grupo_id::text as grupo, p.rol, public.espacio_normaliza(p.nombre_pedagogico) as nombre
    from public.usuarios_perfiles p
    where p.id = auth.uid() and p.estado = 'activo'
      and p.rol in ('monitor','miembro','coordinador','jefatura')
  ), miembros as (
    -- to_jsonb: sirve tanto si espacio_miembros tiene las columnas grupo_id y evento como si no
    select m.zona, nullif(to_jsonb(m)->>'evento', '') as evento, public.espacio_normaliza(m.nombre) as nombre
    from public.espacio_miembros m, yo
    where coalesce(to_jsonb(m)->>'grupo_id', yo.grupo) = yo.grupo
  ), eventos as (
    -- a qué evento pertenece cada comisión
    select zona, evento from miembros where evento is not null
    union
    select c.id, c.evento from public.espacio_comisiones c, yo where c.grupo_id = yo.grupo
  )
  select exists (
    select 1 from yo where yo.nombre <> '' and (
      yo.rol = 'jefatura'
      or exists (select 1 from miembros m where m.nombre = yo.nombre and m.zona = p_zona)
      or (yo.rol = 'coordinador' and exists (
        select 1 from miembros m
        join eventos mio on mio.zona = m.zona
        join eventos esta on esta.evento = mio.evento
        where m.nombre = yo.nombre and esta.zona = p_zona))
    ));
$$;

revoke all on function public.espacio_mi_grupo(), public.espacio_soy_jefatura(),
  public.espacio_normaliza(text), public.espacio_tengo_acceso(text) from public, anon;
grant execute on function public.espacio_mi_grupo(), public.espacio_soy_jefatura(),
  public.espacio_tengo_acceso(text) to authenticated;

do $$
declare t text; ve text; escribe text;
begin
  foreach t in array array['espacio_eventos','espacio_comisiones','espacio_tareas','espacio_enlaces','espacio_patrullas'] loop
    ve := 'grupo_id = (select public.espacio_mi_grupo())';
    if t in ('espacio_eventos','espacio_comisiones') then
      escribe := ve || ' and (select public.espacio_soy_jefatura())';
    elsif t = 'espacio_patrullas' then
      escribe := ve || ' and public.espacio_tengo_acceso(''coord_'' || split_part(id, '':'', 1))';
    else
      ve := ve || ' and public.espacio_tengo_acceso(zona)';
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

commit;

-- Para deshacerlo todo (borra los datos de estas tablas):
--   drop table public.espacio_eventos, public.espacio_comisiones, public.espacio_tareas,
--              public.espacio_enlaces, public.espacio_patrullas;
--   drop function public.espacio_mi_grupo(), public.espacio_soy_jefatura(),
--              public.espacio_tengo_acceso(text), public.espacio_normaliza(text);
