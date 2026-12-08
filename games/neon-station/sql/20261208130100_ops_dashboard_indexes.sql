-- 운영 대시보드 조회 속도용 인덱스 (선택). 기록이 많으면 몇 분 걸릴 수 있어 본 마이그레이션과 나눴다.
-- SQL Editor에서는 한 줄씩 따로 실행해도 된다.
create index if not exists currency_ledger_at_idx on public.currency_ledger (at);
create index if not exists iap_purchases_created_idx on public.iap_purchases (created_at);
create index if not exists player_wallets_synced_idx on public.player_wallets (synced_at);
create index if not exists wallet_flags_at_only_idx on public.wallet_flags (at);

