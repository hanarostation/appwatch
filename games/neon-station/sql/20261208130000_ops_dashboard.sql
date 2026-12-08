-- 운영 대시보드 (2026-12-08). ops-dashboard/index.html 이 부르는 집계 함수.
--  - ops_admins   : 대시보드에 로그인할 수 있는 관리자 계정 (auth.users id)
--  - ops_products : 결제 상품 가격표 (매출 환산용, src/game/data/shop.ts 의 priceKrw 와 맞춘다)
--  - ops_live()       : 15초마다 부르는 가벼운 실시간 지표
--  - ops_overview(n)  : 최근 n일 추이 (유저 · 결제 · 경제 · 콘텐츠)
-- 원본 테이블은 그대로 service_role 전용이다. 함수가 security definer 로 집계만 돌려주고,
-- 호출한 사람이 ops_admins 에 없으면 오류를 낸다 (anon 은 실행 권한 자체가 없다).
--
-- 관리자 등록 (Supabase SQL Editor):
--   insert into public.ops_admins (user_id, note)
--   select id, '운영자' from auth.users where email = 'me@example.com';

create table if not exists public.ops_admins (
  user_id uuid primary key references auth.users (id) on delete cascade,
  note text,
  created_at timestamptz not null default now()
);
alter table public.ops_admins enable row level security;
revoke all on public.ops_admins from anon, authenticated;

create table if not exists public.ops_products (
  product_id text primary key,
  name text not null,
  price_krw int not null check (price_krw >= 0)
);
alter table public.ops_products enable row level security;
revoke all on public.ops_products from anon, authenticated;

insert into public.ops_products (product_id, name, price_krw) values
  ('credits_60', '크레딧 60', 1200),
  ('credits_330', '크레딧 330', 5900),
  ('credits_1100', '크레딧 1,100', 19000),
  ('skip_tickets_10', '전투 건너뛰기권 ×10', 1200),
  ('ad_free', '광고 영구 제거', 9000)
on conflict (product_id) do update set name = excluded.name, price_krw = excluded.price_krw;

-- 관리자 여부
create or replace function public.ops_is_admin()
returns boolean
language sql stable security definer
set search_path = public, pg_temp
as $$
  select auth.uid() is not null and exists (select 1 from public.ops_admins where user_id = auth.uid());
$$;

create or replace function public.ops_assert_admin()
returns void
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
begin
  if not public.ops_is_admin() then
    raise exception '관리자 계정이 아닙니다' using errcode = '42501';
  end if;
end $$;

-- 결제 한 줄이 테스트(샌드박스) 결제인지
create or replace function public.ops_is_test_purchase(p_env text)
returns boolean
language sql immutable
as $$ select coalesce(p_env, '') in ('Sandbox', 'Xcode', 'Test', 'LocalTesting') $$;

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
    'profiles', (select count(*) from public.profiles),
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
               p.environment, p.krw, p.refunded_at, pf.nickname
        from p
        left join public.ops_products pr on pr.product_id = p.product_id
        left join public.profiles pf on pf.id = p.user_id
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
        left join public.profiles pf on pf.id = f.user_id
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
            from pp left join public.profiles pf on pf.id = pp.user_id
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
            left join public.profiles pf on pf.id = f.user_id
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

revoke all on function public.ops_is_admin() from public, anon;
revoke all on function public.ops_assert_admin() from public, anon, authenticated;
revoke all on function public.ops_live(boolean) from public, anon;
revoke all on function public.ops_overview(int, boolean) from public, anon;
grant execute on function public.ops_is_admin() to authenticated;
grant execute on function public.ops_live(boolean) to authenticated;
grant execute on function public.ops_overview(int, boolean) to authenticated;
