-- Quita la colección de la carta personal. Borra también las fotos guardadas en ella.
begin;
drop trigger if exists borrar_carta_objetos on public.educandos;
drop function if exists public.borrar_carta_objetos();
drop table if exists public.carta_objetos;
drop function if exists public.tope_carta_objetos();
commit;
