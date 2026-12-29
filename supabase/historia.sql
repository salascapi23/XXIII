-- ScoutPath · Plantillas de eventos e historia del grupo
--
-- Cómo aplicarlo: Supabase → SQL Editor → pegar todo → Run.
-- La app funciona con y sin este archivo: mientras no esté, no enseña estas partes.
-- Crea dos tablas. No cambia ninguna tabla ni regla existente. Para volver atrás: historia_deshacer.sql.
-- Va en una transacción: si algo falla, no se aplica nada.
--
-- Quién puede hacer qué (siempre dentro de su grupo y con la cuenta activa):
--   · Plantillas: las ve todo el Kraal; las crea, cambia y borra Jefatura.
--   · Historia: la lee todo el Kraal. Jefatura guarda los eventos terminados y el progreso general.
--     Cada equipo guarda los proyectos de su espacio; los cambia o borra quien los guardó y Jefatura.
--   · Familias, educandos y cuentas pendientes: nada.

begin;

create table public.evento_plantillas (
  id         uuid primary key default gen_random_uuid(),
  grupo_id   uuid not null default public.mi_grupo() references public.grupos(id),
  nombre     text not null check (char_length(nombre) between 1 and 40),
  icono      text not null default '📌' check (char_length(icono) <= 8),
  -- Comisiones y tareas, con los días que faltan o han pasado respecto al evento. Sin nombres de personas
  datos      jsonb not null check (jsonb_typeof(datos) = 'object' and char_length(datos::text) <= 60000),
  creado     timestamptz not null default now(),
  creado_por uuid default auth.uid() references public.usuarios_perfiles(id) on delete set null
);
create unique index evento_plantillas_nombre on public.evento_plantillas (grupo_id, lower(nombre));

create table public.grupo_historia (
  id         uuid primary key default gen_random_uuid(),
  grupo_id   uuid not null default public.mi_grupo() references public.grupos(id),
  tipo       text not null check (tipo in ('evento','progreso','proyecto')),
  -- evento: su id en la app. progreso: el mes (2026-12). proyecto: vacío
  ref        text check (char_length(ref) between 1 and 60),
  -- Solo en los proyectos: el espacio al que pertenecen
  zona       text not null default '' check (char_length(zona) <= 60),
  titulo     text not null check (char_length(titulo) between 1 and 80),
  fecha      date not null,
  texto      text not null default '' check (char_length(texto) <= 4000),
  datos      jsonb not null default '{}' check (jsonb_typeof(datos) = 'object' and char_length(datos::text) <= 60000),
  creado     timestamptz not null default now(),
  creado_por uuid default auth.uid() references public.usuarios_perfiles(id) on delete set null,
  check ((tipo = 'proyecto') = (ref is null)),
  check ((tipo = 'proyecto') = (zona <> '')),
  unique (grupo_id, tipo, ref)
);
create index grupo_historia_fecha on public.grupo_historia (grupo_id, fecha desc);

alter table public.evento_plantillas enable row level security;
alter table public.grupo_historia enable row level security;
revoke all on public.evento_plantillas, public.grupo_historia from public, anon, authenticated;
grant select, delete on public.evento_plantillas, public.grupo_historia to authenticated;
grant insert (nombre, icono, datos), update (nombre, icono, datos) on public.evento_plantillas to authenticated;
-- El tipo, el espacio y el autor no se cambian después
grant insert (tipo, ref, zona, titulo, fecha, texto, datos), update (titulo, fecha, texto, datos) on public.grupo_historia to authenticated;

create policy plantillas_ver on public.evento_plantillas for select to authenticated
  using (grupo_id = (select mi_grupo()) and (select es_kraal()));
create policy plantillas_crear on public.evento_plantillas for insert to authenticated
  with check (grupo_id = (select mi_grupo()) and (select es_jefatura()));
create policy plantillas_cambiar on public.evento_plantillas for update to authenticated
  using (grupo_id = (select mi_grupo()) and (select es_jefatura()))
  with check (grupo_id = (select mi_grupo()) and (select es_jefatura()));
create policy plantillas_borrar on public.evento_plantillas for delete to authenticated
  using (grupo_id = (select mi_grupo()) and (select es_jefatura()));

create policy historia_ver on public.grupo_historia for select to authenticated
  using (grupo_id = (select mi_grupo()) and (select es_kraal()));
create policy historia_crear on public.grupo_historia for insert to authenticated
  with check (grupo_id = (select mi_grupo()) and ((select es_jefatura())
    or (tipo = 'proyecto' and (select es_kraal()) and espacio_tengo_acceso(zona))));
create policy historia_cambiar on public.grupo_historia for update to authenticated
  using (grupo_id = (select mi_grupo()) and ((select es_jefatura())
    or (tipo = 'proyecto' and creado_por = auth.uid() and (select es_kraal()))))
  with check (grupo_id = (select mi_grupo()) and ((select es_jefatura())
    or (tipo = 'proyecto' and creado_por = auth.uid() and (select es_kraal()))));
create policy historia_borrar on public.grupo_historia for delete to authenticated
  using (grupo_id = (select mi_grupo()) and ((select es_jefatura())
    or (tipo = 'proyecto' and creado_por = auth.uid() and (select es_kraal()))));

commit;

-- La app los encuentra al momento
notify pgrst, 'reload schema';
