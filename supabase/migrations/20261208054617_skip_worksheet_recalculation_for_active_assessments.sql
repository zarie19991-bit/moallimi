SET LOCAL lock_timeout = '3s';
CREATE OR REPLACE FUNCTION public.lugati_attempt_worksheet_sync_trigger()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  old_sid uuid;
  new_sid uuid;
begin
  -- Worksheet assignments derive exclusively from submitted attempts.
  -- Active assessment inserts, autosaves and deletes cannot change that data.
  -- Keep every completed-attempt transition and all other source tables unchanged.
  if TG_TABLE_SCHEMA = 'public' and TG_TABLE_NAME = 'nafes_assessment_attempts' then
    if TG_OP = 'INSERT' then
      if NEW.submitted_at is null then return NEW; end if;
    elsif TG_OP = 'UPDATE' then
      if OLD.submitted_at is null and NEW.submitted_at is null then return NEW; end if;
    elsif TG_OP = 'DELETE' then
      if OLD.submitted_at is null then return OLD; end if;
    end if;
  end if;
  if tg_op in ('UPDATE','DELETE') then
    old_sid := old.student_id;
  end if;
  if tg_op in ('INSERT','UPDATE') then
    new_sid := new.student_id;
  end if;

  if old_sid is not null and (new_sid is null or old_sid is distinct from new_sid) then
    perform public.lugati_sync_student_worksheets(old_sid);
  end if;
  if new_sid is not null then
    perform public.lugati_sync_student_worksheets(new_sid);
  end if;

  return coalesce(new,old);
end;
$function$
;
