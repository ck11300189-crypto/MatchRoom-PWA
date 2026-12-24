-- MatchRoom 1.4.7: user feedback (bug reports / feature requests).
create table if not exists public.feedback(
  id uuid primary key default gen_random_uuid(),
  type text not null default 'other',
  content text not null,
  nickname text,
  app_version text not null default '',
  platform text not null default 'web',
  device_id text not null default '',
  created_at timestamptz not null default now(),
  is_read boolean not null default false);
alter table public.feedback enable row level security;
revoke all on public.feedback from anon, authenticated;

create or replace function public.submit_feedback(p_type text, p_content text, p_nickname text,
  p_app_version text, p_platform text, p_device_id text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if p_content is null or length(trim(p_content)) < 1 or length(p_content) > 2000 then
    raise exception 'content length invalid'; end if;
  if p_device_id is not null and length(p_device_id) between 8 and 64 and
     (select count(*) from public.feedback
       where device_id = p_device_id and created_at > now() - interval '1 hour') >= 10 then
    raise exception 'too many feedback, try later'; end if;
  insert into public.feedback(type, content, nickname, app_version, platform, device_id)
  values (case when p_type in ('bug','feature','other') then p_type else 'other' end,
          trim(p_content), nullif(left(trim(coalesce(p_nickname,'')), 50), ''),
          left(coalesce(p_app_version,''), 20),
          case when p_platform in ('android','web') then p_platform else 'web' end,
          left(coalesce(p_device_id,''), 64));
end; $$;

create or replace function public.admin_list_feedback()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.matchroom_require_admin();
  return coalesce((select jsonb_agg(row_to_json(f) order by f.created_at desc)
    from (select id, type, content, nickname, app_version, platform, created_at, is_read
          from public.feedback order by created_at desc limit 200) f), '[]'::jsonb);
end; $$;

create or replace function public.admin_mark_feedback_read(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.matchroom_require_admin();
  update public.feedback set is_read = true where id = p_id;
end; $$;

revoke all on function public.submit_feedback(text,text,text,text,text,text) from public;
revoke all on function public.admin_list_feedback() from public;
revoke all on function public.admin_mark_feedback_read(uuid) from public;
grant execute on function public.submit_feedback(text,text,text,text,text,text) to anon, authenticated;
grant execute on function public.admin_list_feedback() to anon, authenticated;
grant execute on function public.admin_mark_feedback_read(uuid) to anon, authenticated;
