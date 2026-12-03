-- MatchRoom 0.9.0 migration: leave room and synchronize member removal.
-- Run this once in Supabase SQL Editor.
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

revoke all on function public.leave_match_room(text,text) from public;
grant execute on function public.leave_match_room(text,text) to anon, authenticated;
