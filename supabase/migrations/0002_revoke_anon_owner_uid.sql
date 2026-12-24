-- 0002 — 3A-932: pgos_owner_uid() ما تبقاش قابلة للاستدعاء من anon
--
-- الحالة في القاعدة (تم التحقق 2026-12-24):
--   anon → POST /rest/v1/rpc/pgos_owner_uid → {"code":"42501","message":"permission denied for function pgos_owner_uid"} · HTTP 401
--   pg_proc.proacl = {postgres=X, service_role=X, authenticated=X}  (anon غير موجود)
--   has_function_privilege('anon', 'pgos_owner_uid()', 'EXECUTE') = false
--
-- المشكلة إن الإصلاح ده في القاعدة بس: الـbaseline (0001) بيعمل CREATE FUNCTION
-- بالصلاحية الافتراضية (PUBLIC بيملك EXECUTE)، فأي ديبلوي من الصفر بيرجّع الثغرة.
-- الميجريشن ده بيخلي الريبو يقول نفس اللي القاعدة بتقوله.

revoke all on function public.pgos_owner_uid() from public;
revoke all on function public.pgos_owner_uid() from anon;
grant execute on function public.pgos_owner_uid() to authenticated;
grant execute on function public.pgos_owner_uid() to service_role;

-- فحوص مسجّلة استُخدمت في إقفال بنود بدليل db_verification.
-- (os_db_check = قايمة الاستعلامات المسجّلة اللي بوابة الإقفال بتشغّلها بنفسها)
insert into public.os_db_check (code, title, sql_text, active, created_by)
values
  ('os156_metric_single_command',
   'OS-156: os_metric بياخد اسم المؤشر ويرجّع الرقم + الأمر اللي يعيد توليده',
   $q$select count(*) from (select public.os_metric('closed_with_evidence_today') as m) x
      where coalesce((x.m->>'ok')::boolean,false)
        and nullif(btrim(x.m->>'command'),'') is not null$q$,
   true, 'منفّذ بناء'),
  ('os39_release_registered',
   'OS-39: إصدار حقيقي مسجّل لوحدة اوس في product_releases بلينك وكوميت',
   $q$select count(*) from public.product_releases
      where unit_id='os'
        and nullif(btrim(url),'') is not null
        and nullif(btrim(evidence_url),'') is not null$q$,
   true, 'منفّذ بناء')
on conflict (code) do nothing;
