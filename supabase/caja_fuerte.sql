-- ScoutPath · Caja fuerte personal
--
-- Cómo aplicarlo: Supabase → SQL Editor → pegar todo → Run, antes de publicar el index.html que la usa.
-- Va en una transacción: si algo falla, no se aplica nada. Para volver atrás: caja_fuerte_deshacer.sql.
--
-- Cada miembro del Kraal tiene una caja, y solo su dueño llega a ella: ni compañeros, ni coordinación, ni Jefatura.
-- Los documentos y sus nombres se cifran en el dispositivo (AES-GCM de 256 bits) antes de enviarse. La clave de
-- cifrado se guarda envuelta dos veces: con la contraseña personal y con un código de recuperación (PBKDF2).
-- La base nunca recibe ni la contraseña ni el código, así que sin uno de los dos nadie puede recuperar el contenido.
-- Lo que sí se ve desde el panel de Supabase: quién tiene caja, cuántos documentos, su tamaño y su fecha.

begin;

create table public.cajas (
  usuario_id uuid primary key default auth.uid() references public.usuarios_perfiles(id) on delete cascade,
  sal text not null, clave text not null,
  rec_sal text not null, rec_clave text not null,
  vueltas integer not null check (vueltas >= 600000),
  creada timestamptz not null default now(),
  check (greatest(length(sal), length(clave), length(rec_sal), length(rec_clave)) <= 200)
);
create table public.caja_documentos (
  id uuid primary key,
  usuario_id uuid not null default auth.uid() references public.cajas(usuario_id) on delete cascade,
  ficha text not null check (length(ficha) <= 1000),  -- nombre y tipo, cifrados
  tamano bigint not null check (tamano between 1 and 10485760),
  creado timestamptz not null default now()
);
create index caja_documentos_dueno on public.caja_documentos (usuario_id);
alter table public.cajas enable row level security;
alter table public.caja_documentos enable row level security;
revoke all on public.cajas, public.caja_documentos from public, anon, authenticated;
grant select on public.cajas, public.caja_documentos to authenticated;
create policy caja_ver on public.cajas for select to authenticated using (usuario_id = auth.uid() and es_kraal());
create policy caja_doc_ver on public.caja_documentos for select to authenticated using (usuario_id = auth.uid() and es_kraal());

create function public.caja_crear(p_sal text, p_clave text, p_rec_sal text, p_rec_clave text, p_vueltas integer)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  if not es_kraal() then raise exception 'Sin permiso'; end if;
  insert into cajas (usuario_id, sal, clave, rec_sal, rec_clave, vueltas)
  values (auth.uid(), p_sal, p_clave, p_rec_sal, p_rec_clave, p_vueltas);
exception when unique_violation then
  raise exception 'Ya tienes una caja fuerte';
end $$;

create function public.caja_cambiar_clave(p_sal text, p_clave text)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  update cajas set sal = p_sal, clave = p_clave where usuario_id = auth.uid() and es_kraal();
  if not found then raise exception 'Sin permiso'; end if;
end $$;

create function public.caja_registrar(p_id uuid, p_ficha text, p_tamano bigint)
returns text language plpgsql security definer set search_path to 'public' as $$
begin
  -- Bloquea la caja para que dos subidas a la vez no se salten el límite
  perform 1 from cajas where usuario_id = auth.uid() and es_kraal() for update;
  if not found then raise exception 'Sin permiso'; end if;
  if (select count(*) from caja_documentos where usuario_id = auth.uid()) >= 50 then
    raise exception 'La caja fuerte está llena: caben 50 documentos';
  end if;
  insert into caja_documentos (id, usuario_id, ficha, tamano) values (p_id, auth.uid(), p_ficha, p_tamano);
  return auth.uid()::text || '/' || p_id::text;
end $$;

-- Quita la ficha cuando el archivo ya no está en el almacén
create function public.caja_quitar(p_id uuid)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  if not es_kraal() then raise exception 'Sin permiso'; end if;
  if exists (select 1 from storage.objects where bucket_id = 'caja-fuerte' and name = auth.uid()::text || '/' || p_id::text) then
    raise exception 'El documento sigue guardado';
  end if;
  delete from caja_documentos where id = p_id and usuario_id = auth.uid();
end $$;

-- Para quien pierde la contraseña y el código: solo cuando la caja ya está vacía
create function public.caja_destruir()
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  if not es_kraal() then raise exception 'Sin permiso'; end if;
  if exists (select 1 from caja_documentos where usuario_id = auth.uid()) then raise exception 'La caja no está vacía'; end if;
  delete from cajas where usuario_id = auth.uid();
end $$;

create function public.caja_objeto_mio(p_ruta text)
returns boolean language sql stable security definer set search_path to 'public' as $$
  select es_kraal() and exists (select 1 from caja_documentos d
    where d.usuario_id = auth.uid() and p_ruta = d.usuario_id::text || '/' || d.id::text)
$$;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('caja-fuerte', 'caja-fuerte', false, 10485788, array['application/octet-stream']);
create policy caja_leer on storage.objects for select to authenticated
  using (bucket_id = 'caja-fuerte' and public.caja_objeto_mio(name));
create policy caja_guardar on storage.objects for insert to authenticated
  with check (bucket_id = 'caja-fuerte' and public.caja_objeto_mio(name));
create policy caja_borrar on storage.objects for delete to authenticated
  using (bucket_id = 'caja-fuerte' and public.caja_objeto_mio(name));

revoke execute on function public.caja_crear(text, text, text, text, integer), public.caja_cambiar_clave(text, text),
  public.caja_registrar(uuid, text, bigint), public.caja_quitar(uuid), public.caja_destruir(), public.caja_objeto_mio(text)
  from public, anon;
grant execute on function public.caja_crear(text, text, text, text, integer), public.caja_cambiar_clave(text, text),
  public.caja_registrar(uuid, text, bigint), public.caja_quitar(uuid), public.caja_destruir(), public.caja_objeto_mio(text)
  to authenticated;

commit;
