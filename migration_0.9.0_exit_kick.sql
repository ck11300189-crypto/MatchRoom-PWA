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
    return v_state;
  end if;

  if coalesce(v_state->'kickedPlayers','[]'::jsonb) @> jsonb_build_array(p_player_id) then
    raise exception '你已被房主踢出，無法使用原身分重新加入';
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
  return v_state;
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
  if v_player is null then raise exception '找不到你的玩家資料'; end if;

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
    return v_state;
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
    if v_best is null or v_ms < v_best then v_best := v_ms; end if;
  end loop;

  v_scores := coalesce(v_state->'scores','{}'::jsonb);
  v_best_finish := coalesce(v_state->'bestFinish','{"A":null,"B":null}'::jsonb);

  for v_player in select value from jsonb_array_elements(v_scoring_players) loop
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
  for v_player in select value from jsonb_array_elements(v_all_players) loop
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

revoke all on function public.join_match_room(text,text,text,text) from public;
revoke all on function public.leave_match_room(text,text) from public;
revoke all on function public.kick_match_player(text,text,text) from public;
grant execute on function public.join_match_room(text,text,text,text) to anon,authenticated;
grant execute on function public.leave_match_room(text,text) to anon,authenticated;
grant execute on function public.kick_match_player(text,text,text) to anon,authenticated;
