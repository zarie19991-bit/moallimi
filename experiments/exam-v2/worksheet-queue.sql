-- Staging-only: move worksheet recomputation out of assessment submission.
-- Requires isolated restored database and explicit opt-in. Never apply to live
-- database while disk pressure exists. Leave grading, evidence and adaptive triggers intact.
BEGIN;
DO $guard$ BEGIN
 IF current_setting('moallimi.exam_v2_staging',true) IS DISTINCT FROM 'on' THEN
  RAISE EXCEPTION 'Staging opt-in is required';
 END IF;
END $guard$;
CREATE SCHEMA IF NOT EXISTS exam_v2_private;
REVOKE ALL ON SCHEMA exam_v2_private FROM PUBLIC, anon, authenticated, service_role;
CREATE TABLE exam_v2_private.worksheet_jobs(
 student_id uuid PRIMARY KEY,
 requested_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 next_run_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 failures integer NOT NULL DEFAULT 0 CHECK (failures>=0),
 last_sqlstate text
);
CREATE INDEX worksheet_jobs_due ON exam_v2_private.worksheet_jobs(next_run_at,student_id);
ALTER TABLE exam_v2_private.worksheet_jobs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON exam_v2_private.worksheet_jobs FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION exam_v2_private.enqueue_assessment_worksheet()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE old_sid uuid; new_sid uuid; sid uuid;
BEGIN
 -- Only submitted records influence the existing worksheet calculation.
 IF TG_OP IN ('UPDATE','DELETE') THEN
  IF OLD.submitted_at IS NOT NULL THEN old_sid:=OLD.student_id; END IF;
 END IF;
 IF TG_OP IN ('UPDATE','INSERT') THEN
  IF NEW.submitted_at IS NOT NULL THEN new_sid:=NEW.student_id; END IF;
 END IF;
 -- Reopening/deleting a completed attempt also recomputes the former student.
 -- Stable lock order when a row's student changes.
 FOR sid IN SELECT DISTINCT x FROM unnest(ARRAY[old_sid,new_sid]) u(x)
 WHERE x IS NOT NULL ORDER BY x LOOP
  INSERT INTO exam_v2_private.worksheet_jobs(student_id) VALUES(sid)
  ON CONFLICT(student_id) DO UPDATE SET requested_at=clock_timestamp(),
    next_run_at=clock_timestamp(),failures=0,last_sqlstate=NULL;
 END LOOP;
 IF TG_OP='DELETE' THEN RETURN OLD; END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION exam_v2_private.enqueue_assessment_worksheet() FROM PUBLIC, anon, authenticated, service_role;

-- A trusted staging database owner invokes this worker in short transactions.
-- Row locks avoid duplicate workers; an enqueue racing a successful worker
-- waits for its commit, then recreates the dirty-student job if necessary.
CREATE FUNCTION exam_v2_private.run_worksheet_jobs(p_limit integer DEFAULT 5)
RETURNS TABLE(processed integer,failed integer) LANGUAGE plpgsql SECURITY INVOKER
SET search_path=pg_catalog AS $$
DECLARE job record; err_state text;
BEGIN
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 10 THEN RAISE EXCEPTION 'Batch must be 1..10'; END IF;
 processed:=0; failed:=0;
 FOR job IN SELECT student_id,failures FROM exam_v2_private.worksheet_jobs
  WHERE next_run_at<=clock_timestamp() ORDER BY next_run_at,student_id
  LIMIT p_limit FOR UPDATE SKIP LOCKED LOOP
  BEGIN
   PERFORM public.lugati_sync_student_worksheets(job.student_id);
   DELETE FROM exam_v2_private.worksheet_jobs WHERE student_id=job.student_id;
   processed:=processed+1;
  EXCEPTION WHEN OTHERS THEN
   GET STACKED DIAGNOSTICS err_state=RETURNED_SQLSTATE;
   UPDATE exam_v2_private.worksheet_jobs SET failures=least(failures+1,30),
    next_run_at=clock_timestamp()+make_interval(secs=>least(900,5*(2^least(failures,7)))::int),
    last_sqlstate=err_state WHERE student_id=job.student_id;
   failed:=failed+1;
  END;
 END LOOP;
 RETURN NEXT;
END $$;
REVOKE ALL ON FUNCTION exam_v2_private.run_worksheet_jobs(integer) FROM PUBLIC, anon, authenticated, service_role;

-- Verify the exact current trigger in staging before replacing it.
DO $guard$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_trigger WHERE tgrelid='public.nafes_assessment_attempts'::regclass
 AND tgname='trg_lugati_ws_assessment' AND tgfoid='public.lugati_attempt_worksheet_sync_trigger()'::regprocedure) THEN
  RAISE EXCEPTION 'Unexpected worksheet trigger; stop and inspect';
 END IF;
END $guard$;
DROP TRIGGER trg_lugati_ws_assessment ON public.nafes_assessment_attempts;
CREATE TRIGGER trg_lugati_ws_assessment AFTER INSERT OR DELETE OR UPDATE
 ON public.nafes_assessment_attempts FOR EACH ROW
 EXECUTE FUNCTION exam_v2_private.enqueue_assessment_worksheet();
COMMIT;

-- Staging worker invocation (no schedule installed):
-- SELECT * FROM exam_v2_private.run_worksheet_jobs(5);
-- Observe pending count, oldest requested_at, retries and failure SQLSTATE;
-- compare actual worksheet output to synchronous baseline, including resubmission,
-- paper grading, deletion/reopen and concurrent completion.
-- Rollback requires draining the queue under a write freeze, restoring original
-- trg_lugati_ws_assessment to public.lugati_attempt_worksheet_sync_trigger(),
-- and verifying no outstanding dirty students. Never discard the queue.
