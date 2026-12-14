-- 유저 상세(ops_player)가 느릴 때만 (선택). currency_ledger 에서 한 유저 기록을 바로 찾는 인덱스.
-- concurrently 라 게임 쓰기를 막지 않지만, 이 한 줄만 따로 실행해야 한다 (다른 문장과 같이 실행하면 오류).
-- 기록이 많으면 몇 분 걸린다. 이미 (user_id, at) 인덱스가 있으면 만들 필요 없다:
--   select indexdef from pg_indexes where tablename = 'currency_ledger';
create index concurrently if not exists currency_ledger_user_at_idx on public.currency_ledger (user_id, at);
