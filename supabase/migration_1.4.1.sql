-- MatchRoom 1.4.1: delete rooms older than 2 days (not active).
-- Client calls cleanup_old_match_rooms() before create/join; safe to re-run.
create or replace function public.cleanup_old_match_rooms()
returns integer language plpgsql security definer
set search_path = public, extensions
as $$
declare v_count integer;
begin
  delete from public.match_voice_signals
   where room_code in (
     select code from public.match_rooms
      where created_at < now() - interval '2 days'
        and coalesce(state->>'status','waiting') <> 'active');
  delete from public.match_rooms
   where created_at < now() - interval '2 days'
     and coalesce(state->>'status','waiting') <> 'active';
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;
revoke all on function public.cleanup_old_match_rooms() from public;
grant execute on function public.cleanup_old_match_rooms() to anon, authenticated;
