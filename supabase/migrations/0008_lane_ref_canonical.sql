-- 0008_lane_ref_canonical.sql
-- 2027-01-02 — OS-10123 · أمر main ٨:٥٧ص: «تطبيع lane_ref مش قرار بودي — جهّز الـmigration وأنا أوافق».
-- **الملف ده مش مطبّق.** مكتوب ومتختبر جوّه transaction + rollback بس.
--
-- العيب: نفس اللينة متسجلة بأكتر من ref في pgos_issues.lane_ref، فكل عدّ بند على لينة بيطلع نصّه
-- (أو أقل). مقيس ٢ يناير ٢٠٢٧ على البنود المفتوحة (archived_at فاضي و status_type مش completed/canceled):
--   pgos-core-build 76 · boss 24 · الاستوديو 20 · studio 16 · sanad 15 · boudy 5 · بوس 5 · سند 4
--   · rifaat 3 · build 2 · zain 1 · (فاضي) 1   = 172
-- بعد التطبيع: pgos-core-build 76 · الاستوديو 36 · بوس 29 · سند 20 · بودي 5 · رفعت 3 · منفّذ بناء 2 · زين 1 = 172
--
-- خريطة التحويل (ناتج os_lane_resolve نفسه، مش تخمين):
--   sanad → سند · studio → الاستوديو · boss → بوس · boudy → بودي · build → منفّذ بناء
--   rifaat → رفعت · zain → زين · pgos-core-build → pgos-core-build (canonical أصلًا)
--   سند/الاستوديو/بوس → زي ما هم
--   (فاضي) + assignee_ref متسجل → lane_ref = os_lane_resolve(assignee_ref)
-- إثبات إن مفيش بند بيتحوّل للينه غلط: os_lane_resolve idempotent على كل القيم الموجودة
--   (select count(*) ... where os_lane_resolve(os_lane_resolve(lr)) <> os_lane_resolve(lr) = 0)،
--   يعني التحويل بيغيّر الشكل مش الهوية.
--
-- التراجع (rollback):
--   1) رجّع lane_ref من النسخة: update pgos_issues p set lane_ref = b.lane_ref
--        from public.pgos_issues_bak_20270102 b where b.id = p.id and p.lane_ref is distinct from b.lane_ref;
--      (النسخة الكاملة قبل الكتابة: public.pgos_issues_bak_20270102)
--   2) drop trigger if exists trg_issue_lane_ref_canonical on public.pgos_issues;
--      drop function if exists public.os_issue_lane_ref_canonical();
--   3) delete from os_system_actors where name = 'system:0008_lane_ref_canonical';

begin;

-- (٣) نسخة احتياطية كاملة قبل أي كتابة
create table if not exists public.pgos_issues_bak_20270102 as
  select * from public.pgos_issues;

-- الفاعل لازم يكون مسجل، وإلا os_write_log_fill بيرفض (actor_not_registered)
insert into public.os_system_actors(name, purpose, created_by)
values ('system:0008_lane_ref_canonical',
        'تطبيع pgos_issues.lane_ref على الـcanonical — migration 0008 (OS-10123). بأمر main ٢ يناير ٨:٥٧ص.',
        'pgos-core-build')
on conflict (name) do nothing;

do $mig$
declare
  v_before_open int;
  v_after_open  int;
  v_before_noncanon int;
  v_after_noncanon  int;
  v_empty_open_before int;
  v_empty_open_after  int;
begin
  select count(*) into v_before_open
    from public.pgos_issues
   where archived_at is null and coalesce(status_type,'') not in ('completed','canceled');

  select count(*) into v_before_noncanon
    from public.pgos_issues
   where nullif(btrim(coalesce(lane_ref,'')),'') is not null
     and public.os_lane_resolve(lane_ref) is not null
     and public.os_lane_resolve(lane_ref) is distinct from lane_ref;

  select count(*) into v_empty_open_before
    from public.pgos_issues
   where archived_at is null and coalesce(status_type,'') not in ('completed','canceled')
     and nullif(btrim(coalesce(lane_ref,'')),'') is null;

  -- مسار الإسناد الموجود هو اللي بيسمح بتغيير lane_ref (os.assign_move) ويسجّله lane_ref_move
  perform set_config('os.assign_move','on',true);
  perform set_config('os.actor_name','system:0008_lane_ref_canonical',true);

  -- (١) تطبيع كل القيم غير الـcanonical (كل الحالات، مفتوح ومقفول — العدّ بيتأثر بالاتنين)
  update public.pgos_issues
     set lane_ref = public.os_lane_resolve(lane_ref)
   where nullif(btrim(coalesce(lane_ref,'')),'') is not null
     and public.os_lane_resolve(lane_ref) is not null
     and public.os_lane_resolve(lane_ref) is distinct from lane_ref;

  -- (٢) البنود المفتوحة اللي lane_ref بتاعها فاضي رغم إن assignee_ref متسجل
  update public.pgos_issues
     set lane_ref = public.os_lane_resolve(assignee_ref)
   where nullif(btrim(coalesce(lane_ref,'')),'') is null
     and nullif(btrim(coalesce(assignee_ref,'')),'') is not null
     and archived_at is null and coalesce(status_type,'') not in ('completed','canceled')
     and public.os_lane_resolve(assignee_ref) is not null;

  select count(*) into v_after_noncanon
    from public.pgos_issues
   where nullif(btrim(coalesce(lane_ref,'')),'') is not null
     and public.os_lane_resolve(lane_ref) is distinct from lane_ref;

  select count(*) into v_empty_open_after
    from public.pgos_issues
   where archived_at is null and coalesce(status_type,'') not in ('completed','canceled')
     and nullif(btrim(coalesce(lane_ref,'')),'') is null;

  select count(*) into v_after_open
    from public.pgos_issues
   where archived_at is null and coalesce(status_type,'') not in ('completed','canceled');

  -- الحرّاس: لو أي واحد فيهم اتحرك، الـmigration تترفض كلها
  if v_after_noncanon <> 0 then
    raise exception '0008_failed: لسه % صف بـlane_ref غير canonical', v_after_noncanon;
  end if;
  if v_after_open <> v_before_open then
    raise exception '0008_failed: عدد البنود المفتوحة اتغيّر % -> %', v_before_open, v_after_open;
  end if;
  if v_empty_open_after > 0 then
    raise exception '0008_failed: % بند مفتوح لسه بلا lane_ref', v_empty_open_after;
  end if;

  raise notice '0008 ok: noncanonical % -> 0 · empty_open % -> 0 · open % -> % (ثابت)',
    v_before_noncanon, v_empty_open_before, v_before_open, v_after_open;
end $mig$;

-- (٤) منع التكرار: أي كتابة جديدة بتطبّع lane_ref تلقائيًا.
-- CHECK constraint مش ممكن هنا لأن os_lane_resolve مش immutable، فالحل trigger.
create or replace function public.os_issue_lane_ref_canonical()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $fn$
begin
  /* 2027-01-02 (OS-10123): lane_ref يتكتب canonical من أول لحظة.
     الترتيب: القيمة الحالية → لينة assignee_ref → سيبها زي ما هي. */
  new.lane_ref := coalesce(
    public.os_lane_resolve(nullif(btrim(coalesce(new.lane_ref,'')),'')),
    public.os_lane_resolve(nullif(btrim(coalesce(new.assignee_ref,'')),'')),
    new.lane_ref);
  return new;
end $fn$;

drop trigger if exists trg_issue_lane_ref_canonical on public.pgos_issues;
create trigger trg_issue_lane_ref_canonical
  before insert or update of lane_ref, assignee_ref on public.pgos_issues
  for each row execute function public.os_issue_lane_ref_canonical();

commit;
