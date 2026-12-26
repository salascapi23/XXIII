-- Quita la caja fuerte personal. Se detiene si alguien ya tiene una, para no perder sus documentos.
-- El almacén «caja-fuerte», ya vacío, se borra a mano desde Supabase → Storage.
begin;
do $$ begin
  if exists (select 1 from public.cajas) then raise exception 'Hay cajas fuertes en uso'; end if;
end $$;
drop policy caja_leer on storage.objects;
drop policy caja_guardar on storage.objects;
drop policy caja_borrar on storage.objects;
drop function public.caja_objeto_mio(text), public.caja_destruir(), public.caja_quitar(uuid),
  public.caja_registrar(uuid, text, bigint), public.caja_cambiar_clave(text, text), public.caja_crear(text, text, text, text, integer);
drop table public.caja_documentos, public.cajas;
commit;
