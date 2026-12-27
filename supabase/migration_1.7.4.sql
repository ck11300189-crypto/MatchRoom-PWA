-- MatchRoom 1.7.4-test：修復裝置統計沒計算 1.6.0/1.7.x 人數
-- 根因：線上 report_device 引用不存在的 device_stats.seen_count 欄位（正確欄位 open_count），
-- 每次回報都報 42703 失敗、前端默默略過，版本分布因此停在舊版。
-- 本檔重建 report_device / admin_device_stats（測試版不計、穩定 ID 去重、舊 ID 合併），可重複執行。
-- 執行後裝置下次開啟 App 即回報目前版本；1.6/1.7 期間未回報的歷史無法回補。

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
