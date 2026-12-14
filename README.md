# 게임 운영 대시보드 (GAME OPS)

여러 게임을 한 화면에서 모니터링하는 운영 대시보드. `index.html` 한 장으로 동작하고, 각 게임의 Supabase에 관리자 계정으로 로그인해 집계 함수를 부른다.

```
C:\Dev_App_Dashbord
├─ index.html                 대시보드 (GitHub Pages에 이 파일만 올리면 된다)
├─ README.md
├─ docs/                      작업 기록
└─ games/
   └─ neon-station/sql/       NEON STATION Supabase에 적용한 집계 함수 (사본)
```

## 화면

| 탭 | 내용 |
|---|---|
| 실시간 | 지금 접속(2분·5분·15분·1시간), 오늘 DAU, 오늘 가입, 오늘·이번 달 매출, 운영 알림, 실시간 접속 추이, 48시간 시간대별 접속, 최근 결제·지갑 경고 |
| 유저 | 일별 DAU, 일별 가입(연동/게스트), 앱 버전, 플랫폼, 진영, 레벨 분포, D1·D7 리텐션 |
| 결제 | 기간 매출·결제자·ARPPU·ARPDAU·전환율·환불, 일별 매출, 상품별, 플랫폼별, 상위 결제자 |
| 경제 | 재화별 획득·소모·순증·소모율, 출처별 변동, 보유 분포, 지갑 검증 경고 |
| 콘텐츠 · 운영 | PVP, 메트릭스, 노선, 쿠폰 사용, 채팅 신고 |
| 리스크 관리 | 트래픽 · 게임 시스템 · 경제/결제 · 콘텐츠 · 채팅 · 보안 · 트러블 슈팅 지표를 1분마다 정상/주의/위험으로 판정, 항목별 대응 방법, 상세 목록, 새 위험 브라우저 알림 |

- 상단 게임 선택에서 게임을 바꾼다 (주소 `?game=<id>` 로도 연다). 게임마다 로그인 · 설정 · 접속 기록이 따로 저장된다.
- 실시간 탭은 5초~1분(기본 15초), 추이는 5분, 리스크는 1분마다 갱신. 창이 가려지면 멈춘다.
- `index.html?demo` 는 가짜 데이터로 화면만 보여 준다.

## 게임 추가하기

1. 그 게임 Supabase에 집계 함수를 만든다. `games/neon-station/sql/` 을 본떠 `ops_admins`, `ops_is_admin()`, `ops_live()`, `ops_overview()`, `ops_risk()` (유저 조회 · 통계 탭을 쓰려면 `ops_players()`, `ops_player()`, `ops_user_stats()` 도) 를 같은 이름 · 같은 반환 형태로 만든다. 테이블 이름 · 재화 · 출처는 게임에 맞게 바꾼다.
2. `index.html` 맨 위 `GAMES` 에 항목 추가:
   ```js
   {
     id: 'new-game', name: 'NEW GAME', url: 'https://xxxx.supabase.co', key: 'sb_publishable_...',
     currencies: [{ id: 'gold', name: '골드', common: true }, { id: 'gems', name: '보석' }],
     sources: { quest: '퀘스트', shop: '상점 구매' },
     riskRules: newGameRiskRules,
   },
   ```
   - key 는 앱에 들어 있는 공개(Publishable) 키. service_role 키는 절대 넣지 않는다.
   - `currencies`: 경제 탭에 보일 재화 (첫 번째가 기본 선택). `common: true` 가 아닌 재화는 잔액 불일치 표에 「중요」로 표시된다.
   - `sources`: 재화 출처 id → 표시 이름.
   - `riskRules`: 리스크 규칙 배열을 돌려주는 함수. `neonStationRiskRules()` 를 복사해 그 게임 `ops_risk()` 지표에 맞게 고친다.
3. 그 게임 Supabase에 관리자 계정을 만들고 `ops_admins` 에 등록한다 (아래 참고).
4. `games/<id>/sql/` 에 적용한 SQL 사본을 남긴다.

재화 이름 · 출처 이름 · 리스크 판정 기준은 게임마다 `GAMES` 항목에 들어 있다. 진영 이름(`RACE_NAME`) · 지갑 경고 사유(`FLAG_NAME`) · `?demo` 가짜 데이터는 아직 NEON STATION 기준으로 공통이다.

## 관리자 계정 (게임마다)

1. Supabase 대시보드 › Authentication › Users › Add user › Create new user (Auto Confirm 체크). Email 로그인이 켜져 있어야 한다.
2. SQL Editor:
   ```sql
   insert into public.ops_admins (user_id, note)
   select id, '운영자' from auth.users where email = '관리자@이메일';
   ```

원본 테이블은 service_role 전용 그대로다. 대시보드는 집계 결과만 받고, `ops_admins` 에 없는 계정은 오류가 난다. 페이지 주소가 공개돼도 로그인 없이는 수치가 보이지 않는다.

## GitHub Pages

1. 새 저장소(예: `game-ops-dashboard`)에 `index.html` 을 올린다.
2. Settings › Pages › Source: Deploy from a branch, Branch: `main` / `(root)` › Save
3. 1~2분 뒤 `https://<계정>.github.io/game-ops-dashboard/`

비공개 저장소의 Pages는 GitHub 유료 요금제가 필요하다. 공개 저장소여도 데이터는 로그인으로 보호된다.

## NEON STATION 메모

- 집계 함수 원본은 게임 저장소 `C:\Dev\supabase\migrations\` 의 `20261208130000_ops_dashboard.sql`, `20261208130100_ops_dashboard_indexes.sql`(선택), `20261208135000_wallet_merchant_level.sql`, `20261208140000_ops_risk.sql`, `20261209110000_wallet_flags_app_version.sql`(경고에 앱 버전 저장 · ops_risk 다시 만듦, `wallet-sync` 함수 배포보다 먼저). 이 폴더의 `games/neon-station/sql/` 은 사본이다.
- 유저 조회 · 유저 통계 탭은 `20261214090000_ops_players.sql` (`ops_players` · `ops_player` · `ops_user_stats`). 전투 스테이지는 세이브 JSON(`player_saves.data` 의 `state.district/stage/loop/bestStage`)에만 있어서, 이 파일이 `player_saves` 에 진행 열(`st_*`)과 저장 때마다 채우는 트리거를 더한다. 세이브 구조(스테이지 키 · 진행 번호 공식 `loop×200 + (구역−1)×20 + 스테이지`)가 바뀌면 `ops_save_progress` 와 `index.html` 의 `progText` 를 맞춘다. 유저 상세가 느리면 `20261214090100_ops_players_index.sql` 을 따로 실행한다.
- 상품 가격이 바뀌면 `ops_products` 가격표를 맞춘다 (`src/game/data/shop.ts` 의 `priceKrw`).
- 무기상 거래 비용 공식이 바뀌면 `ops_trade_cost` 를 맞춘다 (`src/game/data/merchant.ts` 의 `tradeCost`).
- 리스크 판정 기준은 `index.html` 의 `RISK_RULES` (`warn` · `crit`). SQL은 값만 계산한다.
