-- Quita las plantillas y la historia del grupo. Se detiene si ya hay algo guardado, para no perderlo.
begin;
do $$ begin
  if exists (select 1 from public.evento_plantillas) or exists (select 1 from public.grupo_historia) then
    raise exception 'Hay plantillas o historia guardadas: cópialas o bórralas antes';
  end if;
end $$;
drop table public.evento_plantillas, public.grupo_historia;
commit;
