-- 운영 대시보드 · 리스크 관리 탭 (2026-12-08). ops-dashboard/index.html 의 「리스크 관리」가 1분마다 부른다.
-- 값만 돌려주고, 정상 · 주의 · 위험 판정 기준은 index.html 의 RISK_RULES 에 있다 (기준을 바꿀 때 SQL을 건드리지 않게).
-- 20261208130000_ops_dashboard.sql (ops_admins · ops_assert_admin) 다음에 적용한다.

-- 「획득 이상치」는 player_wallets.merchant_level 을 쓴다 (20261208135000_wallet_merchant_level.sql 과 같은 열, 먼저 적용해도 안전)
alter table public.player_wallets add column if not exists merchant_level int
  check (merchant_level is null or merchant_level between 1 and 50);

-- 무기상 1회 거래 비용(코인). src/game/data/merchant.ts 의 tradeCost 와 같은 식:
-- 50 × 1.36^(Lv−1), Lv31부터는 × 1.2^(Lv−30)
create or replace function public.ops_trade_cost(p_level int)
returns numeric
language sql immutable
as $$
  select round(case
    when greatest(coalesce(p_level, 1), 1) <= 30 then 50 * power(1.36::numeric, greatest(coalesce(p_level, 1), 1) - 1)
    else 50 * power(1.36::numeric, 29) * power(1.2::numeric, least(p_level, 50) - 30)
  end);
$$;

-- '1.2.0' → {1,2,0}. 숫자 형식이 아니면 null
create or replace function public.ops_version_arr(v text)
returns int[]
language sql immutable
as $$
  select case when v ~ '^\d+(\.\d+)*$' then string_to_array(v, '.')::int[] end;
$$;

create or replace function public.ops_risk()
returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
declare
  m jsonb := '{}'::jsonb;
  lists jsonb := '{}'::jsonb;
  t0 timestamptz := date_trunc('day', now() at time zone 'Asia/Seoul') at time zone 'Asia/Seoul';
  v_week int := public.pvp_week_of(now());
  v_week_start timestamptz := to_timestamp(345600 + v_week::bigint * 604800);
  v_latest int[];
  v_tmp jsonb;
begin
  perform public.ops_assert_admin();

  -- ───────── 트래픽 ─────────
  select m || jsonb_build_object(
    'active_15m', count(distinct user_id) filter (where at > now() - interval '15 minutes'),
    'active_15m_yday', count(distinct user_id) filter (where at > now() - interval '1 day 15 minutes' and at <= now() - interval '1 day'),
    'active_15m_lastweek', count(distinct user_id) filter (where at > now() - interval '7 days 15 minutes' and at <= now() - interval '7 days'))
  into m
  from public.currency_ledger
  where at > now() - interval '7 days 15 minutes';

  select m || jsonb_build_object(
    'dau7_avg', coalesce(avg(n) filter (where day >= (t0 - interval '7 days')::date and day < t0::date), 0),
    'dau7_prev_avg', coalesce(avg(n) filter (where day >= (t0 - interval '14 days')::date and day < (t0 - interval '7 days')::date), 0))
  into m
  from (
    select (at at time zone 'Asia/Seoul')::date as day, count(distinct user_id) as n
    from public.currency_ledger where at >= t0 - interval '14 days' and at < t0 group by 1) d;

  select m || jsonb_build_object(
    'signups_1h', count(*) filter (where created_at > now() - interval '1 hour'),
    'signups_1h_anon', count(*) filter (where created_at > now() - interval '1 hour' and coalesce(is_anonymous, false)),
    'signups_hourly_avg7', count(*) filter (where created_at > now() - interval '7 days') / 168.0,
    'signups_24h', count(*) filter (where created_at > now() - interval '24 hours' and created_at < now() - interval '1 hour'))
  into m
  from auth.users u;

  select m || jsonb_build_object(
    'd1_cohort', coalesce(sum(cohort), 0),
    'd1_returned', coalesce(sum(d1), 0))
  into m
  from (
    select c.day, count(*) as cohort,
           count(*) filter (where exists (
             select 1 from public.currency_ledger l
             where l.user_id = c.id
               and l.at >= (c.day + 1)::timestamp at time zone 'Asia/Seoul'
               and l.at <  (c.day + 2)::timestamp at time zone 'Asia/Seoul')) as d1
    from (select id, (created_at at time zone 'Asia/Seoul')::date as day from auth.users
          where created_at >= t0 - interval '8 days' and created_at < t0 - interval '1 day') c
    group by c.day) x;

  -- ───────── 시스템 · DB ─────────
  select m || jsonb_build_object(
    'db_connections', (select count(*) from pg_stat_activity),
    'db_max_connections', current_setting('max_connections')::int,
    'db_long_queries', (select count(*) from pg_stat_activity
                        where state = 'active' and pid <> pg_backend_pid() and query_start < now() - interval '30 seconds'
                          and backend_type = 'client backend'),
    'db_idle_in_tx', (select count(*) from pg_stat_activity
                      where state like 'idle in transaction%' and state_change < now() - interval '5 minutes'),
    'db_size_bytes', pg_database_size(current_database()))
  into m;

  select coalesce(jsonb_agg(to_jsonb(x) order by x.bytes desc), '[]'::jsonb) into v_tmp
  from (select c.relname as name, pg_total_relation_size(c.oid) as bytes, c.reltuples::bigint as rows_est
        from pg_class c join pg_namespace n on n.oid = c.relnamespace
        where n.nspname = 'public' and c.relkind = 'r'
        order by pg_total_relation_size(c.oid) desc limit 8) x;
  lists := lists || jsonb_build_object('tables', v_tmp);

  -- 서버 백업 지연: 최근 15분 접속(지갑 동기화)했는데 백업이 40분 넘게 없는 유저 (앱은 10분마다 백업)
  select m || jsonb_build_object(
    'backup_active', count(*),
    'backup_stale', count(*) filter (where s.updated_at is null or s.updated_at < now() - interval '40 minutes'))
  into m
  from public.player_wallets w
  left join public.player_saves s on s.user_id = w.user_id
  where w.synced_at > now() - interval '15 minutes'
    and w.created_at < now() - interval '40 minutes';

  -- 앱 버전: 24시간 안에 보인 가장 높은 버전 기준. 「몇 단계 뒤」는 그 사이에 있는 버전 수
  -- (공지한 버전 app_releases + 30일 안에 접속에 쓰인 버전). 최신보다 5단계 이상 낮으면 오래된 버전으로 본다
  select max(public.ops_version_arr(app_version)) into v_latest
  from public.player_wallets where synced_at > now() - interval '24 hours';
  with vs as (
    select distinct public.ops_version_arr(v) as a
    from (select version as v from public.app_releases
          union select app_version from public.player_wallets where synced_at > now() - interval '30 days') z
    where public.ops_version_arr(v) is not null and public.ops_version_arr(v) <= v_latest
  ), ranked as (
    select a, (row_number() over (order by a desc) - 1)::int as behind from vs
  ), u as (
    select public.ops_version_arr(app_version) as a
    from public.player_wallets where synced_at > now() - interval '7 days'
  )
  select m || jsonb_build_object(
    'latest_version', array_to_string(v_latest, '.'),
    'version_users', count(*),
    'version_old', count(*) filter (where u.a < v_latest),
    'version_behind5', count(*) filter (where r.behind >= 5),
    'version_oldest', array_to_string(min(u.a), '.'),
    'version_unknown', count(*) filter (where u.a is null))
  into m
  from u left join ranked r on r.a = u.a;

  -- 강제 업데이트 설정
  select m || jsonb_build_object(
    'min_version_android', (select value from public.app_config where key = 'min_version_android'),
    'min_version_ios', (select value from public.app_config where key = 'min_version_ios'))
  into m;

  -- 주간 정산 (월 09:05 KST 에 지난주 정산). 이번 주가 시작되고 1시간이 지났는데 지난주 기록이 없으면 누락
  select m || jsonb_build_object(
    'week_started_min', floor(extract(epoch from now() - v_week_start) / 60),
    'pvp_last_settled', (select max(week) from public.pvp_weeks),
    'matrix_last_settled', (select max(week) from public.matrix_weeks),
    'expected_settled', v_week - 1)
  into m;

  -- pg_cron 작업 상태
  if to_regclass('cron.job_run_details') is not null then
    execute $q$
      select coalesce(jsonb_agg(to_jsonb(x) order by x.failures_24h desc, x.jobname), '[]'::jsonb)
      from (
        select j.jobname, j.schedule, j.active,
               max(d.start_time) as last_run,
               (array_agg(d.status order by d.start_time desc))[1] as last_status,
               left((array_agg(d.return_message order by d.start_time desc) filter (where d.status = 'failed'))[1], 160) as last_error,
               count(*) filter (where d.status = 'failed' and d.start_time > now() - interval '24 hours') as failures_24h,
               count(*) filter (where d.status = 'succeeded' and d.start_time > now() - interval '24 hours') as ok_24h
        from cron.job j
        left join cron.job_run_details d on d.jobid = j.jobid and d.start_time > now() - interval '8 days'
        group by j.jobid, j.jobname, j.schedule, j.active) x
    $q$ into v_tmp;
    lists := lists || jsonb_build_object('cron', v_tmp);
    m := m || jsonb_build_object('cron_available', true,
      'cron_failures_24h', (select coalesce(sum((e ->> 'failures_24h')::int), 0) from jsonb_array_elements(v_tmp) e),
      'cron_jobs', jsonb_array_length(v_tmp));
  else
    m := m || jsonb_build_object('cron_available', false);
    lists := lists || jsonb_build_object('cron', '[]'::jsonb);
  end if;

  -- pg_net 외부 호출 (신고 알림 등) 실패
  if to_regclass('net._http_response') is not null then
    execute $q$
      select jsonb_build_object(
        'http_total_24h', count(*),
        'http_failed_24h', count(*) filter (where status_code is null or status_code >= 400 or timed_out or error_msg is not null))
      from net._http_response where created > now() - interval '24 hours'
    $q$ into v_tmp;
    m := m || v_tmp;
  end if;

  -- 팀 임무: 모집 마감이 1시간 넘게 지났는데 결과가 안 난 것 (정산 누락)
  select m || jsonb_build_object(
    'missions_stuck', count(*) filter (where status = 'recruiting' and recruit_ends_at < now() - interval '1 hour'),
    'missions_24h', count(*) filter (where created_at > now() - interval '24 hours'),
    'missions_failed_24h', count(*) filter (where status = 'failed' and resolved_at > now() - interval '24 hours'),
    'missions_success_24h', count(*) filter (where status = 'success' and resolved_at > now() - interval '24 hours'))
  into m
  from public.line_team_missions;

  -- 환불 회수 미적용 (1시간 이상)
  select m || jsonb_build_object(
    'revocations_stale', count(*) filter (where applied_at is null and created_at < now() - interval '1 hour'),
    'revocations_pending', count(*) filter (where applied_at is null))
  into m
  from public.iap_revocations;

  -- ───────── 경제 ─────────
  select m || jsonb_build_object(
    'flags_1h', count(*) filter (where at > now() - interval '1 hour'),
    'flags_24h', count(*) filter (where at > now() - interval '24 hours'),
    'flags_hourly_avg7', count(*) / 168.0,
    'flags_iap_unverified_24h', count(*) filter (where reason = 'iap_unverified' and at > now() - interval '24 hours'),
    'flags_coupon_unverified_24h', count(*) filter (where reason = 'coupon_unverified' and at > now() - interval '24 hours'),
    'flags_credit_cap_24h', count(*) filter (where reason = 'credit_cap' and at > now() - interval '24 hours'),
    'flags_mismatch_24h', count(*) filter (where reason = 'mismatch' and at > now() - interval '24 hours'),
    'flags_negative_24h', count(*) filter (where reason = 'negative' and at > now() - interval '24 hours'),
    'flags_rate_24h', count(*) filter (where reason = 'rate' and at > now() - interval '24 hours'),
    'flag_users_24h', count(distinct user_id) filter (where at > now() - interval '24 hours'))
  into m
  from public.wallet_flags where at > now() - interval '7 days';

  -- 잔액 불일치 · 음수를 버전별로 (2026-12-08 진단: 대부분 1.2.1에서 고친 원인이라 구버전 유저가 남아 있는 동안 계속 뜬다).
  -- wallet_flags 에는 버전이 없어 그 유저 지갑의 지금 버전으로 나눈다 (하루 안에 업데이트한 유저는 최신 쪽으로 잡힐 수 있다)
  select m || jsonb_build_object(
    'mismatch_latest_24h', count(*) filter (where public.ops_version_arr(w.app_version) >= v_latest),
    'mismatch_old_24h', count(*) filter (where public.ops_version_arr(w.app_version) < v_latest or public.ops_version_arr(w.app_version) is null),
    'mismatch_latest_users_24h', count(distinct f.user_id) filter (where public.ops_version_arr(w.app_version) >= v_latest),
    'mismatch_latest_key_24h', count(*) filter (where public.ops_version_arr(w.app_version) >= v_latest and f.currency not in ('coins', 'fame', 'chrome', 'food')))
  into m
  from public.wallet_flags f left join public.player_wallets w on w.user_id = f.user_id
  where f.at > now() - interval '24 hours' and f.reason in ('mismatch', 'negative');

  select coalesce(jsonb_agg(to_jsonb(x) order by x.va desc nulls last, x.currency), '[]'::jsonb) into v_tmp
  from (select coalesce(w.app_version, '알 수 없음') as version, public.ops_version_arr(w.app_version) as va, f.currency,
               count(*) as flags, count(distinct f.user_id) as users,
               coalesce(sum(greatest(0, f.claimed - f.allowed)), 0) as diff_sum,
               coalesce(max(greatest(0, f.claimed - f.allowed)), 0) as diff_max
        from public.wallet_flags f left join public.player_wallets w on w.user_id = f.user_id
        where f.at > now() - interval '24 hours' and f.reason in ('mismatch', 'negative')
        group by 1, 2, 3) x;
  lists := lists || jsonb_build_object('mismatch_versions', v_tmp);

  select m || jsonb_build_object(
    'violators_5', count(*) filter (where violations >= 5),
    'violators_20', count(*) filter (where violations >= 20))
  into m
  from public.player_wallets;

  -- 하루 동안 재화 흐름 (유저당). 무료 크레딧 = 결제 · 쿠폰 · 복원 · 보정이 아닌 출처
  select m || jsonb_build_object(
    'eco_users_24h', count(distinct user_id),
    'credits_free_24h', coalesce(sum(amount) filter (where currency = 'credits' and amount > 0 and source not in ('iap', 'coupon', 'restore', 'server_correction')), 0),
    'credits_spent_24h', coalesce(-sum(amount) filter (where currency = 'credits' and amount < 0), 0),
    'coins_earned_24h', coalesce(sum(amount) filter (where currency = 'coins' and amount > 0), 0),
    'coins_spent_24h', coalesce(-sum(amount) filter (where currency = 'coins' and amount < 0), 0),
    -- 자동 뽑기 판매 환급은 거래 비용이 돌아온 몫이라 획득·소모 양쪽에서 겹치는 만큼 뺀다 (화면에서 계산)
    'coins_sell_24h', coalesce(sum(amount) filter (where currency = 'coins' and amount > 0 and source in ('sellItem', 'sellItems')), 0),
    'coins_trade_24h', coalesce(-sum(amount) filter (where currency = 'coins' and amount < 0 and source = 'trade'), 0))
  into m
  from public.currency_ledger where at > now() - interval '24 hours';

  select m || jsonb_build_object(
    'coins_earned_daily_avg7', coalesce(sum(amount) filter (where amount > 0), 0) / 7.0,
    'coins_sell_daily_avg7', coalesce(sum(amount) filter (where amount > 0 and source in ('sellItem', 'sellItems')), 0) / 7.0,
    'coins_trade_daily_avg7', coalesce(-sum(amount) filter (where amount < 0 and source = 'trade'), 0) / 7.0,
    'eco_users_daily_avg7', coalesce((select avg(n) from (
        select count(distinct user_id) as n from public.currency_ledger
        where at > now() - interval '8 days' and at <= now() - interval '1 day'
        group by date_trunc('day', at)) z), 0))
  into m
  from public.currency_ledger
  where currency = 'coins' and at > now() - interval '8 days' and at <= now() - interval '1 day';

  -- 코인 획득 이상치 (상위 10명). 「중앙값의 몇 배」는 코인 값이 무기상 레벨마다 기하급수로 커져서 중반 유저가 모두 걸렸다.
  -- 지갑 검사와 같은 규칙으로 판매 환급은 거래에 쓴 코인만큼 빼고(순획득), 그 유저 무기상 레벨의 거래 비용으로 나눠
  -- 「하루에 거래 몇 회분을 벌었는지」로 비교한다. 레벨은 지금 값이라 하루 사이 레벨이 오른 유저는 조금 낮게 나온다.
  with e as (
    select user_id,
           coalesce(sum(amount) filter (where amount > 0), 0) as earned,
           coalesce(sum(amount) filter (where amount > 0 and source in ('sellItem', 'sellItems')), 0) as sell,
           coalesce(-sum(amount) filter (where amount < 0 and source = 'trade'), 0) as trade_spent,
           coalesce(sum(amount) filter (where amount > 0 and source in ('offline', 'ad_bonus')), 0) as offline_ad,
           coalesce(sum(amount) filter (where amount > 0 and source = 'other'), 0) as other_src
    from public.currency_ledger
    where currency = 'coins' and at > now() - interval '24 hours'
    group by user_id
  ), x as (
    select e.*, w.merchant_level, public.ops_trade_cost(w.merchant_level) as cost,
           greatest(0, e.earned - least(e.sell, e.trade_spent)) as net
    from e join public.player_wallets w on w.user_id = e.user_id
    where w.merchant_level is not null
  )
  select coalesce(jsonb_agg(to_jsonb(y) order by y.trades desc), '[]'::jsonb) into v_tmp
  from (
    select x.user_id, pf.nickname, x.merchant_level, x.earned, x.net, x.sell, x.trade_spent, x.offline_ad, x.other_src,
           x.net / x.cost as trades,
           greatest(0, x.sell - x.trade_spent) / x.cost as sell_excess_trades
    from x left join public.profiles pf on pf.id = x.user_id
    order by x.net / x.cost desc
    limit 10) y;
  lists := lists || jsonb_build_object('outliers', v_tmp);
  select m || jsonb_build_object(
    'outlier_max_trades', coalesce((v_tmp -> 0 ->> 'trades')::numeric, 0),
    'outlier_max_sell_excess', coalesce((select max((o ->> 'sell_excess_trades')::numeric) from jsonb_array_elements(v_tmp) o), 0),
    'outlier_known', (select count(*) from public.player_wallets where merchant_level is not null and synced_at > now() - interval '24 hours'),
    'outlier_unknown', (select count(*) from public.player_wallets where merchant_level is null and synced_at > now() - interval '24 hours'))
  into m;

  -- 결제 (실결제만)
  select m || jsonb_build_object(
    'iap_last_at', max(created_at),
    'iap_hours_since_last', extract(epoch from now() - max(created_at)) / 3600.0,
    'iap_hourly_avg7', count(*) filter (where created_at > now() - interval '7 days') / 168.0,
    'iap_30d', count(*) filter (where created_at > now() - interval '30 days'),
    'iap_refunds_30d', count(*) filter (where created_at > now() - interval '30 days' and refunded_at is not null),
    'iap_orphan_30d', count(*) filter (where created_at > now() - interval '30 days' and user_id is null),
    'iap_sandbox_24h', (select count(*) from public.iap_purchases
                        where created_at > now() - interval '24 hours' and public.ops_is_test_purchase(environment)))
  into m
  from public.iap_purchases
  where not public.ops_is_test_purchase(environment);

  -- 한 유저가 짧은 시간에 반복 결제 (결제 오류 · 중복 지급 · 도용 의심): 1시간에 5건 이상
  select coalesce(jsonb_agg(to_jsonb(x) order by x.count desc), '[]'::jsonb) into v_tmp
  from (select ip.user_id, max(pf.nickname) as nickname, count(*) as count, max(ip.created_at) as last_at
        from public.iap_purchases ip left join public.profiles pf on pf.id = ip.user_id
        where ip.created_at > now() - interval '24 hours' and ip.user_id is not null
          and not public.ops_is_test_purchase(ip.environment)
        group by ip.user_id, date_trunc('hour', ip.created_at)
        having count(*) >= 5
        order by count(*) desc limit 10) x;
  lists := lists || jsonb_build_object('burst_payers', v_tmp);
  m := m || jsonb_build_object('burst_payers', jsonb_array_length(v_tmp));

  -- ───────── 보안 · 어뷰징 ─────────
  select m || jsonb_build_object(
    'recovery_fail_1h', count(*) filter (where not ok and at > now() - interval '1 hour'),
    'recovery_fail_ips_1h', count(distinct ip) filter (where not ok and at > now() - interval '1 hour'),
    'recovery_ok_24h', count(*) filter (where ok and at > now() - interval '24 hours'))
  into m
  from public.recovery_attempts where at > now() - interval '24 hours';

  select m || jsonb_build_object(
    'coupon_attempts_1h', coalesce(sum(n), 0),
    'coupon_attempts_max_user_1h', coalesce(max(n), 0))
  into m
  from (select user_id, count(*) as n from public.coupon_attempts
        where at > now() - interval '1 hour' group by user_id) x;

  -- ───────── 콘텐츠 ─────────
  select m || jsonb_build_object(
    'pvp_battles_24h', count(*),
    'pvp_attacker_win_24h', coalesce(avg(case when win then 1.0 else 0.0 end), 0),
    'pvp_top_attacker_24h', coalesce((select max(n) from (select count(*) as n from public.pvp_battles
                                       where created_at > now() - interval '24 hours' group by attacker) z), 0))
  into m
  from public.pvp_battles where created_at > now() - interval '24 hours';

  select m || jsonb_build_object(
    'matrix_active7', count(*) filter (where updated_at > now() - interval '7 days'),
    'matrix_capped', count(*) filter (where best_stage >= 100 and updated_at > now() - interval '7 days'))
  into m
  from public.matrix_players;

  select m || jsonb_build_object(
    'lines_total', (select count(*) from public.lines),
    'lines_empty', (select count(*) from public.lines l where not exists (select 1 from public.line_members x where x.line_id = l.id)),
    'lines_solo', (select count(*) from (select line_id from public.line_members group by 1 having count(*) = 1) s),
    'line_leaves_24h', (select count(*) from public.line_leaves where left_at > now() - interval '24 hours'),
    'line_leaves_daily_avg7', (select count(*) from public.line_leaves where left_at > now() - interval '8 days' and left_at <= now() - interval '1 day') / 7.0,
    'line_requests_stale', (select count(*) from public.line_join_requests where created_at < now() - interval '48 hours'))
  into m;

  -- ───────── 채팅 ─────────
  select m || jsonb_build_object(
    'reports_open', count(*) filter (where status = 'open'),
    'reports_oldest_open_h', coalesce(extract(epoch from now() - min(created_at) filter (where status = 'open')) / 3600.0, 0),
    'reports_24h', count(*) filter (where created_at > now() - interval '24 hours'),
    'reports_daily_avg7', count(*) filter (where created_at > now() - interval '8 days' and created_at <= now() - interval '1 day') / 7.0)
  into m
  from public.chat_reports;

  select coalesce(jsonb_agg(to_jsonb(x) order by x.reporters desc), '[]'::jsonb) into v_tmp
  from (select r.reported_user_id as user_id, max(pf.nickname) as nickname,
               count(distinct r.reporter_id) as reporters, count(*) as reports,
               count(*) filter (where r.status = 'open') as open,
               max(r.created_at) as last_at,
               max(b.until) as banned_until
        from public.chat_reports r
        left join public.profiles pf on pf.id = r.reported_user_id
        left join public.chat_bans b on b.user_id = r.reported_user_id and b.until > now()
        where r.created_at > now() - interval '7 days'
        group by r.reported_user_id
        having count(distinct r.reporter_id) >= 2
        order by count(distinct r.reporter_id) desc limit 10) x;
  lists := lists || jsonb_build_object('reported_users', v_tmp);
  m := m || jsonb_build_object('reported_users_3plus',
    (select count(*) from jsonb_array_elements(v_tmp) e where (e ->> 'reporters')::int >= 3 and e ->> 'banned_until' is null));

  select m || jsonb_build_object(
    'bans_active', (select count(*) from public.chat_bans where until > now()),
    'chat_1h', (select count(*) from public.chat_messages where created_at > now() - interval '1 hour'),
    'line_chat_1h', (select count(*) from public.line_chat where created_at > now() - interval '1 hour'),
    'chat_top_sender_10m', coalesce((select max(n) from (
        select count(*) as n from public.chat_messages where created_at > now() - interval '10 minutes' and user_id is not null group by user_id
        union all
        select count(*) from public.line_chat where created_at > now() - interval '10 minutes' group by user_id) z), 0))
  into m;

  select coalesce(jsonb_agg(to_jsonb(x) order by x.messages desc), '[]'::jsonb) into v_tmp
  from (select c.user_id, max(pf.nickname) as nickname, count(*) as messages, max(c.created_at) as last_at
        from (select user_id, created_at from public.chat_messages where created_at > now() - interval '1 hour'
              union all
              select user_id, created_at from public.line_chat where created_at > now() - interval '1 hour') c
        left join public.profiles pf on pf.id = c.user_id
        group by c.user_id having count(*) >= 15
        order by count(*) desc limit 10) x;
  lists := lists || jsonb_build_object('spam_users', v_tmp);

  return jsonb_build_object('server_time', now(), 'm', m, 'lists', lists);
end $$;

revoke all on function public.ops_risk() from public, anon;
grant execute on function public.ops_risk() to authenticated;
