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
  if v_tpl is null or coalesce(v_tpl->>'type','')<>'wheel' then raise exception '此房間不是轉盤滴血賽模板'; end if;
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
  if v_tpl is null or coalesce(v_tpl->>'type','')<>'wheel' then raise exception '此房間不是轉盤滴血賽模板'; end if;
  if coalesce(v_state->>'status','')<>'active' or coalesce(v_state->>'matchPhase','')<>'template_active' then
    raise exception '目前不是可提交成績的比賽階段'; end if;
  v_wheel:=coalesce(v_state->'wheelState','{}'::jsonb);
  v_hp:=coalesce(v_wheel->'hp','{}'::jsonb);
  if coalesce((v_hp->>v_id)::int,0)<=0 then raise exception '你已出局，不能再提交成績'; end if;
  v_times:=jsonb_set(coalesce(v_state->'raceTimes','{}'::jsonb),array[v_id],to_jsonb(p_time_ms),true);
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
