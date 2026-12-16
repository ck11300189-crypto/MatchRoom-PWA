-- MatchRoom Supabase MVP schema
-- Run the whole file once in Supabase Dashboard > SQL Editor.
-- App clients use RPC functions only; base tables are not directly exposed.

create extension if not exists pgcrypto with schema extensions;

create table if not exists public.match_rooms (
  code text primary key check (code ~ '^[A-Z0-9]{6}$'),
  state jsonb not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.match_room_members (
  room_code text not null references public.match_rooms(code) on delete cascade,
  player_id text not null,
  token_hash text not null,
  is_owner boolean not null default false,
  created_at timestamptz not null default now(),
  primary key (room_code, player_id),
  unique (room_code, token_hash)
);


-- 全房間共用管理密碼：首次部署時請先把下方字串改成你自己的密碼。
-- 密碼只以 bcrypt 雜湊儲存；ON CONFLICT DO NOTHING 可避免重跑 schema 時重設密碼。
create table if not exists public.matchroom_admin_config (
  singleton boolean primary key default true check (singleton),
  password_hash text not null,
  updated_at timestamptz not null default now()
);
alter table public.matchroom_admin_config enable row level security;
revoke all on public.matchroom_admin_config from anon, authenticated;
insert into public.matchroom_admin_config(singleton, password_hash)
values (true, crypt('請在執行 SQL 前替換成你自己的共用管理密碼', gen_salt('bf')))
on conflict (singleton) do nothing;

alter table public.match_rooms enable row level security;
alter table public.match_room_members enable row level security;
revoke all on public.match_rooms from anon, authenticated;
revoke all on public.match_room_members from anon, authenticated;

create or replace function public.matchroom_token_hash(p_token text)
returns text language sql immutable security definer
set search_path = public, extensions
as $$ select encode(extensions.digest(convert_to(p_token, 'UTF8'), 'sha256'), 'hex'); $$;

create or replace function public.matchroom_redact_state(p_state jsonb, p_player_id text)
returns jsonb language plpgsql security definer
set search_path = public, extensions
as $$
declare
  v_team text;
  v_owner boolean := false;
  v_chat jsonb := '[]'::jsonb;
  v_item jsonb;
begin
  select elem->>'team',coalesce((elem->>'owner')::boolean,false)
    into v_team,v_owner
  from jsonb_array_elements(coalesce(p_state->'players','[]'::jsonb)) elem
  where elem->>'id'=p_player_id
  limit 1;
  if v_owner then return p_state; end if;
  if v_team in ('A','B') then
    for v_item in select value from jsonb_array_elements(coalesce(p_state->'chat','[]'::jsonb)) loop
      if v_item->>'team'=v_team then v_chat:=v_chat||jsonb_build_array(v_item); end if;
    end loop;
  end if;
  return jsonb_set(p_state,'{chat}',v_chat,true);
end;
$$;

revoke all on function public.matchroom_redact_state(jsonb,text) from public;
grant execute on function public.matchroom_redact_state(jsonb,text) to anon, authenticated;

create or replace function public.create_match_room(
  p_code text, p_token text, p_player_id text, p_state jsonb
) returns jsonb language plpgsql security definer
set search_path = public, extensions
as $$
begin
  if length(p_token) < 24 or p_code !~ '^[A-Z0-9]{6}$' then
    raise exception '房間資料格式錯誤';
  end if;
  insert into public.match_rooms(code, state) values (p_code, p_state);
  insert into public.match_room_members(room_code, player_id, token_hash, is_owner)
  values (p_code, p_player_id, public.matchroom_token_hash(p_token), true);
  return p_state;
end;
$$;

create or replace function public.join_match_room(
  p_code text, p_token text, p_player_id text, p_name text
) returns jsonb language plpgsql security definer
set search_path = public, extensions
as $$
declare v_state jsonb; v_count integer;
begin
  if length(p_token) < 24 or length(trim(p_name)) = 0 then raise exception '玩家資料錯誤'; end if;
  select state into v_state from public.match_rooms where code = upper(p_code) for update;
  if v_state is null then raise exception '找不到此房間'; end if;
  if exists(select 1 from public.match_room_members where room_code=upper(p_code) and token_hash=public.matchroom_token_hash(p_token)) then
    return v_state;
  end if;
  v_count := jsonb_array_length(coalesce(v_state->'players', '[]'::jsonb));
  if v_count >= 6 then raise exception '房間已滿'; end if;
  v_state := jsonb_set(v_state, '{players}', coalesce(v_state->'players','[]'::jsonb) || jsonb_build_array(
    jsonb_build_object('id',p_player_id,'name',left(trim(p_name),16),'team',null,'owner',false,'captain',false)
  ));
  insert into public.match_room_members(room_code, player_id, token_hash, is_owner)
  values (upper(p_code), p_player_id, public.matchroom_token_hash(p_token), false);
  update public.match_rooms set state=v_state, updated_at=now() where code=upper(p_code);
  return v_state;
end;
$$;

create or replace function public.get_match_room(p_code text, p_token text)
returns jsonb language plpgsql security definer
set search_path = public, extensions
as $$
declare v_state jsonb; v_player_id text;
begin
  select player_id into v_player_id from public.match_room_members
  where room_code=upper(p_code) and token_hash=public.matchroom_token_hash(p_token);
  if v_player_id is null then
    raise exception '無法存取此房間';
  end if;
  select state into v_state from public.match_rooms where code=upper(p_code);
  if v_state is null then raise exception '房間不存在'; end if;
  return public.matchroom_redact_state(v_state,v_player_id);
end;
$$;

create or replace function public.set_match_captain(
  p_code text, p_token text, p_player_id text
) returns jsonb language plpgsql security definer
set search_path = public, extensions
as $$
declare v_state jsonb; v_owner boolean; v_team text; v_current boolean;
begin
  select is_owner into v_owner from public.match_room_members
  where room_code=upper(p_code) and token_hash=public.matchroom_token_hash(p_token);
  if not coalesce(v_owner,false) then raise exception '只有房主可以指定隊長'; end if;
  select state into v_state from public.match_rooms where code=upper(p_code) for update;
  if v_state is null then raise exception '房間不存在'; end if;
  if coalesce(v_state->>'status','waiting') <> 'waiting' then raise exception '比賽開始後不能更換隊長'; end if;
  select elem->>'team',coalesce((elem->>'captain')::boolean,false)
    into v_team,v_current
  from jsonb_array_elements(coalesce(v_state->'players','[]'::jsonb)) elem
  where elem->>'id'=p_player_id;
  if not found then raise exception '找不到這位玩家'; end if;
  if v_team not in ('A','B') then raise exception '請先把玩家分配到 A 或 B 隊'; end if;
  select jsonb_set(v_state,'{players}',jsonb_agg(
    case when elem->>'team'=v_team then
      jsonb_set(elem,'{captain}',to_jsonb(case when v_current then false else (elem->>'id'=p_player_id) end),true)
    else elem end order by ord
  )) into v_state
  from jsonb_array_elements(v_state->'players') with ordinality as t(elem,ord);
  update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
  return v_state;
end;
$$;

create or replace function public.set_match_player_team(
  p_code text,p_token text,p_player_id text,p_team text
) returns jsonb language plpgsql security definer
set search_path = public, extensions
as $$
declare v_state jsonb; v_owner boolean; v_found boolean;
begin
  select is_owner into v_owner from public.match_room_members
  where room_code=upper(p_code) and token_hash=public.matchroom_token_hash(p_token);
  if not coalesce(v_owner,false) then raise exception '只有房主可以調整玩家隊伍'; end if;
  if p_team not in ('A','B') then raise exception '隊伍只能指定為 A 或 B'; end if;
  select state into v_state from public.match_rooms where code=upper(p_code) for update;
  if v_state is null then raise exception '房間不存在'; end if;
  if coalesce(v_state->>'status','waiting') <> 'waiting' then raise exception '比賽開始後不能更換隊伍'; end if;
  select exists(select 1 from jsonb_array_elements(coalesce(v_state->'players','[]'::jsonb)) e where e->>'id'=p_player_id) into v_found;
  if not v_found then raise exception '找不到這位玩家'; end if;
  select jsonb_set(v_state,'{players}',jsonb_agg(
    case when elem->>'id'=p_player_id and elem->>'team' is distinct from p_team then
      jsonb_set(jsonb_set(elem,'{team}',to_jsonb(p_team),true),'{captain}','false'::jsonb,true)
    else elem end order by ord
  )) into v_state
  from jsonb_array_elements(v_state->'players') with ordinality as t(elem,ord);
  update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
  return v_state;
end;
$$;

create or replace function public.update_match_room(p_code text,p_token text,p_state jsonb)
returns jsonb language plpgsql security definer
set search_path = public, extensions
as $$
declare
  v_old jsonb; v_member_id text; v_owner boolean; v_player jsonb; v_new_player jsonb;
  v_new_pick jsonb; v_pick_team text; v_is_captain boolean;
  v_old_count integer; v_new_count integer; v_expected_team text; v_expected_action text; v_new_map text;
  v_old_score_count integer; v_new_score_count integer; v_a numeric:=0; v_b numeric:=0;
  v_fa numeric; v_fb numeric; v_tie_team text; v_old_threshold integer; v_new_threshold integer; v_chat_item jsonb; v_member_team text;
begin
  select player_id,is_owner into v_member_id,v_owner from public.match_room_members
  where room_code=upper(p_code) and token_hash=public.matchroom_token_hash(p_token);
  if not found then raise exception '無法修改此房間'; end if;
  select state into v_old from public.match_rooms where code=upper(p_code) for update;
  if v_old is null then raise exception '房間不存在'; end if;
  select elem->>'team' into v_member_team from jsonb_array_elements(coalesce(v_old->'players','[]'::jsonb)) elem where elem->>'id'=v_member_id limit 1;
  v_old_threshold:=coalesce((v_old->>'overtimeThreshold')::integer,6);
  v_new_threshold:=coalesce((p_state->>'overtimeThreshold')::integer,6);
  if v_new_threshold<0 or v_new_threshold>99 then raise exception '加賽門檻必須為 0～99'; end if;

  if not coalesce(v_owner,false) then
    if coalesce(p_state->'mapPool','[]'::jsonb)<>coalesce(v_old->'mapPool','[]'::jsonb) then raise exception '只有房主可以修改地圖清單'; end if;
    if v_new_threshold<>v_old_threshold then raise exception '只有房主可以修改加賽門檻'; end if;
    if v_member_team not in ('A','B') and coalesce(p_state->'chat','[]'::jsonb)<>coalesce(v_old->'chat','[]'::jsonb) then raise exception '觀眾不能使用隊伍聊天室'; end if;
    for v_chat_item in select value from jsonb_array_elements(coalesce(p_state->'chat','[]'::jsonb)) loop
      if v_chat_item->>'team' is distinct from v_member_team then raise exception '只能發送自己隊伍的聊天室訊息'; end if;
    end loop;
    if coalesce(p_state->>'round','1')<>coalesce(v_old->>'round','1')
      or coalesce(p_state->>'status','waiting')<>coalesce(v_old->>'status','waiting')
      or coalesce(p_state->'scores','{}'::jsonb)<>coalesce(v_old->'scores','{}'::jsonb)
      or coalesce(p_state->'bestFinish','{}'::jsonb)<>coalesce(v_old->'bestFinish','{}'::jsonb) then
      raise exception '只有房主可以開始比賽或提交成績';
    end if;
    if coalesce(p_state->>'matchPhase','')<>coalesce(v_old->>'matchPhase','')
       and not (coalesce(p_state->'mapPicks','[]'::jsonb)<>coalesce(v_old->'mapPicks','[]'::jsonb)
                and jsonb_array_length(coalesce(p_state->'mapPicks','[]'::jsonb))=6
                and p_state->>'matchPhase'='initial_maps')
       and not (coalesce(p_state->'scoreMapPicks','[]'::jsonb)<>coalesce(v_old->'scoreMapPicks','[]'::jsonb)
                and p_state->>'matchPhase'='score_map_active') then
      raise exception '比賽階段只能由伺服器驗證的選圖流程變更';
    end if;
    if coalesce(p_state->>'tiePickTeam','')<>coalesce(v_old->>'tiePickTeam','') then raise exception '只有房主可以指定完全平手時的選圖隊伍'; end if;
    if coalesce(p_state->>'currentMap','')<>coalesce(v_old->>'currentMap','')
       and coalesce(p_state->'mapPicks','[]'::jsonb)=coalesce(v_old->'mapPicks','[]'::jsonb)
       and coalesce(p_state->'scoreMapPicks','[]'::jsonb)=coalesce(v_old->'scoreMapPicks','[]'::jsonb) then
      raise exception '目前地圖只能由選圖流程變更';
    end if;
    if jsonb_array_length(coalesce(p_state->'players','[]'::jsonb))<>jsonb_array_length(coalesce(v_old->'players','[]'::jsonb)) then raise exception '玩家名單只能由加入房間流程變更'; end if;
    for v_player in select * from jsonb_array_elements(coalesce(v_old->'players','[]'::jsonb)) loop
      select elem into v_new_player from jsonb_array_elements(coalesce(p_state->'players','[]'::jsonb)) elem where elem->>'id'=v_player->>'id' limit 1;
      if v_new_player is null then raise exception '玩家名單不一致'; end if;
      if coalesce(v_new_player->'owner','false'::jsonb)<>coalesce(v_player->'owner','false'::jsonb)
        or coalesce(v_new_player->'captain','false'::jsonb)<>coalesce(v_player->'captain','false'::jsonb) then raise exception '隊長及房主身分只能由伺服器權限流程變更'; end if;
      if v_player->>'id'<>v_member_id and coalesce(v_new_player->>'team','')<>coalesce(v_player->>'team','') then raise exception '只能變更自己的隊伍'; end if;
      if v_player->>'id'=v_member_id and coalesce(v_new_player->>'team','')<>coalesce(v_player->>'team','') and coalesce(v_old->>'status','waiting')<>'waiting' then raise exception '比賽開始後不能更換隊伍'; end if;
    end loop;
  end if;

  if coalesce(p_state->>'tiePickTeam','')<>coalesce(v_old->>'tiePickTeam','') and coalesce(p_state->>'tiePickTeam','')<>'' then
    if not coalesce(v_owner,false) then raise exception '只有房主可以指定完全平手時的選圖隊伍'; end if;
    if coalesce(v_old->>'matchPhase','')<>'score_pick' or p_state->>'tiePickTeam' not in ('A','B') then raise exception '目前不能指定平手選圖隊伍'; end if;
    v_a:=0;v_b:=0;
    for v_player in select * from jsonb_array_elements(coalesce(v_old->'players','[]'::jsonb)) loop
      if v_player->>'team'='A' then v_a:=v_a+coalesce((v_old->'scores'->>(v_player->>'id'))::numeric,0); elsif v_player->>'team'='B' then v_b:=v_b+coalesce((v_old->'scores'->>(v_player->>'id'))::numeric,0); end if;
    end loop;
    if v_a<>v_b or coalesce(v_old->'bestFinish'->'A','null'::jsonb)<>coalesce(v_old->'bestFinish'->'B','null'::jsonb) then raise exception '只有總分與最快衝線紀錄完全相同時才能指定'; end if;
  end if;

  if coalesce(p_state->'mapPool','[]'::jsonb)<>coalesce(v_old->'mapPool','[]'::jsonb) then
    if not coalesce(v_owner,false) then raise exception '只有房主可以修改地圖清單'; end if;
    if coalesce(v_old->>'status','waiting')<>'waiting' or jsonb_array_length(coalesce(v_old->'mapPicks','[]'::jsonb))>0 then raise exception '比賽開始或選圖後不能修改地圖清單'; end if;
    if jsonb_typeof(p_state->'mapPool')<>'array' or jsonb_array_length(p_state->'mapPool')<6 then raise exception '至少需要 6 張不同地圖'; end if;
    if exists(select 1 from jsonb_array_elements_text(p_state->'mapPool') as m(value) where length(trim(m.value))=0 or length(m.value)>40) then raise exception '地圖名稱不可空白且最多 40 個字'; end if;
    if (select count(*) from jsonb_array_elements_text(p_state->'mapPool'))<>(select count(distinct lower(trim(m.value))) from jsonb_array_elements_text(p_state->'mapPool') as m(value)) then raise exception '地圖名稱不可重複'; end if;
  end if;

  -- 開始比賽只會進入「開場選圖／Ban」階段，不會立即啟動落後方選圖。
  if coalesce(v_old->>'status','waiting')='waiting' and coalesce(p_state->>'status','waiting')='active' then
    if not coalesce(v_owner,false) then raise exception '只有房主可以開始比賽'; end if;
    if p_state->>'matchPhase'<>'draft' then raise exception '比賽必須從開場選圖階段開始'; end if;
    if not exists(select 1 from jsonb_array_elements(p_state->'players') e where e->>'team'='A' and coalesce((e->>'captain')::boolean,false))
      or not exists(select 1 from jsonb_array_elements(p_state->'players') e where e->>'team'='B' and coalesce((e->>'captain')::boolean,false)) then raise exception 'A、B 隊都必須先指定隊長'; end if;
  end if;

  -- 開場六步驟：A 選王圖、B 選王圖、B Ban、A Ban、B Ban、A Ban。
  if coalesce(p_state->'mapPicks','[]'::jsonb)<>coalesce(v_old->'mapPicks','[]'::jsonb) then
    v_old_count:=jsonb_array_length(coalesce(v_old->'mapPicks','[]'::jsonb));
    v_new_count:=jsonb_array_length(coalesce(p_state->'mapPicks','[]'::jsonb));
    if coalesce(v_old->>'matchPhase','draft')<>'draft' or v_new_count<>v_old_count+1 or v_old_count>=6 then raise exception '開場選圖／Ban 必須依序操作'; end if;
    select elem into v_new_pick from jsonb_array_elements(p_state->'mapPicks') with ordinality t(elem,ord) where ord=v_new_count;
    v_pick_team:=v_new_pick->>'team';v_new_map:=v_new_pick->>'map';
    v_expected_team:=case v_old_count when 0 then 'A' when 1 then 'B' when 2 then 'B' when 3 then 'A' when 4 then 'B' when 5 then 'A' end;
    v_expected_action:=case when v_old_count<2 then 'pick' else 'ban' end;
    if v_pick_team is distinct from v_expected_team or v_new_pick->>'action' is distinct from v_expected_action then raise exception '開場選圖／Ban 順序錯誤'; end if;
    if v_new_map is null or not exists(select 1 from jsonb_array_elements_text(v_old->'mapPool') as m(value) where m.value=v_new_map) then raise exception '所選地圖不在地圖清單中'; end if;
    if exists(select 1 from jsonb_array_elements(coalesce(v_old->'mapPicks','[]'::jsonb)) e where e->>'map'=v_new_map) then raise exception '地圖已被選擇或 Ban'; end if;
    select exists(select 1 from jsonb_array_elements(v_old->'players') e where e->>'id'=v_member_id and e->>'team'=v_expected_team and coalesce((e->>'captain')::boolean,false)) into v_is_captain;
    if not v_is_captain then raise exception '只有輪到的隊伍隊長可以操作開場選圖／Ban'; end if;
    if v_new_count=6 then
      if p_state->>'matchPhase'<>'initial_maps' or (p_state->>'initialMapIndex')::integer<>0 or p_state->>'currentMap' is distinct from (p_state->'mapPicks'->0->>'map') then raise exception '六步驟完成後必須先開始第一張王圖'; end if;
    elsif p_state->>'matchPhase'<>'draft' then raise exception '六步驟完成前不可進入比賽地圖階段'; end if;
  end if;

  -- 開場兩張王圖跑完後，才允許依累積總分由落後方隊長選後續地圖。
  if coalesce(p_state->'scoreMapPicks','[]'::jsonb)<>coalesce(v_old->'scoreMapPicks','[]'::jsonb) then
    v_old_score_count:=jsonb_array_length(coalesce(v_old->'scoreMapPicks','[]'::jsonb));
    v_new_score_count:=jsonb_array_length(coalesce(p_state->'scoreMapPicks','[]'::jsonb));
    if coalesce(v_old->>'matchPhase','')<>'score_pick' or v_new_score_count<>v_old_score_count+1 then raise exception '目前不是落後方選圖階段'; end if;
    if jsonb_array_length(coalesce(v_old->'mapPicks','[]'::jsonb))<>6 or coalesce(v_old->>'initialMapIndex','0')::integer<>1 then raise exception '必須先完成兩張開場王圖'; end if;
    for v_player in select * from jsonb_array_elements(coalesce(v_old->'players','[]'::jsonb)) loop
      if v_player->>'team'='A' then v_a:=v_a+coalesce((v_old->'scores'->>(v_player->>'id'))::numeric,0); elsif v_player->>'team'='B' then v_b:=v_b+coalesce((v_old->'scores'->>(v_player->>'id'))::numeric,0); end if;
    end loop;
    if v_a<>v_b then v_expected_team:=case when v_a<v_b then 'A' else 'B' end;
    else
      v_fa:=nullif(v_old->'bestFinish'->>'A','')::numeric;v_fb:=nullif(v_old->'bestFinish'->>'B','')::numeric;
      if v_fa is null and v_fb is null then v_expected_team:=nullif(v_old->>'tiePickTeam','');
      elsif v_fa is null then v_expected_team:='A';
      elsif v_fb is null then v_expected_team:='B';
      elsif v_fa<>v_fb then v_expected_team:=case when v_fa>v_fb then 'A' else 'B' end;
      else v_expected_team:=nullif(v_old->>'tiePickTeam',''); end if;
      if v_expected_team is null then raise exception '總分與最快衝線紀錄皆相同，請房主先指定選圖隊伍'; end if;
    end if;
    select elem into v_new_pick from jsonb_array_elements(p_state->'scoreMapPicks') with ordinality t(elem,ord) where ord=v_new_score_count;
    v_new_map:=v_new_pick->>'map';
    if v_new_pick->>'team' is distinct from v_expected_team or v_new_pick->>'action' is distinct from 'pick' then raise exception '必須由目前總分落後方選圖'; end if;
    if not exists(select 1 from jsonb_array_elements(v_old->'players') e where e->>'id'=v_member_id and e->>'team'=v_expected_team and coalesce((e->>'captain')::boolean,false)) then raise exception '只有落後方隊長可以選圖'; end if;
    if not exists(select 1 from jsonb_array_elements_text(v_old->'mapPool') as m(value) where m.value=v_new_map) then raise exception '所選地圖不在地圖清單中'; end if;
    if exists(select 1 from jsonb_array_elements(coalesce(v_old->'mapPicks','[]'::jsonb)) e where e->>'map'=v_new_map)
      or exists(select 1 from jsonb_array_elements(coalesce(v_old->'scoreMapPicks','[]'::jsonb)) e where e->>'map'=v_new_map) then raise exception '此地圖已選擇或 Ban，不能重複'; end if;
    if p_state->>'matchPhase'<>'score_map_active' or p_state->>'currentMap' is distinct from v_new_map then raise exception '選圖完成後必須進入該地圖比賽'; end if;
  end if;

  -- 非房主只收到自己隊伍的聊天室；寫回時把另一隊原本的訊息合併回去，避免覆蓋。
  if not coalesce(v_owner,false) then
    p_state := jsonb_set(p_state,'{chat}',(
      select coalesce(jsonb_agg(x.elem order by x.ord),'[]'::jsonb)
      from jsonb_array_elements(coalesce(v_old->'chat','[]'::jsonb)) with ordinality x(elem,ord)
      where x.elem->>'team' is distinct from v_member_team
    ) || coalesce(p_state->'chat','[]'::jsonb),true);
  end if;
  -- raceTimes 僅能由 submit_match_result 修改；一般同步保留資料庫最新值，避免舊快照覆蓋提交。
  p_state := jsonb_set(p_state,'{raceTimes}',coalesce(v_old->'raceTimes','{}'::jsonb),true);
  update public.match_rooms set state=p_state,updated_at=now() where code=upper(p_code);
  return public.matchroom_redact_state(p_state,v_member_id);
end;
$$;

-- 使用全房間共用管理密碼接管房主權限。原房主自動降為一般玩家。
create or replace function public.redeem_matchroom_admin(
  p_code text, p_token text, p_password text
) returns jsonb language plpgsql security definer
set search_path = public, extensions
as $$
declare
  v_player_id text;
  v_hash text;
  v_state jsonb;
begin
  if p_password is null or length(p_password) < 1 then
    raise exception '請輸入管理密碼';
  end if;
  select player_id into v_player_id
  from public.match_room_members
  where room_code=upper(p_code)
    and token_hash=public.matchroom_token_hash(p_token);
  if v_player_id is null then
    raise exception '請先加入此房間';
  end if;
  select password_hash into v_hash
  from public.matchroom_admin_config where singleton=true;
  if v_hash is null or crypt(p_password, v_hash) <> v_hash then
    raise exception '管理密碼錯誤';
  end if;
  select state into v_state
  from public.match_rooms where code=upper(p_code) for update;
  if v_state is null then raise exception '房間不存在'; end if;

  update public.match_room_members
    set is_owner=(player_id=v_player_id)
    where room_code=upper(p_code);
  select jsonb_set(v_state, '{players}', coalesce(jsonb_agg(
    case when elem->>'id'=v_player_id
      then jsonb_set(elem,'{owner}','true'::jsonb,true)
      else jsonb_set(elem,'{owner}','false'::jsonb,true)
    end order by ord
  ), '[]'::jsonb)) into v_state
  from jsonb_array_elements(coalesce(v_state->'players','[]'::jsonb)) with ordinality as t(elem,ord);

  update public.match_rooms set state=v_state, updated_at=now() where code=upper(p_code);
  return v_state;
end;
$$;


-- 明確離開房間：同步移除玩家名單；若房主離開，將房主權限交給最早加入的剩餘玩家。
create or replace function public.leave_match_room(
  p_code text, p_token text
) returns jsonb language plpgsql security definer
set search_path = public, extensions
as $$
declare
  v_player_id text;
  v_is_owner boolean;
  v_next_owner text;
  v_state jsonb;
begin
  select player_id,is_owner into v_player_id,v_is_owner
  from public.match_room_members
  where room_code=upper(p_code)
    and token_hash=public.matchroom_token_hash(p_token);
  if not found then raise exception '你已不在此房間'; end if;

  select state into v_state
  from public.match_rooms where code=upper(p_code) for update;
  if v_state is null then raise exception '房間不存在'; end if;

  if v_is_owner then
    select player_id into v_next_owner
    from public.match_room_members
    where room_code=upper(p_code) and player_id<>v_player_id
    order by created_at asc
    limit 1;
  end if;

  delete from public.match_room_members
  where room_code=upper(p_code) and player_id=v_player_id;

  if v_next_owner is null and v_is_owner then
    if not exists(select 1 from public.match_room_members where room_code=upper(p_code)) then
      delete from public.match_rooms where code=upper(p_code);
      return jsonb_build_object('left',true,'room_deleted',true);
    end if;
  end if;

  if v_is_owner and v_next_owner is not null then
    update public.match_room_members
      set is_owner=(player_id=v_next_owner)
      where room_code=upper(p_code);
  end if;

  select jsonb_set(v_state,'{players}',coalesce(jsonb_agg(
    case when v_is_owner and elem->>'id'=v_next_owner
      then jsonb_set(elem,'{owner}','true'::jsonb,true)
      when v_is_owner then jsonb_set(elem,'{owner}','false'::jsonb,true)
      else elem
    end order by ord
  ),'[]'::jsonb)) into v_state
  from jsonb_array_elements(coalesce(v_state->'players','[]'::jsonb))
       with ordinality as t(elem,ord)
  where elem->>'id'<>v_player_id;

  update public.match_rooms
  set state=v_state,updated_at=now()
  where code=upper(p_code);

  return jsonb_build_object('left',true,'new_owner_id',v_next_owner);
end;
$$;

revoke all on function public.matchroom_token_hash(text) from public;
revoke all on function public.create_match_room(text,text,text,jsonb) from public;
revoke all on function public.join_match_room(text,text,text,text) from public;
revoke all on function public.get_match_room(text,text) from public;
revoke all on function public.update_match_room(text,text,jsonb) from public;
revoke all on function public.set_match_captain(text,text,text) from public;
revoke all on function public.set_match_player_team(text,text,text,text) from public;
revoke all on function public.redeem_matchroom_admin(text,text,text) from public;
revoke all on function public.leave_match_room(text,text) from public;
grant execute on function public.create_match_room(text,text,text,jsonb) to anon, authenticated;
grant execute on function public.join_match_room(text,text,text,text) to anon, authenticated;
grant execute on function public.get_match_room(text,text) to anon, authenticated;
grant execute on function public.update_match_room(text,text,jsonb) to anon, authenticated;
grant execute on function public.set_match_captain(text,text,text) to anon, authenticated;
grant execute on function public.set_match_player_team(text,text,text,text) to anon, authenticated;
grant execute on function public.redeem_matchroom_admin(text,text,text) to anon, authenticated;
grant execute on function public.leave_match_room(text,text) to anon, authenticated;

-- MatchRoom 0.9.0: 每位玩家自行提交本回合成績；所有人提交後由資料庫統一計分。
-- 在 Supabase SQL Editor 執行一次即可。
create or replace function public.submit_match_result(
  p_code text,
  p_token text,
  p_time_ms bigint
) returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_player_id text;
  v_state jsonb;
  v_players jsonb;
  v_times jsonb;
  v_scores jsonb;
  v_best_finish jsonb;
  v_player jsonb;
  v_id text;
  v_team text;
  v_ms bigint;
  v_best bigint;
  v_points integer;
  v_old_score integer;
  v_count integer;
  v_submitted integer;
  v_round integer;
  v_phase text;
  v_initial_index integer;
  v_a integer := 0;
  v_b integer := 0;
  v_best_a bigint;
  v_best_b bigint;
  v_winner text;
begin
  if p_time_ms is null or p_time_ms < 0 or p_time_ms > 5999999 then
    raise exception '成績時間無效';
  end if;

  select player_id into v_player_id
  from public.match_room_members
  where room_code=upper(p_code)
    and token_hash=public.matchroom_token_hash(p_token);
  if v_player_id is null then raise exception '你已不在此房間'; end if;

  select state into v_state
  from public.match_rooms
  where code=upper(p_code)
  for update;
  if v_state is null then raise exception '房間不存在'; end if;
  if coalesce(v_state->>'status','waiting') <> 'active' then
    raise exception '目前沒有進行中的比賽';
  end if;

  v_phase := coalesce(v_state->>'matchPhase','');
  if v_phase not in ('initial_maps','score_map_active') then
    raise exception '目前不是可提交成績的比賽階段';
  end if;

  v_players := coalesce(v_state->'players','[]'::jsonb);
  if not exists(select 1 from jsonb_array_elements(v_players) e where e->>'id'=v_player_id) then
    raise exception '找不到你的玩家資料';
  end if;

  v_times := coalesce(v_state->'raceTimes','{}'::jsonb);
  v_times := jsonb_set(v_times, array[v_player_id], to_jsonb(p_time_ms), true);
  select count(*) into v_count from jsonb_array_elements(v_players);
  select count(*) into v_submitted from jsonb_array_elements(v_players) e where v_times ? (e->>'id');

  -- 尚未收齊所有玩家成績：只儲存這位玩家的提交，不改動其他人的資料。
  if v_submitted < v_count then
    v_state := jsonb_set(v_state,'{raceTimes}',v_times,true);
    v_state := jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
    update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
    return v_state;
  end if;

  -- 所有人都已提交：找出本回合最快時間。
  v_best := null;
  for v_player in select value from jsonb_array_elements(v_players) loop
    v_id := v_player->>'id';
    if not (v_times ? v_id) then raise exception '尚有玩家未提交成績'; end if;
    v_ms := (v_times->>v_id)::bigint;
    if v_best is null or v_ms < v_best then v_best := v_ms; end if;
  end loop;

  v_scores := coalesce(v_state->'scores','{}'::jsonb);
  v_best_finish := coalesce(v_state->'bestFinish','{"A":null,"B":null}'::jsonb);

  for v_player in select value from jsonb_array_elements(v_players) loop
    v_id := v_player->>'id';
    v_team := v_player->>'team';
    v_ms := (v_times->>v_id)::bigint;
    -- 第一名 11 分；其餘玩家同時差距不超過 1 秒為 10 分，超過 1 秒扣 1 分，之後每再超過 1 秒再扣 1 分，最低 0 分。
    if v_ms = v_best then
      v_points := 11;
    else
      v_points := greatest(0, 10 - floor((v_ms-v_best-1)::numeric / 1000)::integer);
    end if;
    v_old_score := coalesce((v_scores->>v_id)::integer,0);
    v_scores := jsonb_set(v_scores,array[v_id],to_jsonb(v_old_score+v_points),true);

    if v_team='A' then
      v_best_a := nullif(v_best_finish->>'A','')::bigint;
      if v_best_a is null or v_ms < v_best_a then v_best_finish := jsonb_set(v_best_finish,'{A}',to_jsonb(v_ms),true); end if;
    elsif v_team='B' then
      v_best_b := nullif(v_best_finish->>'B','')::bigint;
      if v_best_b is null or v_ms < v_best_b then v_best_finish := jsonb_set(v_best_finish,'{B}',to_jsonb(v_ms),true); end if;
    end if;
  end loop;

  v_state := jsonb_set(v_state,'{scores}',v_scores,true);
  v_state := jsonb_set(v_state,'{bestFinish}',v_best_finish,true);
  v_state := jsonb_set(v_state,'{raceTimes}','{}'::jsonb,true);
  v_round := coalesce((v_state->>'round')::integer,1)+1;
  v_state := jsonb_set(v_state,'{round}',to_jsonb(v_round),true);
  v_state := jsonb_set(v_state,'{tiePickTeam}','null'::jsonb,true);

  v_a := 0;
  v_b := 0;
  for v_player in select value from jsonb_array_elements(v_players) loop
    v_id := v_player->>'id';
    if v_player->>'team'='A' then
      v_a := v_a + coalesce((v_scores->>v_id)::integer,0);
    elsif v_player->>'team'='B' then
      v_b := v_b + coalesce((v_scores->>v_id)::integer,0);
    end if;
  end loop;

  if (v_round=8 and abs(v_a-v_b)>6) or v_round>9 then
    if v_a>v_b then v_winner:='A';
    elsif v_b>v_a then v_winner:='B';
    else
      v_best_a := nullif(v_best_finish->>'A','')::bigint;
      v_best_b := nullif(v_best_finish->>'B','')::bigint;
      if v_best_a is null and v_best_b is not null then v_winner:='B';
      elsif v_best_b is null and v_best_a is not null then v_winner:='A';
      elsif v_best_a < v_best_b then v_winner:='A';
      elsif v_best_b < v_best_a then v_winner:='B';
      else v_winner:=null; end if;
    end if;
    v_state := jsonb_set(v_state,'{status}','"finished"'::jsonb,true);
    v_state := jsonb_set(v_state,'{matchPhase}','"finished"'::jsonb,true);
    v_state := jsonb_set(v_state,'{winner}',coalesce(to_jsonb(v_winner),'null'::jsonb),true);
  elsif v_phase='initial_maps' then
    v_initial_index := coalesce((v_state->>'initialMapIndex')::integer,0);
    if v_initial_index=0 then
      v_state := jsonb_set(v_state,'{initialMapIndex}','1'::jsonb,true);
      v_state := jsonb_set(v_state,'{currentMap}',to_jsonb(v_state->'mapPicks'->1->>'map'),true);
    else
      v_state := jsonb_set(v_state,'{matchPhase}','"score_pick"'::jsonb,true);
      v_state := jsonb_set(v_state,'{currentMap}','null'::jsonb,true);
    end if;
  else
    v_state := jsonb_set(v_state,'{matchPhase}','"score_pick"'::jsonb,true);
    v_state := jsonb_set(v_state,'{currentMap}','null'::jsonb,true);
  end if;

  v_state := jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
  update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
  return v_state;
end;
$$;

revoke all on function public.submit_match_result(text,text,bigint) from public;
grant execute on function public.submit_match_result(text,text,bigint) to anon, authenticated;

-- MatchRoom 0.9.0：安全退出／重新加入保留成績，以及房主踢人。
-- 在 Supabase SQL Editor 執行一次；不會刪除既有房間、比分或成績。

create or replace function public.join_match_room(
  p_code text, p_token text, p_player_id text, p_name text
) returns jsonb
language plpgsql security definer
set search_path = public, extensions
as $$
declare
  v_state jsonb;
  v_count integer;
  v_existing jsonb;
  v_player jsonb;
  v_departed jsonb;
begin
  if length(p_token) < 24 or length(trim(p_name)) = 0 then
    raise exception '玩家資料錯誤';
  end if;

  select state into v_state
  from public.match_rooms
  where code=upper(p_code)
  for update;
  if v_state is null then raise exception '找不到此房間'; end if;

  if exists(
    select 1 from public.match_room_members
    where room_code=upper(p_code)
      and token_hash=public.matchroom_token_hash(p_token)
  ) then
    select state into v_existing from public.match_rooms where code=upper(p_code);
    return public.matchroom_redact_state(v_existing,p_player_id);
  end if;

  if coalesce(v_state->'kickedPlayers','[]'::jsonb) @> jsonb_build_array(p_player_id) then
    raise exception '你已被房主踢出，無法使用原身分重新加入';
  end if;

  -- 比賽開始後新加入者一律進觀眾席，不加入 players，也不能提交成績。
  if coalesce(v_state->>'status','waiting') in ('active','finished') then
    if not exists(select 1 from jsonb_array_elements(coalesce(v_state->'spectators','[]'::jsonb)) e where e->>'id'=p_player_id) then
      v_state := jsonb_set(v_state,'{spectators}',coalesce(v_state->'spectators','[]'::jsonb)||jsonb_build_array(
        jsonb_build_object('id',p_player_id,'name',left(trim(p_name),16))
      ),true);
    end if;
    insert into public.match_room_members(room_code,player_id,token_hash,is_owner)
    values (upper(p_code),p_player_id,public.matchroom_token_hash(p_token),false);
    v_state := jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
    update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
    return public.matchroom_redact_state(v_state,p_player_id);
  end if;

  v_count := jsonb_array_length(coalesce(v_state->'players','[]'::jsonb));
  if v_count >= 6 then raise exception '房間已滿'; end if;

  -- 若是自行退出後重新加入，恢復原玩家資料（隊伍、隊長及既有比分鍵值不變）。
  select elem into v_player
  from jsonb_array_elements(coalesce(v_state->'departedPlayers','[]'::jsonb)) elem
  where elem->>'id'=p_player_id
  limit 1;

  if v_player is not null then
    v_player := jsonb_set(v_player,'{owner}','false'::jsonb,true);
    v_state := jsonb_set(
      v_state,
      '{players}',
      coalesce(v_state->'players','[]'::jsonb) || jsonb_build_array(v_player),
      true
    );
    select coalesce(jsonb_agg(elem order by ord) filter(where elem->>'id'<>p_player_id),'[]'::jsonb)
      into v_departed
    from jsonb_array_elements(coalesce(v_state->'departedPlayers','[]'::jsonb))
      with ordinality as t(elem,ord);
    v_state := jsonb_set(v_state,'{departedPlayers}',v_departed,true);
  else
    v_state := jsonb_set(
      v_state,
      '{players}',
      coalesce(v_state->'players','[]'::jsonb) || jsonb_build_array(
        jsonb_build_object('id',p_player_id,'name',left(trim(p_name),16),'team',null,'owner',false,'captain',false)
      ),
      true
    );
  end if;

  insert into public.match_room_members(room_code,player_id,token_hash,is_owner)
  values (upper(p_code),p_player_id,public.matchroom_token_hash(p_token),false);

  v_state := jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
  update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
  return public.matchroom_redact_state(v_state,p_player_id);
end;
$$;

create or replace function public.leave_match_room(
  p_code text, p_token text
) returns jsonb
language plpgsql security definer
set search_path = public, extensions
as $$
declare
  v_player_id text;
  v_is_owner boolean;
  v_next_owner text;
  v_state jsonb;
  v_player jsonb;
  v_players jsonb;
  v_departed jsonb;
begin
  select player_id,is_owner into v_player_id,v_is_owner
  from public.match_room_members
  where room_code=upper(p_code)
    and token_hash=public.matchroom_token_hash(p_token);
  if not found then raise exception '你已不在此房間'; end if;

  select state into v_state
  from public.match_rooms where code=upper(p_code) for update;
  if v_state is null then raise exception '房間不存在'; end if;

  select elem into v_player
  from jsonb_array_elements(coalesce(v_state->'players','[]'::jsonb)) elem
  where elem->>'id'=v_player_id;
  if v_player is null then
    if exists(select 1 from jsonb_array_elements(coalesce(v_state->'spectators','[]'::jsonb)) e where e->>'id'=v_player_id) then
      delete from public.match_room_members where room_code=upper(p_code) and player_id=v_player_id;
      v_state := jsonb_set(v_state,'{spectators}',coalesce((select jsonb_agg(e.elem order by e.ord) from jsonb_array_elements(coalesce(v_state->'spectators','[]'::jsonb)) with ordinality e(elem,ord) where e.elem->>'id'<>v_player_id),'[]'::jsonb),true);
      v_state := jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
      update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
      return jsonb_build_object('left',true,'spectator',true);
    end if;
    raise exception '找不到你的玩家資料';
  end if;

  if v_is_owner then
    select player_id into v_next_owner
    from public.match_room_members
    where room_code=upper(p_code) and player_id<>v_player_id
    order by created_at asc limit 1;
  end if;

  delete from public.match_room_members
  where room_code=upper(p_code) and player_id=v_player_id;

  if v_is_owner and v_next_owner is null then
    if not exists(select 1 from public.match_room_members where room_code=upper(p_code)) then
      delete from public.match_rooms where code=upper(p_code);
      return jsonb_build_object('left',true,'room_deleted',true);
    end if;
  end if;

  if v_is_owner and v_next_owner is not null then
    update public.match_room_members
    set is_owner=(player_id=v_next_owner)
    where room_code=upper(p_code);
  end if;

  -- 離開者移入暫離名單，不刪除 scores / raceTimes；重新加入可恢復相同 player_id。
  v_player := jsonb_set(v_player,'{owner}','false'::jsonb,true);
  select coalesce(jsonb_agg(
    case when v_is_owner and elem->>'id'=v_next_owner
      then jsonb_set(elem,'{owner}','true'::jsonb,true)
      when v_is_owner then jsonb_set(elem,'{owner}','false'::jsonb,true)
      else elem
    end order by ord
  ) filter(where elem->>'id'<>v_player_id),'[]'::jsonb)
  into v_players
  from jsonb_array_elements(coalesce(v_state->'players','[]'::jsonb))
    with ordinality as t(elem,ord);

  v_state := jsonb_set(v_state,'{players}',v_players,true);
  v_state := jsonb_set(
    v_state,'{departedPlayers}',
    coalesce(v_state->'departedPlayers','[]'::jsonb) || jsonb_build_array(v_player),true
  );
  v_state := jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);

  update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
  return jsonb_build_object('left',true,'new_owner_id',v_next_owner,'scores_preserved',true);
end;
$$;

create or replace function public.kick_match_player(
  p_code text,
  p_token text,
  p_player_id text
) returns jsonb
language plpgsql security definer
set search_path = public, extensions
as $$
declare
  v_owner boolean;
  v_owner_id text;
  v_state jsonb;
  v_target jsonb;
  v_players jsonb;
begin
  select player_id,is_owner into v_owner_id,v_owner
  from public.match_room_members
  where room_code=upper(p_code)
    and token_hash=public.matchroom_token_hash(p_token);
  if not found or not coalesce(v_owner,false) then
    raise exception '只有房主可以踢出玩家';
  end if;
  if p_player_id=v_owner_id then raise exception '房主不能踢出自己'; end if;

  select state into v_state
  from public.match_rooms where code=upper(p_code) for update;
  if v_state is null then raise exception '房間不存在'; end if;

  select elem into v_target
  from jsonb_array_elements(coalesce(v_state->'players','[]'::jsonb)) elem
  where elem->>'id'=p_player_id;
  if v_target is null then raise exception '找不到要踢出的玩家'; end if;

  delete from public.match_room_members
  where room_code=upper(p_code) and player_id=p_player_id;
  if not found then raise exception '該玩家目前不在房間'; end if;

  select coalesce(jsonb_agg(elem order by ord) filter(where elem->>'id'<>p_player_id),'[]'::jsonb)
  into v_players
  from jsonb_array_elements(coalesce(v_state->'players','[]'::jsonb))
    with ordinality as t(elem,ord);
  v_state := jsonb_set(v_state,'{players}',v_players,true);
  v_state := jsonb_set(v_state,'{raceTimes}',coalesce(v_state->'raceTimes','{}'::jsonb)-p_player_id,true);
  v_state := jsonb_set(
    v_state,'{departedPlayers}',
    coalesce((
      select jsonb_agg(elem order by ord)
      from jsonb_array_elements(coalesce(v_state->'departedPlayers','[]'::jsonb))
        with ordinality as t(elem,ord)
      where elem->>'id'<>p_player_id
    ),'[]'::jsonb),true
  );
  v_state := jsonb_set(
    v_state,'{kickedPlayers}',
    case when coalesce(v_state->'kickedPlayers','[]'::jsonb) @> jsonb_build_array(p_player_id)
      then coalesce(v_state->'kickedPlayers','[]'::jsonb)
      else coalesce(v_state->'kickedPlayers','[]'::jsonb) || jsonb_build_array(p_player_id)
    end,true
  );
  v_state := jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);

  update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
  return v_state;
end;
$$;


-- 暫離玩家若已提交當回合成績，其他人收齊後仍會納入本回合計分。
create or replace function public.submit_match_result(
  p_code text,
  p_token text,
  p_time_ms bigint
) returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_player_id text;
  v_state jsonb;
  v_players jsonb;
  v_all_players jsonb;
  v_scoring_players jsonb;
  v_times jsonb;
  v_scores jsonb;
  v_best_finish jsonb;
  v_player jsonb;
  v_id text;
  v_team text;
  v_ms bigint;
  v_best bigint;
  v_points integer;
  v_old_score integer;
  v_count integer;
  v_submitted integer;
  v_round integer;
  v_phase text;
  v_initial_index integer;
  v_a integer := 0;
  v_b integer := 0;
  v_best_a bigint;
  v_best_b bigint;
  v_winner text; v_overtime_threshold integer;
begin
  -- 1.2.8：p_time_ms = -1 代表未完成（DNF），本回合 0 分
  if p_time_ms is null or p_time_ms < -1 or p_time_ms > 5999999 then
    raise exception '成績時間無效';
  end if;

  select player_id into v_player_id
  from public.match_room_members
  where room_code=upper(p_code)
    and token_hash=public.matchroom_token_hash(p_token);
  if v_player_id is null then raise exception '你已不在此房間'; end if;

  select state into v_state
  from public.match_rooms
  where code=upper(p_code)
  for update;
  if v_state is null then raise exception '房間不存在'; end if;
  v_overtime_threshold:=coalesce((v_state->>'overtimeThreshold')::integer,6);
  if coalesce(v_state->>'status','waiting') <> 'active' then
    raise exception '目前沒有進行中的比賽';
  end if;

  v_phase := coalesce(v_state->>'matchPhase','');
  if v_phase not in ('initial_maps','score_map_active') then
    raise exception '目前不是可提交成績的比賽階段';
  end if;

  v_players := coalesce(v_state->'players','[]'::jsonb);
  v_all_players := v_players || coalesce(v_state->'departedPlayers','[]'::jsonb);
  if not exists(select 1 from jsonb_array_elements(v_players) e where e->>'id'=v_player_id) then
    raise exception '找不到你的玩家資料';
  end if;

  v_times := coalesce(v_state->'raceTimes','{}'::jsonb);
  v_times := jsonb_set(v_times, array[v_player_id], to_jsonb(p_time_ms), true);
  select count(*) into v_count from jsonb_array_elements(v_players);
  select count(*) into v_submitted from jsonb_array_elements(v_players) e where v_times ? (e->>'id');

  -- 尚未收齊所有玩家成績：只儲存這位玩家的提交，不改動其他人的資料。
  if v_submitted < v_count then
    v_state := jsonb_set(v_state,'{raceTimes}',v_times,true);
    v_state := jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
    update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
    return public.matchroom_redact_state(v_state,v_player_id);
  end if;

  -- 所有仍在房內的玩家都已提交：離開前已提交本回合成績的暫離玩家也納入計分。
  v_scoring_players := v_players || coalesce((
    select jsonb_agg(elem)
    from jsonb_array_elements(coalesce(v_state->'departedPlayers','[]'::jsonb)) elem
    where v_times ? (elem->>'id')
  ),'[]'::jsonb);
  v_best := null;
  for v_player in select value from jsonb_array_elements(v_scoring_players) loop
    v_id := v_player->>'id';
    if not (v_times ? v_id) then raise exception '尚有玩家未提交成績'; end if;
    v_ms := (v_times->>v_id)::bigint;
    if v_ms >= 0 and (v_best is null or v_ms < v_best) then v_best := v_ms; end if;
  end loop;

  v_scores := coalesce(v_state->'scores','{}'::jsonb);
  v_best_finish := coalesce(v_state->'bestFinish','{"A":null,"B":null}'::jsonb);

  for v_player in select value from jsonb_array_elements(v_scoring_players) loop
    v_id := v_player->>'id';
    v_team := v_player->>'team';
    v_ms := (v_times->>v_id)::bigint;
    -- 第一名 11 分；其餘玩家同時差距不超過 1 秒為 10 分，超過 1 秒扣 1 分，之後每再超過 1 秒再扣 1 分，最低 0 分。
    if v_ms < 0 or v_best is null then
      v_points := 0;
    elsif v_ms = v_best then
      v_points := 11;
    else
      v_points := greatest(0, 10 - floor((v_ms-v_best-1)::numeric / 1000)::integer);
    end if;
    v_old_score := coalesce((v_scores->>v_id)::integer,0);
    v_scores := jsonb_set(v_scores,array[v_id],to_jsonb(v_old_score+v_points),true);

    if v_ms >= 0 and v_team='A' then
      v_best_a := nullif(v_best_finish->>'A','')::bigint;
      if v_best_a is null or v_ms < v_best_a then v_best_finish := jsonb_set(v_best_finish,'{A}',to_jsonb(v_ms),true); end if;
    elsif v_ms >= 0 and v_team='B' then
      v_best_b := nullif(v_best_finish->>'B','')::bigint;
      if v_best_b is null or v_ms < v_best_b then v_best_finish := jsonb_set(v_best_finish,'{B}',to_jsonb(v_ms),true); end if;
    end if;
  end loop;

  v_state := jsonb_set(v_state,'{scores}',v_scores,true);
  v_state := jsonb_set(v_state,'{bestFinish}',v_best_finish,true);
  v_state := jsonb_set(v_state,'{raceTimes}','{}'::jsonb,true);
  v_round := coalesce((v_state->>'round')::integer,1)+1;
  v_state := jsonb_set(v_state,'{round}',to_jsonb(v_round),true);
  v_state := jsonb_set(v_state,'{tiePickTeam}','null'::jsonb,true);

  v_a := 0;
  v_b := 0;
  for v_player in select value from jsonb_array_elements(v_all_players) loop
    v_id := v_player->>'id';
    if v_player->>'team'='A' then
      v_a := v_a + coalesce((v_scores->>v_id)::integer,0);
    elsif v_player->>'team'='B' then
      v_b := v_b + coalesce((v_scores->>v_id)::integer,0);
    end if;
  end loop;

  if (v_round=8 and abs(v_a-v_b)>v_overtime_threshold) or v_round>9 then
    if v_a>v_b then v_winner:='A';
    elsif v_b>v_a then v_winner:='B';
    else
      v_best_a := nullif(v_best_finish->>'A','')::bigint;
      v_best_b := nullif(v_best_finish->>'B','')::bigint;
      if v_best_a is null and v_best_b is not null then v_winner:='B';
      elsif v_best_b is null and v_best_a is not null then v_winner:='A';
      elsif v_best_a < v_best_b then v_winner:='A';
      elsif v_best_b < v_best_a then v_winner:='B';
      else v_winner:=null; end if;
    end if;
    v_state := jsonb_set(v_state,'{status}','"finished"'::jsonb,true);
    v_state := jsonb_set(v_state,'{matchPhase}','"finished"'::jsonb,true);
    v_state := jsonb_set(v_state,'{winner}',coalesce(to_jsonb(v_winner),'null'::jsonb),true);
  elsif v_phase='initial_maps' then
    v_initial_index := coalesce((v_state->>'initialMapIndex')::integer,0);
    if v_initial_index=0 then
      v_state := jsonb_set(v_state,'{initialMapIndex}','1'::jsonb,true);
      v_state := jsonb_set(v_state,'{currentMap}',to_jsonb(v_state->'mapPicks'->1->>'map'),true);
    else
      v_state := jsonb_set(v_state,'{matchPhase}','"score_pick"'::jsonb,true);
      v_state := jsonb_set(v_state,'{currentMap}','null'::jsonb,true);
    end if;
  else
    v_state := jsonb_set(v_state,'{matchPhase}','"score_pick"'::jsonb,true);
    v_state := jsonb_set(v_state,'{currentMap}','null'::jsonb,true);
  end if;

  v_state := jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
  update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
  return public.matchroom_redact_state(v_state,v_player_id);
end;
$$;

revoke all on function public.join_match_room(text,text,text,text) from public;
revoke all on function public.leave_match_room(text,text) from public;
revoke all on function public.kick_match_player(text,text,text) from public;
grant execute on function public.join_match_room(text,text,text,text) to anon,authenticated;
grant execute on function public.leave_match_room(text,text) to anon,authenticated;
grant execute on function public.kick_match_player(text,text,text) to anon,authenticated;
-- MatchRoom 1.1.0: shared Supabase Auth identity + stable cross-device player ID.
-- Safe to run on the existing project. Does not delete rooms, players, or results.

create or replace function public.matchroom_guard_player_identity()
returns trigger
language plpgsql
security definer
set search_path = public, auth
as $$
begin
  -- Signed-in users may only create/use the Player ID matching their Supabase Auth user.
  if auth.uid() is not null and new.player_id <> auth.uid()::text then
    raise exception '玩家身分與登入帳號不符';
  end if;
  -- An anonymous visitor may not claim a Player ID owned by a registered account.
  if exists (select 1 from auth.users u where u.id::text = new.player_id)
     and auth.uid()::text is distinct from new.player_id then
    raise exception '此玩家身分已綁定正式帳號，請使用該帳號登入';
  end if;
  return new;
end;
$$;

drop trigger if exists matchroom_guard_player_identity on public.match_room_members;
create trigger matchroom_guard_player_identity
before insert or update of player_id on public.match_room_members
for each row execute function public.matchroom_guard_player_identity();

create or replace function public.join_match_room(
  p_code text, p_token text, p_player_id text, p_name text
) returns jsonb
language plpgsql security definer
set search_path = public, extensions, auth
as $$
declare
  v_state jsonb;
  v_count integer;
  v_existing jsonb;
  v_player jsonb;
  v_departed jsonb;
  v_is_registered boolean;
begin
  if length(p_token) < 24 or length(trim(p_name)) = 0 then
    raise exception '玩家資料錯誤';
  end if;

  select exists(select 1 from auth.users u where u.id::text=p_player_id) into v_is_registered;
  if v_is_registered and auth.uid()::text is distinct from p_player_id then
    raise exception '此玩家身分已綁定正式帳號，請使用該帳號登入';
  end if;
  if auth.uid() is not null and p_player_id <> auth.uid()::text then
    raise exception '玩家身分與登入帳號不符';
  end if;

  select state into v_state
  from public.match_rooms
  where code=upper(p_code)
  for update;
  if v_state is null then raise exception '找不到此房間'; end if;

  -- Same registered account on another device: rotate the room token and keep the same player.
  if exists (
    select 1 from public.match_room_members
    where room_code=upper(p_code) and player_id=p_player_id
  ) then
    update public.match_room_members
      set token_hash=public.matchroom_token_hash(p_token)
    where room_code=upper(p_code) and player_id=p_player_id;
    if exists(select 1 from jsonb_array_elements(coalesce(v_state->'players','[]'::jsonb)) e where e->>'id'=p_player_id)
       or exists(select 1 from jsonb_array_elements(coalesce(v_state->'spectators','[]'::jsonb)) e where e->>'id'=p_player_id) then
      return public.matchroom_redact_state(v_state,p_player_id);
    end if;
  end if;

  if exists(
    select 1 from public.match_room_members
    where room_code=upper(p_code)
      and token_hash=public.matchroom_token_hash(p_token)
  ) then
    select state into v_existing from public.match_rooms where code=upper(p_code);
    return public.matchroom_redact_state(v_existing,p_player_id);
  end if;

  if coalesce(v_state->'kickedPlayers','[]'::jsonb) @> jsonb_build_array(p_player_id) then
    raise exception '你已被房主踢出，無法使用原身分重新加入';
  end if;

  -- A previously registered/departed player may reclaim their seat even after the match has started.
  select elem into v_player
  from jsonb_array_elements(coalesce(v_state->'departedPlayers','[]'::jsonb)) elem
  where elem->>'id'=p_player_id
  limit 1;
  if v_player is not null then
    if coalesce(v_state->>'status','waiting')='waiting'
       and jsonb_array_length(coalesce(v_state->'players','[]'::jsonb)) >= 6 then
      raise exception '房間已滿';
    end if;
    v_player := jsonb_set(v_player,'{owner}','false'::jsonb,true);
    v_state := jsonb_set(v_state,'{players}',coalesce(v_state->'players','[]'::jsonb)||jsonb_build_array(v_player),true);
    select coalesce(jsonb_agg(elem order by ord) filter(where elem->>'id'<>p_player_id),'[]'::jsonb)
      into v_departed
    from jsonb_array_elements(coalesce(v_state->'departedPlayers','[]'::jsonb)) with ordinality as t(elem,ord);
    v_state := jsonb_set(v_state,'{departedPlayers}',v_departed,true);
    insert into public.match_room_members(room_code,player_id,token_hash,is_owner)
    values (upper(p_code),p_player_id,public.matchroom_token_hash(p_token),false)
    on conflict (room_code,player_id) do update set token_hash=excluded.token_hash;
    v_state := jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
    update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
    return public.matchroom_redact_state(v_state,p_player_id);
  end if;

  -- During an active match, genuinely new identities join as spectators. Existing members were handled above.
  if coalesce(v_state->>'status','waiting') in ('active','finished') then
    if not exists(select 1 from jsonb_array_elements(coalesce(v_state->'spectators','[]'::jsonb)) e where e->>'id'=p_player_id) then
      v_state := jsonb_set(v_state,'{spectators}',coalesce(v_state->'spectators','[]'::jsonb)||jsonb_build_array(
        jsonb_build_object('id',p_player_id,'name',left(trim(p_name),16))
      ),true);
    end if;
    insert into public.match_room_members(room_code,player_id,token_hash,is_owner)
    values (upper(p_code),p_player_id,public.matchroom_token_hash(p_token),false)
    on conflict (room_code,player_id) do update set token_hash=excluded.token_hash;
    v_state := jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
    update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
    return public.matchroom_redact_state(v_state,p_player_id);
  end if;

  v_count := jsonb_array_length(coalesce(v_state->'players','[]'::jsonb));
  if v_count >= 6 then raise exception '房間已滿'; end if;

  select elem into v_player
  from jsonb_array_elements(coalesce(v_state->'departedPlayers','[]'::jsonb)) elem
  where elem->>'id'=p_player_id
  limit 1;

  if v_player is not null then
    v_player := jsonb_set(v_player,'{owner}','false'::jsonb,true);
    v_state := jsonb_set(v_state,'{players}',coalesce(v_state->'players','[]'::jsonb)||jsonb_build_array(v_player),true);
    select coalesce(jsonb_agg(elem order by ord) filter(where elem->>'id'<>p_player_id),'[]'::jsonb)
      into v_departed
    from jsonb_array_elements(coalesce(v_state->'departedPlayers','[]'::jsonb)) with ordinality as t(elem,ord);
    v_state := jsonb_set(v_state,'{departedPlayers}',v_departed,true);
  else
    v_state := jsonb_set(v_state,'{players}',coalesce(v_state->'players','[]'::jsonb)||jsonb_build_array(
      jsonb_build_object('id',p_player_id,'name',left(trim(p_name),16),'team',null,'owner',false,'captain',false)
    ),true);
  end if;

  insert into public.match_room_members(room_code,player_id,token_hash,is_owner)
  values (upper(p_code),p_player_id,public.matchroom_token_hash(p_token),false)
  on conflict (room_code,player_id) do update set token_hash=excluded.token_hash;

  v_state := jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
  update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
  return public.matchroom_redact_state(v_state,p_player_id);
end;
$$;

revoke all on function public.matchroom_guard_player_identity() from public;
revoke all on function public.join_match_room(text,text,text,text) from public;
grant execute on function public.join_match_room(text,text,text,text) to anon, authenticated;
