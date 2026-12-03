-- ----------------------------------------------------------------------
-- V1_0_20(임시 번호 — 배포 때 release-manager 가 다음 빈 번호로 바꾼다): 팀 자료실 — 작품별 드라이브 링크
--   (team-materials — 사용자 결정 TM-U1~U5 · spec 승인 2026-12-03)
-- 배경: 대본·악보·MR·AR·이벤트 폼을 드라이브 한 폴더에 섞어 올려 배우들이 자료를 찾기 힘들다.
--       관리자가 작품마다 자료 링크(이름·종류·https 주소)를 등록하면, 그 작품 팀 계정으로 로그인한 배우만 본다.
--       파일은 저장하지 않는다(주소만 — 용량·비용·저작권, 사용자 결정). 자료는 작품 단위(같은 작품의 모든 팀이 같은 목록, Q1).
-- 범위:
--   ① performance_materials(신규) — 공연 FK(CASCADE) · 종류(SCRIPT·SCORE·MR·AR·OTHER) · 이름(공백 제외 1~100자) ·
--      주소(https:// 만, 2000자 이하 — javascript:·http:·data:·빈 값 거부, 서버 검증과 이중 방어) · 순서 · 소프트 삭제.
--      작품당 100개 상한·순서 재부여·"맨 뒤에 붙이기"는 서버가 공연 행 잠금 안에서 처리한다(DB 는 상한을 세지 않는다).
--   ② 살아 있는 자료 조회 인덱스 (performance_id, sort_order) WHERE deleted_at IS NULL.
--   ③ RLS + sam_app_all 정책 + GRANT(SELECT·INSERT·UPDATE — 삭제는 deleted_at 이라 DELETE 없음),
--      anon·authenticated·PUBLIC 회수, 끝 검사.
-- 안전성: 새 테이블 하나만 만든다. 기존 테이블·행은 바꾸지 않는다.
--   - 모든 객체는 IF NOT EXISTS / CREATE OR REPLACE / DO 블록 존재 확인으로 만든다(다시 실행해도 같은 결과).
--   - 새 함수는 만들지 않는다(updated_at 은 V1 의 set_updated_at 재사용). flyway_schema_history 는 건드리지 않는다.
-- ----------------------------------------------------------------------

-- ── ① performance_materials: 작품별 자료 링크 ──────────────────────────
CREATE TABLE IF NOT EXISTS performance_materials (
    id             UUID           NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
    -- 자료가 속한 작품. 그 작품의 모든 팀 계정이 같은 목록을 본다
    performance_id UUID           NOT NULL REFERENCES performances (id) ON DELETE CASCADE,
    -- 종류 묶음(화면 순서 대본 → 악보 → MR → AR → 기타)
    kind           VARCHAR(10)    NOT NULL,
    -- 화면에 보이는 이름
    title          VARCHAR(100)   NOT NULL,
    -- 드라이브·폼 주소. 호스트 제한은 없고 https 만 받는다
    url            VARCHAR(2000)  NOT NULL,
    -- 작품 안 순서(관리자가 정함, 서버가 0..n-1 로 재부여)
    sort_order     INTEGER        NOT NULL,
    created_at     TIMESTAMPTZ    NOT NULL DEFAULT now(),
    updated_at     TIMESTAMPTZ    NOT NULL DEFAULT now(),
    deleted_at     TIMESTAMPTZ    NULL,
    CONSTRAINT ck_performance_materials_kind CHECK (kind IN ('SCRIPT', 'SCORE', 'MR', 'AR', 'OTHER')),
    CONSTRAINT ck_performance_materials_title CHECK (char_length(btrim(title)) BETWEEN 1 AND 100),
    -- https 만('https:' 는 'http:' 와 겹치지 않는다) — javascript:·data:·http:·빈 값 거부
    CONSTRAINT ck_performance_materials_url CHECK (url LIKE 'https://%' AND char_length(url) <= 2000)
);
-- ② 살아 있는 자료를 작품별 순서로 읽는다(팀 조회·관리 목록) — performance_id FK 인덱스를 겸한다
CREATE INDEX IF NOT EXISTS idx_performance_materials_performance_id_sort_order
    ON performance_materials (performance_id, sort_order) WHERE deleted_at IS NULL;
CREATE OR REPLACE TRIGGER trg_performance_materials_updated_at
    BEFORE UPDATE ON performance_materials FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- ── ③ 권한 · RLS ─────────────────────────────────────────────────────
-- 관리(추가·수정·순서·소프트 삭제) + 팀 조회. 행은 지우지 않으므로 DELETE 를 주지 않는다(작품 삭제 CASCADE 는 소유자 권한)
GRANT SELECT, INSERT, UPDATE ON performance_materials TO sam_app;

DO $$
DECLARE
    new_tables CONSTANT text[] := ARRAY['performance_materials'];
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
        EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC', t);
        FOREACH r IN ARRAY ARRAY['anon', 'authenticated'] LOOP
            IF to_regrole(r) IS NOT NULL THEN
                EXECUTE format('REVOKE ALL ON public.%I FROM %I', t, r);
            END IF;
        END LOOP;
    END LOOP;
END
$$;

-- ── ④ 끝 검사 — 위반 0건이 아니면 롤백 ─────────────────────────────────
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
        RAISE EXCEPTION 'V1_0_20 끝 검사 실패 — 권한·RLS 위반 %건: %', violation_count, violation_list;
    END IF;
END
$$;
