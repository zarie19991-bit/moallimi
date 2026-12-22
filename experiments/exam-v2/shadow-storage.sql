-- Staging-only shadow migration. Legacy columns remain authoritative.
-- Run as the staging database owner, with an explicit opt-in in this session:
-- SET moallimi.exam_v2_staging = 'on';
-- Do NOT run against the live database until backup/restore and acceptance gates pass.
BEGIN;
DO $guard$
BEGIN
 IF current_setting('moallimi.exam_v2_staging',true) IS DISTINCT FROM 'on' THEN
  RAISE EXCEPTION 'Staging opt-in is required';
 END IF;
END $guard$;
CREATE SCHEMA exam_v2_private;
REVOKE ALL ON SCHEMA exam_v2_private FROM PUBLIC, anon, authenticated, service_role;
CREATE TABLE exam_v2_private.question_dictionary (
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
 digest bytea NOT NULL UNIQUE,
 body jsonb NOT NULL CHECK (jsonb_typeof(body)='object' AND jsonb_typeof(body->'options')='array'),
 CHECK (digest=sha256(convert_to(body::text,'UTF8')))
);
CREATE TABLE exam_v2_private.attempt_manifest (
 attempt_id uuid PRIMARY KEY,
 sections jsonb NOT NULL CHECK (jsonb_typeof(sections)='array'),
 original_digest bytea NOT NULL,
 created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE exam_v2_private.question_dictionary ENABLE ROW LEVEL SECURITY;
ALTER TABLE exam_v2_private.attempt_manifest ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON ALL TABLES IN SCHEMA exam_v2_private FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION exam_v2_private.restore_snapshot(p_attempt_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=pg_catalog AS $$
DECLARE
 manifest jsonb; section jsonb; ref jsonb; base jsonb; opts jsonb; reconstructed jsonb;
 result jsonb:='[]'::jsonb; questions jsonb;
BEGIN
 SELECT sections INTO STRICT manifest FROM exam_v2_private.attempt_manifest WHERE attempt_id=p_attempt_id;
 FOR section IN SELECT value FROM jsonb_array_elements(manifest) LOOP
  questions:='[]'::jsonb;
  FOR ref IN SELECT value FROM jsonb_array_elements(section->'questions') LOOP
   SELECT body INTO STRICT base FROM exam_v2_private.question_dictionary WHERE id=(ref->>'id')::bigint;
   IF jsonb_typeof(ref->'order') IS DISTINCT FROM 'array'
      OR jsonb_array_length(ref->'order')<>jsonb_array_length(base->'options')
      OR EXISTS (SELECT 1 FROM jsonb_array_elements(ref->'order') x(v)
                 WHERE jsonb_typeof(v)<>'number' OR v::text !~ '^[0-9]+$'
                    OR (v::text)::numeric>=jsonb_array_length(base->'options'))
      OR (SELECT count(DISTINCT v) FROM jsonb_array_elements(ref->'order') x(v))<>jsonb_array_length(base->'options') THEN
     RAISE EXCEPTION 'Invalid snapshot option order';
   END IF;
   SELECT coalesce(jsonb_agg((base->'options')->((v::text)::int) ORDER BY ord),'[]'::jsonb)
      INTO opts FROM jsonb_array_elements(ref->'order') WITH ORDINALITY x(v,ord);
   reconstructed:=(base-'options')||jsonb_build_object('options',opts);
   IF ref?'correctIndex' THEN reconstructed:=reconstructed||jsonb_build_object('correctIndex',ref->'correctIndex'); END IF;
   questions:=questions||jsonb_build_array(reconstructed);
  END LOOP;
  result:=result||jsonb_build_array((section-'questions')||jsonb_build_object('questions',questions));
 END LOOP;
 RETURN result;
END $$;

CREATE FUNCTION exam_v2_private.copy_submitted_snapshot(p_attempt_id uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog AS $$
DECLARE
 original jsonb; section jsonb; q jsonb; base jsonb; opts jsonb; option_order jsonb; ref jsonb;
 manifest jsonb:='[]'::jsonb; refs jsonb; key_hash bytea; key_id bigint; stored_body jsonb;
BEGIN
 SELECT rendered_sections INTO STRICT original FROM public.nafes_assessment_attempts
 WHERE id=p_attempt_id AND submitted_at IS NOT NULL;
 IF jsonb_typeof(original) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Invalid original snapshot'; END IF;
 IF EXISTS (SELECT 1 FROM exam_v2_private.attempt_manifest WHERE attempt_id=p_attempt_id) THEN
  IF exam_v2_private.restore_snapshot(p_attempt_id) IS DISTINCT FROM original THEN RAISE EXCEPTION 'Existing copy differs'; END IF;
  RETURN false;
 END IF;
 FOR section IN SELECT value FROM jsonb_array_elements(original) LOOP
  IF jsonb_typeof(section->'questions') IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Invalid questions'; END IF;
  refs:='[]'::jsonb;
  FOR q IN SELECT value FROM jsonb_array_elements(section->'questions') LOOP
   IF jsonb_typeof(q->'options') IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Invalid options'; END IF;
   SELECT coalesce(jsonb_agg(v ORDER BY sorted_position),'[]'::jsonb),
          coalesce(jsonb_agg(sorted_position-1 ORDER BY original_position),'[]'::jsonb)
   INTO opts,option_order
   FROM (SELECT v,original_position,row_number() OVER(ORDER BY v::text COLLATE "C",original_position) sorted_position
         FROM jsonb_array_elements(q->'options') WITH ORDINALITY o(v,original_position)) sorted;
   base:=(q-'options'-'correctIndex')||jsonb_build_object('options',opts);
   key_hash:=sha256(convert_to(base::text,'UTF8'));
   INSERT INTO exam_v2_private.question_dictionary(digest,body) VALUES(key_hash,base)
    ON CONFLICT(digest) DO NOTHING;
   SELECT id,body INTO STRICT key_id,stored_body FROM exam_v2_private.question_dictionary WHERE digest=key_hash;
   IF stored_body IS DISTINCT FROM base THEN RAISE EXCEPTION 'Snapshot hash collision'; END IF;
   ref:=jsonb_build_object('id',key_id,'order',option_order);
   IF q?'correctIndex' THEN ref:=ref||jsonb_build_object('correctIndex',q->'correctIndex'); END IF;
   refs:=refs||jsonb_build_array(ref);
  END LOOP;
  manifest:=manifest||jsonb_build_array((section-'questions')||jsonb_build_object('questions',refs));
 END LOOP;
 INSERT INTO exam_v2_private.attempt_manifest(attempt_id,sections,original_digest)
 VALUES(p_attempt_id,manifest,sha256(convert_to(original::text,'UTF8'))) ON CONFLICT(attempt_id) DO NOTHING;
 IF exam_v2_private.restore_snapshot(p_attempt_id) IS DISTINCT FROM original THEN
  RAISE EXCEPTION 'Snapshot round trip mismatch';
 END IF;
 RETURN true;
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA exam_v2_private FROM PUBLIC, anon, authenticated, service_role;
COMMIT;

-- Owner-only staging batch; use a short transaction per batch, repeat as needed.
-- SELECT exam_v2_private.copy_submitted_snapshot(a.id) FROM public.nafes_assessment_attempts a
-- WHERE a.submitted_at IS NOT NULL AND NOT EXISTS
-- (SELECT 1 FROM exam_v2_private.attempt_manifest m WHERE m.attempt_id=a.id)
-- ORDER BY a.id LIMIT 25;
-- Verify all copies against original before integrating any readers:
-- SELECT count(*) AS copied, count(*) FILTER (WHERE exam_v2_private.restore_snapshot(m.attempt_id)
-- IS DISTINCT FROM a.rendered_sections) AS mismatches
-- FROM exam_v2_private.attempt_manifest m JOIN public.nafes_assessment_attempts a ON a.id=m.attempt_id;
