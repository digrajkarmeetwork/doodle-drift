-- Quick Draw: one player draws, everyone else races to guess the word.
-- Separate from the two-player drift tables; 2 to 8 players per room.
-- Lock order everywhere: the race_rooms row first, then players/strokes.

create table public.race_rooms (
  id uuid primary key default gen_random_uuid(),
  code text unique not null,
  settings jsonb not null default '{"rounds":2,"timer":80,"pack":"words"}'::jsonb,
  phase text not null default 'lobby' check (phase in ('lobby','pick','draw','turn_end','final')),
  game_no int not null default 0,
  round int not null default 0,
  turn int not null default 0,          -- never resets, so stale requests are easy to spot
  drawer_id uuid,
  word text,
  used text[] not null default '{}',
  deadline timestamptz,
  draw_rev int not null default 0,      -- never resets; strokes carry the rev that last wrote them
  stroke_count int not null default 0,
  version bigint not null default 1,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index race_rooms_updated_idx on public.race_rooms(updated_at);

create table public.race_players (
  id uuid primary key default gen_random_uuid(),
  room_id uuid not null references public.race_rooms(id) on delete cascade,
  token uuid not null default gen_random_uuid(),
  seat int not null,
  name text not null,
  score int not null default 0,
  turn_points int not null default 0,
  guessed boolean not null default false,
  away boolean not null default false,
  last_seen timestamptz not null default now(),
  unique (room_id, seat),
  unique (room_id, token)
);

create table public.race_guesses (
  id bigint generated always as identity primary key,
  room_id uuid not null references public.race_rooms(id) on delete cascade,
  turn int not null,
  player_id uuid not null references public.race_players(id) on delete cascade,
  correct boolean not null,
  content text                          -- null for correct guesses, so the word never leaks
);
create index race_guesses_turn_idx on public.race_guesses(room_id, turn, id);
create index race_guesses_player_idx on public.race_guesses(player_id);

create table public.race_strokes (
  room_id uuid not null references public.race_rooms(id) on delete cascade,
  idx int not null,
  rev int not null,
  data jsonb not null,
  primary key (room_id, idx)
);

alter table public.race_rooms enable row level security;
alter table public.race_players enable row level security;
alter table public.race_guesses enable row level security;
alter table public.race_strokes enable row level security;
revoke all on public.race_rooms, public.race_players, public.race_guesses, public.race_strokes from anon, authenticated;

/* ---------- helpers (not callable by players) ---------- */

create function public.race_norm(t text) returns text
language sql immutable set search_path = public as $$
  select translate(lower(coalesce(t,'')), 'àáâãäåçèéêëìíîïñòóôõöùúûüýÿ', 'aaaaaaceeeeiiiinooooouuuuyy');
$$;

-- 'correct', 'close' or 'no'
create function public.race_match(p_word text, p_guess text) returns text
language plpgsql immutable set search_path = public as $$
declare w text := race_norm(p_word); g text := race_norm(p_guess); a text; b text; s int; p int := 0; q int := 0; m int;
begin
  a := regexp_replace(w, '[^[:alnum:]]', '', 'g');
  b := regexp_replace(g, '[^[:alnum:]]', '', 'g');
  if a = '' then a := btrim(w); b := btrim(g); end if;
  if a = b then return 'correct'; end if;
  s := dd_score(w, g);
  if s = 3 then return 'correct'; end if;
  if s = 2 then return 'close'; end if;
  -- one typo away
  if length(a) >= 4 and abs(length(a) - length(b)) <= 1 then
    m := least(length(a), length(b));
    while p < m and substr(a, p + 1, 1) = substr(b, p + 1, 1) loop p := p + 1; end loop;
    while q < m - p and substr(a, length(a) - q, 1) = substr(b, length(b) - q, 1) loop q := q + 1; end loop;
    if greatest(length(a), length(b)) - p - q <= 1 then return 'close'; end if;
  end if;
  return 'no';
end $$;

-- Blanks for the guessers, with a few letters filled in as time runs down.
create function public.race_mask(p_word text, p_elapsed numeric, p_seed text) returns text
language sql immutable set search_path = public as $$
  with ch as (
    select i, substr(p_word, i, 1) as c, substr(p_word, i, 1) ~ '[[:alnum:]]' as letter
    from generate_series(1, length(p_word)) i
  ), ranked as (
    select *, row_number() over (partition by letter order by md5(p_seed || i)) as rk,
      count(*) filter (where letter) over () as letters from ch
  )
  select string_agg(case
    when not letter then c
    when letters >= 4 and rk <= ceil(letters * case when p_elapsed >= 0.75 then 0.25 when p_elapsed >= 0.5 then 0.12 else 0 end) then c
    else '_' end, '' order by i) from ranked;
$$;

create function public.race_me(p_room uuid, p_token uuid) returns public.race_players
language plpgsql stable set search_path = public as $$
declare p race_players;
begin
  select * into p from race_players where room_id = p_room and token = p_token;
  if not found then raise exception 'Not in this game'; end if;
  return p;
end $$;

-- The longest-standing player who is still here runs the lobby.
create function public.race_host(p_room uuid) returns uuid
language sql stable set search_path = public as $$
  select id from race_players where room_id = p_room order by away, seat limit 1;
$$;

-- Start the next turn, or finish the game. Caller holds the room lock.
create function public.race_next(p_room uuid) returns void
language plpgsql set search_path = public as $$
declare r race_rooms; cur int; nxt race_players;
begin
  select * into r from race_rooms where id = p_room;
  select seat into cur from race_players where id = r.drawer_id;
  select * into nxt from race_players where room_id = p_room and not away and seat > coalesce(cur, 0) order by seat limit 1;
  if nxt.id is null then
    r.round := r.round + 1;
    select * into nxt from race_players where room_id = p_room and not away order by seat limit 1;
  end if;
  delete from race_strokes where room_id = p_room;
  if nxt.id is null or r.round > (r.settings->>'rounds')::int then
    update race_rooms set phase = 'final', drawer_id = null, word = null, deadline = null, stroke_count = 0,
      version = version + 1, updated_at = now() where id = p_room;
    return;
  end if;
  update race_players set turn_points = 0, guessed = false where room_id = p_room;
  update race_rooms set phase = 'pick', round = r.round, turn = turn + 1, drawer_id = nxt.id, word = null,
    deadline = now() + interval '20 seconds', stroke_count = 0, version = version + 1, updated_at = now()
    where id = p_room;
end $$;

-- Move the game on if its time is up. Caller holds the room lock.
create function public.race_tick(p_room uuid) returns void
language plpgsql set search_path = public as $$
declare r race_rooms; gone boolean; late boolean;
begin
  select * into r from race_rooms where id = p_room;
  if r.phase not in ('pick','draw','turn_end') then return; end if;
  late := r.deadline <= now();
  gone := not exists (select 1 from race_players where id = r.drawer_id and not away);
  if r.phase = 'turn_end' then
    if late then perform race_next(p_room); end if;
  elsif r.phase = 'pick' then
    -- a few seconds' grace: the drawer's browser picks for them at zero
    if gone or r.deadline + interval '4 seconds' <= now() then perform race_next(p_room); end if;
  elsif late or gone or (
    exists (select 1 from race_players where room_id = p_room and guessed)
    and not exists (select 1 from race_players where room_id = p_room and not guessed and not away and id <> r.drawer_id)
  ) then
    update race_rooms set phase = 'turn_end', used = used || word, deadline = now() + interval '6 seconds',
      version = version + 1, updated_at = now() where id = p_room;
  end if;
end $$;

/* ---------- player actions ---------- */

create function public.race_create(p_name text) returns json
language plpgsql security definer set search_path = public as $$
declare c text; r race_rooms; p race_players; alphabet text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
begin
  p_name := left(trim(coalesce(p_name,'')), 20);
  if p_name = '' then raise exception 'Enter your name'; end if;
  delete from race_rooms where updated_at < now() - interval '2 days';
  loop
    c := '';
    for i in 1..5 loop c := c || substr(alphabet, 1 + floor(random()*length(alphabet))::int, 1); end loop;
    exit when not exists (select 1 from race_rooms where code = c) and not exists (select 1 from rooms where code = c);
  end loop;
  insert into race_rooms(code) values (c) returning * into r;
  insert into race_players(room_id, seat, name) values (r.id, 1, p_name) returning * into p;
  return json_build_object('code', r.code, 'token', p.token);
end $$;

create function public.race_join(p_code text, p_name text) returns json
language plpgsql security definer set search_path = public as $$
declare r race_rooms; p race_players; n int; s int;
begin
  p_name := left(trim(coalesce(p_name,'')), 20);
  if p_name = '' then raise exception 'Enter your name'; end if;
  select * into r from race_rooms where code = upper(trim(p_code)) for update;
  if not found then raise exception 'No game with that code'; end if;
  if exists (select 1 from race_players where room_id = r.id and not away and lower(name) = lower(p_name)) then
    raise exception 'Someone here is already called %. Try another name', p_name; end if;
  if r.phase = 'lobby' then delete from race_players where room_id = r.id and away; end if;
  select count(*), coalesce(max(seat), 0) into n, s from race_players where room_id = r.id;
  if n >= 8 then raise exception 'This game is full'; end if;
  insert into race_players(room_id, seat, name) values (r.id, s + 1, p_name) returning * into p;
  update race_rooms set version = version + 1, updated_at = now() where id = r.id;
  return json_build_object('code', r.code, 'token', p.token);
end $$;

create function public.race_start(p_code text, p_token uuid, p_settings jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare r race_rooms; me race_players; rounds int; timer int; pack text;
begin
  select * into r from race_rooms where code = upper(p_code) for update;
  if not found then raise exception 'No game with that code'; end if;
  me := race_me(r.id, p_token);
  if race_host(r.id) <> me.id then raise exception 'Only the host can start'; end if;
  if r.phase not in ('lobby','final') then raise exception 'A game is already running'; end if;
  delete from race_players where room_id = r.id and away and id <> me.id;
  if (select count(*) from race_players where room_id = r.id) < 2 then raise exception 'You need at least two players'; end if;
  rounds := least(greatest(coalesce((p_settings->>'rounds')::int, 2), 1), 5);
  timer := coalesce((p_settings->>'timer')::int, 80);
  if timer not in (45, 60, 80, 120) then timer := 80; end if;
  pack := coalesce(p_settings->>'pack', 'words');
  if pack not in ('words','classic','couples','silly','mixed') then pack := 'words'; end if;
  update race_players set score = 0 where room_id = r.id;
  delete from race_guesses where room_id = r.id;
  update race_rooms set settings = jsonb_build_object('rounds', rounds, 'timer', timer, 'pack', pack),
    game_no = game_no + 1, round = 1, drawer_id = null where id = r.id;
  perform race_next(r.id);
end $$;

create function public.race_pick(p_code text, p_token uuid, p_turn int, p_word text) returns void
language plpgsql security definer set search_path = public as $$
declare r race_rooms; me race_players;
begin
  select * into r from race_rooms where code = upper(p_code) for update;
  if not found then raise exception 'No game with that code'; end if;
  me := race_me(r.id, p_token);
  if r.phase <> 'pick' or r.turn <> p_turn or r.drawer_id <> me.id then raise exception 'It is not your turn to pick'; end if;
  p_word := left(regexp_replace(trim(coalesce(p_word,'')), '\s+', ' ', 'g'), 40);
  if p_word = '' then raise exception 'Pick a word'; end if;
  update race_rooms set phase = 'draw', word = p_word,
    deadline = now() + make_interval(secs => (settings->>'timer')::int),
    version = version + 1, updated_at = now() where id = r.id;
end $$;

-- Replace strokes from p_from onwards. Undo and clear send fewer strokes.
create function public.race_draw(p_code text, p_token uuid, p_turn int, p_from int, p_strokes jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare r race_rooms; me race_players; n int;
begin
  select * into r from race_rooms where code = upper(p_code) for update;
  if not found then raise exception 'No game with that code'; end if;
  me := race_me(r.id, p_token);
  if r.phase <> 'draw' or r.turn <> p_turn or r.drawer_id <> me.id then raise exception 'Not your turn to draw'; end if;
  if p_strokes is null or jsonb_typeof(p_strokes) <> 'array' or length(p_strokes::text) > 500000 then
    raise exception 'Invalid drawing'; end if;
  n := jsonb_array_length(p_strokes);
  if p_from is null or p_from < 0 or p_from > r.stroke_count or p_from + n > 2000 then raise exception 'Invalid drawing'; end if;
  delete from race_strokes where room_id = r.id and idx >= p_from;
  insert into race_strokes(room_id, idx, rev, data)
    select r.id, p_from + o - 1, r.draw_rev + 1, v from jsonb_array_elements(p_strokes) with ordinality as e(v, o);
  update race_rooms set draw_rev = draw_rev + 1, stroke_count = p_from + n where id = r.id;
end $$;

create function public.race_guess(p_code text, p_token uuid, p_turn int, p_guess text) returns json
language plpgsql security definer set search_path = public as $$
declare r race_rooms; me race_players; res text; pts int; timer int;
begin
  select * into r from race_rooms where code = upper(p_code) for update;
  if not found then raise exception 'No game with that code'; end if;
  me := race_me(r.id, p_token);
  if r.drawer_id = me.id then raise exception 'You are drawing this one'; end if;
  if r.phase <> 'draw' or r.turn <> p_turn or r.deadline <= clock_timestamp() then return json_build_object('result', 'late'); end if;
  if me.guessed then return json_build_object('result', 'correct', 'points', me.turn_points); end if;
  p_guess := left(trim(coalesce(p_guess,'')), 60);
  if p_guess = '' then return json_build_object('result', 'no'); end if;
  res := race_match(r.word, p_guess);
  if res = 'correct' then
    timer := (r.settings->>'timer')::int;
    pts := 100 + round(400 * least(1, extract(epoch from r.deadline - clock_timestamp()) / timer));
    update race_players set guessed = true, turn_points = pts, score = score + pts where id = me.id;
    update race_players set turn_points = turn_points + 50, score = score + 50 where id = r.drawer_id;
  end if;
  insert into race_guesses(room_id, turn, player_id, correct, content)
    values (r.id, r.turn, me.id, res = 'correct', case when res <> 'correct' then p_guess end);
  update race_rooms set version = version + 1, updated_at = now() where id = r.id;
  if res = 'correct' then perform race_tick(r.id); end if;
  return json_build_object('result', res, 'points', pts);
end $$;

-- One call per tick: heartbeat, clock, new strokes, and full state only when it changed.
create function public.race_poll(p_code text, p_token uuid, p_version bigint, p_rev int) returns json
language plpgsql security definer set search_path = public as $$
declare r race_rooms; me race_players; n int; st jsonb; strokes jsonb; knows boolean; elapsed numeric; host uuid;
begin
  select * into r from race_rooms where code = upper(p_code);
  if not found then raise exception 'No game with that code'; end if;
  me := race_me(r.id, p_token);

  if me.away or me.last_seen < now() - interval '5 seconds' or r.deadline <= now() then
    perform 1 from race_rooms where id = r.id for update;
    update race_players set last_seen = now(), away = false where id = me.id;
    update race_players set away = true where room_id = r.id and not away and last_seen < now() - interval '30 seconds';
    get diagnostics n = row_count;
    if me.away or n > 0 then update race_rooms set version = version + 1 where id = r.id; end if;
    perform race_tick(r.id);
    select * into r from race_rooms where id = r.id;
    me := race_me(r.id, p_token);
  end if;

  knows := r.phase = 'turn_end' or r.drawer_id = me.id or me.guessed;
  if p_version is distinct from r.version then
    host := race_host(r.id);
    st := jsonb_build_object(
      'code', r.code, 'me', me.id, 'is_host', host = me.id, 'settings', r.settings,
      'phase', r.phase, 'round', r.round, 'game_no', r.game_no, 'turn', r.turn,
      'drawer', r.drawer_id, 'deadline', r.deadline, 'word', case when knows then r.word end,
      'used', case when r.drawer_id = me.id then to_jsonb(r.used) end,
      'players', (select jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name, 'score', p.score,
          'turn_points', p.turn_points, 'guessed', p.guessed, 'away', p.away, 'host', p.id = host) order by p.seat)
        from race_players p where p.room_id = r.id),
      'guesses', (select coalesce(jsonb_agg(jsonb_build_object('id', g.id, 'player', g.player_id, 'correct', g.correct, 'text', g.content) order by g.id), '[]'::jsonb)
        from (select * from race_guesses where room_id = r.id and turn = r.turn order by id desc limit 40) g));
  end if;

  if r.phase in ('draw','turn_end') then
    select jsonb_agg(jsonb_build_array(s.idx, s.data) order by s.idx) into strokes
      from race_strokes s where s.room_id = r.id and s.rev > p_rev;
  end if;
  if r.phase = 'draw' and not knows then
    elapsed := 1 - extract(epoch from r.deadline - now()) / (r.settings->>'timer')::int;
  end if;

  return json_build_object('version', r.version, 'turn', r.turn, 'now', clock_timestamp(), 'state', st,
    'mask', case when elapsed is not null then race_mask(r.word, elapsed, r.id::text || r.turn) end,
    'rev', r.draw_rev, 'count', r.stroke_count, 'strokes', strokes);
end $$;

-- Lets one "join" box work for both modes.
create function public.room_mode(p_code text) returns text
language sql stable security definer set search_path = public as $$
  select case when exists (select 1 from race_rooms where code = upper(trim(p_code))) then 'race'
              when exists (select 1 from rooms where code = upper(trim(p_code))) then 'drift' end;
$$;

revoke execute on function public.race_norm(text), public.race_match(text,text), public.race_mask(text,numeric,text),
  public.race_me(uuid,uuid), public.race_host(uuid), public.race_next(uuid), public.race_tick(uuid)
  from public, anon, authenticated;
grant execute on function public.race_create(text), public.race_join(text,text), public.race_start(text,uuid,jsonb),
  public.race_pick(text,uuid,int,text), public.race_draw(text,uuid,int,int,jsonb), public.race_guess(text,uuid,int,text),
  public.race_poll(text,uuid,bigint,int), public.room_mode(text) to anon, authenticated;
