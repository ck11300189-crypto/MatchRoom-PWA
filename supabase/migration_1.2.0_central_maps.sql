-- MatchRoom 1.2.0: 中央地圖管理 + 選車模式（Supabase 後端 migration）
-- 前置條件：已執行過 schema.sql（需要 match_rooms / match_room_members /
--   matchroom_token_hash）。本檔可重複執行（idempotent）。
-- 執行方式：Supabase Dashboard > SQL Editor 貼上整份執行，或 psql -f。
-- 注意：若之後重跑舊版 schema.sql，它會重建 4 參數版 create_match_room
--   造成 overload 歧義；重跑 schema.sql 後請再重跑本檔一次。
-- 種子資料（107 張地圖 / 車輛清單）不在本檔，另有 seed 檔；
--   表為空時 get_official_pool 回空陣列、建房保留前端送來的 state。
-- 設計原則延續現行架構：資料表全部 enable RLS + revoke all，
--   前端只能經 SECURITY DEFINER RPC 存取；管理類 RPC 以
--   auth.jwt() 的 email 比對 matchroom_admins 把關（前端隱藏入口只是 UX）。

create extension if not exists pgcrypto with schema extensions;

-- ============================================================
-- 1. 資料表
-- ============================================================

-- 中央管理員（與既有「共用管理密碼接管房主」matchroom_admin_config 是兩回事）
create table if not exists public.matchroom_admins (
  email text primary key,
  user_id uuid,
  created_at timestamptz not null default now()
);
insert into public.matchroom_admins(email) values ('tingyuz074@gmail.com')
on conflict (email) do nothing;

-- 官方地圖主檔（封面與星級放這裡；房間 state 內仍以名稱字串為識別）
create table if not exists public.official_maps (
  id uuid primary key default gen_random_uuid(),
  name text not null unique check (length(trim(name)) > 0),
  stars integer not null check (stars between 1 and 7),
  cover_url text,
  enabled boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- 全圖 / 聯賽圖兩池：成員、排序、啟用狀態各自獨立，同一張圖可同時在兩池
create table if not exists public.official_map_pools (
  pool text not null check (pool in ('all','league')),
  map_id uuid not null references public.official_maps(id) on delete cascade,
  sort_order integer not null default 0,
  enabled boolean not null default true,
  primary key (pool, map_id)
);
create index if not exists official_map_pools_pool_sort_idx
  on public.official_map_pools(pool, sort_order);

-- 已發布版本快照：發布時凍結兩池清單，只影響之後新建的房間。
-- snapshot 格式：{"all":[{name,stars,cover_url,sort_order}...], "league":[...]}
-- diff 格式：{added:[],removed:[],changed:[], pools:{all:{...},league:{...}}}
--   （頂層為兩池聯集，pools 內為各池明細；changed = 同名但星級/封面/排序不同）
create table if not exists public.official_map_versions (
  version bigint generated always as identity primary key,
  published_at timestamptz not null default now(),
  published_by text,
  note text,
  snapshot jsonb not null default '{}'::jsonb,
  diff jsonb not null default '{}'::jsonb
);

-- 官方車輛主檔。car_class：T/A/B/C/D 一般車、S 聯賽車（S 開頭車名歸此類，
-- 由資料整理時判定，不在前端用字串猜）、M2 摩托、M1 滑板。
create table if not exists public.official_cars (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(trim(name)) > 0),
  car_class text not null check (car_class in ('T','A','B','C','D','S','M1','M2')),
  enabled boolean not null default true,
  sort_order integer not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (name, car_class)
);

-- 選車紀錄：獨立表 + RPC，未公佈前不進共用 state，避免輪詢洩漏他人選擇。
-- segment 區分正式賽(main)與加賽(overtime)：同車在同一段只能用一次，
-- 加賽刷新即換 segment 重新計算已用集合。改選同回合 = 更新同一列，舊車自動釋放。
-- car_id on delete set null：管理員刪車不被舊房間紀錄擋住，car_name 保留顯示。
create table if not exists public.match_car_picks (
  room_code text not null references public.match_rooms(code) on delete cascade,
  round_key text not null,
  segment text not null check (segment in ('main','overtime')),
  player_id text not null,
  car_id uuid references public.official_cars(id) on delete set null,
  car_name text,
  created_at timestamptz not null default now(),
  primary key (room_code, round_key, player_id),
  unique (room_code, segment, player_id, car_id)
);

-- 管理操作稽核
create table if not exists public.official_audit_log (
  id bigint generated always as identity primary key,
  actor text,
  action text not null,
  detail jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
create index if not exists official_audit_log_created_idx
  on public.official_audit_log(created_at desc);

alter table public.matchroom_admins enable row level security;
alter table public.official_maps enable row level security;
alter table public.official_map_pools enable row level security;
alter table public.official_map_versions enable row level security;
alter table public.official_cars enable row level security;
alter table public.match_car_picks enable row level security;
alter table public.official_audit_log enable row level security;
revoke all on public.matchroom_admins from anon, authenticated;
revoke all on public.official_maps from anon, authenticated;
revoke all on public.official_map_pools from anon, authenticated;
revoke all on public.official_map_versions from anon, authenticated;
revoke all on public.official_cars from anon, authenticated;
revoke all on public.match_car_picks from anon, authenticated;
revoke all on public.official_audit_log from anon, authenticated;

-- ============================================================
-- 2. 管理員驗證與內部輔助函數（內部函數不 grant 給前端）
-- ============================================================

-- 是否為中央管理員：auth.jwt() email（lower 比對）在 matchroom_admins 內。
-- 若 JWT 帶有 email_verified 宣告且為 false 則拒絕；宣告缺失時
-- （部分 Email 登入 token 不帶此欄位）以 email 比對為準，避免管理員被鎖在門外。
-- 驗證通過時順手把 auth user id 回填 admins.user_id。
create or replace function public.matchroom_is_admin()
returns boolean language plpgsql security definer
set search_path = public
as $$
declare
  v_jwt jsonb := coalesce(auth.jwt(), '{}'::jsonb);
  v_email text := lower(trim(coalesce(v_jwt->>'email','')));
  v_verified_raw text := lower(coalesce(v_jwt->'user_metadata'->>'email_verified', v_jwt->>'email_verified',''));
  v_sub text := coalesce(v_jwt->>'sub','');
begin
  if v_email = '' then return false; end if;
  if coalesce(v_jwt->>'role','authenticated') <> 'authenticated' then return false; end if;
  if v_verified_raw = 'false' then return false; end if;
  if not exists (select 1 from public.matchroom_admins where lower(email) = v_email) then
    return false;
  end if;
  if v_sub ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' then
    update public.matchroom_admins set user_id = v_sub::uuid
    where lower(email) = v_email and user_id is distinct from v_sub::uuid;
  end if;
  return true;
end;
$$;

create or replace function public.matchroom_require_admin()
returns text language plpgsql security definer
set search_path = public
as $$
begin
  if not public.matchroom_is_admin() then
    raise exception '需要管理員權限' using errcode = '42501';
  end if;
  return lower(trim(coalesce(auth.jwt()->>'email','')));
end;
$$;

create or replace function public.matchroom_audit(p_actor text, p_action text, p_detail jsonb)
returns void language sql security definer
set search_path = public
as $$
  insert into public.official_audit_log(actor, action, detail)
  values (p_actor, p_action, coalesce(p_detail,'{}'::jsonb));
$$;

-- 目前兩池「已啟用」清單的快照（地圖與池成員都 enabled 才入列）
create or replace function public.matchroom_current_snapshot()
returns jsonb language sql security definer
set search_path = public
as $$
  select jsonb_build_object(
    'all', coalesce((
      select jsonb_agg(jsonb_build_object(
               'name', m.name, 'stars', m.stars,
               'cover_url', m.cover_url, 'sort_order', p.sort_order)
             order by p.sort_order, m.name)
      from public.official_map_pools p
      join public.official_maps m on m.id = p.map_id
      where p.pool = 'all' and p.enabled and m.enabled), '[]'::jsonb),
    'league', coalesce((
      select jsonb_agg(jsonb_build_object(
               'name', m.name, 'stars', m.stars,
               'cover_url', m.cover_url, 'sort_order', p.sort_order)
             order by p.sort_order, m.name)
      from public.official_map_pools p
      join public.official_maps m on m.id = p.map_id
      where p.pool = 'league' and p.enabled and m.enabled), '[]'::jsonb)
  );
$$;

-- 兩份快照的差異（名稱陣列）：added / removed / changed
create or replace function public.matchroom_snapshot_diff(p_old jsonb, p_new jsonb)
returns jsonb language plpgsql security definer
set search_path = public
as $$
declare
  v_pool text;
  v_added text[]; v_removed text[]; v_changed text[];
  v_all_added text[] := '{}'; v_all_removed text[] := '{}'; v_all_changed text[] := '{}';
  v_pools jsonb := '{}'::jsonb;
begin
  foreach v_pool in array array['all','league'] loop
    select coalesce(array_agg(n.name order by n.name), '{}') into v_added
    from (select e->>'name' as name
          from jsonb_array_elements(coalesce(p_new->v_pool,'[]'::jsonb)) e) n
    where not exists (select 1 from jsonb_array_elements(coalesce(p_old->v_pool,'[]'::jsonb)) o
                      where o->>'name' = n.name);
    select coalesce(array_agg(o.name order by o.name), '{}') into v_removed
    from (select e->>'name' as name
          from jsonb_array_elements(coalesce(p_old->v_pool,'[]'::jsonb)) e) o
    where not exists (select 1 from jsonb_array_elements(coalesce(p_new->v_pool,'[]'::jsonb)) n
                      where n->>'name' = o.name);
    select coalesce(array_agg(n->>'name' order by n->>'name'), '{}') into v_changed
    from jsonb_array_elements(coalesce(p_new->v_pool,'[]'::jsonb)) n
    join jsonb_array_elements(coalesce(p_old->v_pool,'[]'::jsonb)) o
      on o->>'name' = n->>'name'
    where (o->>'stars') is distinct from (n->>'stars')
       or (o->>'cover_url') is distinct from (n->>'cover_url')
       or (o->>'sort_order') is distinct from (n->>'sort_order');
    v_pools := jsonb_set(v_pools, array[v_pool], jsonb_build_object(
      'added', to_jsonb(v_added), 'removed', to_jsonb(v_removed),
      'changed', to_jsonb(v_changed)), true);
    v_all_added := v_all_added || v_added;
    v_all_removed := v_all_removed || v_removed;
    v_all_changed := v_all_changed || v_changed;
  end loop;
  return jsonb_build_object(
    'added',   (select coalesce(jsonb_agg(distinct x order by x),'[]'::jsonb) from unnest(v_all_added) x),
    'removed', (select coalesce(jsonb_agg(distinct x order by x),'[]'::jsonb) from unnest(v_all_removed) x),
    'changed', (select coalesce(jsonb_agg(distinct x order by x),'[]'::jsonb) from unnest(v_all_changed) x),
    'pools', v_pools);
end;
$$;

-- 發布目前現況為新版本（呼叫端須已驗證管理員）
create or replace function public.matchroom_publish_internal(p_note text, p_actor text)
returns jsonb language plpgsql security definer
set search_path = public
as $$
declare
  v_snapshot jsonb := public.matchroom_current_snapshot();
  v_prev jsonb;
  v_diff jsonb;
  v_version bigint;
  v_published_at timestamptz;
begin
  select snapshot into v_prev from public.official_map_versions
  order by version desc limit 1;
  v_diff := public.matchroom_snapshot_diff(coalesce(v_prev,'{}'::jsonb), v_snapshot);
  insert into public.official_map_versions(published_by, note, snapshot, diff)
  values (p_actor, nullif(trim(coalesce(p_note,'')),''), v_snapshot, v_diff)
  returning version, published_at into v_version, v_published_at;
  perform public.matchroom_audit(p_actor, 'publish_version',
    jsonb_build_object('version', v_version, 'note', p_note, 'diff', v_diff));
  return jsonb_build_object(
    'version', v_version,
    'published_at', v_published_at,
    'diff', v_diff,
    'counts', jsonb_build_object(
      'all', jsonb_array_length(v_snapshot->'all'),
      'league', jsonb_array_length(v_snapshot->'league')));
end;
$$;

-- 房間 token 驗證（比照 get_match_room 的 token_hash 比對）；p_lock 時鎖房間列
create or replace function public.matchroom_require_room_member(
  p_code text, p_token text, p_lock boolean,
  out o_player_id text, out o_state jsonb, out o_is_owner boolean)
language plpgsql security definer
set search_path = public
as $$
begin
  select player_id, is_owner into o_player_id, o_is_owner
  from public.match_room_members
  where room_code = upper(coalesce(p_code,''))
    and token_hash = public.matchroom_token_hash(coalesce(p_token,''));
  if o_player_id is null then raise exception '無法存取此房間'; end if;
  if p_lock then
    select state into o_state from public.match_rooms
    where code = upper(p_code) for update;
  else
    select state into o_state from public.match_rooms
    where code = upper(p_code);
  end if;
  if o_state is null then raise exception '房間不存在'; end if;
end;
$$;

-- ============================================================
-- 3. 管理員 RPC：總覽 / 地圖 / 兩池 / 版本
-- ============================================================

-- 總覽計數（maps/cars 為總數，pool_* 為「發布時會入列」的啟用數）
create or replace function public.admin_get_overview()
returns jsonb language plpgsql security definer
set search_path = public
as $$
declare v_latest public.official_map_versions%rowtype;
begin
  perform public.matchroom_require_admin();
  select * into v_latest from public.official_map_versions
  order by version desc limit 1;
  return jsonb_build_object(
    'maps', (select count(*) from public.official_maps),
    'maps_enabled', (select count(*) from public.official_maps where enabled),
    'pool_all', (select count(*) from public.official_map_pools p
                 join public.official_maps m on m.id = p.map_id
                 where p.pool = 'all' and p.enabled and m.enabled),
    'pool_all_total', (select count(*) from public.official_map_pools where pool = 'all'),
    'pool_league', (select count(*) from public.official_map_pools p
                    join public.official_maps m on m.id = p.map_id
                    where p.pool = 'league' and p.enabled and m.enabled),
    'pool_league_total', (select count(*) from public.official_map_pools where pool = 'league'),
    'cars', (select count(*) from public.official_cars),
    'cars_enabled', (select count(*) from public.official_cars where enabled),
    'latest_version', v_latest.version,
    'latest_published_at', v_latest.published_at);
end;
$$;

create or replace function public.admin_list_maps()
returns jsonb language plpgsql security definer
set search_path = public
as $$
begin
  perform public.matchroom_require_admin();
  return coalesce((
    select jsonb_agg(x.obj order by x.stars desc, x.name)
    from (
      select m.stars, m.name, jsonb_build_object(
        'id', m.id, 'name', m.name, 'stars', m.stars,
        'cover_url', m.cover_url, 'enabled', m.enabled,
        'pools', jsonb_build_object(
          'all', (select jsonb_build_object('enabled', p.enabled, 'sort_order', p.sort_order)
                  from public.official_map_pools p
                  where p.pool = 'all' and p.map_id = m.id),
          'league', (select jsonb_build_object('enabled', p.enabled, 'sort_order', p.sort_order)
                     from public.official_map_pools p
                     where p.pool = 'league' and p.map_id = m.id))
      ) as obj
      from public.official_maps m
    ) x), '[]'::jsonb);
end;
$$;

-- p_id 為 null 新增，否則更新該圖。名稱上限 40 字與房間 mapPool 驗證一致。
create or replace function public.admin_upsert_map(
  p_id uuid, p_name text, p_stars integer, p_cover_url text, p_enabled boolean)
returns jsonb language plpgsql security definer
set search_path = public
as $$
declare
  v_actor text := public.matchroom_require_admin();
  v_name text := trim(coalesce(p_name,''));
  v_cover text := nullif(trim(coalesce(p_cover_url,'')),'');
  v_id uuid;
begin
  if v_name = '' or length(v_name) > 40 then
    raise exception '地圖名稱不可空白且最多 40 個字';
  end if;
  if p_stars is null or p_stars < 1 or p_stars > 7 then
    raise exception '星級必須為 1～7';
  end if;
  begin
    if p_id is null then
      insert into public.official_maps(name, stars, cover_url, enabled)
      values (v_name, p_stars, v_cover, coalesce(p_enabled, true))
      returning id into v_id;
    else
      update public.official_maps
      set name = v_name, stars = p_stars, cover_url = v_cover,
          enabled = coalesce(p_enabled, enabled), updated_at = now()
      where id = p_id
      returning id into v_id;
      if v_id is null then raise exception '找不到這張地圖'; end if;
    end if;
  exception when unique_violation then
    raise exception '地圖名稱已存在：%', v_name;
  end;
  perform public.matchroom_audit(v_actor,
    case when p_id is null then 'create_map' else 'update_map' end,
    jsonb_build_object('id', v_id, 'name', v_name, 'stars', p_stars,
                       'cover_url', v_cover, 'enabled', coalesce(p_enabled, true)));
  return (
    select jsonb_build_object(
      'id', m.id, 'name', m.name, 'stars', m.stars,
      'cover_url', m.cover_url, 'enabled', m.enabled,
      'pools', jsonb_build_object(
        'all', (select jsonb_build_object('enabled', p.enabled, 'sort_order', p.sort_order)
                from public.official_map_pools p
                where p.pool = 'all' and p.map_id = m.id),
        'league', (select jsonb_build_object('enabled', p.enabled, 'sort_order', p.sort_order)
                   from public.official_map_pools p
                   where p.pool = 'league' and p.map_id = m.id)))
    from public.official_maps m where m.id = v_id);
end;
$$;

create or replace function public.admin_delete_map(p_id uuid)
returns void language plpgsql security definer
set search_path = public
as $$
declare
  v_actor text := public.matchroom_require_admin();
  v_name text;
begin
  delete from public.official_maps where id = p_id returning name into v_name;
  if v_name is null then raise exception '找不到這張地圖'; end if;
  perform public.matchroom_audit(v_actor, 'delete_map',
    jsonb_build_object('id', p_id, 'name', v_name));
end;
$$;

-- 加入或更新池成員；p_sort_order 為 null 時新成員排到池尾，舊成員保留原排序
create or replace function public.admin_set_pool(
  p_pool text, p_map_id uuid, p_enabled boolean, p_sort_order integer)
returns void language plpgsql security definer
set search_path = public
as $$
declare
  v_actor text := public.matchroom_require_admin();
  v_name text;
  v_sort integer := p_sort_order;
begin
  if p_pool not in ('all','league') then raise exception '地圖池只能是 all 或 league'; end if;
  select name into v_name from public.official_maps where id = p_map_id;
  if v_name is null then raise exception '找不到這張地圖'; end if;
  if v_sort is null then
    select coalesce(max(sort_order), 0) + 10 into v_sort
    from public.official_map_pools where pool = p_pool;
  end if;
  insert into public.official_map_pools(pool, map_id, sort_order, enabled)
  values (p_pool, p_map_id, v_sort, coalesce(p_enabled, true))
  on conflict (pool, map_id) do update
    set enabled = coalesce(p_enabled, public.official_map_pools.enabled),
        sort_order = coalesce(p_sort_order, public.official_map_pools.sort_order);
  perform public.matchroom_audit(v_actor, 'set_pool',
    jsonb_build_object('pool', p_pool, 'map_id', p_map_id, 'name', v_name,
                       'enabled', p_enabled, 'sort_order', p_sort_order));
end;
$$;

-- 移出池（不存在時不報錯，方便前端重複操作）
create or replace function public.admin_remove_from_pool(p_pool text, p_map_id uuid)
returns void language plpgsql security definer
set search_path = public
as $$
declare
  v_actor text := public.matchroom_require_admin();
  v_deleted integer;
begin
  if p_pool not in ('all','league') then raise exception '地圖池只能是 all 或 league'; end if;
  delete from public.official_map_pools where pool = p_pool and map_id = p_map_id;
  get diagnostics v_deleted = row_count;
  if v_deleted > 0 then
    perform public.matchroom_audit(v_actor, 'remove_from_pool',
      jsonb_build_object('pool', p_pool, 'map_id', p_map_id));
  end if;
end;
$$;

create or replace function public.admin_publish_version(p_note text)
returns jsonb language plpgsql security definer
set search_path = public
as $$
declare v_actor text := public.matchroom_require_admin();
begin
  return public.matchroom_publish_internal(p_note, v_actor);
end;
$$;

create or replace function public.admin_list_versions()
returns jsonb language plpgsql security definer
set search_path = public
as $$
begin
  perform public.matchroom_require_admin();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'version', v.version,
             'published_at', v.published_at,
             'published_by', v.published_by,
             'note', v.note,
             'diff', v.diff,
             'counts', jsonb_build_object(
               'all', jsonb_array_length(coalesce(v.snapshot->'all','[]'::jsonb)),
               'league', jsonb_array_length(coalesce(v.snapshot->'league','[]'::jsonb))))
           order by v.version desc)
    from (select * from public.official_map_versions
          order by version desc limit 100) v), '[]'::jsonb);
end;
$$;

-- 以舊快照重建現況並發布為新版本（不刪歷史）。
-- 快照內的圖：upsert 主檔（星級/封面/enabled=true）與池成員（排序/enabled=true）。
-- 快照外的池成員與地圖：enabled=false（保留主檔資料，不刪除）；
--   注意快照只含當時啟用的池內圖，當時未入池的主檔圖回復後也會被停用。
create or replace function public.admin_restore_version(p_version bigint)
returns jsonb language plpgsql security definer
set search_path = public
as $$
declare
  v_actor text := public.matchroom_require_admin();
  v_snapshot jsonb;
  v_pool text;
  v_item jsonb;
  v_map_id uuid;
  v_result jsonb;
begin
  select snapshot into v_snapshot from public.official_map_versions
  where version = p_version;
  if v_snapshot is null then raise exception '找不到此版本'; end if;

  foreach v_pool in array array['all','league'] loop
    for v_item in select value from jsonb_array_elements(coalesce(v_snapshot->v_pool,'[]'::jsonb)) loop
      insert into public.official_maps(name, stars, cover_url, enabled)
      values (v_item->>'name', (v_item->>'stars')::integer, v_item->>'cover_url', true)
      on conflict (name) do update
        set stars = excluded.stars, cover_url = excluded.cover_url,
            enabled = true, updated_at = now()
      returning id into v_map_id;
      insert into public.official_map_pools(pool, map_id, sort_order, enabled)
      values (v_pool, v_map_id, coalesce((v_item->>'sort_order')::integer, 0), true)
      on conflict (pool, map_id) do update
        set sort_order = excluded.sort_order, enabled = true;
    end loop;
  end loop;

  update public.official_map_pools p set enabled = false
  where p.enabled and not exists (
    select 1 from jsonb_array_elements(coalesce(v_snapshot->p.pool,'[]'::jsonb)) e
    join public.official_maps m on m.name = e->>'name'
    where m.id = p.map_id);

  update public.official_maps m set enabled = false, updated_at = now()
  where m.enabled and not exists (
    select 1 from (
      select e->>'name' as name from jsonb_array_elements(coalesce(v_snapshot->'all','[]'::jsonb)) e
      union
      select e->>'name' from jsonb_array_elements(coalesce(v_snapshot->'league','[]'::jsonb)) e
    ) s where s.name = m.name);

  perform public.matchroom_audit(v_actor, 'restore_version',
    jsonb_build_object('restored_from', p_version));
  v_result := public.matchroom_publish_internal(
    '回復至版本 ' || p_version::text, v_actor);
  return v_result || jsonb_build_object('restored_from', p_version);
end;
$$;

-- 讀官方池清單（建房/前端預覽用，開放 anon/authenticated）。
-- 有已發布版本時讀最新快照（該池為空就回空陣列，不回退現況）；
-- 尚無任何版本時讀目前池現況，version 為 null。
create or replace function public.get_official_pool(p_pool text)
returns jsonb language plpgsql security definer
set search_path = public
as $$
declare
  v_version bigint;
  v_snapshot jsonb;
  v_maps jsonb;
begin
  if p_pool not in ('all','league') then raise exception '地圖池只能是 all 或 league'; end if;
  select version, snapshot into v_version, v_snapshot
  from public.official_map_versions order by version desc limit 1;
  if v_version is not null then
    select coalesce(jsonb_agg(jsonb_build_object(
             'name', e->>'name', 'stars', (e->>'stars')::integer,
             'cover_url', e->>'cover_url') order by ord), '[]'::jsonb)
    into v_maps
    from jsonb_array_elements(coalesce(v_snapshot->p_pool,'[]'::jsonb))
         with ordinality as t(e, ord);
  else
    select coalesce(jsonb_agg(jsonb_build_object(
             'name', m.name, 'stars', m.stars, 'cover_url', m.cover_url)
           order by p.sort_order, m.name), '[]'::jsonb)
    into v_maps
    from public.official_map_pools p
    join public.official_maps m on m.id = p.map_id
    where p.pool = p_pool and p.enabled and m.enabled;
  end if;
  return jsonb_build_object('version', v_version, 'pool', p_pool, 'maps', v_maps);
end;
$$;

-- ============================================================
-- 4. 車輛 RPC
-- ============================================================

create or replace function public.admin_list_cars()
returns jsonb language plpgsql security definer
set search_path = public
as $$
begin
  perform public.matchroom_require_admin();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', c.id, 'name', c.name, 'car_class', c.car_class,
             'enabled', c.enabled, 'sort_order', c.sort_order)
           order by case c.car_class
                      when 'T' then 0 when 'A' then 1 when 'B' then 2
                      when 'C' then 3 when 'D' then 4 when 'S' then 5
                      when 'M2' then 6 when 'M1' then 7 else 8 end,
                    c.sort_order, c.name)
    from public.official_cars c), '[]'::jsonb);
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
  if p_car_class not in ('T','A','B','C','D','S','M1','M2') then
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

create or replace function public.admin_delete_car(p_id uuid)
returns void language plpgsql security definer
set search_path = public
as $$
declare
  v_actor text := public.matchroom_require_admin();
  v_name text;
begin
  delete from public.official_cars where id = p_id returning name into v_name;
  if v_name is null then raise exception '找不到這輛車'; end if;
  perform public.matchroom_audit(v_actor, 'delete_car',
    jsonb_build_object('id', p_id, 'name', v_name));
end;
$$;

-- 啟用中的車輛清單，依分類順序 T,A,B,C,D,S,M2,M1 再依 sort_order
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
                      when 'M2' then 6 when 'M1' then 7 else 8 end,
                    c.sort_order, c.name)
    from public.official_cars c where c.enabled), '[]'::jsonb);
end;
$$;

-- ============================================================
-- 5. 選車 RPC（房間 token 驗證；全員選完才公佈）
-- ============================================================

-- 選車 / 改選。僅正式玩家（state.players 內）可選；
-- 同 segment 內同車只能用一次（不同 round_key 視為已使用）；
-- 同 round_key 改選直接覆蓋，舊車釋放。回 {ok,my_car_id,...}
create or replace function public.submit_car_pick(
  p_code text, p_token text, p_round_key text, p_segment text, p_car_id uuid)
returns jsonb language plpgsql security definer
set search_path = public
as $$
declare
  v_player_id text;
  v_state jsonb;
  v_is_owner boolean;
  v_round_key text := trim(coalesce(p_round_key,''));
  v_car_name text;
begin
  if p_segment not in ('main','overtime') then
    raise exception '選車段別只能是 main 或 overtime';
  end if;
  if v_round_key = '' or length(v_round_key) > 64 then
    raise exception '回合識別錯誤';
  end if;
  select o_player_id, o_state, o_is_owner
    into v_player_id, v_state, v_is_owner
  from public.matchroom_require_room_member(p_code, p_token, true);
  if not exists (select 1
                 from jsonb_array_elements(coalesce(v_state->'players','[]'::jsonb)) e
                 where e->>'id' = v_player_id) then
    raise exception '只有正式玩家可以選車';
  end if;
  select name into v_car_name from public.official_cars
  where id = p_car_id and enabled;
  if v_car_name is null then raise exception '這輛車不存在或未啟用'; end if;
  if exists (select 1 from public.match_car_picks
             where room_code = upper(p_code) and segment = p_segment
               and player_id = v_player_id and car_id = p_car_id
               and round_key <> v_round_key) then
    raise exception '這輛車在同一段比賽只能使用一次';
  end if;
  begin
    insert into public.match_car_picks(
      room_code, round_key, segment, player_id, car_id, car_name)
    values (upper(p_code), v_round_key, p_segment, v_player_id, p_car_id, v_car_name)
    on conflict (room_code, round_key, player_id) do update
      set segment = excluded.segment, car_id = excluded.car_id,
          car_name = excluded.car_name, created_at = now();
  exception when unique_violation then
    raise exception '這輛車在同一段比賽只能使用一次';
  end;
  return jsonb_build_object(
    'ok', true, 'my_car_id', p_car_id, 'car_name', v_car_name,
    'round_key', v_round_key, 'segment', p_segment);
end;
$$;

-- 查某回合選車進度。全員 = state.players 全部正式玩家；
-- 未全員選完時 picks 只含自己的選擇（picked_player_ids 可見，
-- 讓前端顯示誰已選），全員選完 revealed=true 才公佈全部。
create or replace function public.get_car_picks(
  p_code text, p_token text, p_round_key text)
returns jsonb language plpgsql security definer
set search_path = public
as $$
declare
  v_player_id text;
  v_state jsonb;
  v_is_owner boolean;
  v_total integer;
  v_picked jsonb;
  v_picked_count integer;
  v_revealed boolean;
  v_picks jsonb;
  v_my_car_id uuid;
begin
  select o_player_id, o_state, o_is_owner
    into v_player_id, v_state, v_is_owner
  from public.matchroom_require_room_member(p_code, p_token, false);
  select count(*) into v_total
  from jsonb_array_elements(coalesce(v_state->'players','[]'::jsonb));
  select coalesce(jsonb_agg(pk.player_id order by pk.created_at), '[]'::jsonb),
         count(*)
    into v_picked, v_picked_count
  from public.match_car_picks pk
  where pk.room_code = upper(p_code) and pk.round_key = p_round_key
    and exists (select 1
                from jsonb_array_elements(coalesce(v_state->'players','[]'::jsonb)) e
                where e->>'id' = pk.player_id);
  v_revealed := v_total > 0 and v_picked_count >= v_total;
  select coalesce(jsonb_agg(jsonb_build_object(
           'player_id', pk.player_id, 'car_id', pk.car_id,
           'car_name', pk.car_name) order by pk.created_at), '[]'::jsonb)
    into v_picks
  from public.match_car_picks pk
  where pk.room_code = upper(p_code) and pk.round_key = p_round_key
    and (v_revealed or pk.player_id = v_player_id)
    and exists (select 1
                from jsonb_array_elements(coalesce(v_state->'players','[]'::jsonb)) e
                where e->>'id' = pk.player_id);
  select car_id into v_my_car_id from public.match_car_picks
  where room_code = upper(p_code) and round_key = p_round_key
    and player_id = v_player_id;
  return jsonb_build_object(
    'revealed', v_revealed,
    'picked_player_ids', v_picked,
    'picks', v_picks,
    'total_players', v_total,
    'my_car_id', v_my_car_id);
end;
$$;

-- 自己在某 segment 已用過的車 id 陣列（前端灰掉已用車）
create or replace function public.get_my_used_cars(
  p_code text, p_token text, p_segment text)
returns jsonb language plpgsql security definer
set search_path = public
as $$
declare
  v_player_id text;
  v_state jsonb;
  v_is_owner boolean;
begin
  if p_segment not in ('main','overtime') then
    raise exception '選車段別只能是 main 或 overtime';
  end if;
  select o_player_id, o_state, o_is_owner
    into v_player_id, v_state, v_is_owner
  from public.matchroom_require_room_member(p_code, p_token, false);
  return coalesce((
    select jsonb_agg(distinct car_id)
    from public.match_car_picks
    where room_code = upper(p_code) and segment = p_segment
      and player_id = v_player_id and car_id is not null), '[]'::jsonb);
end;
$$;

-- ============================================================
-- 6. create_match_room：新增 p_pool，建房帶入最新已發布快照
--    先 drop 舊 4 參數版避免 overload 歧義；新版 p_pool 有 default，
--    舊前端以參數名呼叫（不帶 p_pool）仍相容。
-- ============================================================

drop function if exists public.create_match_room(text,text,text,jsonb);

create or replace function public.create_match_room(
  p_code text, p_token text, p_player_id text, p_state jsonb,
  p_pool text default 'all')
returns jsonb language plpgsql security definer
set search_path = public
as $$
declare
  v_pool text := coalesce(nullif(trim(coalesce(p_pool,'')),''), 'all');
  v_version bigint;
  v_snapshot jsonb;
  v_maps jsonb;
begin
  if length(coalesce(p_token,'')) < 24 or p_code !~ '^[A-Z0-9]{6}$' then
    raise exception '房間資料格式錯誤';
  end if;
  if v_pool not in ('all','league') then
    raise exception '地圖池只能是 all 或 league';
  end if;
  if p_state is null or jsonb_typeof(p_state) <> 'object' then
    raise exception '房間資料格式錯誤';
  end if;
  -- 最新已發布快照該池有圖時，伺服器以快照清單取代前端送來的地圖清單
  -- （版本快照只影響新房間；舊房間 state 不受官方更新影響）。
  -- 無版本或該池為空時保留前端 state，相容舊版前端與未發布狀態。
  select version, snapshot into v_version, v_snapshot
  from public.official_map_versions order by version desc limit 1;
  v_maps := coalesce(v_snapshot->v_pool, '[]'::jsonb);
  if v_version is not null and jsonb_array_length(v_maps) > 0 then
    p_state := p_state || jsonb_build_object(
      'mapPool', (select jsonb_agg(e->>'name' order by ord)
                  from jsonb_array_elements(v_maps) with ordinality as t(e, ord)),
      'mapStars', (select coalesce(
                     jsonb_object_agg(e->>'name', (e->>'stars')::integer),
                     '{}'::jsonb)
                   from jsonb_array_elements(v_maps) e),
      'mapCovers', (select coalesce(
                      jsonb_object_agg(e->>'name', e->>'cover_url')
                        filter (where e->>'cover_url' is not null),
                      '{}'::jsonb)
                    from jsonb_array_elements(v_maps) e),
      'officialPool', v_pool,
      'officialVersion', v_version,
      'customMaps', '[]'::jsonb);
  end if;
  insert into public.match_rooms(code, state) values (p_code, p_state);
  insert into public.match_room_members(room_code, player_id, token_hash, is_owner)
  values (p_code, p_player_id, public.matchroom_token_hash(p_token), true);
  return p_state;
end;
$$;

-- ============================================================
-- 7. update_match_room：現行版全文 + 新欄位缺失保留 + 非房主保護
--    （以下函數主體照抄 schema.sql 現行版，僅在標記處加入新邏輯，
--      既有驗證一項未刪）
-- ============================================================

create or replace function public.update_match_room(p_code text,p_token text,p_state jsonb)
returns jsonb language plpgsql security definer
set search_path = public, extensions
as $$
declare
  v_old jsonb; v_member_id text; v_owner boolean; v_player jsonb; v_new_player jsonb;
  v_new_pick jsonb; v_pick_team text; v_is_captain boolean;
  v_old_count integer; v_new_count integer; v_expected_team text; v_expected_action text; v_new_map text;
  v_old_score_count integer; v_new_score_count integer; v_a numeric:=0; v_b numeric:=0;
  v_fa numeric; v_fb numeric; v_tie_team text; v_old_threshold integer; v_new_threshold integer; v_chat_item jsonb; v_member_team text;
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
  select elem->>'team' into v_member_team from jsonb_array_elements(coalesce(v_old->'players','[]'::jsonb)) elem where elem->>'id'=v_member_id limit 1;
  v_old_threshold:=coalesce((v_old->>'overtimeThreshold')::integer,6);
  v_new_threshold:=coalesce((p_state->>'overtimeThreshold')::integer,6);
  if v_new_threshold<0 or v_new_threshold>99 then raise exception '加賽門檻必須為 0～99'; end if;

  if not coalesce(v_owner,false) then
    if coalesce(p_state->'mapPool','[]'::jsonb)<>coalesce(v_old->'mapPool','[]'::jsonb) then raise exception '只有房主可以修改地圖清單'; end if;
    if coalesce(p_state->'carModeEnabled','false'::jsonb)<>coalesce(v_old->'carModeEnabled','false'::jsonb) then raise exception '只有房主可以開關選車模式'; end if;
    if coalesce(p_state->'officialPool','null'::jsonb)<>coalesce(v_old->'officialPool','null'::jsonb) then raise exception '只有房主可以修改官方地圖池'; end if;
    if coalesce(p_state->'officialVersion','null'::jsonb)<>coalesce(v_old->'officialVersion','null'::jsonb) then raise exception '只有房主可以修改官方地圖版本'; end if;
    if v_new_threshold<>v_old_threshold then raise exception '只有房主可以修改加賽門檻'; end if;
    if v_member_team not in ('A','B') and coalesce(p_state->'chat','[]'::jsonb)<>coalesce(v_old->'chat','[]'::jsonb) then raise exception '觀眾不能使用隊伍聊天室'; end if;
    for v_chat_item in select value from jsonb_array_elements(coalesce(p_state->'chat','[]'::jsonb)) loop
      if v_chat_item->>'team' is distinct from v_member_team then raise exception '只能發送自己隊伍的聊天室訊息'; end if;
    end loop;
    if coalesce(p_state->>'round','1')<>coalesce(v_old->>'round','1')
      or coalesce(p_state->>'status','waiting')<>coalesce(v_old->>'status','waiting')
      or coalesce(p_state->'scores','{}'::jsonb)<>coalesce(v_old->'scores','{}'::jsonb)
      or coalesce(p_state->'bestFinish','{}'::jsonb)<>coalesce(v_old->'bestFinish','{}'::jsonb) then
      raise exception '只有房主可以開始比賽或提交成績';
    end if;
    if coalesce(p_state->>'matchPhase','')<>coalesce(v_old->>'matchPhase','')
       and not (coalesce(p_state->'mapPicks','[]'::jsonb)<>coalesce(v_old->'mapPicks','[]'::jsonb)
                and jsonb_array_length(coalesce(p_state->'mapPicks','[]'::jsonb))=6
                and p_state->>'matchPhase'='initial_maps')
       and not (coalesce(p_state->'scoreMapPicks','[]'::jsonb)<>coalesce(v_old->'scoreMapPicks','[]'::jsonb)
                and p_state->>'matchPhase'='score_map_active') then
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
    if p_state->>'matchPhase'<>'draft' then raise exception '比賽必須從開場選圖階段開始'; end if;
    if not exists(select 1 from jsonb_array_elements(p_state->'players') e where e->>'team'='A' and coalesce((e->>'captain')::boolean,false))
      or not exists(select 1 from jsonb_array_elements(p_state->'players') e where e->>'team'='B' and coalesce((e->>'captain')::boolean,false)) then raise exception 'A、B 隊都必須先指定隊長'; end if;
  end if;

  -- 開場六步驟：A 選王圖、B 選王圖、B Ban、A Ban、B Ban、A Ban。
  if coalesce(p_state->'mapPicks','[]'::jsonb)<>coalesce(v_old->'mapPicks','[]'::jsonb) then
    v_old_count:=jsonb_array_length(coalesce(v_old->'mapPicks','[]'::jsonb));
    v_new_count:=jsonb_array_length(coalesce(p_state->'mapPicks','[]'::jsonb));
    if coalesce(v_old->>'matchPhase','draft')<>'draft' or v_new_count<>v_old_count+1 or v_old_count>=6 then raise exception '開場選圖／Ban 必須依序操作'; end if;
    select elem into v_new_pick from jsonb_array_elements(p_state->'mapPicks') with ordinality t(elem,ord) where ord=v_new_count;
    v_pick_team:=v_new_pick->>'team';v_new_map:=v_new_pick->>'map';
    v_expected_team:=case v_old_count when 0 then 'A' when 1 then 'B' when 2 then 'B' when 3 then 'A' when 4 then 'B' when 5 then 'A' end;
    v_expected_action:=case when v_old_count<2 then 'pick' else 'ban' end;
    if v_pick_team is distinct from v_expected_team or v_new_pick->>'action' is distinct from v_expected_action then raise exception '開場選圖／Ban 順序錯誤'; end if;
    if v_new_map is null or not exists(select 1 from jsonb_array_elements_text(v_old->'mapPool') as m(value) where m.value=v_new_map) then raise exception '所選地圖不在地圖清單中'; end if;
    if exists(select 1 from jsonb_array_elements(coalesce(v_old->'mapPicks','[]'::jsonb)) e where e->>'map'=v_new_map) then raise exception '地圖已被選擇或 Ban'; end if;
    select exists(select 1 from jsonb_array_elements(v_old->'players') e where e->>'id'=v_member_id and e->>'team'=v_expected_team and coalesce((e->>'captain')::boolean,false)) into v_is_captain;
    if not v_is_captain then raise exception '只有輪到的隊伍隊長可以操作開場選圖／Ban'; end if;
    if v_new_count=6 then
      if p_state->>'matchPhase'<>'initial_maps' or (p_state->>'initialMapIndex')::integer<>0 or p_state->>'currentMap' is distinct from (p_state->'mapPicks'->0->>'map') then raise exception '六步驟完成後必須先開始第一張王圖'; end if;
    elsif p_state->>'matchPhase'<>'draft' then raise exception '六步驟完成前不可進入比賽地圖階段'; end if;
  end if;

  -- 開場兩張王圖跑完後，才允許依累積總分由落後方隊長選後續地圖。
  if coalesce(p_state->'scoreMapPicks','[]'::jsonb)<>coalesce(v_old->'scoreMapPicks','[]'::jsonb) then
    v_old_score_count:=jsonb_array_length(coalesce(v_old->'scoreMapPicks','[]'::jsonb));
    v_new_score_count:=jsonb_array_length(coalesce(p_state->'scoreMapPicks','[]'::jsonb));
    if coalesce(v_old->>'matchPhase','')<>'score_pick' or v_new_score_count<>v_old_score_count+1 then raise exception '目前不是落後方選圖階段'; end if;
    if jsonb_array_length(coalesce(v_old->'mapPicks','[]'::jsonb))<>6 or coalesce(v_old->>'initialMapIndex','0')::integer<>1 then raise exception '必須先完成兩張開場王圖'; end if;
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

  -- 非房主只收到自己隊伍的聊天室；寫回時把另一隊原本的訊息合併回去，避免覆蓋。
  if not coalesce(v_owner,false) then
    p_state := jsonb_set(p_state,'{chat}',(
      select coalesce(jsonb_agg(x.elem order by x.ord),'[]'::jsonb)
      from jsonb_array_elements(coalesce(v_old->'chat','[]'::jsonb)) with ordinality x(elem,ord)
      where x.elem->>'team' is distinct from v_member_team
    ) || coalesce(p_state->'chat','[]'::jsonb),true);
  end if;
  -- raceTimes 僅能由 submit_match_result 修改；一般同步保留資料庫最新值，避免舊快照覆蓋提交。
  p_state := jsonb_set(p_state,'{raceTimes}',coalesce(v_old->'raceTimes','{}'::jsonb),true);
  update public.match_rooms set state=p_state,updated_at=now() where code=upper(p_code);
  return public.matchroom_redact_state(p_state,v_member_id);
end;
$$;

-- ============================================================
-- 8. 權限：RPC 開放 anon/authenticated（內部驗證把關），
--    內部輔助函數不開放，資料表維持全關閉（見第 1 節）
-- ============================================================

revoke all on function public.matchroom_require_admin() from public;
revoke all on function public.matchroom_audit(text,text,jsonb) from public;
revoke all on function public.matchroom_current_snapshot() from public;
revoke all on function public.matchroom_snapshot_diff(jsonb,jsonb) from public;
revoke all on function public.matchroom_publish_internal(text,text) from public;
revoke all on function public.matchroom_require_room_member(text,text,boolean) from public;

revoke all on function public.matchroom_is_admin() from public;
revoke all on function public.admin_get_overview() from public;
revoke all on function public.admin_list_maps() from public;
revoke all on function public.admin_upsert_map(uuid,text,integer,text,boolean) from public;
revoke all on function public.admin_delete_map(uuid) from public;
revoke all on function public.admin_set_pool(text,uuid,boolean,integer) from public;
revoke all on function public.admin_remove_from_pool(text,uuid) from public;
revoke all on function public.admin_publish_version(text) from public;
revoke all on function public.admin_list_versions() from public;
revoke all on function public.admin_restore_version(bigint) from public;
revoke all on function public.get_official_pool(text) from public;
revoke all on function public.admin_list_cars() from public;
revoke all on function public.admin_upsert_car(uuid,text,text,boolean,integer) from public;
revoke all on function public.admin_delete_car(uuid) from public;
revoke all on function public.get_official_cars() from public;
revoke all on function public.submit_car_pick(text,text,text,text,uuid) from public;
revoke all on function public.get_car_picks(text,text,text) from public;
revoke all on function public.get_my_used_cars(text,text,text) from public;
revoke all on function public.create_match_room(text,text,text,jsonb,text) from public;
revoke all on function public.update_match_room(text,text,jsonb) from public;

grant execute on function public.matchroom_is_admin() to anon, authenticated;
grant execute on function public.admin_get_overview() to anon, authenticated;
grant execute on function public.admin_list_maps() to anon, authenticated;
grant execute on function public.admin_upsert_map(uuid,text,integer,text,boolean) to anon, authenticated;
grant execute on function public.admin_delete_map(uuid) to anon, authenticated;
grant execute on function public.admin_set_pool(text,uuid,boolean,integer) to anon, authenticated;
grant execute on function public.admin_remove_from_pool(text,uuid) to anon, authenticated;
grant execute on function public.admin_publish_version(text) to anon, authenticated;
grant execute on function public.admin_list_versions() to anon, authenticated;
grant execute on function public.admin_restore_version(bigint) to anon, authenticated;
grant execute on function public.get_official_pool(text) to anon, authenticated;
grant execute on function public.admin_list_cars() to anon, authenticated;
grant execute on function public.admin_upsert_car(uuid,text,text,boolean,integer) to anon, authenticated;
grant execute on function public.admin_delete_car(uuid) to anon, authenticated;
grant execute on function public.get_official_cars() to anon, authenticated;
grant execute on function public.submit_car_pick(text,text,text,text,uuid) to anon, authenticated;
grant execute on function public.get_car_picks(text,text,text) to anon, authenticated;
grant execute on function public.get_my_used_cars(text,text,text) to anon, authenticated;
grant execute on function public.create_match_room(text,text,text,jsonb,text) to anon, authenticated;
grant execute on function public.update_match_room(text,text,jsonb) to anon, authenticated;
