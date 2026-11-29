-- ----------------------------------------------------------------------
-- V1_0_19: 입금 기한 방식 — '공연 전날 밤 12시까지' (U67 — 사용자 결정 2026-11-30 "B로 해서 쭉쭉")
-- 배경: 지금 입금 기한은 min(접수 + deposit_deadline_hours 시간, 회차 시작)뿐이다. 공연 당일 입금 확인이 어려워
--       "공연 전날 밤 12시(= 공연일 00:00 KST)까지 입금" 방식을 공연별로 고를 수 있게 한다.
-- 범위:
--   ① booking_policies.deposit_deadline_mode — 'HOURS'(기본, 지금 동작) | 'DAY_BEFORE'(공연일 00:00 KST 까지).
--      DAY_BEFORE 이면 서버가 deposit_deadline_hours 를 쓰지 않고(값은 지우지 않고 남긴다 — 다시 HOURS 로 바꿀 때 그대로),
--      공연 당일(00:00 KST 부터)은 온라인 예매를 닫는다(서버 booking-state.util — 관리자 수동·현장 등록은 그대로).
--   열거값은 VARCHAR + CHECK(AGENTS.md §5 — DB enum 금지). 값 = API 값(변환 없음).
-- 안전성: 기존 테이블에 열 하나 추가. NOT NULL DEFAULT 'HOURS' 라 기존 행은 지금 동작 그대로(데이터 변경 없음 —
--   PG 11+ 는 상수 기본값 열 추가가 테이블을 다시 쓰지 않는다). 새 테이블·함수·트리거·정책 없음(RLS·GRANT 는 테이블 단위라 그대로).
--   열은 IF NOT EXISTS, CHECK 는 DO 블록 존재 확인으로 만든다(다시 실행해도 같은 결과).
-- ----------------------------------------------------------------------

-- ── ① booking_policies.deposit_deadline_mode ───────────────────────────
ALTER TABLE booking_policies ADD COLUMN IF NOT EXISTS deposit_deadline_mode VARCHAR(10) NOT NULL DEFAULT 'HOURS';

-- ── ② CHECK — 허용 값(서버 검증 COMMON_001 의 마지막 방어) ────────────────
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conname = 'ck_booking_policies_deposit_deadline_mode' AND conrelid = 'public.booking_policies'::regclass
    ) THEN
        ALTER TABLE booking_policies ADD CONSTRAINT ck_booking_policies_deposit_deadline_mode
            CHECK (deposit_deadline_mode IN ('HOURS', 'DAY_BEFORE'));
    END IF;
END
$$;

COMMENT ON COLUMN booking_policies.deposit_deadline_mode IS
    '입금 기한 방식(U67): HOURS = min(접수 + deposit_deadline_hours, 회차 시작) · DAY_BEFORE = 공연일 00:00 KST(전날 밤 12시), 당일 온라인 예매 닫힘';
