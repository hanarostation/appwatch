-- 지갑에 무기상 레벨 저장 (2026-12-08). wallet-sync가 이미 받는 merchantLevel을 남긴다.
-- 운영 대시보드 「획득 이상치」가 코인 획득을 「그 레벨의 거래 몇 회분」으로 환산하는 데 쓴다.
-- 코인 값은 무기상 레벨마다 1.36배(Lv31부터 1.2배)씩 커져서, 레벨을 모르면 중반 유저가 모두 이상치로 보였다.
-- 비어 있는 줄은 wallet-sync를 배포한 뒤 그 유저가 접속하면(1분 안) 채워진다.
alter table public.player_wallets add column if not exists merchant_level int
  check (merchant_level is null or merchant_level between 1 and 50);
