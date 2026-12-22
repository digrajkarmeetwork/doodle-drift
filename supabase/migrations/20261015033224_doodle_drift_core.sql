create table public.rooms (
  id uuid primary key default gen_random_uuid(),
  code text unique not null,
  host_token uuid not null default gen_random_uuid(),
  guest_token uuid,
  host_name text not null,
  guest_name text,
  settings jsonb not null default '{"rounds":3,"timer":0,"pack":"classic"}'::jsonb,
  phase text not null default 'lobby',
  round int not null default 0,
  game_no int not null default 0,
  deadline timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.chains (
  id uuid primary key default gen_random_uuid(),
  room_id uuid not null references public.rooms(id) on delete cascade,
  game_no int not null,
  owner text not null check (owner in ('h','g')),
  prompt text,
  created_at timestamptz not null default now(),
  unique (room_id, game_no, owner)
);

create table public.steps (
  id uuid primary key default gen_random_uuid(),
  chain_id uuid not null references public.chains(id) on delete cascade,
  idx int not null,
  kind text not null check (kind in ('draw','guess')),
  author text not null check (author in ('h','g')),
  content text not null,
  score int,
  close_enough boolean not null default false,
  created_at timestamptz not null default now(),
  unique (chain_id, idx)
);

alter table public.rooms enable row level security;
alter table public.chains enable row level security;
alter table public.steps enable row level security;
revoke all on public.rooms, public.chains, public.steps from anon, authenticated;

-- word normalisation for scoring
create or replace function public.dd_words(t text) returns text[]
language sql immutable set search_path = public as $$
  select coalesce(array_agg(distinct w2), '{}'::text[]) from (
    select case when length(w) > 3 and right(w,1) = 's' and right(w,2) <> 'ss'
                then left(w, length(w)-1) else w end as w2
    from regexp_split_to_table(regexp_replace(lower(coalesce(t,'')), '[^a-z0-9 ]', ' ', 'g'), '\s+') as w
    where w <> '' and w not in ('a','an','the','of','in','on','at','to','and','or','with','is','are','my','your','our','his','her','their','its','for','by','from','some','very','it','this','that')
  ) x;
$$;

create or replace function public.dd_score(target text, guess text) returns int
language plpgsql immutable set search_path = public as $$
declare tw text[]; gw text[]; ov int;
begin
  tw := dd_words(target); gw := dd_words(guess);
  if cardinality(tw) = 0 or cardinality(gw) = 0 then return 0; end if;
  if tw @> gw and gw @> tw then return 3; end if;
  select count(*) into ov from (select unnest(tw) intersect select unnest(gw)) z;
  if ov * 2 >= cardinality(tw) then return 2; end if;
  if ov >= 1 then return 1; end if;
  return 0;
end $$;

create or replace function public.dd_seat(r public.rooms, p_token uuid) returns text
language plpgsql immutable as $$
begin
  if p_token is null then raise exception 'Not in this game'; end if;
  if r.host_token = p_token then return 'h'; end if;
  if r.guest_token = p_token then return 'g'; end if;
  raise exception 'Not in this game';
end $$;

create or replace function public.create_room(p_name text) returns json
language plpgsql security definer set search_path = public as $$
declare c text; r rooms; alphabet text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789'; i int;
begin
  p_name := left(trim(coalesce(p_name,'')), 20);
  if p_name = '' then raise exception 'Enter your name'; end if;
  loop
    c := '';
    for i in 1..5 loop c := c || substr(alphabet, 1 + floor(random()*length(alphabet))::int, 1); end loop;
    exit when not exists (select 1 from rooms where code = c);
  end loop;
  insert into rooms(code, host_name) values (c, p_name) returning * into r;
  return json_build_object('code', r.code, 'token', r.host_token, 'seat', 'h');
end $$;

create or replace function public.join_room(p_code text, p_name text) returns json
language plpgsql security definer set search_path = public as $$
declare r rooms; t uuid := gen_random_uuid();
begin
  p_name := left(trim(coalesce(p_name,'')), 20);
  if p_name = '' then raise exception 'Enter your name'; end if;
  select * into r from rooms where code = upper(trim(p_code)) for update;
  if not found then raise exception 'No game with that code'; end if;
  if r.guest_token is not null then raise exception 'This game already has two players'; end if;
  update rooms set guest_token = t, guest_name = p_name, updated_at = now() where id = r.id;
  return json_build_object('code', r.code, 'token', t, 'seat', 'g');
end $$;

create or replace function public.start_game(p_code text, p_token uuid, p_settings jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare r rooms; s jsonb; rounds int; timer int; pack text;
begin
  select * into r from rooms where code = upper(p_code) for update;
  if not found then raise exception 'No game with that code'; end if;
  if dd_seat(r, p_token) <> 'h' then raise exception 'Only the host can start'; end if;
  if r.guest_token is null then raise exception 'Waiting for your partner to join'; end if;
  if r.phase not in ('lobby','reveal') then raise exception 'A game is already running'; end if;
  rounds := least(greatest(coalesce((p_settings->>'rounds')::int, 3), 2), 5);
  timer := coalesce((p_settings->>'timer')::int, 0);
  if timer not in (0, 30, 45, 60, 90) then timer := 0; end if;
  pack := coalesce(p_settings->>'pack', 'classic');
  if pack not in ('classic','couples','silly','mixed') then pack := 'classic'; end if;
  s := jsonb_build_object('rounds', rounds, 'timer', timer, 'pack', pack);
  update rooms set settings = s, game_no = game_no + 1, phase = 'prompt', round = 0, deadline = null, updated_at = now()
    where id = r.id;
  insert into chains(room_id, game_no, owner) values (r.id, r.game_no + 1, 'h'), (r.id, r.game_no + 1, 'g');
end $$;

create or replace function public.set_prompt(p_code text, p_token uuid, p_prompt text) returns void
language plpgsql security definer set search_path = public as $$
declare r rooms; seat text; n int;
begin
  select * into r from rooms where code = upper(p_code) for update;
  if not found then raise exception 'No game with that code'; end if;
  seat := dd_seat(r, p_token);
  if r.phase <> 'prompt' then raise exception 'Not choosing prompts right now'; end if;
  p_prompt := left(trim(coalesce(p_prompt,'')), 60);
  if p_prompt = '' then raise exception 'Prompt is empty'; end if;
  update chains set prompt = p_prompt where room_id = r.id and game_no = r.game_no and owner = seat;
  select count(*) into n from chains where room_id = r.id and game_no = r.game_no and prompt is not null;
  if n = 2 then
    update rooms set phase = 'draw', round = 1,
      deadline = case when (settings->>'timer')::int > 0 then now() + make_interval(secs => (settings->>'timer')::int + 2) end,
      updated_at = now() where id = r.id;
  else
    update rooms set updated_at = now() where id = r.id;
  end if;
end $$;

create or replace function public.submit_step(p_code text, p_token uuid, p_content text) returns void
language plpgsql security definer set search_path = public as $$
declare r rooms; seat text; other text; ch chains; i int; tgt text; n int; rounds int; timer int;
begin
  select * into r from rooms where code = upper(p_code) for update;
  if not found then raise exception 'No game with that code'; end if;
  seat := dd_seat(r, p_token);
  other := case seat when 'h' then 'g' else 'h' end;
  rounds := (r.settings->>'rounds')::int;
  timer := (r.settings->>'timer')::int;
  if r.phase = 'draw' then
    if p_content is null or left(p_content, 11) <> 'data:image/' or length(p_content) > 600000 then
      raise exception 'Invalid drawing'; end if;
    select * into ch from chains where room_id = r.id and game_no = r.game_no and owner = seat;
    i := 2 * (r.round - 1);
    insert into steps(chain_id, idx, kind, author, content) values (ch.id, i, 'draw', seat, p_content)
      on conflict (chain_id, idx) do nothing;
  elsif r.phase = 'guess' then
    p_content := left(trim(coalesce(p_content,'')), 60);
    if p_content = '' then p_content := '¯\_(ツ)_/¯'; end if;
    select * into ch from chains where room_id = r.id and game_no = r.game_no and owner = other;
    i := 2 * (r.round - 1) + 1;
    if i = 1 then tgt := ch.prompt;
    else select content into tgt from steps where chain_id = ch.id and idx = i - 2; end if;
    insert into steps(chain_id, idx, kind, author, content, score)
      values (ch.id, i, 'guess', seat, p_content, dd_score(tgt, p_content))
      on conflict (chain_id, idx) do nothing;
  else
    raise exception 'Nothing to submit right now';
  end if;

  select count(*) into n from steps s join chains c on c.id = s.chain_id
    where c.room_id = r.id and c.game_no = r.game_no and s.idx = i;
  if n = 2 then
    if r.phase = 'draw' then
      update rooms set phase = 'guess',
        deadline = case when timer > 0 then now() + make_interval(secs => greatest(timer / 2, 20) + 2) end,
        updated_at = now() where id = r.id;
    elsif r.round < rounds then
      update rooms set phase = 'draw', round = round + 1,
        deadline = case when timer > 0 then now() + make_interval(secs => timer + 2) end,
        updated_at = now() where id = r.id;
    else
      update rooms set phase = 'reveal', deadline = null, updated_at = now() where id = r.id;
    end if;
  else
    update rooms set updated_at = now() where id = r.id;
  end if;
end $$;

create or replace function public.toggle_close(p_code text, p_token uuid, p_step uuid) returns void
language plpgsql security definer set search_path = public as $$
declare r rooms;
begin
  select * into r from rooms where code = upper(p_code) for update;
  if not found then raise exception 'No game with that code'; end if;
  perform dd_seat(r, p_token);
  if r.phase <> 'reveal' then raise exception 'Only during the reveal'; end if;
  update steps s set close_enough = not s.close_enough
    from chains c where c.id = s.chain_id and s.id = p_step and s.kind = 'guess'
      and c.room_id = r.id and c.game_no = r.game_no;
  update rooms set updated_at = now() where id = r.id;
end $$;

create or replace function public.get_state(p_code text, p_token uuid) returns json
language plpgsql security definer set search_path = public as $$
declare r rooms; seat text; other text; mine chains; theirs chains; i int; res jsonb; task jsonb := null;
  chains_json jsonb := null; games jsonb;
begin
  select * into r from rooms where code = upper(p_code);
  if not found then raise exception 'No game with that code'; end if;
  seat := dd_seat(r, p_token);
  other := case seat when 'h' then 'g' else 'h' end;
  select * into mine from chains where room_id = r.id and game_no = r.game_no and owner = seat;
  select * into theirs from chains where room_id = r.id and game_no = r.game_no and owner = other;

  if r.phase = 'prompt' then
    task := jsonb_build_object('my_prompt', mine.prompt,
      'me_done', mine.prompt is not null, 'partner_done', theirs.prompt is not null);
  elsif r.phase = 'draw' then
    i := 2 * (r.round - 1);
    task := jsonb_build_object(
      'target', case when i = 0 then mine.prompt else (select content from steps where chain_id = mine.id and idx = i - 1) end,
      'me_done', exists(select 1 from steps where chain_id = mine.id and idx = i),
      'partner_done', exists(select 1 from steps where chain_id = theirs.id and idx = i));
  elsif r.phase = 'guess' then
    i := 2 * (r.round - 1) + 1;
    task := jsonb_build_object(
      'drawing', (select content from steps where chain_id = theirs.id and idx = i - 1),
      'me_done', exists(select 1 from steps where chain_id = theirs.id and idx = i),
      'partner_done', exists(select 1 from steps where chain_id = mine.id and idx = i));
  elsif r.phase = 'reveal' then
    select jsonb_agg(jsonb_build_object(
        'owner', c.owner,
        'owner_name', case c.owner when 'h' then r.host_name else r.guest_name end,
        'prompt', c.prompt,
        'drift', dd_score(c.prompt, (select content from steps where chain_id = c.id and kind = 'guess' order by idx desc limit 1)),
        'steps', (select coalesce(jsonb_agg(jsonb_build_object(
            'id', s.id, 'idx', s.idx, 'kind', s.kind,
            'author_name', case s.author when 'h' then r.host_name else r.guest_name end,
            'content', s.content, 'score', s.score, 'close_enough', s.close_enough) order by s.idx), '[]'::jsonb)
          from steps s where s.chain_id = c.id)
      ) order by (c.owner <> seat))
      into chains_json from chains c where c.room_id = r.id and c.game_no = r.game_no;
  end if;

  select coalesce(jsonb_agg(jsonb_build_object('game_no', g.game_no, 'score', g.score) order by g.game_no), '[]'::jsonb)
    into games from (
      select c.game_no, sum(case when s.close_enough then 3 else coalesce(s.score,0) end)::int as score
      from chains c join steps s on s.chain_id = c.id and s.kind = 'guess'
      where c.room_id = r.id and (c.game_no < r.game_no or (c.game_no = r.game_no and r.phase = 'reveal'))
      group by c.game_no) g;

  res := jsonb_build_object(
    'code', r.code, 'seat', seat,
    'my_name', case seat when 'h' then r.host_name else r.guest_name end,
    'partner_name', case seat when 'h' then r.guest_name else r.host_name end,
    'settings', r.settings, 'phase', r.phase, 'round', r.round, 'game_no', r.game_no,
    'deadline', r.deadline, 'server_now', now(), 'updated_at', r.updated_at,
    'task', task, 'chains', chains_json, 'games', games);
  return res::json;
end $$;

revoke execute on function public.dd_words(text), public.dd_score(text,text), public.dd_seat(public.rooms, uuid) from public, anon, authenticated;
grant execute on function public.create_room(text), public.join_room(text,text), public.start_game(text,uuid,jsonb),
  public.set_prompt(text,uuid,text), public.submit_step(text,uuid,text), public.toggle_close(text,uuid,uuid),
  public.get_state(text,uuid) to anon, authenticated;
