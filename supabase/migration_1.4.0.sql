-- MatchRoom 1.4.0 migration（可重複執行）
-- 1) 三隊搶七：teamCount=3（A/B/C）、totalRounds 局數設定、首圖房主選、
--    之後總分第二名選圖（同分看上局排名）、無 Ban 圖、計時挑戰賽三隊停用。
-- 2) 回上一步：roundHistory 紀錄每回合，revert_last_round 退回上一回合改成績。
-- 3) 聊天室單窗：訊息 scope='all'|'team'；舊訊息（只有 team）視為隊伍訊息。
--    redact 後端擋：隊伍訊息只有同隊（與房主）看得到。
-- 4) 麥克風 signaling：match_voice_signals 表 + send/poll RPC。
-- 5) 房間容量：兩隊 6 人、三隊 9 人。

-- ============================================================
-- 0. 輔助：三隊第二名判定
--    先看總分，同分看上局（該回合各隊得分）排名；
--    1、3 隊（A、C）同分且 B 不同分時由 C 選；
--    仍同分時由上局第二名選；最後以 C>B>A 順序定案，避免卡死。
-- ============================================================
create or replace function public.matchroom_second_place_team(
  p_totals jsonb, p_last_points jsonb)
returns text language plpgsql immutable
set search_path = public
as $$
declare
  v_a int := coalesce((p_totals->>'A')::int,0);
  v_b int := coalesce((p_totals->>'B')::int,0);
  v_c int := coalesce((p_totals->>'C')::int,0);
  v_la int := coalesce((p_last_points->>'A')::int,0);
  v_lb int := coalesce((p_last_points->>'B')::int,0);
  v_lc int := coalesce((p_last_points->>'C')::int,0);
  v_ranked text[];
  v_last_ranked text[];
begin
  if v_a = v_c and v_b <> v_a then
    return 'C';
  end if;
  select array_agg(t order by tot desc, lastp desc,
                   case t when 'C' then 0 when 'B' then 1 else 2 end)
    into v_ranked
  from (values ('A',v_a,v_la),('B',v_b,v_lb),('C',v_c,v_lc)) as x(t,tot,lastp);
  -- 總分與上局得分都同分、且同分涉及第二名時，用上局排名的第二名
  select array_agg(t order by lastp desc,
                   case t when 'C' then 0 when 'B' then 1 else 2 end)
    into v_last_ranked
  from (values ('A',v_la),('B',v_lb),('C',v_lc)) as x(t,lastp);
  return v_ranked[2];
end;
$$;
revoke all on function public.matchroom_second_place_team(jsonb,jsonb) from public;
grant execute on function public.matchroom_second_place_team(jsonb,jsonb) to anon, authenticated;

-- ============================================================
-- 1. redact：聊天 scope（all 全員可見；team 只有同隊與房主）
-- ============================================================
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
  for v_item in select value from jsonb_array_elements(coalesce(p_state->'chat','[]'::jsonb)) loop
    if coalesce(v_item->>'scope','team') = 'all' then
      v_chat := v_chat || jsonb_build_array(v_item);
    elsif v_team in ('A','B','C') and v_item->>'team' = v_team then
      v_chat := v_chat || jsonb_build_array(v_item);
    end if;
  end loop;
  return jsonb_set(p_state,'{chat}',v_chat,true);
end;
$$;
revoke all on function public.matchroom_redact_state(jsonb,text) from public;
grant execute on function public.matchroom_redact_state(jsonb,text) to anon, authenticated;

-- ============================================================
-- 2. 隊長 / 分隊：允許 C 隊
-- ============================================================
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
  if v_team not in ('A','B','C') then raise exception '請先把玩家分配到隊伍'; end if;
  select jsonb_set(v_state,'{players}',jsonb_agg(
    case when elem->>'team'=v_team then
      jsonb_set(elem,'{captain}',to_jsonb(case when v_current then false else (elem->>'id'=p_player_id) end),true)
    else elem end order by ord
  )) into v_state
  from jsonb_array_elements(v_state->'players') with ordinality as t(elem,ord);
  v_state := jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
  update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
  return public.matchroom_redact_state(v_state,
    (select player_id from public.match_room_members
     where room_code=upper(p_code) and token_hash=public.matchroom_token_hash(p_token)));
end;
$$;

create or replace function public.set_match_player_team(
  p_code text,p_token text,p_player_id text,p_team text
) returns jsonb language plpgsql security definer
set search_path = public, extensions
as $$
declare v_state jsonb; v_owner boolean; v_found boolean; v_member_id text;
begin
  select player_id,is_owner into v_member_id,v_owner from public.match_room_members
  where room_code=upper(p_code) and token_hash=public.matchroom_token_hash(p_token);
  if not coalesce(v_owner,false) then raise exception '只有房主可以調整玩家隊伍'; end if;
  if p_team not in ('A','B','C') then raise exception '隊伍只能指定為 A、B 或 C'; end if;
  select state into v_state from public.match_rooms where code=upper(p_code) for update;
  if v_state is null then raise exception '房間不存在'; end if;
  if coalesce(v_state->>'status','waiting') <> 'waiting' then raise exception '比賽開始後不能更換隊伍'; end if;
  if p_team='C' and coalesce((v_state->>'teamCount')::int,2) < 3 then
    raise exception '此房間尚未開啟三隊模式';
  end if;
  select exists(select 1 from jsonb_array_elements(coalesce(v_state->'players','[]'::jsonb)) e where e->>'id'=p_player_id) into v_found;
  if not v_found then raise exception '找不到這位玩家'; end if;
  select jsonb_set(v_state,'{players}',jsonb_agg(
    case when elem->>'id'=p_player_id and elem->>'team' is distinct from p_team then
      jsonb_set(jsonb_set(elem,'{team}',to_jsonb(p_team),true),'{captain}','false'::jsonb,true)
    else elem end order by ord
  )) into v_state
  from jsonb_array_elements(v_state->'players') with ordinality as t(elem,ord);
  v_state := jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
  update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
  return public.matchroom_redact_state(v_state,v_member_id);
end;
$$;

-- ============================================================
-- 3. join：容量依 teamCount（兩隊 6、三隊 9）
--    主體照 1.1.0 版，僅容量判斷改為動態。
-- ============================================================
create or replace function public.join_match_room(
  p_code text, p_token text, p_player_id text, p_name text
) returns jsonb
language plpgsql security definer
set search_path = public, extensions, auth
as $$
declare
  v_state jsonb;
  v_count integer;
  v_capacity integer;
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
  select state into v_state from public.match_rooms where code=upper(p_code) for update;
  if v_state is null then raise exception '找不到此房間'; end if;
  v_capacity := case when coalesce((v_state->>'teamCount')::int,2) >= 3 then 9 else 6 end;

  if exists (select 1 from public.match_room_members
             where room_code=upper(p_code) and player_id=p_player_id) then
    update public.match_room_members
      set token_hash=public.matchroom_token_hash(p_token)
    where room_code=upper(p_code) and player_id=p_player_id;
    if exists(select 1 from jsonb_array_elements(coalesce(v_state->'players','[]'::jsonb)) e where e->>'id'=p_player_id)
       or exists(select 1 from jsonb_array_elements(coalesce(v_state->'spectators','[]'::jsonb)) e where e->>'id'=p_player_id) then
      return public.matchroom_redact_state(v_state,p_player_id);
    end if;
  end if;

  if exists (select 1 from public.match_room_members
             where room_code=upper(p_code)
               and token_hash=public.matchroom_token_hash(p_token)) then
    select state into v_existing from public.match_rooms where code=upper(p_code);
    return public.matchroom_redact_state(v_existing,p_player_id);
  end if;

  if coalesce(v_state->'kickedPlayers','[]'::jsonb) @> jsonb_build_array(p_player_id) then
    raise exception '你已被房主踢出，無法使用原身分重新加入';
  end if;

  select elem into v_player
  from jsonb_array_elements(coalesce(v_state->'departedPlayers','[]'::jsonb)) elem
  where elem->>'id'=p_player_id limit 1;
  if v_player is not null then
    if coalesce(v_state->>'status','waiting')='waiting'
       and jsonb_array_length(coalesce(v_state->'players','[]'::jsonb)) >= v_capacity then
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
  if v_count >= v_capacity then raise exception '房間已滿'; end if;

  v_state := jsonb_set(v_state,'{players}',coalesce(v_state->'players','[]'::jsonb)||jsonb_build_array(
    jsonb_build_object('id',p_player_id,'name',left(trim(p_name),16),'team',null,'owner',false,'captain',false)
  ),true);
  insert into public.match_room_members(room_code,player_id,token_hash,is_owner)
  values (upper(p_code),p_player_id,public.matchroom_token_hash(p_token),false)
  on conflict (room_code,player_id) do update set token_hash=excluded.token_hash;
  v_state := jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
  update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
  return public.matchroom_redact_state(v_state,p_player_id);
end;
$$;
revoke all on function public.join_match_room(text,text,text,text) from public;
grant execute on function public.join_match_room(text,text,text,text) to anon, authenticated;

-- ============================================================
-- 4. submit_match_result：三隊 / 局數 / roundHistory
--    計分不變：最快 11 分，其餘依差距遞減，DNF 0 分。
-- ============================================================
create or replace function public.submit_match_result(
  p_code text, p_token text, p_time_ms bigint
) returns jsonb
language plpgsql security definer
set search_path = public, extensions
as $$
declare
  v_player_id text; v_state jsonb; v_players jsonb; v_all_players jsonb;
  v_scoring_players jsonb; v_times jsonb; v_scores jsonb; v_best_finish jsonb;
  v_player jsonb; v_id text; v_team text; v_ms bigint; v_best bigint;
  v_points integer; v_old_score integer; v_count integer; v_submitted integer;
  v_round integer; v_completed integer; v_phase text; v_initial_index integer;
  v_team_count integer; v_total_rounds integer; v_threshold integer;
  v_totals jsonb := '{"A":0,"B":0,"C":0}'::jsonb;
  v_last_points jsonb := '{"A":0,"B":0,"C":0}'::jsonb;
  v_points_map jsonb := '{}'::jsonb;
  v_scores_before jsonb; v_best_before jsonb;
  v_sorted_totals integer[]; v_winner text; v_finish boolean := false;
  v_history jsonb; v_entry jsonb;
begin
  if p_time_ms is null or p_time_ms < -1 or p_time_ms > 5999999 then
    raise exception '成績時間無效';
  end if;
  select player_id into v_player_id from public.match_room_members
  where room_code=upper(p_code) and token_hash=public.matchroom_token_hash(p_token);
  if v_player_id is null then raise exception '你已不在此房間'; end if;
  select state into v_state from public.match_rooms where code=upper(p_code) for update;
  if v_state is null then raise exception '房間不存在'; end if;
  v_threshold := coalesce((v_state->>'overtimeThreshold')::integer,6);
  v_team_count := case when coalesce((v_state->>'teamCount')::int,2) >= 3 then 3 else 2 end;
  v_total_rounds := greatest(1, least(15, coalesce((v_state->>'totalRounds')::int,7)));
  if coalesce(v_state->>'status','waiting') <> 'active' then
    raise exception '目前沒有進行中的比賽';
  end if;
  v_phase := coalesce(v_state->>'matchPhase','');
  if v_phase not in ('initial_maps','score_map_active','three_map_active') then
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
  if v_submitted < v_count then
    v_state := jsonb_set(v_state,'{raceTimes}',v_times,true);
    v_state := jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
    update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
    return public.matchroom_redact_state(v_state,v_player_id);
  end if;

  v_scoring_players := v_players || coalesce((
    select jsonb_agg(elem) from jsonb_array_elements(coalesce(v_state->'departedPlayers','[]'::jsonb)) elem
    where v_times ? (elem->>'id')), '[]'::jsonb);
  v_best := null;
  for v_player in select value from jsonb_array_elements(v_scoring_players) loop
    v_id := v_player->>'id';
    if not (v_times ? v_id) then raise exception '尚有玩家未提交成績'; end if;
    v_ms := (v_times->>v_id)::bigint;
    if v_ms >= 0 and (v_best is null or v_ms < v_best) then v_best := v_ms; end if;
  end loop;

  v_scores := coalesce(v_state->'scores','{}'::jsonb);
  v_scores_before := v_scores;
  v_best_finish := coalesce(v_state->'bestFinish','{"A":null,"B":null,"C":null}'::jsonb);
  v_best_before := v_best_finish;

  for v_player in select value from jsonb_array_elements(v_scoring_players) loop
    v_id := v_player->>'id'; v_team := v_player->>'team';
    v_ms := (v_times->>v_id)::bigint;
    if v_ms < 0 or v_best is null then v_points := 0;
    elsif v_ms = v_best then v_points := 11;
    else v_points := greatest(0, 10 - floor((v_ms-v_best-1)::numeric / 1000)::integer);
    end if;
    v_points_map := jsonb_set(v_points_map, array[v_id], to_jsonb(v_points), true);
    if v_team in ('A','B','C') then
      v_last_points := jsonb_set(v_last_points, array[v_team],
        to_jsonb(coalesce((v_last_points->>v_team)::int,0) + v_points), true);
    end if;
    v_old_score := coalesce((v_scores->>v_id)::integer,0);
    v_scores := jsonb_set(v_scores,array[v_id],to_jsonb(v_old_score+v_points),true);
    if v_ms >= 0 and v_team in ('A','B','C') then
      if nullif(v_best_finish->>v_team,'') is null
         or v_ms < (v_best_finish->>v_team)::bigint then
        v_best_finish := jsonb_set(v_best_finish,array[v_team],to_jsonb(v_ms),true);
      end if;
    end if;
  end loop;

  -- roundHistory：供回上一步完整還原
  v_completed := coalesce((v_state->>'round')::integer,1);
  v_entry := jsonb_build_object(
    'round', v_completed,
    'map', v_state->'currentMap',
    'phase', v_phase,
    'initialMapIndex', coalesce((v_state->>'initialMapIndex')::int,0),
    'times', v_times,
    'points', v_points_map,
    'teamPoints', v_last_points,
    'scoresBefore', v_scores_before,
    'bestFinishBefore', v_best_before,
    'scoreMapPicksLength', jsonb_array_length(coalesce(v_state->'scoreMapPicks','[]'::jsonb)),
    'nextPickTeamBefore', v_state->'nextPickTeam',
    'at', (extract(epoch from clock_timestamp())*1000)::bigint);
  v_history := coalesce(v_state->'roundHistory','[]'::jsonb) || jsonb_build_array(v_entry);

  v_state := jsonb_set(v_state,'{scores}',v_scores,true);
  v_state := jsonb_set(v_state,'{bestFinish}',v_best_finish,true);
  v_state := jsonb_set(v_state,'{raceTimes}','{}'::jsonb,true);
  v_state := jsonb_set(v_state,'{roundHistory}',v_history,true);
  v_state := jsonb_set(v_state,'{lastRoundTeamPoints}',v_last_points,true);
  v_round := v_completed + 1;
  v_state := jsonb_set(v_state,'{round}',to_jsonb(v_round),true);
  v_state := jsonb_set(v_state,'{tiePickTeam}','null'::jsonb,true);

  for v_player in select value from jsonb_array_elements(v_all_players) loop
    v_id := v_player->>'id'; v_team := v_player->>'team';
    if v_team in ('A','B','C') then
      v_totals := jsonb_set(v_totals, array[v_team],
        to_jsonb(coalesce((v_totals->>v_team)::int,0) + coalesce((v_scores->>v_id)::int,0)), true);
    end if;
  end loop;
  if v_team_count = 3 then
    select array_agg(x order by x desc) into v_sorted_totals
    from (values ((v_totals->>'A')::int),((v_totals->>'B')::int),((v_totals->>'C')::int)) v(x);
  else
    select array_agg(x order by x desc) into v_sorted_totals
    from (values ((v_totals->>'A')::int),((v_totals->>'B')::int)) v(x);
  end if;

  if v_completed >= v_total_rounds + 2 then
    v_finish := true;
  elsif v_completed = v_total_rounds
        and (v_sorted_totals[1] - v_sorted_totals[2]) > v_threshold then
    v_finish := true;
  end if;

  if v_finish then
    -- 勝隊：總分最高；同分比 bestFinish（越小越好）；仍同分 winner=null
    select t into v_winner from (
      select t, (v_totals->>t)::int as tot,
             nullif(v_best_finish->>t,'')::bigint as bf
      from unnest(case when v_team_count=3 then array['A','B','C'] else array['A','B'] end) as t
    ) s order by tot desc, bf asc nulls last limit 1;
    if exists (
      select 1 from unnest(case when v_team_count=3 then array['A','B','C'] else array['A','B'] end) as t
      where t <> v_winner
        and (v_totals->>t)::int = (v_totals->>v_winner)::int
        and nullif(v_best_finish->>t,'')::bigint is not distinct from nullif(v_best_finish->>v_winner,'')::bigint
    ) then v_winner := null; end if;
    v_state := jsonb_set(v_state,'{status}','"finished"'::jsonb,true);
    v_state := jsonb_set(v_state,'{matchPhase}','"finished"'::jsonb,true);
    v_state := jsonb_set(v_state,'{winner}',coalesce(to_jsonb(v_winner),'null'::jsonb),true);
    v_state := jsonb_set(v_state,'{nextPickTeam}','null'::jsonb,true);
  elsif v_team_count = 3 then
    v_state := jsonb_set(v_state,'{matchPhase}','"three_pick"'::jsonb,true);
    v_state := jsonb_set(v_state,'{currentMap}','null'::jsonb,true);
    v_state := jsonb_set(v_state,'{nextPickTeam}',
      to_jsonb(public.matchroom_second_place_team(v_totals, v_last_points)),true);
  elsif v_phase = 'initial_maps' then
    v_initial_index := coalesce((v_state->>'initialMapIndex')::integer,0);
    if v_initial_index = 0 then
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

-- ============================================================
-- 5. 回上一步：退回上一回合，成績回到可編輯狀態
--    房主或任一隊長可操作；下一回合已有人提交成績時不可退。
-- ============================================================
create or replace function public.revert_last_round(p_code text, p_token text)
returns jsonb language plpgsql security definer
set search_path = public, extensions
as $$
declare
  v_player_id text; v_owner boolean; v_state jsonb; v_history jsonb;
  v_entry jsonb; v_is_captain boolean; v_keep_picks integer;
begin
  select player_id,is_owner into v_player_id,v_owner from public.match_room_members
  where room_code=upper(p_code) and token_hash=public.matchroom_token_hash(p_token);
  if v_player_id is null then raise exception '你已不在此房間'; end if;
  select state into v_state from public.match_rooms where code=upper(p_code) for update;
  if v_state is null then raise exception '房間不存在'; end if;
  select exists(select 1 from jsonb_array_elements(coalesce(v_state->'players','[]'::jsonb)) e
                where e->>'id'=v_player_id and coalesce((e->>'captain')::boolean,false))
    into v_is_captain;
  if not coalesce(v_owner,false) and not coalesce(v_is_captain,false) then
    raise exception '只有房主或隊長可以回上一步';
  end if;
  v_history := coalesce(v_state->'roundHistory','[]'::jsonb);
  if jsonb_array_length(v_history) = 0 then raise exception '沒有可退回的回合'; end if;
  if coalesce(v_state->'raceTimes','{}'::jsonb) <> '{}'::jsonb then
    raise exception '下一回合已有人提交成績，不能回上一步';
  end if;
  v_entry := v_history -> (jsonb_array_length(v_history)-1);
  v_keep_picks := coalesce((v_entry->>'scoreMapPicksLength')::int,0);
  v_state := jsonb_set(v_state,'{scores}',coalesce(v_entry->'scoresBefore','{}'::jsonb),true);
  v_state := jsonb_set(v_state,'{bestFinish}',coalesce(v_entry->'bestFinishBefore','{"A":null,"B":null,"C":null}'::jsonb),true);
  v_state := jsonb_set(v_state,'{raceTimes}',coalesce(v_entry->'times','{}'::jsonb),true);
  v_state := jsonb_set(v_state,'{round}',to_jsonb(coalesce((v_entry->>'round')::int,1)),true);
  v_state := jsonb_set(v_state,'{matchPhase}',to_jsonb(coalesce(v_entry->>'phase','score_map_active')),true);
  v_state := jsonb_set(v_state,'{currentMap}',coalesce(v_entry->'map','null'::jsonb),true);
  v_state := jsonb_set(v_state,'{initialMapIndex}',to_jsonb(coalesce((v_entry->>'initialMapIndex')::int,0)),true);
  v_state := jsonb_set(v_state,'{nextPickTeam}',coalesce(v_entry->'nextPickTeamBefore','null'::jsonb),true);
  v_state := jsonb_set(v_state,'{status}','"active"'::jsonb,true);
  v_state := jsonb_set(v_state,'{winner}','null'::jsonb,true);
  v_state := jsonb_set(v_state,'{scoreMapPicks}',coalesce((
    select jsonb_agg(elem order by ord)
    from jsonb_array_elements(coalesce(v_state->'scoreMapPicks','[]'::jsonb)) with ordinality as t(elem,ord)
    where ord <= v_keep_picks),'[]'::jsonb),true);
  v_state := jsonb_set(v_state,'{roundHistory}',coalesce((
    select jsonb_agg(elem order by ord)
    from jsonb_array_elements(v_history) with ordinality as t(elem,ord)
    where ord < jsonb_array_length(v_history)),'[]'::jsonb),true);
  v_state := jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
  update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
  return public.matchroom_redact_state(v_state,v_player_id);
end;
$$;
revoke all on function public.revert_last_round(text,text) from public;
grant execute on function public.revert_last_round(text,text) to anon, authenticated;

-- ============================================================
-- 6. update_match_room：1.4.0（三隊/局數/聊天 scope；其餘驗證照 1.2.8）
-- ============================================================
create or replace function public.update_match_room(p_code text,p_token text,p_state jsonb)
returns jsonb language plpgsql security definer
set search_path = public, extensions
as $$
declare
  v_old jsonb; v_member_id text; v_owner boolean; v_player jsonb; v_new_player jsonb;
  v_new_pick jsonb; v_pick_team text; v_is_captain boolean;
  v_old_count integer; v_new_count integer; v_expected_team text; v_expected_action text; v_new_map text;
  v_old_score_count integer; v_new_score_count integer; v_a numeric:=0; v_b numeric:=0;
  v_fa numeric; v_fb numeric; v_tie_team text; v_team_count int; v_total_rounds int; v_old_threshold integer; v_new_threshold integer; v_chat_item jsonb; v_member_team text;
begin
  select player_id,is_owner into v_member_id,v_owner from public.match_room_members
  where room_code=upper(p_code) and token_hash=public.matchroom_token_hash(p_token);
  if not found then raise exception '無法修改此房間'; end if;
  select state into v_old from public.match_rooms where code=upper(p_code) for update;
  if v_old is null then raise exception '房間不存在'; end if;
  -- 1.2.0 新欄位缺失保留：舊版前端送來的 state 沒有這些欄位時，
  -- 從舊 state 補回，避免整份覆蓋把官方池資訊/選車開關洗掉。
  if not (p_state ? 'mapCovers') and (v_old ? 'mapCovers') then
    p_state := jsonb_set(p_state,'{mapCovers}',v_old->'mapCovers',true);
  end if;
  if not (p_state ? 'officialPool') and (v_old ? 'officialPool') then
    p_state := jsonb_set(p_state,'{officialPool}',v_old->'officialPool',true);
  end if;
  if not (p_state ? 'officialVersion') and (v_old ? 'officialVersion') then
    p_state := jsonb_set(p_state,'{officialVersion}',v_old->'officialVersion',true);
  end if;
  if not (p_state ? 'customMaps') and (v_old ? 'customMaps') then
    p_state := jsonb_set(p_state,'{customMaps}',v_old->'customMaps',true);
  end if;
  if not (p_state ? 'carModeEnabled') and (v_old ? 'carModeEnabled') then
    p_state := jsonb_set(p_state,'{carModeEnabled}',v_old->'carModeEnabled',true);
  end if;
  if not (p_state ? 'timeTrialEnabled') and (v_old ? 'timeTrialEnabled') then
    p_state := jsonb_set(p_state,'{timeTrialEnabled}',v_old->'timeTrialEnabled',true);
  end if;
  if not (p_state ? 'timeTrial') and (v_old ? 'timeTrial') then
    p_state := jsonb_set(p_state,'{timeTrial}',v_old->'timeTrial',true);
  end if;
  if not (p_state ? 'teamCount') and (v_old ? 'teamCount') then
    p_state := jsonb_set(p_state,'{teamCount}',v_old->'teamCount',true);
  end if;
  if not (p_state ? 'totalRounds') and (v_old ? 'totalRounds') then
    p_state := jsonb_set(p_state,'{totalRounds}',v_old->'totalRounds',true);
  end if;
  if not (p_state ? 'roundHistory') and (v_old ? 'roundHistory') then
    p_state := jsonb_set(p_state,'{roundHistory}',v_old->'roundHistory',true);
  end if;
  if not (p_state ? 'nextPickTeam') and (v_old ? 'nextPickTeam') then
    p_state := jsonb_set(p_state,'{nextPickTeam}',v_old->'nextPickTeam',true);
  end if;
  if not (p_state ? 'lastRoundTeamPoints') and (v_old ? 'lastRoundTeamPoints') then
    p_state := jsonb_set(p_state,'{lastRoundTeamPoints}',v_old->'lastRoundTeamPoints',true);
  end if;
  -- roundHistory / lastRoundTeamPoints 僅能由 submit/revert 修改，一般同步保留 DB 值
  p_state := jsonb_set(p_state,'{roundHistory}',coalesce(v_old->'roundHistory','[]'::jsonb),true);
  p_state := jsonb_set(p_state,'{lastRoundTeamPoints}',coalesce(v_old->'lastRoundTeamPoints','{"A":0,"B":0,"C":0}'::jsonb),true);
  select elem->>'team' into v_member_team from jsonb_array_elements(coalesce(v_old->'players','[]'::jsonb)) elem where elem->>'id'=v_member_id limit 1;
  v_team_count := case when coalesce((v_old->>'teamCount')::int,2) >= 3 then 3 else 2 end;
  v_total_rounds := greatest(1, least(15, coalesce((p_state->>'totalRounds')::int,7)));
  if coalesce((p_state->>'teamCount')::int,2) not in (2,3) then raise exception '隊伍數只能是 2 或 3'; end if;
  if coalesce((p_state->>'teamCount')::int,2) <> coalesce((v_old->>'teamCount')::int,2) then
    if not coalesce(v_owner,false) then raise exception '只有房主可以切換三隊模式'; end if;
    if coalesce(v_old->>'status','waiting') <> 'waiting' then raise exception '比賽開始後不能切換隊伍數'; end if;
    v_team_count := coalesce((p_state->>'teamCount')::int,2);
  end if;
  if coalesce((p_state->>'totalRounds')::int,7) <> coalesce((v_old->>'totalRounds')::int,7) then
    if not coalesce(v_owner,false) then raise exception '只有房主可以修改對局數'; end if;
    if coalesce(v_old->>'status','waiting') <> 'waiting' then raise exception '比賽開始後不能修改對局數'; end if;
  end if;
  if v_team_count >= 3 and coalesce(p_state->'timeTrialEnabled','false'::jsonb)='true'::jsonb then
    raise exception '三隊模式不適用計時挑戰賽';
  end if;
  v_old_threshold:=coalesce((v_old->>'overtimeThreshold')::integer,6);
  v_new_threshold:=coalesce((p_state->>'overtimeThreshold')::integer,6);
  if v_new_threshold<0 or v_new_threshold>99 then raise exception '加賽門檻必須為 0～99'; end if;

  if not coalesce(v_owner,false) then
    if coalesce(p_state->'mapPool','[]'::jsonb)<>coalesce(v_old->'mapPool','[]'::jsonb) then raise exception '只有房主可以修改地圖清單'; end if;
    if coalesce(p_state->'carModeEnabled','false'::jsonb)<>coalesce(v_old->'carModeEnabled','false'::jsonb) then raise exception '只有房主可以開關選車模式'; end if;
    if coalesce(p_state->'timeTrialEnabled','false'::jsonb)<>coalesce(v_old->'timeTrialEnabled','false'::jsonb) then raise exception '只有房主可以開關計時挑戰賽'; end if;
    if coalesce(p_state->'officialPool','null'::jsonb)<>coalesce(v_old->'officialPool','null'::jsonb) then raise exception '只有房主可以修改官方地圖池'; end if;
    if coalesce(p_state->'officialVersion','null'::jsonb)<>coalesce(v_old->'officialVersion','null'::jsonb) then raise exception '只有房主可以修改官方地圖版本'; end if;
    if v_new_threshold<>v_old_threshold then raise exception '只有房主可以修改加賽門檻'; end if;
    if v_member_team not in ('A','B','C') and coalesce(p_state->'chat','[]'::jsonb)<>coalesce(v_old->'chat','[]'::jsonb) then raise exception '觀眾不能使用聊天室'; end if;
    for v_chat_item in select value from jsonb_array_elements(coalesce(p_state->'chat','[]'::jsonb)) loop
      if coalesce(v_chat_item->>'scope','team') not in ('all','team') then raise exception '聊天範圍錯誤'; end if;
      if coalesce(v_chat_item->>'scope','team')='team' and v_chat_item->>'team' is distinct from v_member_team then raise exception '只能發送自己隊伍的聊天室訊息'; end if;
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
                and p_state->>'matchPhase'='score_map_active')
       and not (coalesce(v_old->>'matchPhase','')='time_trial' and p_state->>'matchPhase'='draft'
                and coalesce(p_state->'timeTrial'->>'winnerTeam','') in ('A','B'))
       and not (coalesce(p_state->'scoreMapPicks','[]'::jsonb)<>coalesce(v_old->'scoreMapPicks','[]'::jsonb)
                and coalesce(v_old->>'matchPhase','')='three_pick'
                and p_state->>'matchPhase'='three_map_active') then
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
    if v_team_count >= 3 then
      if p_state->>'matchPhase'<>'three_pick' then raise exception '三隊模式必須從房主選首圖開始'; end if;
      if coalesce(p_state->'timeTrialEnabled','false'::jsonb)='true'::jsonb then raise exception '三隊模式不適用計時挑戰賽'; end if;
      if not exists(select 1 from jsonb_array_elements(p_state->'players') e where e->>'team'='A' and coalesce((e->>'captain')::boolean,false))
        or not exists(select 1 from jsonb_array_elements(p_state->'players') e where e->>'team'='B' and coalesce((e->>'captain')::boolean,false))
        or not exists(select 1 from jsonb_array_elements(p_state->'players') e where e->>'team'='C' and coalesce((e->>'captain')::boolean,false)) then raise exception 'A、B、C 隊都必須先指定隊長'; end if;
    else
      if p_state->>'matchPhase'='time_trial' then
        if coalesce(p_state->'timeTrialEnabled','false'::jsonb)<>'true'::jsonb then raise exception '此房間未開啟計時挑戰賽'; end if;
      elsif p_state->>'matchPhase'<>'draft' then raise exception '比賽必須從開場選圖階段開始'; end if;
      if not exists(select 1 from jsonb_array_elements(p_state->'players') e where e->>'team'='A' and coalesce((e->>'captain')::boolean,false))
        or not exists(select 1 from jsonb_array_elements(p_state->'players') e where e->>'team'='B' and coalesce((e->>'captain')::boolean,false)) then raise exception 'A、B 隊都必須先指定隊長'; end if;
    end if;
  end if;

  -- 開場六步驟：A 選王圖、B 選王圖、B Ban、A Ban、B Ban、A Ban。
  if coalesce(p_state->'mapPicks','[]'::jsonb)<>coalesce(v_old->'mapPicks','[]'::jsonb) then
    v_old_count:=jsonb_array_length(coalesce(v_old->'mapPicks','[]'::jsonb));
    v_new_count:=jsonb_array_length(coalesce(p_state->'mapPicks','[]'::jsonb));
    if coalesce(v_old->>'matchPhase','draft')<>'draft' or v_new_count<>v_old_count+1 or v_old_count>=6 then raise exception '開場選圖／Ban 必須依序操作'; end if;
    select elem into v_new_pick from jsonb_array_elements(p_state->'mapPicks') with ordinality t(elem,ord) where ord=v_new_count;
    v_pick_team:=v_new_pick->>'team';v_new_map:=v_new_pick->>'map';
    if coalesce(v_old->'timeTrialEnabled','false'::jsonb)='true'::jsonb and coalesce(v_old->'timeTrial'->>'winnerTeam','') in ('A','B') then
      -- 計時挑戰房間：ABABAB（勝隊先選）
      v_expected_team:=case when v_old_count % 2 = 0 then v_old->'timeTrial'->>'winnerTeam'
                            else case when v_old->'timeTrial'->>'winnerTeam'='A' then 'B' else 'A' end end;
    else
      v_expected_team:=case v_old_count when 0 then 'A' when 1 then 'B' when 2 then 'B' when 3 then 'A' when 4 then 'B' when 5 then 'A' end;
    end if;
    v_expected_action:=case when v_old_count<2 then 'pick' else 'ban' end;
    if v_pick_team is distinct from v_expected_team or v_new_pick->>'action' is distinct from v_expected_action then raise exception '開場選圖／Ban 順序錯誤'; end if;
    if v_new_map is null or not exists(select 1 from jsonb_array_elements_text(v_old->'mapPool') as m(value) where m.value=v_new_map) then raise exception '所選地圖不在地圖清單中'; end if;
    if exists(select 1 from jsonb_array_elements(coalesce(v_old->'mapPicks','[]'::jsonb)) e where e->>'map'=v_new_map) then raise exception '地圖已被選擇或 Ban'; end if;
    select exists(select 1 from jsonb_array_elements(v_old->'players') e where e->>'id'=v_member_id and e->>'team'=v_expected_team and coalesce((e->>'captain')::boolean,false)) into v_is_captain;
    if not v_is_captain then raise exception '只有輪到的隊伍隊長可以操作開場選圖／Ban'; end if;
    -- 1.2.8 Ban 星級：每隊第一次 Ban 五星以上、第二次 Ban 五星以下（該區間無未用圖時放寬）
    if v_expected_action='ban' then
      declare v_stars integer; v_high boolean;
      begin
        v_high := v_old_count in (2,3);
        v_stars := coalesce((v_old->'mapStars'->>v_new_map)::integer,3);
        if (v_high and v_stars<5) or (not v_high and v_stars>=5) then
          if exists(select 1 from jsonb_array_elements_text(v_old->'mapPool') as m(value)
                    where not exists(select 1 from jsonb_array_elements(coalesce(v_old->'mapPicks','[]'::jsonb)) e where e->>'map'=m.value)
                      and case when v_high then coalesce((v_old->'mapStars'->>m.value)::integer,3)>=5
                               else coalesce((v_old->'mapStars'->>m.value)::integer,3)<5 end) then
            raise exception 'Ban 圖星級不符：% ', case when v_high then '這一步必須 Ban 五星以上的圖' else '這一步必須 Ban 五星以下的圖（不含五星）' end;
          end if;
        end if;
      end;
    end if;
    if v_new_count=6 then
      if p_state->>'matchPhase'<>'initial_maps' or (p_state->>'initialMapIndex')::integer<>0 or p_state->>'currentMap' is distinct from (p_state->'mapPicks'->0->>'map') then raise exception '六步驟完成後必須先開始第一張王圖'; end if;
    elsif p_state->>'matchPhase'<>'draft' then raise exception '六步驟完成前不可進入比賽地圖階段'; end if;
  end if;

  -- 三隊選圖：首圖房主選，之後由 nextPickTeam（總分第二名）隊長選，無 Ban。
  if v_team_count >= 3 and coalesce(p_state->'scoreMapPicks','[]'::jsonb)<>coalesce(v_old->'scoreMapPicks','[]'::jsonb) then
    v_old_score_count:=jsonb_array_length(coalesce(v_old->'scoreMapPicks','[]'::jsonb));
    v_new_score_count:=jsonb_array_length(coalesce(p_state->'scoreMapPicks','[]'::jsonb));
    if coalesce(v_old->>'matchPhase','')<>'three_pick' or v_new_score_count<>v_old_score_count+1 then raise exception '目前不是三隊選圖階段'; end if;
    select elem into v_new_pick from jsonb_array_elements(p_state->'scoreMapPicks') with ordinality t(elem,ord) where ord=v_new_score_count;
    v_new_map:=v_new_pick->>'map';
    if v_old_score_count=0 then
      if not coalesce(v_owner,false) then raise exception '首圖由房主選圖'; end if;
      v_expected_team:=v_member_team;
    else
      v_expected_team:=nullif(v_old->>'nextPickTeam','');
      if v_expected_team is null then raise exception '尚未決定選圖隊伍'; end if;
      if not exists(select 1 from jsonb_array_elements(v_old->'players') e where e->>'id'=v_member_id and e->>'team'=v_expected_team and coalesce((e->>'captain')::boolean,false)) then raise exception '只有總分第二名隊伍的隊長可以選圖'; end if;
    end if;
    if v_new_pick->>'action' is distinct from 'pick' then raise exception '三隊模式沒有 Ban 圖'; end if;
    if not exists(select 1 from jsonb_array_elements_text(v_old->'mapPool') as m(value) where m.value=v_new_map) then raise exception '所選地圖不在地圖清單中'; end if;
    if exists(select 1 from jsonb_array_elements(coalesce(v_old->'scoreMapPicks','[]'::jsonb)) e where e->>'map'=v_new_map) then raise exception '此地圖已選擇，不能重複'; end if;
    if p_state->>'matchPhase'<>'three_map_active' or p_state->>'currentMap' is distinct from v_new_map then raise exception '選圖完成後必須進入該地圖比賽'; end if;
  elsif coalesce(p_state->'scoreMapPicks','[]'::jsonb)<>coalesce(v_old->'scoreMapPicks','[]'::jsonb) then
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

  -- 1.2.8 計時挑戰狀態：只能在 time_trial 階段變更，跑者選定後不可換
  if coalesce(p_state->'timeTrial','null'::jsonb)<>coalesce(v_old->'timeTrial','null'::jsonb) then
    if coalesce(v_old->>'matchPhase','') not in ('waiting','time_trial') then
      raise exception '計時挑戰狀態只能在計時挑戰階段變更';
    end if;
    if coalesce(v_old->'timeTrial'->'runners'->>'A','')<>'' and coalesce(p_state->'timeTrial'->'runners'->>'A','')<>coalesce(v_old->'timeTrial'->'runners'->>'A','') then
      raise exception 'A 隊跑者已鎖定，不能更換';
    end if;
    if coalesce(v_old->'timeTrial'->'runners'->>'B','')<>'' and coalesce(p_state->'timeTrial'->'runners'->>'B','')<>coalesce(v_old->'timeTrial'->'runners'->>'B','') then
      raise exception 'B 隊跑者已鎖定，不能更換';
    end if;
  end if;

  -- 非房主只收到自己隊伍的聊天室；寫回時把另一隊原本的訊息合併回去，避免覆蓋。
  if not coalesce(v_owner,false) then
    p_state := jsonb_set(p_state,'{chat}',(
      select coalesce(jsonb_agg(x.elem order by x.ord),'[]'::jsonb)
      from jsonb_array_elements(coalesce(v_old->'chat','[]'::jsonb)) with ordinality x(elem,ord)
      where coalesce(x.elem->>'scope','team')='team' and x.elem->>'team' is distinct from v_member_team
    ) || coalesce(p_state->'chat','[]'::jsonb),true);
  end if;
  -- raceTimes 僅能由 submit_match_result 修改；一般同步保留資料庫最新值，避免舊快照覆蓋提交。
  p_state := jsonb_set(p_state,'{raceTimes}',coalesce(v_old->'raceTimes','{}'::jsonb),true);
  update public.match_rooms set state=p_state,updated_at=now() where code=upper(p_code);
  return public.matchroom_redact_state(p_state,v_member_id);
end;
$$;

-- ============================================================
-- 7. 麥克風 WebRTC signaling（polling；訊息 10 分鐘後清理）
-- ============================================================
create table if not exists public.match_voice_signals (
  id bigint generated always as identity primary key,
  room_code text not null,
  from_player text not null,
  to_player text not null,
  kind text not null check (kind in ('offer','answer','ice','bye','hello')),
  payload jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
create index if not exists match_voice_signals_room_idx
  on public.match_voice_signals(room_code, id);
alter table public.match_voice_signals enable row level security;
revoke all on public.match_voice_signals from anon, authenticated;

create or replace function public.send_voice_signal(
  p_code text, p_token text, p_to text, p_kind text, p_payload jsonb)
returns jsonb language plpgsql security definer
set search_path = public, extensions
as $$
declare v_player_id text; v_state jsonb; v_id bigint;
begin
  select player_id into v_player_id from public.match_room_members
  where room_code=upper(p_code) and token_hash=public.matchroom_token_hash(p_token);
  if v_player_id is null then raise exception '你已不在此房間'; end if;
  if p_kind not in ('offer','answer','ice','bye','hello') then raise exception '訊號種類錯誤'; end if;
  if length(coalesce(p_payload::text,'')) > 20000 then raise exception '訊號過大'; end if;
  select state into v_state from public.match_rooms where code=upper(p_code);
  if v_state is null then raise exception '房間不存在'; end if;
  if not exists(select 1 from jsonb_array_elements(coalesce(v_state->'players','[]'::jsonb)) e where e->>'id'=v_player_id) then
    raise exception '只有正式玩家可以使用麥克風';
  end if;
  if p_to <> '*' and not exists(select 1 from jsonb_array_elements(coalesce(v_state->'players','[]'::jsonb)) e where e->>'id'=p_to) then
    raise exception '對方不在此房間';
  end if;
  delete from public.match_voice_signals
   where room_code=upper(p_code) and created_at < now() - interval '10 minutes';
  insert into public.match_voice_signals(room_code,from_player,to_player,kind,payload)
  values (upper(p_code),v_player_id,p_to,p_kind,coalesce(p_payload,'{}'::jsonb))
  returning id into v_id;
  return jsonb_build_object('ok',true,'id',v_id);
end;
$$;

create or replace function public.poll_voice_signals(
  p_code text, p_token text, p_since_id bigint default 0)
returns jsonb language plpgsql security definer
set search_path = public, extensions
as $$
declare v_player_id text;
begin
  select player_id into v_player_id from public.match_room_members
  where room_code=upper(p_code) and token_hash=public.matchroom_token_hash(p_token);
  if v_player_id is null then raise exception '你已不在此房間'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id',s.id,'from',s.from_player,'to',s.to_player,
      'kind',s.kind,'payload',s.payload) order by s.id)
    from public.match_voice_signals s
    where s.room_code=upper(p_code) and s.id > coalesce(p_since_id,0)
      and (s.to_player = v_player_id or s.to_player = '*')
      and s.from_player <> v_player_id
      and s.created_at > now() - interval '10 minutes'
  ), '[]'::jsonb);
end;
$$;

revoke all on function public.send_voice_signal(text,text,text,text,jsonb) from public;
grant execute on function public.send_voice_signal(text,text,text,text,jsonb) to anon, authenticated;
revoke all on function public.poll_voice_signals(text,text,bigint) from public;
grant execute on function public.poll_voice_signals(text,text,bigint) to anon, authenticated;
