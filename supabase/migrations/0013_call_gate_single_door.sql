-- 0013_call_gate_single_door.sql
-- 2027-01-02 — أمر main ٣:٠٣ظ: «بوابة واحدة في مكان واحد ... مسارين بقاعدتين هو أصل العطل».
--
-- العيب المقيس: OS-10074 عليه بلوكر needs_owner مفتوح، وبرضه جاله نداء attempt 3 الساعة ١:٠٠ظ
-- من `os:call:overdue` (os_calls_overdue_detect) — لأن بوابة البلوكر كانت مزروعة في
-- os_call_open_items بس، وماسح التأخير بيفتح نداءات بنفسه ومش بيقراها.
--
-- المسارات اللي بتفتح نداء (من created_by في os_item_calls):
--   os_calls_sweep (787) · os_calls_digest (682) · os_call_open_items (456) · os:call:overdue (101)
--   · pgos-core-build (74) · os_beat_alert_forward (19) · os_engine (10) · system:ops-pulse (8)
--   · test:signal-proof (1) · instinct:task-repair (1)
--
-- الحل: بوابة واحدة على مستوى الجدول — trigger BEFORE INSERT على os_item_calls بيرفض أي نداء:
--   (١) على بند عليه بلوكر مفتوح (needs_owner أو needs_sanad وresolved_at is null)
--   (٢) على لينة مش قابلة للنداء (لا callable ولا can_pull)
-- الرفض بترجيع NULL (تخطّي صامت للصف) مش استثناء — عشان مايوقفش الدورة كلها على بند واحد.
-- كل تخطّي بيتسجل صف في os_write_log (screen='call_gate_skip') ليكون قابل للتتبع.
-- التكرار (مسارين يفتحوا نفس البند) محمي أصلًا بالفهرس الفريد الجزئي على (issue_identifier) where closed_at is null.
--
-- النسخة الاحتياطية: public.os_item_calls_bak_20270102_01 (بنية + عدد).
-- التراجع:
--   drop trigger if exists trg_os_item_calls_gate on public.os_item_calls;
--   drop function if exists public.os_call_gate();
--   delete from os_system_actors where name = 'system:os_call_gate';

begin;

create table if not exists public.os_item_calls_bak_20270102_01 as
  select now() as taken_at, count(*)::int as row_count from public.os_item_calls;

insert into public.os_system_actors(name, purpose, created_by)
values ('system:os_call_gate', 'بوابة النداء الموحّدة — trigger على os_item_calls يرفض النداء على بند عليه بلوكر مفتوح أو لينة مش قابلة للنداء. بأمر main ٢ يناير ٣:٠٣ظ.', 'pgos-core-build')
on conflict (name) do nothing;

create or replace function public.os_call_gate()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $fn$
declare
  v_blocker text;
begin
  -- (١) بلوكر مفتوح = البند مستني قرار، مش مستني مندوب
  select b.kind into v_blocker
    from public.os_blockers b
   where b.ref = new.issue_identifier
     and b.kind in ('needs_owner','needs_sanad')
     and b.resolved_at is null
   limit 1;

  if v_blocker is not null then
    insert into public.os_write_log(id,tbl,row_id,row_ref,action,actor_name,screen,changed)
    values (gen_random_uuid(), 'os_item_calls', null, new.issue_identifier, 'insert',
            'system:os_call_gate', 'call_gate_skip',
            jsonb_build_object('reason','open_blocker','blocker',v_blocker,'lane',new.lane,
                               'created_by',new.created_by,'call_kind',new.call_kind));
    return null;
  end if;

  -- (٢) لينة مش قابلة للنداء
  if not (public.os_lane_callable(new.lane) or public.os_lane_can_pull(new.lane)) then
    insert into public.os_write_log(id,tbl,row_id,row_ref,action,actor_name,screen,changed)
    values (gen_random_uuid(), 'os_item_calls', null, new.issue_identifier, 'insert',
            'system:os_call_gate', 'call_gate_skip',
            jsonb_build_object('reason','lane_not_callable','lane',new.lane,
                               'created_by',new.created_by,'call_kind',new.call_kind));
    return null;
  end if;

  return new;
end $fn$;

drop trigger if exists trg_os_item_calls_gate on public.os_item_calls;
create trigger trg_os_item_calls_gate
  before insert on public.os_item_calls
  for each row execute function public.os_call_gate();

commit;
