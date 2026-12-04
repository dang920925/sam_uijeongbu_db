-- ----------------------------------------------------------------------
-- V1_0_22(임시 번호 — 배포 때 release-manager 가 빈 번호로 바꾼다, develop §1): 관리자 앱 예매·신청 알림 기기(apk-push)
-- 배경: 관리자 앱(APK)은 대시보드를 WebView 로 띄우는데 WebView 는 웹 푸시를 받지 못해, 앱을 쓰는 관리자도
--       크롬 대시보드를 따로 설치해야 했다("이apk에도 참관알림 기능이 같이 들어있어야하는데", 2026-12-04).
--       앱이 FCM 으로 새 예매·참관·상담 알림을 받도록, 앱 안 대시보드(관리자 로그인)에서 기기를 등록한다.
--       정본: spec docs/specs/sam-uijeongbu/apk-push/spec.md(AC-1) · develop §1(J-AP3·J-AP7).
-- 범위:
--   ① app_push_devices(신규) — 관리자 계정 × 앱 설치 1행. registration_id = Firebase Installation ID(FID, J-AP3).
--      registration_id 는 전역 유일 — 같은 폰을 다른 관리자가 등록하면 서버가 소유(admin_id)를 옮기고 updated_at 을 갱신한다(upsert).
--      updated_at = 마지막 등록 시각(서버가 upsert 때 직접 쓴다 — last_success_at 갱신 때는 바뀌면 안 되므로 updated_at 트리거를 달지 않는다).
--      registration_id 문자 집합 CHECK 는 서버 DTO 정규식 ^[A-Za-z0-9_:-]+$ 와 같은 문자열이다(B-004 — DB·DTO 규칙 일치).
--      관리자 계정을 지우면 그 기기도 함께 지운다(CASCADE). FCM 이 UNREGISTERED·잘못된 등록을 주면 서버가 그 행을 지운다.
--      이름·연락처 같은 개인정보는 이 표에 없다(알림 본문은 저장하지 않는다). device_name 은 폰 모델명(서버가 200자로 자름).
--      웹 푸시 표(push_subscriptions)를 넓히지 않고 새 표로 둔다 — 기존 endpoint https·키 CHECK 를 풀지 않기 위해(J-AP7).
--   ② RLS + sam_app_all 정책 + GRANT(SELECT·INSERT·UPDATE·DELETE), anon·authenticated·PUBLIC 회수, 끝 검사(V1_0_7 과 같은 식).
-- 안전성: 새 테이블 하나만 만든다 — 기존 테이블·행을 바꾸지 않는다. admins 만 FK 로 참조한다.
--   - 모든 객체는 IF NOT EXISTS / DO 블록 존재 확인으로 만든다(다시 실행해도 같은 결과).
--   - 옛 서버는 이 표를 모르므로 영향이 없다. 마이그레이션 안에서 flyway_schema_history 는 건드리지 않는다.
-- ----------------------------------------------------------------------

-- ── ① app_push_devices: 관리자 앱 기기별 FCM 등록 (develop §1) ──────────
CREATE TABLE IF NOT EXISTS app_push_devices (
    id              UUID          NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
    admin_id        UUID          NOT NULL REFERENCES admins (id) ON DELETE CASCADE,
    -- Firebase Installation ID(앱이 정함). FCM 발송 대상 fid
    registration_id VARCHAR(512)  NOT NULL,
    -- 기기 이름 표시용(SCR-AP1 기기 목록 'SAM 의정부 관리 앱 · {deviceName}'). 서버가 200자로 자르고 빈 값은 NULL
    device_name     VARCHAR(200)  NULL,
    -- 등록할 때 앱 버전(예: 1.2.0)
    app_version     VARCHAR(20)   NULL,
    created_at      TIMESTAMPTZ   NOT NULL DEFAULT now(),
    -- 마지막 등록 시각(upsert 때 서버가 갱신)
    updated_at      TIMESTAMPTZ   NOT NULL DEFAULT now(),
    last_success_at TIMESTAMPTZ   NULL,
    CONSTRAINT uq_app_push_devices_registration_id UNIQUE (registration_id),
    CONSTRAINT ck_app_push_devices_registration_id_not_blank CHECK (char_length(registration_id) > 0),
    CONSTRAINT ck_app_push_devices_registration_id_charset CHECK (registration_id ~ '^[A-Za-z0-9_:-]+$')
);
-- FK 인덱스 + "내 기기 목록"(admin_id 로 등록 순)·"이 계정 전체에 시험 발송"
CREATE INDEX IF NOT EXISTS idx_app_push_devices_admin_id_created_at ON app_push_devices (admin_id, created_at);

-- ── ② 권한 · RLS ─────────────────────────────────────────────────────
-- 등록·갱신(같은 registration_id — 소유 이전)·발송 성공 시각 기록·해지·만료 정리
GRANT SELECT, INSERT, UPDATE, DELETE ON app_push_devices TO sam_app;

DO $$
DECLARE
    new_tables CONSTANT text[] := ARRAY['app_push_devices'];
    t text;
    r text;
BEGIN
    FOREACH t IN ARRAY new_tables LOOP
        EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
        IF NOT EXISTS (
            SELECT 1 FROM pg_policies
             WHERE schemaname = 'public' AND tablename = t AND policyname = 'sam_app_all'
        ) THEN
            EXECUTE format(
                'CREATE POLICY sam_app_all ON public.%I AS PERMISSIVE FOR ALL TO sam_app USING (true) WITH CHECK (true)',
                t
            );
        END IF;
        -- Supabase 기본 권한이 새 테이블에 붙었을 수 있다 — 테이블 단위로 다시 회수한다(V1_0_2 ③ 과 같은 대상)
        EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC', t);
        FOREACH r IN ARRAY ARRAY['anon', 'authenticated'] LOOP
            IF to_regrole(r) IS NOT NULL THEN
                EXECUTE format('REVOKE ALL ON public.%I FROM %I', t, r);
            END IF;
        END LOOP;
    END LOOP;
END
$$;

-- ── ③ 끝 검사 — 위반 0건이 아니면 롤백 ─────────────────────────────────
-- 아래 begin·end 표시 사이는 scripts/check-security.sql 과 같은 식이어야 한다
-- (db 테스트 scripts/check-security.test.mjs 가 check:begin 이 있는 모든 마이그레이션을 공백 정규화해 비교한다).
DO $$
DECLARE
    violation_count integer;
    violation_list  text;
BEGIN
    WITH
-- check:begin
    target_roles AS (
        SELECT rolname::text AS role_name FROM pg_roles WHERE rolname IN ('anon', 'authenticated')
        UNION ALL SELECT 'public'
    ),
    relation_privileges AS (
        SELECT 'relation' AS kind, c.relname::text AS object_name, t.role_name, p.privilege
          FROM pg_class c
          CROSS JOIN target_roles t
          CROSS JOIN unnest(ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'REFERENCES', 'TRIGGER']) AS p(privilege)
         WHERE c.relnamespace = 'public'::regnamespace
           AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
           AND (has_table_privilege(t.role_name, c.oid, p.privilege)
                OR (p.privilege IN ('SELECT', 'INSERT', 'UPDATE', 'REFERENCES')
                    AND has_any_column_privilege(t.role_name, c.oid, p.privilege)))
    ),
    sequence_privileges AS (
        SELECT 'sequence', c.relname::text, t.role_name, p.privilege
          FROM pg_class c
          CROSS JOIN target_roles t
          CROSS JOIN unnest(ARRAY['USAGE', 'SELECT', 'UPDATE']) AS p(privilege)
         WHERE c.relnamespace = 'public'::regnamespace AND c.relkind = 'S'
           AND has_sequence_privilege(t.role_name, c.oid, p.privilege)
    ),
    function_privileges AS (
        SELECT 'function', p.oid::regprocedure::text, t.role_name, 'EXECUTE'
          FROM pg_proc p
          CROSS JOIN target_roles t
         WHERE p.pronamespace = 'public'::regnamespace
           AND has_function_privilege(t.role_name, p.oid, 'EXECUTE')
    ),
    schema_privileges AS (
        SELECT 'schema', 'public', g.rolname::text, a.privilege_type
          FROM pg_namespace n
          CROSS JOIN LATERAL aclexplode(n.nspacl) a
          JOIN pg_roles g ON g.oid = a.grantee
         WHERE n.nspname = 'public'
           AND g.rolname IN ('anon', 'authenticated')
        UNION
        SELECT 'schema', 'public', t.role_name, 'CREATE'
          FROM target_roles t
         WHERE has_schema_privilege(t.role_name, 'public', 'CREATE')
    ),
    default_privileges AS (
        SELECT 'default_acl', pg_get_userbyid(d.defaclrole) || ':' || d.defaclobjtype::text, g.rolname::text, a.privilege_type
          FROM pg_default_acl d
          CROSS JOIN LATERAL aclexplode(d.defaclacl) a
          JOIN pg_roles g ON g.oid = a.grantee
         WHERE (d.defaclnamespace = 'public'::regnamespace OR d.defaclnamespace = 0)
           AND g.rolname IN ('anon', 'authenticated')
           AND (d.defaclrole = current_user::regrole
                OR d.defaclrole IN (SELECT c.relowner FROM pg_class c WHERE c.relnamespace = 'public'::regnamespace))
    ),
    rls_disabled AS (
        SELECT 'rls_disabled', c.relname::text, '-', 'ROW LEVEL SECURITY'
          FROM pg_class c
         WHERE c.relnamespace = 'public'::regnamespace
           AND c.relkind IN ('r', 'p')
           AND c.relname <> 'flyway_schema_history'
           AND NOT c.relrowsecurity
    ),
    policy_to_supabase_roles AS (
        SELECT 'policy', p.tablename::text || '.' || p.policyname::text, r.role_name::text, p.cmd::text
          FROM pg_policies p
          CROSS JOIN LATERAL unnest(p.roles) AS r(role_name)
         WHERE p.schemaname = 'public'
           AND r.role_name IN ('anon', 'authenticated', 'public')
    ),
    violations AS (
        SELECT * FROM relation_privileges
        UNION ALL SELECT * FROM sequence_privileges
        UNION ALL SELECT * FROM function_privileges
        UNION ALL SELECT * FROM schema_privileges
        UNION ALL SELECT * FROM default_privileges
        UNION ALL SELECT * FROM rls_disabled
        UNION ALL SELECT * FROM policy_to_supabase_roles
    )
-- check:end
    SELECT count(*), string_agg(kind || ':' || object_name || ':' || role_name || ':' || privilege, ', ')
      INTO violation_count, violation_list
      FROM violations;

    IF violation_count > 0 THEN
        RAISE EXCEPTION 'V1_0_22 끝 검사 실패 — 권한·RLS 위반 %건: %', violation_count, violation_list;
    END IF;
END
$$;
