-- MatchRoom 1.7.0（test 先行）：用戶反饋，賽制只新增兩個
-- 1 單挑 solo（首圖11城可改、贏+1、積分少選圖、先到目標分預設7）
-- 2 亞洲盃 asia（四人混戰9局、各自王圖第一12分→淘汰最低→2,3搶七→勝者vs第1 Bo3搶五）
--    四人積分王圖加分包含在亞洲盃內；沒有 2v 王圖模式。
-- 3 全速對決不是獨立模式，是一般搶七加賽的選圖方式：進加賽打前一隊選一張、
--    只有困難圖（五星以上）、難圖可刷新，兩隊各一張依序跑完結束（overtime_pick）。
-- 4 年限車分類 Y（L 系列前端併入 S 聯賽分頁） 5 賽車搜索（前端）
-- 以 migration_1.4.0 的 submit/revert/update 為底修改，可重複執行。

-- 年限車分類 Y（12 台依使用者名單）
alter table public.official_cars drop constraint if exists official_cars_car_class_check;
alter table public.official_cars add constraint official_cars_car_class_check
  check (car_class in ('T','A','B','C','D','S','Y','M1','M2'));
update public.official_cars set car_class='Y'
 where name like '%浴火嘯天%' or name like '%天蓬%' or name like '%神風玉堂%' or name like '%御炎神兵%'
    or name like '%奔雷聖衛%' or name like '%裂地玄甲%' or name like '%星海幻翼%' or name like '%炎君%'
    or name like '%蒼瑞%' or name like '%玄月%' or name like '%幻金龍影%' or name like '%燼蛇%';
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
  v_mode text; v_bonus jsonb; v_wins jsonb; v_round_winner text; v_ms_state jsonb; v_active jsonb; v_winner_id text; v_target int;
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
  v_ms_state := coalesce(v_state->'modeState','{}'::jsonb);
  v_total_rounds := greatest(1, least(15, coalesce((v_state->>'totalRounds')::int,7)));
  if coalesce(v_state->>'status','waiting') <> 'active' then
    raise exception '目前沒有進行中的比賽';
  end if;
  v_phase := coalesce(v_state->>'matchPhase','');
  if v_phase not in ('initial_maps','score_map_active','three_map_active','asia_map_active') then
    raise exception '目前不是可提交成績的比賽階段';
  end if;
  v_players := coalesce(v_state->'players','[]'::jsonb);
  v_all_players := v_players || coalesce(v_state->'departedPlayers','[]'::jsonb);
  if not exists(select 1 from jsonb_array_elements(v_players) e where e->>'id'=v_player_id) then
    raise exception '找不到你的玩家資料';
  end if;
  v_times := coalesce(v_state->'raceTimes','{}'::jsonb);
  v_times := jsonb_set(v_times, array[v_player_id], to_jsonb(p_time_ms), true);
  v_active := case when v_mode='asia' and jsonb_typeof(v_ms_state->'activeIds')='array' and jsonb_array_length(v_ms_state->'activeIds')>0
    then v_ms_state->'activeIds' else (select coalesce(jsonb_agg(e->>'id'),'[]'::jsonb) from jsonb_array_elements(v_players) e) end;
  select count(*) into v_count from jsonb_array_elements_text(v_active);
  select count(*) into v_submitted from jsonb_array_elements_text(v_active) e where v_times ? e;
  if v_submitted < v_count then
    v_state := jsonb_set(v_state,'{raceTimes}',v_times,true);
    v_state := jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
    update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
    return public.matchroom_redact_state(v_state,v_player_id);
  end if;

  v_scoring_players := coalesce((select jsonb_agg(elem) from jsonb_array_elements(v_players) elem
    where v_active ? (elem->>'id')), '[]'::jsonb);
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
    if v_ms < 0 or v_best is null or v_mode='solo' or (v_mode='asia' and coalesce(v_ms_state->>'stage','ffa') <> 'ffa') then v_points := 0;
    elsif v_ms = v_best then v_points := case when v_mode='asia' and coalesce(v_ms_state->>'stage','')='ffa' and (v_ms_state->'kingPicks'->>v_id) is not null and (v_ms_state->'kingPicks'->>v_id)=(v_state->>'currentMap') then 12 else 11 end;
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
    'modeBonusBefore', v_bonus, 'modeWinsBefore', v_wins, 'modeStateBefore', v_ms_state,
    'at', (extract(epoch from clock_timestamp())*1000)::bigint);
  v_history := coalesce(v_state->'roundHistory','[]'::jsonb) || jsonb_build_array(v_entry);

  -- 本回合勝隊（隊分較高，平手比本回合最快成績）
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
  -- ===== 單挑 / 亞洲盃專屬流程 =====
  if v_mode in ('solo','asia') then
    -- 本局贏家（最快且唯一）
    select e->>'id' into v_winner_id from jsonb_array_elements(v_scoring_players) e
      where (v_times->>(e->>'id'))::bigint = v_best;
    if (select count(*) from jsonb_array_elements(v_scoring_players) e where (v_times->>(e->>'id'))::bigint = v_best) <> 1 then
      v_winner_id := null;
    end if;
    if v_mode='solo' then
      if v_winner_id is not null then
        select e->>'team' into v_round_winner from jsonb_array_elements(v_players) e where e->>'id'=v_winner_id;
        v_wins := jsonb_set(v_wins, array[v_round_winner], to_jsonb(coalesce((v_wins->>v_round_winner)::int,0)+1), true);
        for v_player in select value from jsonb_array_elements(v_players) loop
          v_scores := jsonb_set(v_scores, array[v_player->>'id'], to_jsonb(coalesce((v_wins->>(v_player->>'team'))::int,0)), true);
        end loop;
      end if;
      v_target := greatest(1, least(15, coalesce((v_ms_state->>'target')::int,7)));
      v_state := jsonb_set(v_state,'{modeWins}',v_wins,true);
      v_state := jsonb_set(v_state,'{scores}',v_scores,true);
      if greatest(coalesce((v_wins->>'A')::int,0),coalesce((v_wins->>'B')::int,0)) >= v_target then
        v_winner := case when (v_wins->>'A')::int >= v_target then 'A' else 'B' end;
        v_state := jsonb_set(v_state,'{status}','"finished"'::jsonb,true);
        v_state := jsonb_set(v_state,'{matchPhase}','"finished"'::jsonb,true);
        v_state := jsonb_set(v_state,'{winner}',to_jsonb(v_winner),true);
      else
        v_state := jsonb_set(v_state,'{matchPhase}','"score_pick"'::jsonb,true);
        v_state := jsonb_set(v_state,'{currentMap}','null'::jsonb,true);
        -- 積分少選圖；平分由追平的人（本局贏家）選
        v_state := jsonb_set(v_state,'{tiePickTeam}', to_jsonb(case
          when coalesce((v_wins->>'A')::int,0) < coalesce((v_wins->>'B')::int,0) then 'A'
          when coalesce((v_wins->>'B')::int,0) < coalesce((v_wins->>'A')::int,0) then 'B'
          else coalesce(v_round_winner,'A') end), true);
      end if;
      v_state := jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
      update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
      return public.matchroom_redact_state(v_state,v_player_id);
    end if;
    -- 亞洲盃
    declare
      v_stage text := coalesce(v_ms_state->>'stage','ffa');
      v_ranked text[]; v_picker text; v_next_map text; v_duel_wins jsonb; v_set_wins jsonb;
      v_a_id text; v_b_id text; v_wa int; v_wb int; v_set_no int; v_ties jsonb; v_pair jsonb;
    begin
      if v_stage='ffa' then
        if v_completed < 5 then
          v_next_map := v_ms_state->'kingQueue'->(v_completed-1)->>'map';
          v_state := jsonb_set(v_state,'{matchPhase}','"asia_map_active"'::jsonb,true);
          v_state := jsonb_set(v_state,'{currentMap}',to_jsonb(v_next_map),true);
          v_ms_state := jsonb_set(v_ms_state,'{stageLabel}',to_jsonb('四人混戰第'||v_round||'局（王圖）'),true);
        elsif v_completed < 9 then
          -- 第二名選圖；平分由追平者（本局得分最高者）選
          select e->>'id' into v_picker from jsonb_array_elements(v_players) e
            order by coalesce((v_scores->>(e->>'id'))::int,0) desc,
                     coalesce((v_points_map->>(e->>'id'))::int,0) desc limit 1 offset 1;
          v_ms_state := jsonb_set(v_ms_state,'{pickerId}',to_jsonb(v_picker),true);
          v_ms_state := jsonb_set(v_ms_state,'{stageLabel}',to_jsonb('四人混戰第'||v_round||'局選圖'),true);
          v_state := jsonb_set(v_state,'{matchPhase}','"asia_pick"'::jsonb,true);
          v_state := jsonb_set(v_state,'{currentMap}','null'::jsonb,true);
        else
          -- 9局結束：排名與邊界平分決一死戰
          select array_agg(e->>'id' order by coalesce((v_scores->>(e->>'id'))::int,0) desc) into v_ranked
            from jsonb_array_elements(v_players) e;
          v_ms_state := jsonb_set(v_ms_state,'{ranked}',to_jsonb(v_ranked),true);
          v_ties := '[]'::jsonb;
          for i in 1..3 loop
            if coalesce((v_scores->>v_ranked[i])::int,0) = coalesce((v_scores->>v_ranked[i+1])::int,0) then
              v_ties := v_ties || jsonb_build_array(jsonb_build_array(v_ranked[i],v_ranked[i+1]));
            end if;
          end loop;
          if jsonb_array_length(v_ties) > 0 then
            v_pair := v_ties->0;
            v_ms_state := jsonb_set(v_ms_state,'{stage}','"deathmatch"'::jsonb,true);
            v_ms_state := jsonb_set(v_ms_state,'{tieQueue}',v_ties,true);
            v_ms_state := jsonb_set(v_ms_state,'{activeIds}',v_pair,true);
            v_ms_state := jsonb_set(v_ms_state,'{stageLabel}','"平分決一死戰（混戰首圖）"'::jsonb,true);
            v_state := jsonb_set(v_state,'{matchPhase}','"asia_map_active"'::jsonb,true);
            v_state := jsonb_set(v_state,'{currentMap}',to_jsonb(v_ms_state->>'firstMap'),true);
          else
            v_ms_state := jsonb_set(v_ms_state,'{stage}','"duel23"'::jsonb,true);
            v_ms_state := jsonb_set(v_ms_state,'{stageLabel}','"2、3名搶七"'::jsonb,true);
            v_ms_state := jsonb_set(v_ms_state,'{activeIds}',jsonb_build_array(v_ranked[2],v_ranked[3]),true);
            v_ms_state := jsonb_set(v_ms_state,'{duelWins}','{}'::jsonb,true);
            v_ms_state := jsonb_set(v_ms_state,'{duelUsed}','[]'::jsonb,true);
            v_state := jsonb_set(v_state,'{matchPhase}','"asia_map_active"'::jsonb,true);
            v_state := jsonb_set(v_state,'{currentMap}',to_jsonb(case when (v_state->'mapPool') ? '11城' then '11城' else v_ms_state->>'firstMap' end),true);
          end if;
        end if;
      elsif v_stage='deathmatch' then
        -- 贏家排名加權，處理下一組平分或進搶七
        if v_winner_id is not null then
          v_ms_state := jsonb_set(v_ms_state,'{rankBoost}', jsonb_set(coalesce(v_ms_state->'rankBoost','{}'::jsonb), array[v_winner_id], '1'::jsonb, true), true);
        end if;
        v_ties := coalesce(v_ms_state->'tieQueue','[]'::jsonb);
        if jsonb_array_length(v_ties) > 1 then
          v_ties := v_ties - 0; v_pair := v_ties->0;
          v_ms_state := jsonb_set(v_ms_state,'{tieQueue}',v_ties,true);
          v_ms_state := jsonb_set(v_ms_state,'{activeIds}',v_pair,true);
          v_state := jsonb_set(v_state,'{matchPhase}','"asia_map_active"'::jsonb,true);
          v_state := jsonb_set(v_state,'{currentMap}',to_jsonb(v_ms_state->>'firstMap'),true);
        else
          select array_agg(e->>'id' order by coalesce((v_scores->>(e->>'id'))::int,0) desc,
                   coalesce((v_ms_state->'rankBoost'->>(e->>'id'))::int,0) desc) into v_ranked
            from jsonb_array_elements(v_players) e;
          v_ms_state := jsonb_set(v_ms_state,'{ranked}',to_jsonb(v_ranked),true);
          v_ms_state := jsonb_set(v_ms_state,'{stage}','"duel23"'::jsonb,true);
          v_ms_state := jsonb_set(v_ms_state,'{stageLabel}','"2、3名搶七"'::jsonb,true);
          v_ms_state := jsonb_set(v_ms_state,'{activeIds}',jsonb_build_array(v_ranked[2],v_ranked[3]),true);
          v_ms_state := jsonb_set(v_ms_state,'{duelWins}','{}'::jsonb,true);
          v_ms_state := jsonb_set(v_ms_state,'{duelUsed}','[]'::jsonb,true);
          v_state := jsonb_set(v_state,'{matchPhase}','"asia_map_active"'::jsonb,true);
          v_state := jsonb_set(v_state,'{currentMap}',to_jsonb(case when (v_state->'mapPool') ? '11城' then '11城' else v_ms_state->>'firstMap' end),true);
        end if;
      elsif v_stage in ('duel23','bo3') then
        v_duel_wins := coalesce(v_ms_state->'duelWins','{}'::jsonb);
        if v_winner_id is not null then
          v_duel_wins := jsonb_set(v_duel_wins, array[v_winner_id], to_jsonb(coalesce((v_duel_wins->>v_winner_id)::int,0)+1), true);
        end if;
        v_ms_state := jsonb_set(v_ms_state,'{duelWins}',v_duel_wins,true);
        v_a_id := v_ms_state->'activeIds'->>0; v_b_id := v_ms_state->'activeIds'->>1;
        v_wa := coalesce((v_duel_wins->>v_a_id)::int,0); v_wb := coalesce((v_duel_wins->>v_b_id)::int,0);
        v_set_no := coalesce((v_ms_state->>'setNumber')::int,1);
        v_target := case when v_stage='duel23' then 7 else 5 end;
        -- 第三局 4:4 加賽：需領先2分，最多15局（8:7）
        if (v_stage='duel23' and greatest(v_wa,v_wb) >= 7)
           or (v_stage='bo3' and v_set_no < 3 and greatest(v_wa,v_wb) >= 5)
           or (v_stage='bo3' and v_set_no = 3 and ((greatest(v_wa,v_wb) >= 5 and abs(v_wa-v_wb) >= 2 and least(v_wa,v_wb) >= 4) or (greatest(v_wa,v_wb) >= 5 and least(v_wa,v_wb) < 4) or greatest(v_wa,v_wb) >= 8)) then
          v_winner_id := case when v_wa > v_wb then v_a_id else v_b_id end;
          if v_stage='duel23' then
            v_ranked := array(select jsonb_array_elements_text(v_ms_state->'ranked'));
            v_ms_state := jsonb_set(v_ms_state,'{stage}','"bo3"'::jsonb,true);
            v_ms_state := jsonb_set(v_ms_state,'{stageLabel}','"冠軍戰 Bo3 搶五（第1局）"'::jsonb,true);
            v_ms_state := jsonb_set(v_ms_state,'{activeIds}',jsonb_build_array(v_ranked[1],v_winner_id),true);
            v_ms_state := jsonb_set(v_ms_state,'{duelWins}','{}'::jsonb,true);
            v_ms_state := jsonb_set(v_ms_state,'{setWins}','{}'::jsonb,true);
            v_ms_state := jsonb_set(v_ms_state,'{setNumber}','1'::jsonb,true);
            v_ms_state := jsonb_set(v_ms_state,'{duelUsed}','[]'::jsonb,true);
            v_state := jsonb_set(v_state,'{matchPhase}','"asia_map_active"'::jsonb,true);
            v_state := jsonb_set(v_state,'{currentMap}',to_jsonb(case when (v_state->'mapPool') ? '11城' then '11城' else v_ms_state->>'firstMap' end),true);
          else
            v_set_wins := coalesce(v_ms_state->'setWins','{}'::jsonb);
            v_set_wins := jsonb_set(v_set_wins, array[v_winner_id], to_jsonb(coalesce((v_set_wins->>v_winner_id)::int,0)+1), true);
            v_ms_state := jsonb_set(v_ms_state,'{setWins}',v_set_wins,true);
            if coalesce((v_set_wins->>v_winner_id)::int,0) >= 2 then
              v_ms_state := jsonb_set(v_ms_state,'{stage}','"champion"'::jsonb,true);
              v_ms_state := jsonb_set(v_ms_state,'{championId}',to_jsonb(v_winner_id),true);
              v_ms_state := jsonb_set(v_ms_state,'{stageLabel}',to_jsonb('亞洲盃冠軍：'||coalesce((select e->>'name' from jsonb_array_elements(v_players) e where e->>'id'=v_winner_id),'')),true);
              v_state := jsonb_set(v_state,'{status}','"finished"'::jsonb,true);
              v_state := jsonb_set(v_state,'{matchPhase}','"finished"'::jsonb,true);
              v_state := jsonb_set(v_state,'{winner}','null'::jsonb,true);
            else
              v_ms_state := jsonb_set(v_ms_state,'{setNumber}',to_jsonb(v_set_no+1),true);
              v_ms_state := jsonb_set(v_ms_state,'{duelWins}','{}'::jsonb,true);
              v_ms_state := jsonb_set(v_ms_state,'{duelUsed}','[]'::jsonb,true);
              v_ms_state := jsonb_set(v_ms_state,'{stageLabel}',to_jsonb('冠軍戰 Bo3 搶五（第'||(v_set_no+1)||'局）'),true);
              v_state := jsonb_set(v_state,'{matchPhase}','"asia_map_active"'::jsonb,true);
              v_state := jsonb_set(v_state,'{currentMap}',to_jsonb(case when (v_state->'mapPool') ? '11城' then '11城' else v_ms_state->>'firstMap' end),true);
            end if;
          end if;
        else
          -- 積分少選圖，平分追平者選
          v_picker := case when v_wa < v_wb then v_a_id when v_wb < v_wa then v_b_id else coalesce(v_winner_id,v_a_id) end;
          v_ms_state := jsonb_set(v_ms_state,'{pickerId}',to_jsonb(v_picker),true);
          v_state := jsonb_set(v_state,'{matchPhase}','"asia_pick"'::jsonb,true);
          v_state := jsonb_set(v_state,'{currentMap}','null'::jsonb,true);
        end if;
      end if;
      v_state := jsonb_set(v_state,'{modeState}',v_ms_state,true);
      v_state := jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
      update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
      return public.matchroom_redact_state(v_state,v_player_id);
    end;
  end if;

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
  elsif v_completed = v_total_rounds then
    -- 搶七加賽改打全速對決：打前一隊選一張困難圖，兩隊各一張
    v_state := jsonb_set(v_state,'{matchPhase}','"overtime_pick"'::jsonb,true);
    v_state := jsonb_set(v_state,'{currentMap}','null'::jsonb,true);
  elsif v_completed = v_total_rounds + 1
        and (select count(*) from jsonb_array_elements(coalesce(v_state->'scoreMapPicks','[]'::jsonb)) e
             where coalesce((e->>'overtime')::boolean,false)) >= 2 then
    -- 全速對決第一張跑完，直接跑 B 隊選的第二張，不再落後方選圖
    v_state := jsonb_set(v_state,'{matchPhase}','"score_map_active"'::jsonb,true);
    v_state := jsonb_set(v_state,'{currentMap}',to_jsonb((
      select e->>'map' from jsonb_array_elements(coalesce(v_state->'scoreMapPicks','[]'::jsonb)) e
      where coalesce((e->>'overtime')::boolean,false) order by (e->>'round')::int desc limit 1)),true);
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
  v_state := jsonb_set(v_state,'{modeState}',coalesce(v_entry->'modeStateBefore','null'::jsonb),true);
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
  if not (p_state ? 'modeState') and (v_old ? 'modeState') then
    p_state := jsonb_set(p_state,'{modeState}',v_old->'modeState',true);
  end if;
  v_mode := coalesce(v_old->>'matchMode','standard');
  v_draft_len := 6;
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
  if coalesce(p_state->>'matchMode','standard') not in ('standard','solo','asia') then
    raise exception '賽制模式錯誤';
  end if;
  if coalesce(p_state->>'matchMode','standard') <> v_mode then
    if not coalesce(v_owner,false) then raise exception '只有房主可以修改賽制模式'; end if;
    if coalesce(v_old->>'status','waiting') <> 'waiting' then raise exception '比賽開始後不能修改賽制模式'; end if;
    v_mode := coalesce(p_state->>'matchMode','standard');
    v_draft_len := 6;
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
                and p_state->>'matchPhase'='three_map_active')
       and not (v_mode='asia' and coalesce(v_old->>'matchPhase','') in ('asia_king_pick','asia_pick')
                and p_state->>'matchPhase' in ('asia_king_pick','asia_map_active'))
       and not (coalesce(v_old->>'matchPhase','')='overtime_pick'
                and p_state->>'matchPhase' in ('overtime_pick','score_map_active')
                and coalesce(p_state->'scoreMapPicks','[]'::jsonb)<>coalesce(v_old->'scoreMapPicks','[]'::jsonb)) then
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
    elsif v_mode='asia' then
      if p_state->>'matchPhase'<>'asia_king_pick' then raise exception '亞洲盃必須從選王圖開始'; end if;
      if jsonb_array_length(coalesce(p_state->'players','[]'::jsonb)) <> 4 then raise exception '亞洲盃需要剛好 4 位玩家'; end if;
      if coalesce(p_state->>'officialPool','') <> 'league' then raise exception '亞洲盃地圖都只有聯賽圖'; end if;
    else
      if p_state->>'matchPhase'='time_trial' then
        if coalesce(p_state->'timeTrialEnabled','false'::jsonb)<>'true'::jsonb then raise exception '此房間未開啟計時挑戰賽'; end if;
      elsif v_mode='solo' then
        if p_state->>'matchPhase'<>'score_map_active' then raise exception '單挑必須從首圖開始'; end if;
      elsif p_state->>'matchPhase'<>'draft' then raise exception '比賽必須從開場選圖階段開始'; end if;
      if not exists(select 1 from jsonb_array_elements(p_state->'players') e where e->>'team'='A' and coalesce((e->>'captain')::boolean,false))
        or not exists(select 1 from jsonb_array_elements(p_state->'players') e where e->>'team'='B' and coalesce((e->>'captain')::boolean,false)) then raise exception 'A、B 隊都必須先指定隊長'; end if;
      declare v_need integer := case when v_mode='solo' then 1 else 0 end;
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
  elsif coalesce(v_old->>'matchPhase','')='overtime_pick'
        and coalesce(p_state->'scoreMapPicks','[]'::jsonb)<>coalesce(v_old->'scoreMapPicks','[]'::jsonb) then
    -- 全速對決加賽選圖：A 隊先選一張、B 隊再選一張，只有困難圖（未用難圖用完才放寬）
    v_old_score_count:=jsonb_array_length(coalesce(v_old->'scoreMapPicks','[]'::jsonb));
    v_new_score_count:=jsonb_array_length(coalesce(p_state->'scoreMapPicks','[]'::jsonb));
    if v_new_score_count<>v_old_score_count+1 then raise exception '全速對決選圖必須依序操作'; end if;
    select count(*) into v_old_count from jsonb_array_elements(coalesce(v_old->'scoreMapPicks','[]'::jsonb)) e
      where coalesce((e->>'overtime')::boolean,false);
    if v_old_count >= 2 then raise exception '全速對決兩隊都已選圖'; end if;
    v_expected_team:=case when v_old_count=0 then 'A' else 'B' end;
    select elem into v_new_pick from jsonb_array_elements(p_state->'scoreMapPicks') with ordinality t(elem,ord) where ord=v_new_score_count;
    v_new_map:=v_new_pick->>'map';
    if v_new_pick->>'team' is distinct from v_expected_team or v_new_pick->>'action' is distinct from 'pick'
       or not coalesce((v_new_pick->>'overtime')::boolean,false) then
      raise exception '全速對決必須由 % 隊選圖', v_expected_team; end if;
    if not exists(select 1 from jsonb_array_elements(v_old->'players') e where e->>'id'=v_member_id and e->>'team'=v_expected_team and coalesce((e->>'captain')::boolean,false)) then raise exception '只有 % 隊隊長可以選全速對決加賽圖', v_expected_team; end if;
    if not exists(select 1 from jsonb_array_elements_text(v_old->'mapPool') as m(value) where m.value=v_new_map) then raise exception '所選地圖不在地圖清單中'; end if;
    if exists(select 1 from jsonb_array_elements(coalesce(v_old->'mapPicks','[]'::jsonb)) e where e->>'map'=v_new_map)
      or exists(select 1 from jsonb_array_elements(coalesce(v_old->'scoreMapPicks','[]'::jsonb)) e where e->>'map'=v_new_map) then raise exception '此地圖已選擇或 Ban，不能重複'; end if;
    if coalesce((v_old->'mapStars'->>v_new_map)::integer,3) < 5
       and exists(select 1 from jsonb_array_elements_text(v_old->'mapPool') as m(value)
                  where coalesce((v_old->'mapStars'->>m.value)::integer,3) >= 5
                    and not exists(select 1 from jsonb_array_elements(coalesce(v_old->'mapPicks','[]'::jsonb)) e where e->>'map'=m.value)
                    and not exists(select 1 from jsonb_array_elements(coalesce(v_old->'scoreMapPicks','[]'::jsonb)) e where e->>'map'=m.value)) then
      raise exception '全速對決只有困難圖（五星以上）'; end if;
    if v_old_count=0 then
      if p_state->>'matchPhase'<>'overtime_pick' or coalesce(p_state->>'currentMap','')<>'' then raise exception 'A 隊選完後等待 B 隊選圖'; end if;
    else
      if p_state->>'matchPhase'<>'score_map_active'
         or p_state->>'currentMap' is distinct from (
           select e->>'map' from jsonb_array_elements(coalesce(v_old->'scoreMapPicks','[]'::jsonb)) e
           where coalesce((e->>'overtime')::boolean,false) limit 1) then
        raise exception '兩隊選完後先跑 A 隊選的全速對決圖'; end if;
    end if;
  elsif coalesce(p_state->'scoreMapPicks','[]'::jsonb)<>coalesce(v_old->'scoreMapPicks','[]'::jsonb) then
    v_old_score_count:=jsonb_array_length(coalesce(v_old->'scoreMapPicks','[]'::jsonb));
    v_new_score_count:=jsonb_array_length(coalesce(p_state->'scoreMapPicks','[]'::jsonb));
    if coalesce(v_old->>'matchPhase','')<>'score_pick' or v_new_score_count<>v_old_score_count+1 then raise exception '目前不是落後方選圖階段'; end if;
    if v_mode <> 'solo' and (jsonb_array_length(coalesce(v_old->'mapPicks','[]'::jsonb))<>v_draft_len or coalesce(v_old->>'initialMapIndex','0')::integer<>1) then raise exception '必須先完成兩張開場王圖'; end if;
    for v_player in select * from jsonb_array_elements(coalesce(v_old->'players','[]'::jsonb)) loop
      if v_player->>'team'='A' then v_a:=v_a+coalesce((v_old->'scores'->>(v_player->>'id'))::numeric,0); elsif v_player->>'team'='B' then v_b:=v_b+coalesce((v_old->'scores'->>(v_player->>'id'))::numeric,0); end if;
    end loop;
    if v_mode='solo' and nullif(v_old->>'tiePickTeam','') is not null then v_expected_team:=v_old->>'tiePickTeam';
    elsif v_a<>v_b then v_expected_team:=case when v_a<v_b then 'A' else 'B' end;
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

  -- 亞洲盃選王圖／選圖驗證
  if v_mode='asia' and coalesce(p_state->'modeState','null'::jsonb)<>coalesce(v_old->'modeState','null'::jsonb) then
    if coalesce(v_old->>'matchPhase','')='asia_king_pick' then
      if coalesce(v_old->'modeState'->'kingPicks'->>v_member_id,'')<>'' then raise exception '你已選過王圖'; end if;
      if coalesce(p_state->'modeState'->'kingPicks'->>v_member_id,'')='' then raise exception '只能選自己的王圖'; end if;
      if exists(select 1 from jsonb_each_text(coalesce(v_old->'modeState'->'kingPicks','{}'::jsonb)) k
                where k.value = p_state->'modeState'->'kingPicks'->>v_member_id) then raise exception '王圖已被選走'; end if;
      if not exists(select 1 from jsonb_array_elements_text(v_old->'mapPool') as m(value)
                    where m.value = p_state->'modeState'->'kingPicks'->>v_member_id) then raise exception '王圖必須是聯賽圖'; end if;
    elsif coalesce(v_old->>'matchPhase','')='asia_pick' then
      if v_member_id is distinct from (v_old->'modeState'->>'pickerId') then raise exception '目前不是你選圖'; end if;
      if p_state->>'matchPhase'<>'asia_map_active' then raise exception '選圖完成後必須進入該地圖比賽'; end if;
      if not exists(select 1 from jsonb_array_elements_text(v_old->'mapPool') as m(value) where m.value=p_state->>'currentMap') then raise exception '所選地圖不在聯賽圖池中'; end if;
    elsif coalesce(v_old->>'status','waiting')='waiting' then
      if not coalesce(v_owner,false) then raise exception '只有房主可以設定亞洲盃'; end if;
    else
      -- 比賽中 modeState 僅能由 submit 修改；一般同步還原舊值
      p_state := jsonb_set(p_state,'{modeState}',coalesce(v_old->'modeState','null'::jsonb),true);
    end if;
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

-- AI 自定義賽制（start/submit template 支援 type=ai）
-- 1.5.0 賽制模板：轉盤滴血賽
-- start_template_match：房主開始模板賽（隨機地圖、初始化血量）
-- submit_template_result：全員提交後抽名次扣血、禁車、出局、下一局隨機地圖
create or replace function public.start_template_match(p_code text,p_token text)
returns jsonb language plpgsql security definer set search_path=public,extensions as $$
declare v_id text; v_owner boolean; v_state jsonb; v_tpl jsonb; v_hp int; v_map text; v_wheel jsonb;
begin
  select player_id,is_owner into v_id,v_owner from public.match_room_members
   where room_code=upper(p_code) and token_hash=public.matchroom_token_hash(p_token);
  if v_id is null then raise exception '你已不在此房間'; end if;
  if not coalesce(v_owner,false) then raise exception '只有房主可以開始比賽'; end if;
  select state into v_state from public.match_rooms where code=upper(p_code) for update;
  if v_state is null then raise exception '房間不存在'; end if;
  v_tpl:=v_state->'templateMode';
  if v_tpl is null or coalesce(v_tpl->>'type','') not in ('wheel','ai') then raise exception '此房間不是賽制模板'; end if;
  if coalesce(v_state->>'status','waiting')<>'waiting' then raise exception '比賽已開始'; end if;
  if jsonb_array_length(coalesce(v_state->'players','[]'::jsonb))<2 then raise exception '至少需要 2 位玩家'; end if;
  v_hp:=greatest(1,least(999,coalesce((v_tpl->>'hp')::int,20)));
  select m into v_map from jsonb_array_elements_text(coalesce(v_state->'mapPool','[]'::jsonb)) m order by random() limit 1;
  if v_map is null then raise exception '地圖清單是空的'; end if;
  select jsonb_object_agg(e->>'id',v_hp) into v_wheel from jsonb_array_elements(v_state->'players') e;
  v_state:=jsonb_set(v_state,'{status}','"active"'::jsonb,true);
  v_state:=jsonb_set(v_state,'{matchPhase}','"template_active"'::jsonb,true);
  v_state:=jsonb_set(v_state,'{round}','1'::jsonb,true);
  v_state:=jsonb_set(v_state,'{currentMap}',to_jsonb(v_map),true);
  v_state:=jsonb_set(v_state,'{raceTimes}','{}'::jsonb,true);
  v_state:=jsonb_set(v_state,'{wheelState}',jsonb_build_object('hp',v_wheel,'banPlayerId',null,'lastDraw',null,'log','[]'::jsonb),true);
  v_state:=jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
  update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
  return public.matchroom_redact_state(v_state,v_id);
end; $$;

create or replace function public.submit_template_result(p_code text,p_token text,p_time_ms bigint)
returns jsonb language plpgsql security definer set search_path=public,extensions as $$
declare v_id text; v_state jsonb; v_tpl jsonb; v_wheel jsonb; v_hp jsonb; v_times jsonb;
  v_alive text[]; v_ranked text[]; v_first text; v_draw_rank int; v_victim text;
  v_stars int; v_map text; v_next_map text; v_log jsonb; v_entry jsonb; v_alive_after int; v_winner text;
begin
  if p_time_ms is null or p_time_ms<-1 or p_time_ms>5999999 then raise exception '成績時間無效'; end if;
  select player_id into v_id from public.match_room_members
   where room_code=upper(p_code) and token_hash=public.matchroom_token_hash(p_token);
  if v_id is null then raise exception '你已不在此房間'; end if;
  select state into v_state from public.match_rooms where code=upper(p_code) for update;
  if v_state is null then raise exception '房間不存在'; end if;
  v_tpl:=v_state->'templateMode';
  if v_tpl is null or coalesce(v_tpl->>'type','') not in ('wheel','ai') then raise exception '此房間不是賽制模板'; end if;
  if coalesce(v_state->>'status','')<>'active' or coalesce(v_state->>'matchPhase','')<>'template_active' then
    raise exception '目前不是可提交成績的比賽階段'; end if;
  v_wheel:=coalesce(v_state->'wheelState','{}'::jsonb);
  v_hp:=coalesce(v_wheel->'hp','{}'::jsonb);
  if coalesce((v_hp->>v_id)::int,0)<=0 then raise exception '你已出局，不能再提交成績'; end if;
  v_times:=jsonb_set(coalesce(v_state->'raceTimes','{}'::jsonb),array[v_id],to_jsonb(p_time_ms),true);

  -- AI 自定義規則：winnerBy slower/faster、scoreMultiplier、drawRankDamage、banWinnerClass、targetScore/rounds
  if coalesce(v_tpl->>'type','')='ai' then
    declare v_rule jsonb:=coalesce(v_tpl->'rule','{}'::jsonb); v_scores jsonb:=coalesce(v_state->'scores','{}'::jsonb);
      v_best_ms bigint; v_mult int:=greatest(1,least(10,coalesce((v_rule->>'scoreMultiplier')::int,1)));
      v_pts int; v_round_no int:=coalesce((v_state->>'round')::int,1); v_target2 int;
    begin
      if exists(select 1 from jsonb_array_elements(v_state->'players') e where not (v_times ? (e->>'id'))) then
        v_state:=jsonb_set(v_state,'{raceTimes}',v_times,true);
        v_state:=jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
        update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
        return public.matchroom_redact_state(v_state,v_id);
      end if;
      if coalesce(v_rule->>'winnerBy','faster')='slower' then
        select max((v_times->>(e->>'id'))::bigint) into v_best_ms from jsonb_array_elements(v_state->'players') e where (v_times->>(e->>'id'))::bigint>=0;
        select array_agg(e->>'id' order by case when (v_times->>(e->>'id'))::bigint<0 then 1 else 0 end,(v_times->>(e->>'id'))::bigint desc) into v_ranked from jsonb_array_elements(v_state->'players') e;
      else
        select min((v_times->>(e->>'id'))::bigint) into v_best_ms from jsonb_array_elements(v_state->'players') e where (v_times->>(e->>'id'))::bigint>=0;
        select array_agg(e->>'id' order by case when (v_times->>(e->>'id'))::bigint<0 then 1 else 0 end,(v_times->>(e->>'id'))::bigint) into v_ranked from jsonb_array_elements(v_state->'players') e;
      end if;
      v_first:=v_ranked[1]; v_map:=v_state->>'currentMap';
      v_stars:=greatest(1,least(7,coalesce((v_state->'mapStars'->>v_map)::int,3)));
      for i in 1..array_length(v_ranked,1) loop
        v_pts:=case when (v_times->>v_ranked[i])::bigint<0 or v_best_ms is null then 0
          when (v_times->>v_ranked[i])::bigint=v_best_ms then 11
          else greatest(0,10-floor((abs((v_times->>v_ranked[i])::bigint-v_best_ms)-1)::numeric/1000)::int) end * v_mult;
        v_scores:=jsonb_set(v_scores,array[v_ranked[i]],to_jsonb(coalesce((v_scores->>v_ranked[i])::int,0)+v_pts),true);
      end loop;
      v_state:=jsonb_set(v_state,'{scores}',v_scores,true);
      if coalesce((v_rule->>'drawRankDamage')::boolean,false) and array_length(v_ranked,1)>1 then
        v_draw_rank:=2+floor(random()*(array_length(v_ranked,1)-1))::int;
        v_victim:=v_ranked[v_draw_rank];
        v_hp:=jsonb_set(v_hp,array[v_victim],to_jsonb(greatest(0,coalesce((v_hp->>v_victim)::int,20)-v_stars)),true);
        v_entry:=jsonb_build_object('round',v_round_no,'map',v_map,'stars',v_stars,'firstId',v_first,'drawRank',v_draw_rank,'victimId',v_victim,'damage',v_stars,'victimHp',(v_hp->>v_victim)::int,'ranked',to_jsonb(v_ranked),'times',v_times,'at',(extract(epoch from clock_timestamp())*1000)::bigint);
        v_wheel:=jsonb_build_object('hp',v_hp,'log',coalesce(v_wheel->'log','[]'::jsonb)||jsonb_build_array(v_entry),'lastDraw',v_entry,
          'banPlayerId',case when (select count(*) from jsonb_each_text(v_hp) where value::int>0)>2 and coalesce(v_rule->>'banWinnerClass','')<>'' then to_jsonb(v_first) else 'null'::jsonb end);
        v_state:=jsonb_set(v_state,'{wheelState}',v_wheel,true);
        select count(*) into v_alive_after from jsonb_each_text(v_hp) where value::int>0;
        if v_alive_after<=1 then
          select key into v_winner from jsonb_each_text(v_hp) where value::int>0 limit 1;
          v_state:=jsonb_set(v_state,'{status}','"finished"'::jsonb,true);
          v_state:=jsonb_set(v_state,'{matchPhase}','"finished"'::jsonb,true);
          v_state:=jsonb_set(v_state,'{templateWinnerId}',coalesce(to_jsonb(v_winner),'null'::jsonb),true);
          v_state:=jsonb_set(v_state,'{raceTimes}','{}'::jsonb,true);
          v_state:=jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
          update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
          return public.matchroom_redact_state(v_state,v_id);
        end if;
      end if;
      v_target2:=nullif(v_rule->>'targetScore','')::int;
      if (v_target2 is not null and exists(select 1 from jsonb_each_text(v_scores) where value::int>=v_target2))
         or (v_target2 is null and v_round_no>=coalesce((v_rule->>'rounds')::int,7)) then
        select key into v_winner from jsonb_each_text(v_scores) order by value::int desc limit 1;
        v_state:=jsonb_set(v_state,'{status}','"finished"'::jsonb,true);
        v_state:=jsonb_set(v_state,'{matchPhase}','"finished"'::jsonb,true);
        v_state:=jsonb_set(v_state,'{templateWinnerId}',coalesce(to_jsonb(v_winner),'null'::jsonb),true);
      else
        select m into v_next_map from jsonb_array_elements_text(coalesce(v_state->'mapPool','[]'::jsonb)) m order by random() limit 1;
        v_state:=jsonb_set(v_state,'{round}',to_jsonb(v_round_no+1),true);
        v_state:=jsonb_set(v_state,'{currentMap}',to_jsonb(v_next_map),true);
      end if;
      v_state:=jsonb_set(v_state,'{raceTimes}','{}'::jsonb,true);
      v_state:=jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
      update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
      return public.matchroom_redact_state(v_state,v_id);
    end;
  end if;
  select array_agg(e->>'id') into v_alive from jsonb_array_elements(v_state->'players') e
   where coalesce((v_hp->>(e->>'id'))::int,0)>0;
  if exists(select 1 from unnest(v_alive) a where not (v_times ? a)) then
    v_state:=jsonb_set(v_state,'{raceTimes}',v_times,true);
    v_state:=jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
    update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
    return public.matchroom_redact_state(v_state,v_id);
  end if;
  -- 排名：完賽者依時間升序，DNF(-1)排最後
  select array_agg(a order by case when (v_times->>a)::bigint<0 then 1 else 0 end,(v_times->>a)::bigint)
    into v_ranked from unnest(v_alive) a;
  v_first:=v_ranked[1];
  v_map:=v_state->>'currentMap';
  v_stars:=greatest(1,least(7,coalesce((v_state->'mapStars'->>v_map)::int,3)));
  v_draw_rank:=2+floor(random()*(array_length(v_ranked,1)-1))::int;
  v_victim:=v_ranked[v_draw_rank];
  v_hp:=jsonb_set(v_hp,array[v_victim],to_jsonb(greatest(0,(v_hp->>v_victim)::int-v_stars)),true);
  select count(*) into v_alive_after from jsonb_each_text(v_hp) where value::int>0;
  v_entry:=jsonb_build_object('round',coalesce((v_state->>'round')::int,1),'map',v_map,'stars',v_stars,
    'firstId',v_first,'drawRank',v_draw_rank,'victimId',v_victim,'damage',v_stars,
    'victimHp',(v_hp->>v_victim)::int,'ranked',to_jsonb(v_ranked),'times',v_times,
    'at',(extract(epoch from clock_timestamp())*1000)::bigint);
  v_log:=coalesce(v_wheel->'log','[]'::jsonb)||jsonb_build_array(v_entry);
  v_wheel:=jsonb_build_object('hp',v_hp,'log',v_log,'lastDraw',v_entry,
    'banPlayerId',case when v_alive_after>2 then to_jsonb(v_first) else 'null'::jsonb end);
  v_state:=jsonb_set(v_state,'{wheelState}',v_wheel,true);
  v_state:=jsonb_set(v_state,'{raceTimes}','{}'::jsonb,true);
  if v_alive_after<=1 then
    select key into v_winner from jsonb_each_text(v_hp) where value::int>0 limit 1;
    v_state:=jsonb_set(v_state,'{status}','"finished"'::jsonb,true);
    v_state:=jsonb_set(v_state,'{matchPhase}','"finished"'::jsonb,true);
    v_state:=jsonb_set(v_state,'{templateWinnerId}',coalesce(to_jsonb(v_winner),'null'::jsonb),true);
  else
    select m into v_next_map from jsonb_array_elements_text(coalesce(v_state->'mapPool','[]'::jsonb)) m order by random() limit 1;
    v_state:=jsonb_set(v_state,'{round}',to_jsonb(coalesce((v_state->>'round')::int,1)+1),true);
    v_state:=jsonb_set(v_state,'{currentMap}',to_jsonb(v_next_map),true);
  end if;
  v_state:=jsonb_set(v_state,'{updatedAt}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint),true);
  update public.match_rooms set state=v_state,updated_at=now() where code=upper(p_code);
  return public.matchroom_redact_state(v_state,v_id);
end; $$;
grant execute on function public.start_template_match(text,text) to anon,authenticated;
grant execute on function public.submit_template_result(text,text,bigint) to anon,authenticated;
