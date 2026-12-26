-- MatchRoom 1.7.0（test 先行）：用戶反饋六項
-- 1 單挑模式（普通搶七 solo_qi7 1v1 打滿7局／亞洲盃 Bo3 solo_asia_bo3 1v1 先贏2局）
-- 2 2v王圖 king2v（2v2 現行王圖流程） 3 四人積分王圖加分 points4_king（2v2，王圖勝隊+2）
-- 4 年限車分類 Y（L 系列前端併入 S 聯賽分頁） 5 賽車搜索（前端） 6 2v全速對決 speed2v（一隊一張不Ban、難圖可刷新重抽）
-- 以 migration_1.4.0 的 submit/revert/update 為底修改，可重複執行。

-- 年限車分類 Y
alter table public.official_cars drop constraint if exists official_cars_car_class_check;
alter table public.official_cars add constraint official_cars_car_class_check
  check (car_class in ('T','A','B','C','D','S','Y','M1','M2'));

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
  v_mode text; v_bonus jsonb; v_wins jsonb; v_round_winner text;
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
  v_mode := coalesce(v_state->>'matchMode','standard');
  v_bonus := coalesce(v_state->'modeBonus','{"A":0,"B":0}'::jsonb);
  v_wins := coalesce(v_state->'modeWins','{"A":0,"B":0}'::jsonb);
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
    'modeBonusBefore', v_bonus, 'modeWinsBefore', v_wins,
    'at', (extract(epoch from clock_timestamp())*1000)::bigint);
  v_history := coalesce(v_state->'roundHistory','[]'::jsonb) || jsonb_build_array(v_entry);

  -- 1.7.0 四人積分王圖加分：開場王圖回合勝隊（本回合隊分較高）+2 隊伍加分；平手不加
  -- 1.7.0 亞洲盃 Bo3：本回合隊分較高者記 1 勝；平手比本回合最快成績
  v_round_winner := null;
  if (v_last_points->>'A')::int > (v_last_points->>'B')::int then v_round_winner := 'A';
  elsif (v_last_points->>'B')::int > (v_last_points->>'A')::int then v_round_winner := 'B';
  else
    declare v_fa bigint; v_fb bigint;
    begin
      select min((v_times->>(e->>'id'))::bigint) into v_fa from jsonb_array_elements(v_scoring_players) e
        where e->>'team'='A' and (v_times->>(e->>'id'))::bigint >= 0;
      select min((v_times->>(e->>'id'))::bigint) into v_fb from jsonb_array_elements(v_scoring_players) e
        where e->>'team'='B' and (v_times->>(e->>'id'))::bigint >= 0;
      if v_fa is not null and (v_fb is null or v_fa < v_fb) then v_round_winner := 'A';
      elsif v_fb is not null and (v_fa is null or v_fb < v_fa) then v_round_winner := 'B'; end if;
    end;
  end if;
  if v_mode='points4_king' and v_phase='initial_maps' and v_round_winner is not null then
    v_bonus := jsonb_set(v_bonus, array[v_round_winner],
      to_jsonb(coalesce((v_bonus->>v_round_winner)::int,0) + 2), true);
  end if;
  if v_mode='solo_asia_bo3' and v_round_winner is not null then
    v_wins := jsonb_set(v_wins, array[v_round_winner],
      to_jsonb(coalesce((v_wins->>v_round_winner)::int,0) + 1), true);
  end if;
  v_state := jsonb_set(v_state,'{modeBonus}',v_bonus,true);
  v_state := jsonb_set(v_state,'{modeWins}',v_wins,true);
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
  v_totals := jsonb_set(v_totals,'{A}',to_jsonb((v_totals->>'A')::int + coalesce((v_bonus->>'A')::int,0)),true);
  v_totals := jsonb_set(v_totals,'{B}',to_jsonb((v_totals->>'B')::int + coalesce((v_bonus->>'B')::int,0)),true);
  if v_team_count = 3 then
    select array_agg(x order by x desc) into v_sorted_totals
    from (values ((v_totals->>'A')::int),((v_totals->>'B')::int),((v_totals->>'C')::int)) v(x);
  else
    select array_agg(x order by x desc) into v_sorted_totals
    from (values ((v_totals->>'A')::int),((v_totals->>'B')::int)) v(x);
  end if;

  if v_mode='solo_asia_bo3' then
    -- Bo3 先贏 2 局結束；打滿 3 局仍未分（平手局）最多延長到第 5 局
    if greatest(coalesce((v_wins->>'A')::int,0), coalesce((v_wins->>'B')::int,0)) >= 2
       or v_completed >= 5 then v_finish := true; end if;
  elsif v_completed >= v_total_rounds + 2 then
    v_finish := true;
  elsif v_completed = v_total_rounds
        and (v_sorted_totals[1] - v_sorted_totals[2]) > v_threshold then
    v_finish := true;
  end if;

  if v_finish then
    -- 勝隊：總分最高；同分比 bestFinish（越小越好）；仍同分 winner=null
    if v_mode='solo_asia_bo3' and coalesce((v_wins->>'A')::int,0) <> coalesce((v_wins->>'B')::int,0) then
      v_winner := case when (v_wins->>'A')::int > (v_wins->>'B')::int then 'A' else 'B' end;
    else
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
    end if;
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
  v_state := jsonb_set(v_state,'{modeBonus}',coalesce(v_entry->'modeBonusBefore','{"A":0,"B":0}'::jsonb),true);
  v_state := jsonb_set(v_state,'{modeWins}',coalesce(v_entry->'modeWinsBefore','{"A":0,"B":0}'::jsonb),true);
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


create or replace function public.update_match_room(p_code text,p_token text,p_state jsonb)
returns jsonb language plpgsql security definer
set search_path = public, extensions
as $$
declare
  v_old jsonb; v_member_id text; v_owner boolean; v_player jsonb; v_new_player jsonb;
  v_new_pick jsonb; v_pick_team text; v_is_captain boolean;
  v_old_count integer; v_new_count integer; v_expected_team text; v_expected_action text; v_new_map text;
  v_old_score_count integer; v_new_score_count integer; v_mode text; v_draft_len integer; v_a numeric:=0; v_b numeric:=0;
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
  if not (p_state ? 'matchMode') and (v_old ? 'matchMode') then
    p_state := jsonb_set(p_state,'{matchMode}',v_old->'matchMode',true);
  end if;
  -- modeBonus / modeWins 僅能由 submit/revert 修改
  p_state := jsonb_set(p_state,'{modeBonus}',coalesce(v_old->'modeBonus','{"A":0,"B":0}'::jsonb),true);
  p_state := jsonb_set(p_state,'{modeWins}',coalesce(v_old->'modeWins','{"A":0,"B":0}'::jsonb),true);
  v_mode := coalesce(v_old->>'matchMode','standard');
  v_draft_len := case when v_mode='speed2v' then 2 else 6 end;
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
  if coalesce(p_state->>'matchMode','standard') not in ('standard','solo_qi7','solo_asia_bo3','king2v','points4_king','speed2v') then
    raise exception '賽制模式錯誤';
  end if;
  if coalesce(p_state->>'matchMode','standard') <> v_mode then
    if not coalesce(v_owner,false) then raise exception '只有房主可以修改賽制模式'; end if;
    if coalesce(v_old->>'status','waiting') <> 'waiting' then raise exception '比賽開始後不能修改賽制模式'; end if;
    v_mode := coalesce(p_state->>'matchMode','standard');
    v_draft_len := case when v_mode='speed2v' then 2 else 6 end;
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
                and jsonb_array_length(coalesce(p_state->'mapPicks','[]'::jsonb))=v_draft_len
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
      declare v_need integer := case when v_mode in ('solo_qi7','solo_asia_bo3') then 1
                                     when v_mode in ('king2v','points4_king','speed2v') then 2 else 0 end;
      begin
        if v_need > 0 and ((select count(*) from jsonb_array_elements(p_state->'players') e where e->>'team'='A') <> v_need
           or (select count(*) from jsonb_array_elements(p_state->'players') e where e->>'team'='B') <> v_need) then
          raise exception '此賽制需要每隊剛好 % 人', v_need;
        end if;
      end;
    end if;
  end if;

  -- 開場六步驟：A 選王圖、B 選王圖、B Ban、A Ban、B Ban、A Ban。
  if coalesce(p_state->'mapPicks','[]'::jsonb)<>coalesce(v_old->'mapPicks','[]'::jsonb) then
    v_old_count:=jsonb_array_length(coalesce(v_old->'mapPicks','[]'::jsonb));
    v_new_count:=jsonb_array_length(coalesce(p_state->'mapPicks','[]'::jsonb));
    if coalesce(v_old->>'matchPhase','draft')<>'draft' or v_new_count<>v_old_count+1 or v_old_count>=v_draft_len then raise exception '開場選圖／Ban 必須依序操作'; end if;
    select elem into v_new_pick from jsonb_array_elements(p_state->'mapPicks') with ordinality t(elem,ord) where ord=v_new_count;
    v_pick_team:=v_new_pick->>'team';v_new_map:=v_new_pick->>'map';
    if coalesce(v_old->'timeTrialEnabled','false'::jsonb)='true'::jsonb and coalesce(v_old->'timeTrial'->>'winnerTeam','') in ('A','B') then
      -- 計時挑戰房間：ABABAB（勝隊先選）
      v_expected_team:=case when v_old_count % 2 = 0 then v_old->'timeTrial'->>'winnerTeam'
                            else case when v_old->'timeTrial'->>'winnerTeam'='A' then 'B' else 'A' end end;
    elsif v_mode='speed2v' then
      v_expected_team:=case v_old_count when 0 then 'A' when 1 then 'B' end;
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
    if v_new_count=v_draft_len then
      if p_state->>'matchPhase'<>'initial_maps' or (p_state->>'initialMapIndex')::integer<>0 or p_state->>'currentMap' is distinct from (p_state->'mapPicks'->0->>'map') then raise exception '六步驟完成後必須先開始第一張王圖'; end if;
    elsif p_state->>'matchPhase'<>'draft' then raise exception '開場選圖完成前不可進入比賽地圖階段'; end if;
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
    if jsonb_array_length(coalesce(v_old->'mapPicks','[]'::jsonb))<>v_draft_len or coalesce(v_old->>'initialMapIndex','0')::integer<>1 then raise exception '必須先完成兩張開場王圖'; end if;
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


create or replace function public.admin_upsert_car(
  p_id uuid, p_name text, p_car_class text, p_enabled boolean, p_sort_order integer)
returns jsonb language plpgsql security definer
set search_path = public
as $$
declare
  v_actor text := public.matchroom_require_admin();
  v_name text := trim(coalesce(p_name,''));
  v_id uuid;
begin
  if v_name = '' or length(v_name) > 60 then
    raise exception '車名不可空白且最多 60 個字';
  end if;
  if p_car_class not in ('T','A','B','C','D','S','Y','M1','M2') then
    raise exception '車輛分類錯誤';
  end if;
  begin
    if p_id is null then
      insert into public.official_cars(name, car_class, enabled, sort_order)
      values (v_name, p_car_class, coalesce(p_enabled, true), coalesce(p_sort_order, 0))
      returning id into v_id;
    else
      update public.official_cars
      set name = v_name, car_class = p_car_class,
          enabled = coalesce(p_enabled, enabled),
          sort_order = coalesce(p_sort_order, sort_order),
          updated_at = now()
      where id = p_id
      returning id into v_id;
      if v_id is null then raise exception '找不到這輛車'; end if;
    end if;
  exception when unique_violation then
    raise exception '同分類已有同名車輛：%', v_name;
  end;
  perform public.matchroom_audit(v_actor,
    case when p_id is null then 'create_car' else 'update_car' end,
    jsonb_build_object('id', v_id, 'name', v_name, 'car_class', p_car_class,
                       'enabled', coalesce(p_enabled, true), 'sort_order', p_sort_order));
  return (select jsonb_build_object(
            'id', c.id, 'name', c.name, 'car_class', c.car_class,
            'enabled', c.enabled, 'sort_order', c.sort_order)
          from public.official_cars c where c.id = v_id);
end;
$$;


create or replace function public.get_official_cars()
returns jsonb language plpgsql security definer
set search_path = public
as $$
begin
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', c.id, 'name', c.name, 'car_class', c.car_class,
             'sort_order', c.sort_order)
           order by case c.car_class
                      when 'T' then 0 when 'A' then 1 when 'B' then 2
                      when 'C' then 3 when 'D' then 4 when 'S' then 5
                      when 'Y' then 6 when 'M2' then 7 when 'M1' then 8 else 9 end,
                    c.sort_order, c.name)
    from public.official_cars c where c.enabled), '[]'::jsonb);
end;
$$;

-- ============================================================

revoke all on function public.submit_match_result(text,text,bigint) from public;
grant execute on function public.submit_match_result(text,text,bigint) to anon, authenticated;
revoke all on function public.revert_last_round(text,text) from public;
grant execute on function public.revert_last_round(text,text) to anon, authenticated;
revoke all on function public.update_match_room(text,text,jsonb) from public;
grant execute on function public.update_match_room(text,text,jsonb) to anon, authenticated;
