-- 운영 대시보드 닉네임 표시 (2026-12-11).
-- 대시보드 함수가 닉네임을 public.profiles 에서 찾았는데, 앱은 profiles 에 행을 쓰지 않는다
-- (첫 닉네임 설정은 기기 안 상태에만 저장). 그래서 「최근 결제」 등이 전부 「(삭제/미설정)」이나 user_id 로 나왔다.
-- 서버에 닉네임이 실제로 남는 곳을 순서대로 본다:
--   1) pvp_players.nickname   (pvp-sync 가 user_id = auth uid 로 upsert)
--   2) profiles.nickname      (나중에 서버 연동되면 채워질 곳)
--   3) 가장 최근 chat_messages.profile->>'nickname'
-- ops_live · ops_overview 는 20261208130000_ops_dashboard.sql, ops_risk 는 20261209110000_wallet_flags_app_version.sql
-- 과 같고, 「left join public.profiles pf on pf.id = X」 만 「ops_nickname(X)」 로 바꿨다.
-- 「프로필」 수(결제 전환율 분모)도 profiles 가 비어 0 이었으므로 profiles ∪ pvp_players 의 계정 수로 바꿨다.
-- 이 파일 하나만 SQL Editor 에서 실행하면 된다 (앞 파일들 다음).

create or replace function public.ops_nickname(p_uid uuid)
returns text
language sql stable security definer
set search_path = public
as $$
  select coalesce(
    (select nullif(btrim(pp.nickname), '') from public.pvp_players pp where pp.user_id = p_uid),
    (select nullif(btrim(pf.nickname), '') from public.profiles pf where pf.id = p_uid),
    (select nullif(btrim(c.profile->>'nickname'), '') from public.chat_messages c
      where c.user_id = p_uid and c.profile ? 'nickname' order by c.created_at desc limit 1));
$$;
revoke all on function public.ops_nickname(uuid) from public, anon, authenticated;

-- ───────────────────────── 실시간 (가벼움) ─────────────────────────
create or replace function public.ops_live(p_include_test boolean default false)
returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
declare
  t0 timestamptz := date_trunc('day', now() at time zone 'Asia/Seoul') at time zone 'Asia/Seoul';
  t_month timestamptz := date_trunc('month', now() at time zone 'Asia/Seoul') at time zone 'Asia/Seoul';
  t_yday_now timestamptz := now() - interval '1 day';
  r jsonb;
begin
  perform public.ops_assert_admin();

  with p as (
    select ip.id, ip.user_id, ip.platform, ip.product_id, ip.environment, ip.created_at, ip.refunded_at,
           coalesce(pr.price_krw, 0) as krw
    from public.iap_purchases ip
    left join public.ops_products pr on pr.product_id = ip.product_id
    where p_include_test or not public.ops_is_test_purchase(ip.environment)
  )
  select jsonb_build_object(
    'server_time', now(),
    'online', (
      select jsonb_build_object(
        'm2',  count(*) filter (where synced_at > now() - interval '2 minutes'),
        'm5',  count(*) filter (where synced_at > now() - interval '5 minutes'),
        'm15', count(*) filter (where synced_at > now() - interval '15 minutes'),
        'm60', count(*) filter (where synced_at > now() - interval '60 minutes'),
        'today', count(*) filter (where synced_at >= t0),
        'd7',  count(*) filter (where synced_at > now() - interval '7 days'),
        'd30', count(*) filter (where synced_at > now() - interval '30 days'),
        'wallets', count(*))
      from public.player_wallets),
    'accounts', (
      select jsonb_build_object(
        'total', count(*),
        'anonymous', count(*) filter (where coalesce(is_anonymous, false)),
        'linked', count(*) filter (where not coalesce(is_anonymous, false)),
        'today', count(*) filter (where created_at >= t0),
        'yesterday', count(*) filter (where created_at >= t0 - interval '1 day' and created_at < t0),
        'yesterday_same_time', count(*) filter (where created_at >= t0 - interval '1 day' and created_at < t_yday_now))
      from auth.users),
    'profiles', (select count(*) from (select id from public.profiles union select user_id from public.pvp_players) u),
    'revenue', (
      select jsonb_build_object(
        'today_krw', coalesce(sum(krw) filter (where created_at >= t0 and refunded_at is null), 0),
        'today_count', count(*) filter (where created_at >= t0),
        'today_payers', count(distinct user_id) filter (where created_at >= t0),
        'yesterday_krw', coalesce(sum(krw) filter (where created_at >= t0 - interval '1 day' and created_at < t0 and refunded_at is null), 0),
        'yesterday_same_time_krw', coalesce(sum(krw) filter (where created_at >= t0 - interval '1 day' and created_at < t_yday_now and refunded_at is null), 0),
        'month_krw', coalesce(sum(krw) filter (where created_at >= t_month and refunded_at is null), 0),
        'month_count', count(*) filter (where created_at >= t_month),
        'total_krw', coalesce(sum(krw) filter (where refunded_at is null), 0),
        'total_count', count(*),
        'total_payers', count(distinct user_id),
        'refunds_today', count(*) filter (where refunded_at >= t0),
        'refunds_month', count(*) filter (where refunded_at >= t_month))
      from p),
    'recent_purchases', (
      select coalesce(jsonb_agg(to_jsonb(x) order by x.created_at desc), '[]'::jsonb)
      from (
        select p.id, p.created_at, p.product_id, coalesce(pr.name, p.product_id) as product_name, p.platform,
               p.environment, p.krw, p.refunded_at, pf.nickname, p.user_id
        from p
        left join public.ops_products pr on pr.product_id = p.product_id
        left join lateral (select public.ops_nickname(p.user_id) as nickname) pf on true
        order by p.created_at desc
        limit 20) x),
    'flags', (
      select jsonb_build_object(
        'h1', count(*) filter (where at > now() - interval '1 hour'),
        'h24', count(*),
        'enforced_h24', count(*) filter (where enforced),
        'users_h24', count(distinct user_id))
      from public.wallet_flags where at > now() - interval '24 hours'),
    'recent_flags', (
      select coalesce(jsonb_agg(to_jsonb(x) order by x.at desc), '[]'::jsonb)
      from (
        select f.id, f.at, f.currency, f.reason, f.claimed, f.allowed, f.enforced, f.mode, pf.nickname, f.user_id
        from public.wallet_flags f
        left join lateral (select public.ops_nickname(f.user_id) as nickname) pf on true
        order by f.at desc
        limit 15) x),
    'reports_open', (select count(*) from public.chat_reports where status = 'open'),
    'revocations_pending', (select count(*) from public.iap_revocations where applied_at is null),
    'chat_h24', (select count(*) from public.chat_messages where created_at > now() - interval '24 hours'),
    'pvp_today', (select count(*) from public.pvp_battles where created_at >= t0),
    'coupons_today', (select count(*) from public.coupon_redemptions where redeemed_at >= t0)
  ) into r;

  return r;
end $$;

-- ───────────────────────── 추이 (n일) ─────────────────────────
create or replace function public.ops_overview(p_days int default 30, p_include_test boolean default false)
returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
declare
  d int := greatest(1, least(coalesce(p_days, 30), 90));
  t0 timestamptz := date_trunc('day', now() at time zone 'Asia/Seoul') at time zone 'Asia/Seoul';
  t_from timestamptz;
  r_users jsonb;
  r_pay jsonb;
  r_eco jsonb;
  r_content jsonb;
begin
  perform public.ops_assert_admin();
  t_from := t0 - make_interval(days => d - 1);

  -- 유저
  select jsonb_build_object(
    'dau', (
      select coalesce(jsonb_agg(jsonb_build_object('day', g.day, 'users', coalesce(a.users, 0)) order by g.day), '[]'::jsonb)
      from (select (gs at time zone 'Asia/Seoul')::date as day from generate_series(t_from, t0, interval '1 day') gs) g
      left join (
        select (at at time zone 'Asia/Seoul')::date as day, count(distinct user_id) as users
        from public.currency_ledger where at >= t_from group by 1) a using (day)),
    'hourly', (
      select coalesce(jsonb_agg(jsonb_build_object('hour', g.h, 'users', coalesce(a.users, 0)) order by g.h), '[]'::jsonb)
      from (select gs as h from generate_series(date_trunc('hour', now()) - interval '47 hours', date_trunc('hour', now()), interval '1 hour') gs) g
      left join (
        select date_trunc('hour', at) as h, count(distinct user_id) as users
        from public.currency_ledger where at >= date_trunc('hour', now()) - interval '47 hours' group by 1) a using (h)),
    'signups', (
      select coalesce(jsonb_agg(jsonb_build_object('day', g.day, 'anonymous', coalesce(a.anon, 0), 'linked', coalesce(a.linked, 0)) order by g.day), '[]'::jsonb)
      from (select (gs at time zone 'Asia/Seoul')::date as day from generate_series(t_from, t0, interval '1 day') gs) g
      left join (
        select (created_at at time zone 'Asia/Seoul')::date as day,
               count(*) filter (where coalesce(is_anonymous, false)) as anon,
               count(*) filter (where not coalesce(is_anonymous, false)) as linked
        from auth.users where created_at >= t_from group by 1) a using (day)),
    'versions', (
      select coalesce(jsonb_agg(jsonb_build_object('version', v, 'users', n) order by n desc), '[]'::jsonb)
      from (select coalesce(app_version, '알 수 없음') as v, count(*) as n
            from public.player_wallets where synced_at > now() - interval '7 days' group by 1) x),
    'platforms', (
      select coalesce(jsonb_agg(jsonb_build_object('platform', pl, 'users', n) order by n desc), '[]'::jsonb)
      from (select coalesce(platform, '알 수 없음') as pl, count(*) as n
            from public.player_saves where updated_at > now() - interval '7 days' group by 1) x),
    'levels', (
      select coalesce(jsonb_agg(jsonb_build_object('from', b * 10 + 1, 'to', b * 10 + 10, 'users', n) order by b), '[]'::jsonb)
      from (select (greatest(level, 1) - 1) / 10 as b, count(*) as n
            from public.player_saves where level is not null group by 1) x),
    'races', (
      select coalesce(jsonb_agg(jsonb_build_object('race', race, 'users', n) order by n desc), '[]'::jsonb)
      from (select race, count(*) as n from public.profiles group by 1) x),
    'retention', (
      -- 가입 코호트별 다음 날 · 7일 뒤 접속 (재화 기록 기준, 90일 보관분 안에서)
      select coalesce(jsonb_agg(to_jsonb(x) order by x.day), '[]'::jsonb)
      from (
        select c.day, count(*) as cohort,
               count(*) filter (where exists (
                 select 1 from public.currency_ledger l
                 where l.user_id = c.id
                   and l.at >= (c.day + 1)::timestamp at time zone 'Asia/Seoul'
                   and l.at <  (c.day + 2)::timestamp at time zone 'Asia/Seoul')) as d1,
               count(*) filter (where exists (
                 select 1 from public.currency_ledger l
                 where l.user_id = c.id
                   and l.at >= (c.day + 7)::timestamp at time zone 'Asia/Seoul'
                   and l.at <  (c.day + 8)::timestamp at time zone 'Asia/Seoul')) as d7
        from (select id, (created_at at time zone 'Asia/Seoul')::date as day
              from auth.users where created_at >= greatest(t_from, t0 - interval '30 days')) c
        group by c.day) x)
  ) into r_users;

  -- 결제
  with p as (
    select ip.*, coalesce(pr.price_krw, 0) as krw, coalesce(pr.name, ip.product_id) as product_name
    from public.iap_purchases ip
    left join public.ops_products pr on pr.product_id = ip.product_id
    where (p_include_test or not public.ops_is_test_purchase(ip.environment))
  ), pp as (
    select * from p where created_at >= t_from
  )
  select jsonb_build_object(
    'daily', (
      select coalesce(jsonb_agg(jsonb_build_object('day', g.day, 'krw', coalesce(a.krw, 0), 'count', coalesce(a.cnt, 0), 'payers', coalesce(a.payers, 0)) order by g.day), '[]'::jsonb)
      from (select (gs at time zone 'Asia/Seoul')::date as day from generate_series(t_from, t0, interval '1 day') gs) g
      left join (
        select (created_at at time zone 'Asia/Seoul')::date as day,
               sum(krw) filter (where refunded_at is null) as krw, count(*) as cnt, count(distinct user_id) as payers
        from pp group by 1) a using (day)),
    'summary', (
      select jsonb_build_object(
        'krw', coalesce(sum(krw) filter (where refunded_at is null), 0),
        'count', count(*),
        'payers', count(distinct user_id),
        'refunds', count(*) filter (where refunded_at is not null),
        'refund_krw', coalesce(sum(krw) filter (where refunded_at is not null), 0),
        'credits_granted', coalesce(sum((grant_data ->> 'credits')::numeric) filter (where refunded_at is null), 0))
      from pp),
    'first_time_payers', (
      select count(*) from (select user_id, min(created_at) as first_at from p where user_id is not null group by 1) f
      where f.first_at >= t_from),
    'by_product', (
      select coalesce(jsonb_agg(to_jsonb(x) order by x.krw desc), '[]'::jsonb)
      from (select product_id, max(product_name) as name, count(*) as count,
                   coalesce(sum(krw) filter (where refunded_at is null), 0) as krw,
                   count(*) filter (where refunded_at is not null) as refunds
            from pp group by product_id) x),
    'by_platform', (
      select coalesce(jsonb_agg(to_jsonb(x) order by x.krw desc), '[]'::jsonb)
      from (select platform, count(*) as count, coalesce(sum(krw) filter (where refunded_at is null), 0) as krw,
                   count(distinct user_id) as payers
            from pp group by platform) x),
    'top_payers', (
      select coalesce(jsonb_agg(to_jsonb(x) order by x.krw desc), '[]'::jsonb)
      from (select pp.user_id, max(pf.nickname) as nickname, count(*) as count,
                   coalesce(sum(pp.krw) filter (where pp.refunded_at is null), 0) as krw,
                   max(pp.created_at) as last_at
            from pp left join lateral (select public.ops_nickname(pp.user_id) as nickname) pf on true
            where pp.user_id is not null
            group by pp.user_id order by krw desc limit 10) x)
  ) into r_pay;

  -- 경제
  select jsonb_build_object(
    'wallets', (
      select coalesce(jsonb_object_agg(cur, s), '{}'::jsonb)
      from (
        select v.cur, jsonb_build_object(
                 'users', count(*),
                 'holders', count(*) filter (where v.val > 0),
                 'sum', sum(v.val),
                 'avg', avg(v.val),
                 'p50', percentile_cont(0.5) within group (order by v.val),
                 'p90', percentile_cont(0.9) within group (order by v.val),
                 'max', max(v.val)) as s
        from public.player_wallets w
        cross join lateral (values
          ('coins', w.coins), ('fame', w.fame), ('chrome', w.chrome), ('food', w.food),
          ('credits', w.credits), ('chips', w.chips), ('blueprintShards', w.blueprint_shards),
          ('transcendCores', coalesce(w.transcend_cores, 0))) v(cur, val)
        where w.synced_at > now() - interval '7 days'
        group by v.cur) x),
    'credit_sources', (
      select jsonb_build_object(
        'iap', coalesce(sum(iap_reported), 0),
        'coupon', coalesce(sum(coupon_reported), 0),
        'balance', coalesce(sum(credits), 0),
        'violations', coalesce(sum(violations), 0))
      from public.player_wallets),
    'flows', (
      select coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb)
      from (select currency,
                   coalesce(sum(amount) filter (where amount > 0), 0) as earned,
                   coalesce(-sum(amount) filter (where amount < 0), 0) as spent,
                   count(distinct user_id) as users
            from public.currency_ledger where at >= t_from group by currency) x),
    'sources', (
      select coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb)
      from (select currency, source,
                   coalesce(sum(amount) filter (where amount > 0), 0) as earned,
                   coalesce(-sum(amount) filter (where amount < 0), 0) as spent,
                   count(distinct user_id) as users
            from public.currency_ledger where at >= t_from group by currency, source) x),
    'daily', (
      select coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb)
      from (select (at at time zone 'Asia/Seoul')::date as day, currency,
                   coalesce(sum(amount) filter (where amount > 0), 0) as earned,
                   coalesce(-sum(amount) filter (where amount < 0), 0) as spent
            from public.currency_ledger where at >= t_from group by 1, 2) x),
    'flags', (
      select coalesce(jsonb_agg(to_jsonb(x) order by x.count desc), '[]'::jsonb)
      from (select reason, currency, count(*) as count, count(*) filter (where enforced) as enforced,
                   count(distinct user_id) as users, max(at) as last_at
            from public.wallet_flags where at >= t_from group by reason, currency) x),
    'flag_users', (
      select coalesce(jsonb_agg(to_jsonb(x) order by x.count desc), '[]'::jsonb)
      from (select f.user_id, max(pf.nickname) as nickname, count(*) as count, max(f.at) as last_at,
                   max(w.violations) as violations
            from public.wallet_flags f
            left join lateral (select public.ops_nickname(f.user_id) as nickname) pf on true
            left join public.player_wallets w on w.user_id = f.user_id
            where f.at >= t_from
            group by f.user_id order by count(*) desc limit 10) x)
  ) into r_eco;

  -- 콘텐츠 · 운영
  select jsonb_build_object(
    'pvp', (
      select jsonb_build_object(
        'battles', count(*),
        'attackers', count(distinct attacker),
        'attacker_win_rate', coalesce(avg(case when win then 1.0 else 0.0 end), 0))
      from public.pvp_battles where created_at >= t_from),
    'pvp_daily', (
      select coalesce(jsonb_agg(jsonb_build_object('day', g.day, 'battles', coalesce(a.n, 0)) order by g.day), '[]'::jsonb)
      from (select (gs at time zone 'Asia/Seoul')::date as day from generate_series(t_from, t0, interval '1 day') gs) g
      left join (select (created_at at time zone 'Asia/Seoul')::date as day, count(*) as n
                 from public.pvp_battles where created_at >= t_from group by 1) a using (day)),
    'pvp_players', (
      select jsonb_build_object('total', count(*), 'active7', count(*) filter (where updated_at > now() - interval '7 days'))
      from public.pvp_players),
    'top_cp', (
      select coalesce(jsonb_agg(to_jsonb(x) order by x.combat_power desc), '[]'::jsonb)
      from (select nickname, level, combat_power, points, wins, losses, updated_at
            from public.pvp_players order by combat_power desc limit 10) x),
    'matrix', (
      select jsonb_build_object(
        'players', count(*),
        'active7', count(*) filter (where updated_at > now() - interval '7 days'),
        'avg_best', coalesce(avg(best_stage) filter (where updated_at > now() - interval '7 days'), 0),
        'max_best', coalesce(max(best_stage), 0))
      from public.matrix_players),
    'lines', (
      select jsonb_build_object(
        'lines', (select count(*) from public.lines),
        'members', (select count(*) from public.line_members),
        'top', (
          select coalesce(jsonb_agg(to_jsonb(x) order by x.exp desc), '[]'::jsonb)
          from (select l.id, l.name, l.number, l.exp, count(m.user_id) as members,
                       coalesce(sum(m.week_damage), 0) as week_damage
                from public.lines l left join public.line_members m on m.line_id = l.id
                group by l.id order by l.exp desc limit 10) x))),
    'coupons', (
      select coalesce(jsonb_agg(to_jsonb(x) order by x.count desc), '[]'::jsonb)
      from (select code, count(*) as count, max(redeemed_at) as last_at
            from public.coupon_redemptions where redeemed_at >= t_from group by code) x),
    'reports', (
      select coalesce(jsonb_agg(to_jsonb(x) order by x.count desc), '[]'::jsonb)
      from (select reason, status, count(*) as count
            from public.chat_reports where created_at >= t_from group by reason, status) x)
  ) into r_content;

  return jsonb_build_object(
    'days', d,
    'from', (t_from at time zone 'Asia/Seoul')::date,
    'server_time', now(),
    'users', r_users,
    'payments', r_pay,
    'economy', r_eco,
    'content', r_content);
end $$;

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
  -- 경고가 난 앱 버전(wallet_flags.app_version, 20261209110000)으로 나눈다. 그 열이 없는 예전 경고만 그 유저 지갑의 지금 버전으로
  select m || jsonb_build_object(
    'mismatch_latest_24h', count(*) filter (where public.ops_version_arr(coalesce(f.app_version, w.app_version)) >= v_latest),
    'mismatch_old_24h', count(*) filter (where public.ops_version_arr(coalesce(f.app_version, w.app_version)) < v_latest or public.ops_version_arr(coalesce(f.app_version, w.app_version)) is null),
    'mismatch_latest_users_24h', count(distinct f.user_id) filter (where public.ops_version_arr(coalesce(f.app_version, w.app_version)) >= v_latest),
    'mismatch_latest_key_24h', count(*) filter (where public.ops_version_arr(coalesce(f.app_version, w.app_version)) >= v_latest and f.currency not in ('coins', 'fame', 'chrome', 'food')))
  into m
  from public.wallet_flags f left join public.player_wallets w on w.user_id = f.user_id
  where f.at > now() - interval '24 hours' and f.reason in ('mismatch', 'negative');

  select coalesce(jsonb_agg(to_jsonb(x) order by x.va desc nulls last, x.currency), '[]'::jsonb) into v_tmp
  from (select coalesce(f.app_version, w.app_version, '알 수 없음') as version, public.ops_version_arr(coalesce(f.app_version, w.app_version)) as va, f.currency,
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
    from x left join lateral (select public.ops_nickname(x.user_id) as nickname) pf on true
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
        from public.iap_purchases ip left join lateral (select public.ops_nickname(ip.user_id) as nickname) pf on true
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
        left join lateral (select public.ops_nickname(r.reported_user_id) as nickname) pf on true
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
        left join lateral (select public.ops_nickname(c.user_id) as nickname) pf on true
        group by c.user_id having count(*) >= 15
        order by count(*) desc limit 10) x;
  lists := lists || jsonb_build_object('spam_users', v_tmp);

  return jsonb_build_object('server_time', now(), 'm', m, 'lists', lists);
end $$;


revoke all on function public.ops_live(boolean) from public, anon;
revoke all on function public.ops_overview(int, boolean) from public, anon;
revoke all on function public.ops_risk() from public, anon;
grant execute on function public.ops_live(boolean) to authenticated;
grant execute on function public.ops_overview(int, boolean) to authenticated;
grant execute on function public.ops_risk() to authenticated;
