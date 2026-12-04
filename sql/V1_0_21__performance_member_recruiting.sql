-- ----------------------------------------------------------------------
-- V1_0_21: 작품별 "단원 모집 중" 스위치 (recruiting-switch — 사용자 결정 RS-U1~U4 · spec 승인 2026-12-04)
-- 배경: 홈페이지 신청 폼의 관심(참관)·참가 희망(단원 등록 상담) 작품 목록은 지금 "ACTIVE 반이 있고
--       마감이 없거나 오늘(KST) 이후"인 작품만 담는다. 연습 일정용인 반이 모집 여부까지 대신해,
--       관리자가 작품을 목록에 넣으려면 반 관리에서 활성 반을 만들어야 했다.
--       작품마다 관리자가 직접 켜고 끄는 칸을 두고, 서버 목록·신청 검증이 반 조건 대신 이 칸을 본다.
-- 범위:
--   ① performances.member_recruiting BOOLEAN NOT NULL DEFAULT false — 새 작품은 꺼짐(J-RS3).
--      배역 "모집 중"(performance_roles.is_recruiting)과는 다른 칸이다(J-RS1).
--   ② 1회 백필: 적용 시점에 지금 목록 규칙(노출 · 미삭제 · ENDED 아님 + ACTIVE 반 마감 없음/오늘 KST 이후)에
--      드는 작품만 true 로 켠다(J-RS2 — 적용 직후 목록이 적용 전과 같다). "오늘"은 KST 날짜(B-001).
--      적용일 기준이라 개발·운영 결과가 다를 수 있다 — 운영은 배포 전후 목록 대조(release 단계).
--   ③ COMMENT.
-- 안전성: 기존 테이블에 열 하나 추가 + true 로만 바꾸는 UPDATE.
--   - PG 11+ 는 상수 기본값 열 추가가 테이블을 다시 쓰지 않는다. 열은 IF NOT EXISTS 라 다시 실행해도 같다.
--   - 백필은 true 만 켜고 끄지 않으므로 다시 실행해도 같은 행이 true 다(그 사이 관리자가 끈 작품이 규칙에 들면
--     다시 켜지므로, 운영에 적용된 뒤에는 이 파일을 다시 돌리지 않는다 — Flyway 는 같은 버전을 다시 돌리지 않는다).
--   - 새 테이블·함수·트리거·정책·인덱스 없음(RLS·GRANT 는 테이블 단위라 그대로 — 끝 검사 불필요).
--   - 옛 서버는 이 열을 모르고 기본값 false 라 깨지지 않는다. flyway_schema_history 는 건드리지 않는다.
-- ----------------------------------------------------------------------

-- ── ① performances.member_recruiting ────────────────────────────────────
ALTER TABLE performances ADD COLUMN IF NOT EXISTS member_recruiting BOOLEAN NOT NULL DEFAULT false;

-- ── ② 1회 백필 — 적용 시점 목록 규칙에 드는 작품만 켠다 ─────────────────────
UPDATE performances p
   SET member_recruiting = true
 WHERE p.is_visible
   AND p.deleted_at IS NULL
   AND p.status <> 'ENDED'
   AND NOT p.member_recruiting
   AND EXISTS (
        SELECT 1
          FROM classes c
         WHERE c.performance_id = p.id
           AND c.status = 'ACTIVE'
           AND (c.deadline IS NULL OR c.deadline >= (now() AT TIME ZONE 'Asia/Seoul')::date)
   );

-- ── ③ 설명 ────────────────────────────────────────────────────────────
COMMENT ON COLUMN performances.member_recruiting IS
    '단원 모집 중(recruiting-switch): true 이고 노출·미삭제·ENDED 아님이면 홈페이지 신청 관심·참가 희망 작품 목록에 나온다. 기본 false, V1_0_21 적용 시점 ACTIVE 반 규칙으로 1회 백필';
