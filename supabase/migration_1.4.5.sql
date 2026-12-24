-- MatchRoom 1.4.5: anonymous device stats (random device id only, no personal data).
create table if not exists public.device_stats(
  device_id text primary key,
  platform text not null default 'web',
  app_version text not null default '',
  first_seen timestamptz not null default now(),
  last_seen timestamptz not null default now(),
  open_count integer not null default 1);
alter table public.device_stats enable row level security;
revoke all on public.device_stats from anon, authenticated;

create or replace function public.report_device(p_device_id text, p_platform text, p_version text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if p_device_id is null or length(p_device_id) < 8 or length(p_device_id) > 64 then return; end if;
  insert into public.device_stats(device_id, platform, app_version)
  values (p_device_id,
          case when p_platform in ('android','web') then p_platform else 'web' end,
          left(coalesce(p_version,''), 20))
  on conflict (device_id) do update set
    platform = excluded.platform, app_version = excluded.app_version,
    last_seen = now(), open_count = public.device_stats.open_count + 1;
end; $$;

create or replace function public.admin_device_stats()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.matchroom_require_admin();
  return jsonb_build_object(
    'total', (select count(*) from public.device_stats),
    'today', (select count(*) from public.device_stats
      where (last_seen at time zone 'Asia/Taipei')::date = (now() at time zone 'Asia/Taipei')::date),
    'last_7d', (select count(*) from public.device_stats where last_seen >= now() - interval '7 days'),
    'by_platform', coalesce((select jsonb_object_agg(platform, c) from
      (select platform, count(*) c from public.device_stats group by platform) s), '{}'::jsonb),
    'by_version', coalesce((select jsonb_object_agg(app_version, c) from
      (select app_version, count(*) c from public.device_stats group by app_version) s), '{}'::jsonb));
end; $$;

revoke all on function public.report_device(text,text,text) from public;
revoke all on function public.admin_device_stats() from public;
grant execute on function public.report_device(text,text,text) to anon, authenticated;
grant execute on function public.admin_device_stats() to anon, authenticated;
