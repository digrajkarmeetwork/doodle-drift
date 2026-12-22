create or replace function public.get_version(p_code text, p_token uuid) returns text
language plpgsql security definer set search_path = public as $$
declare r rooms;
begin
  select * into r from rooms where code = upper(p_code);
  if not found then raise exception 'No game with that code'; end if;
  perform dd_seat(r, p_token);
  return r.updated_at::text || '|' || coalesce(r.guest_name, '');
end $$;
grant execute on function public.get_version(text, uuid) to anon, authenticated;
