-- ScoutPath · Colección de la carta personal
-- Parches, chapas, pines e insignias que cada persona escanea y coloca en su carta.
--
--   Ver:      quien ya puede ver esa carta (puede_ver_perfil), el educando la suya y cada familia la de sus hijos.
--   Cambiar:  quien ya puede editar esa carta (puede_editar_perfil), y el educando la suya.
--   No cambia ninguna tabla ni regla existente. Se deshace con carta_objetos_deshacer.sql.
--
-- Va en una transacción: si algo falla, no se aplica nada.

begin;

create table public.carta_objetos (
  id         uuid primary key default gen_random_uuid(),
  grupo_id   uuid not null default public.mi_grupo() references public.grupos(id),
  -- La misma clave que en «perfiles»: «e:<educando>» o «k:<nombre>»
  key        text not null check (key ~ '^[ek]:.{1,120}$'),
  tipo       text not null check (tipo in ('insignia','parche','chapa','pin','objeto')),
  nombre     text not null check (char_length(nombre) between 1 and 60),
  origen     text not null default '' check (char_length(origen) <= 80),
  fecha      date,
  -- La foto ya recortada, o la clave de una insignia ganada en la app
  img        text check (img ~ '^data:image/(webp|png);base64,[A-Za-z0-9+/=]+$' and char_length(img) <= 150000),
  insignia   text check (char_length(insignia) <= 60),
  -- Sitio en la carta, en tanto por ciento. Sin x, está en la colección pero no colocado
  x          real check (x between 0 and 100),
  y          real check (y between 0 and 100),
  tam        real not null default 18 check (tam between 8 and 45),
  giro       real not null default 0 check (giro between -180 and 180),
  creado     timestamptz not null default now(),
  creado_por uuid default auth.uid() references public.usuarios_perfiles(id) on delete set null,
  check ((img is null) <> (insignia is null)),
  unique (grupo_id, key, insignia)
);
create index carta_objetos_key on public.carta_objetos(grupo_id, key);

alter table public.carta_objetos enable row level security;
revoke all on public.carta_objetos from anon, authenticated;
grant select, delete on public.carta_objetos to authenticated;
grant insert (key, tipo, nombre, origen, fecha, img, insignia, x, y, tam, giro) on public.carta_objetos to authenticated;
-- La foto y el dueño no se cambian: para eso se borra y se escanea otra vez
grant update (tipo, nombre, origen, fecha, x, y, tam, giro) on public.carta_objetos to authenticated;

create policy objetos_ver on public.carta_objetos for select to authenticated
  using (grupo_id = mi_grupo() and (puede_ver_perfil(key) or key = 'e:' || mi_ficha()
         or key in (select 'e:' || h.educando_id from mis_hijos() h)));
create policy objetos_crear on public.carta_objetos for insert to authenticated
  with check (grupo_id = mi_grupo() and (puede_editar_perfil(key) or key = 'e:' || mi_ficha()));
create policy objetos_cambiar on public.carta_objetos for update to authenticated
  using (grupo_id = mi_grupo() and (puede_editar_perfil(key) or key = 'e:' || mi_ficha()))
  with check (grupo_id = mi_grupo() and (puede_editar_perfil(key) or key = 'e:' || mi_ficha()));
create policy objetos_borrar on public.carta_objetos for delete to authenticated
  using (grupo_id = mi_grupo() and (puede_editar_perfil(key) or key = 'e:' || mi_ficha()));

-- Como mucho 60 por persona, para que las fotos no llenen la base
create function public.tope_carta_objetos() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform pg_advisory_xact_lock(hashtext(new.grupo_id::text || new.key));
  if (select count(*) from carta_objetos where grupo_id = new.grupo_id and key = new.key) >= 60 then
    raise exception 'coleccion_llena';
  end if;
  return new;
end $$;
revoke all on function public.tope_carta_objetos() from public, anon, authenticated;
create trigger tope_carta_objetos before insert on public.carta_objetos
  for each row execute function public.tope_carta_objetos();

-- Al borrar una ficha se borra también su colección
create function public.borrar_carta_objetos() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  delete from carta_objetos where grupo_id = old.grupo_id and key = 'e:' || old.id;
  return old;
end $$;
revoke all on function public.borrar_carta_objetos() from public, anon, authenticated;
create trigger borrar_carta_objetos after delete on public.educandos
  for each row execute function public.borrar_carta_objetos();

commit;
