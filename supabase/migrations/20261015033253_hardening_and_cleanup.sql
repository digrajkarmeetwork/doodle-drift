alter function public.dd_seat(public.rooms, uuid) set search_path = public;
create index if not exists rooms_updated_idx on public.rooms(updated_at);
create or replace function public.create_room(p_name text) returns json
language plpgsql security definer set search_path = public as $$
declare c text; r rooms; alphabet text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789'; i int;
begin
  p_name := left(trim(coalesce(p_name,'')), 20);
  if p_name = '' then raise exception 'Enter your name'; end if;
  delete from rooms where updated_at < now() - interval '30 days';
  loop
    c := '';
    for i in 1..5 loop c := c || substr(alphabet, 1 + floor(random()*length(alphabet))::int, 1); end loop;
    exit when not exists (select 1 from rooms where code = c);
  end loop;
  insert into rooms(code, host_name) values (c, p_name) returning * into r;
  return json_build_object('code', r.code, 'token', r.host_token, 'seat', 'h');
end $$;
