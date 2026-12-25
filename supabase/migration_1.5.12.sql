-- MatchRoom 裝置統計清理（1.5.12 / 1.6.6-test）
-- 測試版（版本含 -test，含 1.6.0-test 兩筆）不計入裝置統計：
-- 刪除既有測試版列，並確保 admin_device_stats / report_device 都排除 -test。
-- 驗證時請查 app_version（不是 device_id）：
--   select app_version, count(*) from public.device_stats group by 1 order by 1;

delete from public.device_stats where app_version like '%-test%';

drop function if exists public.report_device(text, text, text);
drop function if exists public.report_device(text, text, text, text);

create or replace function public.report_device(
  p_device_id text, p_platform text, p_version text,
  p_legacy_device_id text default null)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_legacy_first timestamptz;
  v_legacy_count integer := 0;
begin
  if coalesce(p_version, '') like '%-test%' then return; end if;
  if p_device_id is null or length(p_device_id) < 8 or length(p_device_id) > 80 then return; end if;
  if p_legacy_device_id is not null
     and length(p_legacy_device_id) between 8 and 80
     and p_legacy_device_id <> p_device_id then
    select first_seen, open_count into v_legacy_first, v_legacy_count
      from public.device_stats where device_id = p_legacy_device_id;
    if found then
      delete from public.device_stats where device_id = p_legacy_device_id;
    else
      v_legacy_count := 0;
    end if;
  end if;
  insert into public.device_stats(device_id, platform, app_version, first_seen, open_count)
  values (p_device_id,
          case when p_platform in ('android','web') then p_platform else 'web' end,
          left(coalesce(p_version,''), 20),
          coalesce(v_legacy_first, now()),
          v_legacy_count + 1)
  on conflict (device_id) do update set
    platform = excluded.platform, app_version = excluded.app_version,
    first_seen = least(public.device_stats.first_seen, excluded.first_seen),
    last_seen = now(),
    open_count = public.device_stats.open_count + v_legacy_count + 1;
end; $$;

create or replace function public.admin_device_stats()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.matchroom_require_admin();
  return jsonb_build_object(
    'total', (select count(*) from public.device_stats
      where app_version not like '%-test%'),
    'today', (select count(*) from public.device_stats
      where app_version not like '%-test%'
        and (last_seen at time zone 'Asia/Taipei')::date = (now() at time zone 'Asia/Taipei')::date),
    'last_7d', (select count(*) from public.device_stats
      where app_version not like '%-test%'
        and last_seen >= now() - interval '7 days'),
    'by_platform', coalesce((select jsonb_object_agg(platform, c) from
      (select platform, count(*) c from public.device_stats
        where app_version not like '%-test%' group by platform) s), '{}'::jsonb),
    'by_version', coalesce((select jsonb_object_agg(app_version, c) from
      (select app_version, count(*) c from public.device_stats
        where app_version not like '%-test%' group by app_version) s), '{}'::jsonb));
end; $$;

revoke all on function public.report_device(text,text,text,text) from public;
revoke all on function public.admin_device_stats() from public;
grant execute on function public.report_device(text,text,text,text) to anon, authenticated;
grant execute on function public.admin_device_stats() to anon, authenticated;

notify pgrst, 'reload schema';
