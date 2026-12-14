-- 운영 대시보드: 유저 조회 · 유저 통계 (2026-12-14).
--
-- 메인 전투 스테이지는 서버 백업(player_saves.data, text 로 된 JSON)의 state 안에만 있다.
--   state.district (1~10) · state.stage (1~20) · state.loop (0 = 일반, 1+ = 하드 N바퀴)
--   state.bestStage = 가장 멀리 간 진행 번호 = loop×200 + (district−1)×20 + stage (일반 1-1 = 1, 일반 10-20 = 200)
-- 세이브 JSON 은 유저당 최대 2MB 라 조회할 때마다 파싱하면 느리다. 그래서 player_saves 에 진행 열을 두고
-- 저장될 때마다 트리거가 채운다 (앱 · save-sync 는 바꿀 필요 없음). 파싱에 실패해도 저장은 막지 않는다.
--
-- 이 파일 하나를 SQL Editor 에서 실행한다 (20261211090000_ops_nickname.sql 다음).
-- 맨 아래 「기존 세이브 채우기」 update 가 시간 제한에 걸리면, 그 아래 주석의 나눠 실행하는 문장을 여러 번 돌린다.
-- 유저 상세가 느리면 20261214090100_ops_players_index.sql 도 따로 실행한다.

-- ───────────────────────── 세이브 진행 열 ─────────────────────────
alter table public.player_saves
  add column if not exists st_district int,
  add column if not exists st_stage int,
  add column if not exists st_loop int,
  add column if not exists st_best int,
  add column if not exists st_xp double precision,
  add column if not exists st_kills bigint,
  add column if not exists st_parsed_at timestamptz;

-- 세이브 문자열에서 진행 값만 꺼낸다. 잘못된 JSON 이면 null.
create or replace function public.ops_save_progress(p_data text)
returns jsonb
language plpgsql immutable
set search_path = public, pg_temp
as $$
declare
  s jsonb;
  v_int text := '^-?[0-9]+(\.[0-9]+)?$';
begin
  if p_data is null or p_data = '' then return null; end if;
  begin
    s := p_data::jsonb -> 'state';
  exception when others then
    return null;
  end;
  if s is null or jsonb_typeof(s) <> 'object' then return null; end if;
  return jsonb_build_object(
    'district', case when (s->>'district') ~ v_int then floor((s->>'district')::numeric)::int end,
    'stage',    case when (s->>'stage') ~ v_int then floor((s->>'stage')::numeric)::int end,
    'loop',     case when (s->>'loop') ~ v_int then floor((s->>'loop')::numeric)::int end,
    'best',     case when (s->>'bestStage') ~ v_int then floor((s->>'bestStage')::numeric)::int end,
    'xp',       case when (s->>'xp') ~ v_int then (s->>'xp')::double precision end,
    'kills',    case when (s->>'totalKills') ~ v_int then floor((s->>'totalKills')::numeric)::bigint end);
end $$;

create or replace function public.ops_save_progress_trg()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
declare
  p jsonb;
begin
  begin
    p := public.ops_save_progress(new.data);
    if p is not null then
      new.st_district := (p->>'district')::int;
      new.st_stage := (p->>'stage')::int;
      new.st_loop := (p->>'loop')::int;
      new.st_best := (p->>'best')::int;
      new.st_xp := (p->>'xp')::double precision;
      new.st_kills := (p->>'kills')::bigint;
    end if;
    new.st_parsed_at := now();
  exception when others then
    -- 진행 열 계산이 실패해도 백업 저장은 그대로 진행한다
    null;
  end;
  return new;
end $$;

drop trigger if exists player_saves_progress on public.player_saves;
create trigger player_saves_progress
  before insert or update of data on public.player_saves
  for each row execute function public.ops_save_progress_trg();

-- 진행 번호 → 구역 묶음 (1~10 = 일반 구역, 11 = 하드)
create or replace function public.ops_stage_band(p int)
returns int
language sql immutable
as $$ select case when p is null or p < 1 then null when p > 200 then 11 else (p - 1) / 20 + 1 end $$;

-- ───────────────────────── 유저 목록 ─────────────────────────
-- p_sort: seen(최근 접속) · new(가입) · level · stage · cp · paid · coins · credits
create or replace function public.ops_players(
  p_q text default null,
  p_sort text default 'seen',
  p_active_days int default null,
  p_payer boolean default null,
  p_limit int default 50,
  p_offset int default 0)
returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
declare
  q text := nullif(btrim(coalesce(p_q, '')), '');
  lim int := greatest(1, least(coalesce(p_limit, 50), 200));
  off int := greatest(0, coalesce(p_offset, 0));
  r jsonb;
begin
  perform public.ops_assert_admin();

  with pay as (
    select ip.user_id, count(*) as pay_count,
           coalesce(sum(coalesce(pr.price_krw, 0)) filter (where ip.refunded_at is null), 0) as paid_krw,
           max(ip.created_at) as last_paid_at
    from public.iap_purchases ip
    left join public.ops_products pr on pr.product_id = ip.product_id
    where ip.user_id is not null and not public.ops_is_test_purchase(ip.environment)
    group by ip.user_id
  ), base as (
    select u.id as user_id, u.created_at, coalesce(u.is_anonymous, false) as anonymous,
           coalesce(nullif(btrim(pp.nickname), ''), nullif(btrim(pf.nickname), '')) as nick,
           w.synced_at, w.app_version, w.merchant_level, w.violations,
           w.coins, w.credits, w.fame, w.chrome, w.food, w.chips, w.blueprint_shards, w.transcend_cores,
           s.level, s.platform, s.st_district, s.st_stage, s.st_loop, s.st_best, s.updated_at as saved_at,
           pp.combat_power, pp.tier, mp.best_stage as matrix_best,
           coalesce(pay.paid_krw, 0) as paid_krw, coalesce(pay.pay_count, 0) as pay_count, pay.last_paid_at
    from auth.users u
    left join public.player_wallets w on w.user_id = u.id
    left join public.player_saves s on s.user_id = u.id
    left join public.pvp_players pp on pp.user_id = u.id
    left join public.profiles pf on pf.id = u.id
    left join public.matrix_players mp on mp.user_id = u.id
    left join pay on pay.user_id = u.id
  ), f as (
    select * from base
    where (q is null or nick ilike '%' || q || '%' or user_id::text ilike q || '%')
      and (p_active_days is null or synced_at > now() - make_interval(days => p_active_days))
      and (p_payer is null or (paid_krw > 0 or pay_count > 0) = p_payer)
  ), pg as (
    select f.*, count(*) over () as total_count
    from f
    order by
      case coalesce(p_sort, 'seen')
        when 'seen' then extract(epoch from synced_at)
        when 'new' then extract(epoch from created_at)
        when 'level' then level::double precision
        when 'stage' then st_best::double precision
        when 'cp' then combat_power::double precision
        when 'paid' then paid_krw::double precision
        when 'coins' then coins
        when 'credits' then credits
      end desc nulls last,
      user_id
    limit lim offset off
  )
  select jsonb_build_object(
    'total', coalesce((select max(total_count) from pg), (select count(*) from f)),
    'limit', lim,
    'offset', off,
    'rows', coalesce((
      select jsonb_agg((to_jsonb(pg) - 'total_count' - 'nick') || jsonb_build_object('nickname', coalesce(pg.nick, public.ops_nickname(pg.user_id))))
      from pg), '[]'::jsonb)
  ) into r;
  return r;
end $$;

-- ───────────────────────── 유저 한 명 상세 ─────────────────────────
create or replace function public.ops_player(p_uid uuid, p_days int default 30)
returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
declare
  d int := greatest(1, least(coalesce(p_days, 30), 90));
  t0 timestamptz := date_trunc('day', now() at time zone 'Asia/Seoul') at time zone 'Asia/Seoul';
  t_from timestamptz;
  v_state jsonb;
  v_size int;
  r jsonb;
begin
  perform public.ops_assert_admin();
  t_from := t0 - make_interval(days => d - 1);

  -- 세이브 원문에서 몇 가지 더 꺼낸다 (한 명이라 그때 파싱)
  select length(s.data) into v_size from public.player_saves s where s.user_id = p_uid;
  begin
    select s.data::jsonb -> 'state' into v_state from public.player_saves s where s.user_id = p_uid;
  exception when others then
    v_state := null;
  end;

  select jsonb_build_object(
    'user_id', p_uid,
    'days', d,
    'server_time', now(),
    'nickname', public.ops_nickname(p_uid),
    'account', (
      select jsonb_build_object(
        'created_at', u.created_at, 'last_sign_in_at', u.last_sign_in_at,
        'anonymous', coalesce(u.is_anonymous, false),
        'providers', coalesce(u.raw_app_meta_data -> 'providers', '[]'::jsonb))
      from auth.users u where u.id = p_uid),
    'wallet', (select to_jsonb(w) - 'user_id' from public.player_wallets w where w.user_id = p_uid),
    'save', (
      select jsonb_build_object(
        'updated_at', s.updated_at, 'app_version', s.app_version, 'platform', s.platform, 'save_version', s.save_version,
        'level', s.level, 'district', s.st_district, 'stage', s.st_stage, 'loop', s.st_loop, 'best', s.st_best,
        'xp', s.st_xp, 'kills', s.st_kills, 'size', v_size)
      from public.player_saves s where s.user_id = p_uid),
    'state', case when v_state is null then null else jsonb_build_object(
        'race', v_state -> 'race',
        'merchantLevel', v_state -> 'merchantLevel',
        'transcendStars', v_state -> 'transcendStars',
        'petStar', v_state -> 'petStar',
        'implantStar', v_state -> 'implantStar',
        'ripperdocPulls', v_state -> 'ripperdocPulls',
        'breederPulls', v_state -> 'breederPulls',
        'adFree', v_state -> 'adFree',
        'lastSeenAt', v_state -> 'lastSeenAt',
        'stageKills', v_state -> 'stageKills',
        'pvpPoints', v_state -> 'pvpPoints',
        'inventory', case when jsonb_typeof(v_state -> 'inventory') = 'array' then jsonb_array_length(v_state -> 'inventory') end,
        'pets', case when jsonb_typeof(v_state -> 'pets') = 'array' then jsonb_array_length(v_state -> 'pets') end,
        'implants', case when jsonb_typeof(v_state -> 'implants') = 'array' then jsonb_array_length(v_state -> 'implants') end)
      end,
    'pvp', (select to_jsonb(p) - 'snapshot' - 'user_id' from public.pvp_players p where p.user_id = p_uid),
    'matrix', (select to_jsonb(m) - 'user_id' from public.matrix_players m where m.user_id = p_uid),
    'line', (
      select to_jsonb(lm) - 'user_id' || jsonb_build_object('name', l.name, 'number', l.number, 'exp', l.exp)
      from public.line_members lm left join public.lines l on l.id = lm.line_id
      where lm.user_id = p_uid limit 1),
    -- 재화별 획득 · 소모 (1일 · 7일 · 30일 · 90일 = 기록 보관 기간)
    'totals', (
      select coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb)
      from (select currency,
                   coalesce(sum(amount) filter (where amount > 0 and at > now() - interval '1 day'), 0) as earned_1d,
                   coalesce(sum(amount) filter (where amount > 0 and at > now() - interval '7 days'), 0) as earned_7d,
                   coalesce(sum(amount) filter (where amount > 0 and at > now() - interval '30 days'), 0) as earned_30d,
                   coalesce(sum(amount) filter (where amount > 0), 0) as earned_90d,
                   coalesce(-sum(amount) filter (where amount < 0 and at > now() - interval '7 days'), 0) as spent_7d,
                   coalesce(-sum(amount) filter (where amount < 0 and at > now() - interval '30 days'), 0) as spent_30d,
                   coalesce(-sum(amount) filter (where amount < 0), 0) as spent_90d
            from public.currency_ledger
            where user_id = p_uid and at > now() - interval '90 days'
            group by currency) x),
    'sources', (
      select coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb)
      from (select currency, source,
                   coalesce(sum(amount) filter (where amount > 0), 0) as earned,
                   coalesce(-sum(amount) filter (where amount < 0), 0) as spent,
                   count(*) as n
            from public.currency_ledger
            where user_id = p_uid and at >= t_from
            group by currency, source) x),
    'daily', (
      select coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb)
      from (select (at at time zone 'Asia/Seoul')::date as day, currency,
                   coalesce(sum(amount) filter (where amount > 0), 0) as earned,
                   coalesce(-sum(amount) filter (where amount < 0), 0) as spent
            from public.currency_ledger
            where user_id = p_uid and at >= t_from
            group by 1, 2) x),
    'activity', (
      select jsonb_build_object(
        'days_30', count(distinct (at at time zone 'Asia/Seoul')::date) filter (where at > now() - interval '30 days'),
        'days_7', count(distinct (at at time zone 'Asia/Seoul')::date) filter (where at > now() - interval '7 days'),
        'first_at', min(at), 'last_at', max(at))
      from public.currency_ledger
      where user_id = p_uid and at > now() - interval '90 days'),
    'purchases', (
      select coalesce(jsonb_agg(to_jsonb(x) order by x.created_at desc), '[]'::jsonb)
      from (select ip.created_at, ip.product_id, coalesce(pr.name, ip.product_id) as product_name, ip.platform,
                   ip.environment, coalesce(pr.price_krw, 0) as krw, ip.refunded_at
            from public.iap_purchases ip
            left join public.ops_products pr on pr.product_id = ip.product_id
            where ip.user_id = p_uid
            order by ip.created_at desc limit 100) x),
    'flags', (
      select coalesce(jsonb_agg(to_jsonb(x) order by x.at desc), '[]'::jsonb)
      from (select f.at, f.currency, f.reason, f.claimed, f.allowed, f.enforced, f.app_version
            from public.wallet_flags f
            where f.user_id = p_uid
            order by f.at desc limit 50) x)
  ) into r;
  return r;
end $$;

-- ───────────────────────── 유저 통계 ─────────────────────────
-- 임시 테이블을 쓰므로 volatile (읽기만 한다)
create or replace function public.ops_user_stats(p_days int default 30)
returns jsonb
language plpgsql volatile security definer
set search_path = public, pg_temp
as $$
declare
  d int := greatest(1, least(coalesce(p_days, 30), 90));
  t0 timestamptz := date_trunc('day', now() at time zone 'Asia/Seoul') at time zone 'Asia/Seoul';
  t_from timestamptz;
  r_seg jsonb;
  r_prog jsonb;
  r_pay jsonb;
  r_eco jsonb;
  r_top jsonb;
begin
  perform public.ops_assert_admin();
  t_from := t0 - make_interval(days => d - 1);

  create temp table if not exists _ops_u (
    user_id uuid, created_at timestamptz, last_seen timestamptz, level int, best int, band int,
    cp bigint, merchant_level int, tier text, paid boolean, paid_krw numeric) on commit drop;
  truncate _ops_u;
  insert into _ops_u
  select u.id, u.created_at, w.synced_at, s.level, s.st_best, public.ops_stage_band(s.st_best),
         pp.combat_power, w.merchant_level, pp.tier,
         coalesce(pay.krw, 0) > 0 or coalesce(pay.cnt, 0) > 0, coalesce(pay.krw, 0)
  from auth.users u
  left join public.player_wallets w on w.user_id = u.id
  left join public.player_saves s on s.user_id = u.id
  left join public.pvp_players pp on pp.user_id = u.id
  left join (
    select ip.user_id, count(*) as cnt, sum(coalesce(pr.price_krw, 0)) filter (where ip.refunded_at is null) as krw
    from public.iap_purchases ip left join public.ops_products pr on pr.product_id = ip.product_id
    where ip.user_id is not null and not public.ops_is_test_purchase(ip.environment)
    group by ip.user_id) pay on pay.user_id = u.id;

  -- 활동 구간
  select jsonb_build_object(
    'accounts', count(*),
    'with_wallet', count(*) filter (where last_seen is not null),
    'with_save', count(*) filter (where level is not null or best is not null),
    'with_stage', count(*) filter (where best is not null),
    'active_1d', count(*) filter (where last_seen > now() - interval '1 day'),
    'active_7d', count(*) filter (where last_seen > now() - interval '7 days'),
    'active_30d', count(*) filter (where last_seen > now() - interval '30 days'),
    'dormant', count(*) filter (where last_seen <= now() - interval '7 days' and last_seen > now() - interval '30 days'),
    'churned', count(*) filter (where last_seen <= now() - interval '30 days'),
    'never', count(*) filter (where last_seen is null),
    'new_period', count(*) filter (where created_at >= t_from),
    'payers', count(*) filter (where paid),
    'level_avg', avg(level), 'level_p50', percentile_cont(0.5) within group (order by level),
    'best_avg', avg(best), 'best_p50', percentile_cont(0.5) within group (order by best),
    'best_p90', percentile_cont(0.9) within group (order by best), 'best_max', max(best),
    'active_days', (
      -- 기간 안에 접속(재화 기록)한 날 수별 유저
      select coalesce(jsonb_agg(jsonb_build_object('bucket', b, 'users', n) order by b), '[]'::jsonb)
      from (select case when days = 1 then 1 when days <= 3 then 2 when days <= 7 then 3 when days <= 14 then 4 else 5 end as b, count(*) as n
            from (select user_id, count(distinct (at at time zone 'Asia/Seoul')::date) as days
                  from public.currency_ledger where at >= t_from group by user_id) a
            group by 1) x))
  into r_seg
  from _ops_u;

  -- 진행도
  select jsonb_build_object(
    'bands', (
      -- 최고 도달 구역별: 전체 · 최근 7일 접속 · 7일 넘게 안 들어온 유저(이탈 지점)
      select coalesce(jsonb_agg(jsonb_build_object('band', band, 'users', n, 'active7', a7, 'left7', l7) order by band), '[]'::jsonb)
      from (select band, count(*) as n,
                   count(*) filter (where last_seen > now() - interval '7 days') as a7,
                   count(*) filter (where last_seen <= now() - interval '7 days') as l7
            from _ops_u where band is not null group by band) x),
    'stages', (
      -- 최근 7일 접속 유저의 진행 번호(1~200, 하드는 201+) 분포 · 일반 구간은 5단계 단위
      select coalesce(jsonb_agg(jsonb_build_object('from', b * 5 + 1, 'to', b * 5 + 5, 'users', n) order by b), '[]'::jsonb)
      from (select (least(best, 201) - 1) / 5 as b, count(*) as n
            from _ops_u where best >= 1 and last_seen > now() - interval '7 days' group by 1) x),
    'by_age', (
      -- 가입 후 지난 날짜별 평균 진행
      select coalesce(jsonb_agg(to_jsonb(x) order by x.bucket), '[]'::jsonb)
      from (select case when age < 1 then 0 when age < 3 then 1 when age < 7 then 2 when age < 14 then 3 when age < 30 then 4 else 5 end as bucket,
                   count(*) as users,
                   avg(level) as level_avg,
                   avg(best) as best_avg,
                   percentile_cont(0.5) within group (order by best) as best_p50,
                   count(*) filter (where last_seen > now() - interval '7 days') as active7
            from (select *, extract(epoch from now() - created_at) / 86400 as age from _ops_u) a
            where best is not null or level is not null
            group by 1) x),
    'merchant', (
      select coalesce(jsonb_agg(jsonb_build_object('from', b * 5 + 1, 'to', b * 5 + 5, 'users', n) order by b), '[]'::jsonb)
      from (select (greatest(merchant_level, 1) - 1) / 5 as b, count(*) as n
            from _ops_u where merchant_level is not null and last_seen > now() - interval '7 days' group by 1) x),
    'tiers', (
      select coalesce(jsonb_agg(jsonb_build_object('tier', tier, 'users', n) order by n desc), '[]'::jsonb)
      from (select coalesce(tier, '없음') as tier, count(*) as n from _ops_u where cp is not null group by 1) x),
    'cp', (
      select jsonb_build_object('users', count(*), 'avg', avg(cp),
                                'p50', percentile_cont(0.5) within group (order by cp),
                                'p90', percentile_cont(0.9) within group (order by cp), 'max', max(cp))
      from _ops_u where cp is not null))
  into r_prog;

  -- 결제자 vs 비결제자
  select coalesce(jsonb_agg(to_jsonb(x) order by x.paid desc), '[]'::jsonb) into r_pay
  from (select paid, count(*) as users,
               avg(level) as level_avg,
               avg(best) as best_avg,
               percentile_cont(0.5) within group (order by best) as best_p50,
               avg(cp) as cp_avg,
               count(*) filter (where last_seen > now() - interval '7 days') as active7,
               avg(extract(epoch from now() - created_at) / 86400) as age_avg,
               coalesce(sum(paid_krw), 0) as krw
        from _ops_u where last_seen is not null group by paid) x;

  -- 유저 1인당 하루 획득량 (기간 안에 그 재화를 얻은 날 기준)
  select coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb) into r_eco
  from (
    select currency, count(*) as users,
           avg(per_day) as avg, percentile_cont(0.5) within group (order by per_day) as p50,
           percentile_cont(0.9) within group (order by per_day) as p90, max(per_day) as max,
           avg(total) as total_avg
    from (select user_id, currency, sum(earned) as total, sum(earned) / count(*) as per_day
          from (select user_id, currency, (at at time zone 'Asia/Seoul')::date as day, sum(amount) as earned
                from public.currency_ledger
                where at >= t_from and amount > 0
                group by 1, 2, 3) dd
          group by 1, 2) pu
    group by currency) x;

  -- 진행 상위
  select coalesce(jsonb_agg(to_jsonb(x) order by x.best desc, x.level desc nulls last), '[]'::jsonb) into r_top
  from (select u.user_id, public.ops_nickname(u.user_id) as nickname, u.level, u.best, u.cp, u.last_seen, u.paid_krw
        from _ops_u u where u.best is not null
        order by u.best desc, u.level desc nulls last limit 20) x;

  return jsonb_build_object(
    'days', d,
    'from', (t_from at time zone 'Asia/Seoul')::date,
    'server_time', now(),
    'segments', r_seg,
    'progress', r_prog,
    'payers', r_pay,
    'earn', r_eco,
    'top', r_top);
end $$;

revoke all on function public.ops_players(text, text, int, boolean, int, int) from public, anon;
revoke all on function public.ops_player(uuid, int) from public, anon;
revoke all on function public.ops_user_stats(int) from public, anon;
grant execute on function public.ops_players(text, text, int, boolean, int, int) to authenticated;
grant execute on function public.ops_player(uuid, int) to authenticated;
grant execute on function public.ops_user_stats(int) to authenticated;

-- ───────────────────────── 기존 세이브 채우기 (한 번) ─────────────────────────
-- 트리거는 다음 백업부터 채운다. 지금 있는 세이브는 아래로 한 번 채운다.
update public.player_saves s
set st_district = (p->>'district')::int, st_stage = (p->>'stage')::int, st_loop = (p->>'loop')::int,
    st_best = (p->>'best')::int, st_xp = (p->>'xp')::double precision, st_kills = (p->>'kills')::bigint,
    st_parsed_at = now()
from (select user_id, public.ops_save_progress(data) as p from public.player_saves where st_parsed_at is null) x
where x.user_id = s.user_id;

-- 위 문장이 시간 제한에 걸리면 이것을 「0 rows」가 나올 때까지 여러 번 실행:
-- update public.player_saves s
-- set st_district = (p->>'district')::int, st_stage = (p->>'stage')::int, st_loop = (p->>'loop')::int,
--     st_best = (p->>'best')::int, st_xp = (p->>'xp')::double precision, st_kills = (p->>'kills')::bigint,
--     st_parsed_at = now()
-- from (select user_id, public.ops_save_progress(data) as p from public.player_saves
--       where st_parsed_at is null limit 1000) x
-- where x.user_id = s.user_id;
