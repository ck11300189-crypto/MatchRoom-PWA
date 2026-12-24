-- MatchRoom 1.4.9: admin announcements targeted by app version.
create table if not exists public.announcements(
  id uuid primary key default gen_random_uuid(),
  title text not null,
  content text not null,
  target_type text not null default 'all',
  target_version text,
  force_popup boolean not null default false,
  is_active boolean not null default true,
  created_at timestamptz not null default now());
alter table public.announcements enable row level security;
revoke all on public.announcements from anon, authenticated;

create or replace function public.matchroom_ver_parts(p text)
returns int[] language sql immutable as $$
  select array(select coalesce(nullif(regexp_replace(x,'[^0-9]','','g'),'')::int,0)
               from unnest(string_to_array(coalesce(p,'0'),'.')) x) $$;

create or replace function public.admin_publish_announcement(
  p_title text, p_content text, p_target_type text, p_target_version text, p_force boolean)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  perform public.matchroom_require_admin();
  if length(trim(coalesce(p_title,''))) < 1 or length(p_title) > 100
     or length(trim(coalesce(p_content,''))) < 1 or length(p_content) > 1000 then
    raise exception 'title/content length invalid'; end if;
  if p_target_type not in ('all','exact','below') then
    raise exception 'target type invalid'; end if;
  if p_target_type <> 'all' and coalesce(p_target_version,'') !~ '^[0-9]+(\.[0-9]+){1,2}$' then
    raise exception 'target version invalid'; end if;
  insert into public.announcements(title, content, target_type, target_version, force_popup)
  values (trim(p_title), trim(p_content), p_target_type,
          case when p_target_type='all' then null else p_target_version end,
          coalesce(p_force,false))
  returning id into v_id;
  return v_id;
end; $$;

create or replace function public.admin_list_announcements()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.matchroom_require_admin();
  return coalesce((select jsonb_agg(row_to_json(a) order by a.created_at desc)
    from (select id, title, content, target_type, target_version, force_popup, is_active, created_at
          from public.announcements order by created_at desc limit 100) a), '[]'::jsonb);
end; $$;

create or replace function public.admin_set_announcement_active(p_id uuid, p_active boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.matchroom_require_admin();
  update public.announcements set is_active = coalesce(p_active,false) where id = p_id;
end; $$;

create or replace function public.get_announcements(p_version text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v int[] := public.matchroom_ver_parts(p_version);
begin
  return coalesce((select jsonb_agg(row_to_json(a) order by a.created_at desc)
    from (select id, title, content, force_popup, created_at
          from public.announcements
          where is_active and (
            target_type = 'all'
            or (target_type = 'exact'
                and public.matchroom_ver_parts(target_version) = v)
            or (target_type = 'below'
                and public.matchroom_ver_parts(target_version) > v))
          order by created_at desc limit 20) a), '[]'::jsonb);
end; $$;

revoke all on function public.admin_publish_announcement(text,text,text,text,boolean) from public;
revoke all on function public.admin_list_announcements() from public;
revoke all on function public.admin_set_announcement_active(uuid,boolean) from public;
revoke all on function public.get_announcements(text) from public;
grant execute on function public.admin_publish_announcement(text,text,text,text,boolean) to anon, authenticated;
grant execute on function public.admin_list_announcements() to anon, authenticated;
grant execute on function public.admin_set_announcement_active(uuid,boolean) to anon, authenticated;
grant execute on function public.get_announcements(text) to anon, authenticated;
