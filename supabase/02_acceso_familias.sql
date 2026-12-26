-- ScoutPath · Acceso de familias
-- NO está aplicado. Supabase → SQL Editor → pegar → Run.
--
-- La base ya tiene casi todo (codigos_familia, familias_educandos, unirse_como_familia,
-- vincular_hijo, mis_hijos…) y este archivo no lo toca. Solo añade lo que falta:
--   1. fichas_hijos(): la ficha y las misiones de los hijos de quien pregunta.
--   2. desvincular_familia(): para que Jefatura pueda quitar un vínculo.
--   3. Una regla: las familias dejan de ver la lista de cuentas del grupo.
--
-- Va en una transacción: si algo falla, no se aplica nada.

begin;

-- 1) Familia: ficha de sus hijos. No incluye el campo «contacto».
create function public.fichas_hijos()
returns table (educando_id text, responsable text, foto text, puntos jsonb, insignias jsonb, misiones jsonb)
language sql stable security definer set search_path = 'public' as $$
  select e.id, e.responsable, p.foto,
         coalesce(p.puntos, '{}'::jsonb), coalesce(p.insignias, '[]'::jsonb),
         coalesce((
           select jsonb_agg(jsonb_build_object(
                    'titulo', m.titulo, 'descripcion', m.descripcion, 'fecha_fin', m.fecha_fin,
                    'aprobada', coalesce(m.aprobadas, '[]'::jsonb) ? ('e:' || e.id)
                  ) order by m.fecha_fin)
           from public.misiones m
           where m.grupo_id = e.grupo_id
             and ((m.alcance_tipo = 'rama' and m.alcance_id = e.rama)
               or (m.alcance_tipo = 'personal' and m.alcance_id = 'e:' || e.id))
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

commit;

-- Para deshacerlo:
--   drop policy familias_solo_su_perfil on public.usuarios_perfiles;
--   drop function public.fichas_hijos(), public.desvincular_familia(uuid, text);
