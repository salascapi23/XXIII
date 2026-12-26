-- ScoutPath · Acceso de familias
-- NO está aplicado: espera a que Miguel confirme los permisos.
--
-- La base ya tiene casi todo (codigos_familia, familias_educandos, unirse_como_familia,
-- vincular_hijo, mis_hijos…) y este archivo no lo toca. Solo añade lo que falta:
--   1. fichas_hijos(): la ficha y las misiones de los hijos de quien pregunta.
--   2. desvincular_familia(): para que Jefatura pueda quitar un vínculo.
--   3. Una regla: las familias dejan de ver la lista de cuentas del grupo.
--   4. Un chat privado por educando: su familia, los responsables de su rama, Relaciones y Jefatura.
--
-- Orden: aplicar antes permisos_por_rol.sql. Sin él, quien está en Relaciones o en una rama
-- solo por su nombre (sin cuenta vinculada) no podría entrar en estos chats.
--
-- Va en una transacción: si algo falla, no se aplica nada.

begin;

-- 1) Familia: ficha de sus hijos. No incluye el campo «contacto».
create function public.fichas_hijos()
returns table (educando_id text, responsable text, foto text, puntos jsonb, insignias jsonb, misiones jsonb)
language sql stable security definer set search_path = 'public' as $$
  -- La foto pasa de perfiles a educandos con permisos_ajuste_1.sql; así vale antes y después de aplicarlo
  select e.id, e.responsable, coalesce(nullif(to_jsonb(e)->>'foto', ''), p.foto),
         coalesce(p.puntos, '{}'::jsonb), coalesce(p.insignias, '[]'::jsonb),
         coalesce((
           select jsonb_agg(jsonb_build_object(
                    'titulo', m.titulo, 'descripcion', m.descripcion, 'fecha_fin', m.fecha_fin,
                    -- Las misiones que se repiten guardan «e:<id>|<periodo>» cada vez
                    'veces', (select count(*) from jsonb_array_elements_text(coalesce(m.aprobadas, '[]'::jsonb)) v
                              where v = 'e:' || e.id or starts_with(v, 'e:' || e.id || '|'))
                  ) order by m.fecha_fin)
           from public.misiones m
           where m.grupo_id = e.grupo_id
             -- Las propuestas sin enviar no se enseñan (columna «estado», de permisos_ajuste_2.sql; sin ella, todas están enviadas)
             and coalesce(to_jsonb(m)->>'estado', 'enviada') = 'enviada'
             and ((m.alcance_tipo = 'rama' and m.alcance_id = e.rama)
               or (m.alcance_tipo = 'personal' and m.alcance_id = 'e:' || e.id)
               or (m.alcance_tipo = 'patrulla' and exists (
                     select 1 from public.patrullas pt
                     where pt.grupo_id = e.grupo_id and pt.educando_id = e.id
                       and pt.rama || ':' || pt.patrulla = m.alcance_id)))
         ), '[]'::jsonb)
  from public.mis_hijos() h
  join public.educandos e on e.id = h.educando_id
  left join public.perfiles p on p.key = 'e:' || e.id and p.grupo_id = e.grupo_id
$$;

-- 2) Jefatura: quitar un vínculo. Borra también el código del educando; si no,
--    la familia podría volver a vincularse con el que ya conoce.
create function public.desvincular_familia(p_usuario uuid, p_educando text)
returns void language plpgsql security definer set search_path = 'public' as $$
begin
  if not public.es_jefatura() then raise exception 'Solo Jefatura puede desvincular familias'; end if;
  delete from public.familias_educandos
   where usuario_id = p_usuario and educando_id = p_educando and grupo_id = public.mi_grupo();
  if not found then raise exception 'Ese vínculo no existe'; end if;
  delete from public.codigos_familia where educando_id = p_educando;
end $$;

revoke all on function public.fichas_hijos(), public.desvincular_familia(uuid, text) from public, anon;
grant execute on function public.fichas_hijos(), public.desvincular_familia(uuid, text) to authenticated;

-- 3) Hoy cualquier cuenta activa, también una familia, puede leer el nombre y el rol de
--    todas las del grupo. Esta regla se suma a la existente y solo afecta a las familias.
create policy familias_solo_su_perfil on public.usuarios_perfiles as restrictive
  for select to authenticated
  using (id = auth.uid() or not public.es_padre_activo());

-- 4) Chat de familia. Es un chat de tipo 'zona' con zona 'fam_<id del educando>'.
create function public.puede_chat_familia(p_zona text) returns boolean
language sql stable security definer set search_path = 'public' as $$
  select exists (
    select 1 from public.educandos e
    where p_zona = 'fam_' || e.id and e.grupo_id = public.mi_grupo()
      and (
        public.es_jefatura()
        or (public.es_kraal() and (
              public.mi_rama() = e.rama
              or public.tiene_cargo('coord_' || e.rama)
              or public.tiene_cargo('relaciones')
              or exists (select 1 from public.espacio_miembros m
                         where m.usuario_id = auth.uid() and m.grupo_id = e.grupo_id
                           and m.zona in ('coord_' || e.rama, 'relaciones'))))
        or (public.es_padre_activo() and exists (
              select 1 from public.familias_educandos f
              where f.usuario_id = auth.uid() and f.educando_id = e.id))
      ))
$$;

create function public.abrir_chat_familia(p_educando text) returns uuid
language plpgsql security definer set search_path = 'public' as $$
declare v_zona text := 'fam_' || p_educando; v_chat uuid;
begin
  if not public.puede_chat_familia(v_zona) then raise exception 'No perteneces a este chat'; end if;
  insert into public.chats (tipo, zona, grupo_id, nombre)
  select 'zona', v_zona, e.grupo_id, left('Familia de ' || e.nombre, 80)
  from public.educandos e where e.id = p_educando
  on conflict (zona) where zona is not null do nothing;
  select id into v_chat from public.chats where zona = v_zona and grupo_id = public.mi_grupo();
  return v_chat;
end $$;

-- Las familias no ven la lista de cuentas: esto les da solo los nombres de quienes han escrito
create function public.nombres_chat_familia(p_chat uuid) returns table (id uuid, nombre text)
language sql stable security definer set search_path = 'public' as $$
  select distinct u.id, u.nombre_pedagogico
  from public.chats c
  join public.mensajes m on m.chat_id = c.id
  join public.usuarios_perfiles u on u.id = m.emisor_id
  where c.id = p_chat and c.zona like 'fam\_%' and public.puede_chat_familia(c.zona)
$$;

create policy chat_familia_ver on public.chats for select to authenticated
  using (zona like 'fam\_%' and public.puede_chat_familia(zona));
create policy chat_familia_leer on public.mensajes for select to authenticated
  using (exists (select 1 from public.chats c
                 where c.id = mensajes.chat_id and c.zona like 'fam\_%' and public.puede_chat_familia(c.zona)));
create policy chat_familia_escribir on public.mensajes for insert to authenticated
  with check (emisor_id = auth.uid() and exists (
    select 1 from public.chats c
    where c.id = mensajes.chat_id and c.zona like 'fam\_%' and public.puede_chat_familia(c.zona)));

revoke all on function public.puede_chat_familia(text), public.abrir_chat_familia(text),
  public.nombres_chat_familia(uuid) from public, anon;
grant execute on function public.puede_chat_familia(text), public.abrir_chat_familia(text),
  public.nombres_chat_familia(uuid) to authenticated;

commit;

-- Para deshacerlo (los mensajes ya escritos se conservan):
--   drop policy chat_familia_ver on public.chats;
--   drop policy chat_familia_leer on public.mensajes;
--   drop policy chat_familia_escribir on public.mensajes;
--   drop function public.abrir_chat_familia(text), public.nombres_chat_familia(uuid), public.puede_chat_familia(text);
--   drop policy familias_solo_su_perfil on public.usuarios_perfiles;
--   drop function public.fichas_hijos(), public.desvincular_familia(uuid, text);
