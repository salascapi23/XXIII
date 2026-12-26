-- ScoutPath · Acceso de familias
-- NO está aplicado: espera el visto bueno final de Miguel.
--
-- La base ya tiene casi todo (codigos_familia, familias_educandos, unirse_como_familia,
-- vincular_hijo, mis_hijos…) y este archivo no lo toca. Solo añade lo que falta:
--   1. fichas_hijos(): la ficha y las misiones de los hijos de quien pregunta.
--   2. desvincular_familia(): para que Jefatura pueda quitar un vínculo.
--   3. Una regla: las familias dejan de ver la lista de cuentas del grupo.
--   4. Los grupos de familias: uno por rama y uno general. Fuera de ellos, las familias no ven ningún chat.
--
-- Orden: permisos_por_rol.sql, permisos_ajuste_1.sql (mueve la foto y el contacto,
-- que aquí se leen de su sitio nuevo), los demás ajustes y misiones_propuestas.sql, y este el último.
--
-- Va en una transacción: si algo falla, no se aplica nada.

begin;

-- 1) Familia: todos los datos de sus hijos, también el contacto guardado.
create function public.fichas_hijos()
returns table (educando_id text, responsable text, contacto text, patrulla text, foto text, puntos jsonb, insignias jsonb, progresos jsonb, misiones jsonb)
language sql stable security definer set search_path = 'public' as $$
  select e.id, e.responsable, coalesce(pr.contacto, ''),
         -- El nombre que le han puesto o, si no tiene, su número: p1, p2…
         (select coalesce(max(nullif(pt.alias, '')), min(pt.patrulla)) from public.patrullas pt
          where pt.grupo_id = e.grupo_id and pt.rama = e.rama and pt.educando_id = e.id),
         e.foto,
         coalesce(p.puntos, '{}'::jsonb), coalesce(p.insignias, '[]'::jsonb),
         -- La columna «progresos» llega con el ajuste 3; sin ella, sale vacío
         coalesce(to_jsonb(pr)->'progresos', '{}'::jsonb),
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
  left join public.educandos_privado pr on pr.educando_id = e.id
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

-- 4) Grupos de familias. Son de dos clases:
--    · el canal «padres» de cada rama, que ya existe (tipo 'rama', subtipo 'padres');
--    · uno general, con zona 'familias', que se crea aquí.
insert into public.chats (tipo, zona, grupo_id, nombre)
select 'zona', 'familias', id, 'Familias, Relaciones y Jefatura' from public.grupos
on conflict (zona) where zona is not null do nothing;

-- Quién lee y escribe en cada uno. Sin rama, el general.
create function public.puede_grupo_familias(p_rama text) returns boolean
language sql stable security definer set search_path = 'public' as $$
  select case
    -- Una familia: el general y el de cada rama donde tenga hijos
    when public.es_padre_activo() then exists (
      select 1 from public.mis_hijos() h where p_rama is null or h.rama = p_rama)
    when p_rama is null then public.es_jefatura() or public.tiene_cargo('relaciones')
    -- El de una rama: Jefatura y sus responsables. Relaciones no entra.
    else public.es_jefatura() or public.es_resp_de(p_rama)
      or (public.es_kraal() and public.mi_rol() in ('monitor', 'coordinador') and public.mi_rama() = p_rama)
  end
$$;

-- Verdadero o falso si el chat es un grupo de familias; nulo si es cualquier otro chat
create function public.acceso_grupo_familias(p_chat uuid) returns boolean
language sql stable security definer set search_path = 'public' as $$
  select coalesce(public.puede_grupo_familias(c.rama_id), false) from public.chats c
  where c.id = p_chat and c.grupo_id = public.mi_grupo()
    and ((c.tipo = 'rama' and c.subtipo = 'padres') or (c.tipo = 'zona' and c.zona = 'familias'))
$$;

-- Las familias no ven la lista de cuentas: esto les da solo los nombres de quienes han escrito
create function public.nombres_grupo_familias(p_chat uuid) returns table (id uuid, nombre text)
language sql stable security definer set search_path = 'public' as $$
  select distinct u.id, u.nombre_pedagogico
  from public.mensajes m
  join public.usuarios_perfiles u on u.id = m.emisor_id
  where m.chat_id = p_chat and public.acceso_grupo_familias(p_chat)
$$;

-- Dan acceso a los grupos
create policy grupo_familias_ver on public.chats for select to authenticated
  using (public.acceso_grupo_familias(id));
create policy grupo_familias_leer on public.mensajes for select to authenticated
  using (public.acceso_grupo_familias(chat_id));
create policy grupo_familias_escribir on public.mensajes for insert to authenticated
  with check (emisor_id = auth.uid() and public.acceso_grupo_familias(chat_id));

-- Lo limitan, aunque otra regla lo permita: en los grupos solo entra quien debe,
-- y una familia no entra en ningún otro chat, tampoco en los directos
create policy grupo_familias_limite on public.chats as restrictive for all to authenticated
  using (coalesce(public.acceso_grupo_familias(id), not public.es_padre_activo()));
create policy grupo_familias_limite on public.mensajes as restrictive for all to authenticated
  using (coalesce(public.acceso_grupo_familias(chat_id), not public.es_padre_activo()));

revoke all on function public.puede_grupo_familias(text), public.acceso_grupo_familias(uuid),
  public.nombres_grupo_familias(uuid) from public, anon;
grant execute on function public.puede_grupo_familias(text), public.acceso_grupo_familias(uuid),
  public.nombres_grupo_familias(uuid) to authenticated;

commit;

-- Para deshacerlo, antes que permisos_ajuste_1.sql (los mensajes ya escritos se conservan):
--   drop policy grupo_familias_ver on public.chats;
--   drop policy grupo_familias_limite on public.chats;
--   drop policy grupo_familias_leer on public.mensajes;
--   drop policy grupo_familias_escribir on public.mensajes;
--   drop policy grupo_familias_limite on public.mensajes;
--   drop function public.nombres_grupo_familias(uuid), public.acceso_grupo_familias(uuid), public.puede_grupo_familias(text);
--   drop policy familias_solo_su_perfil on public.usuarios_perfiles;
--   drop function public.fichas_hijos(), public.desvincular_familia(uuid, text);
