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
