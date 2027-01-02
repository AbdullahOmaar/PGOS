-- 0104_security_grants_round2.sql
-- 2027-01-02 · أمر main ٢:١٦م — تكميل المعيار على الـ٣٥ الباقية.
-- الـ٣٥ اللي بتكتب ولسه anon: ٣٠ منهم فيهم حارس حقيقي (assert_lane/os_system_write/
-- lane_from_token/token_hash/puller_token_ok/os_is_service_caller). الخمسة دول بلا حارس:
--   os_call_dispatch           → بيناديها os_calls_sweep (41) وos_calls_digest (65)
--   os_ddl_capture             → event_trigger، مابيتنادىش مباشرة
--   os_publish_mark_unverified → بيناديها os_publish_no_republish_guard
--   os_telegram_flush          → بيناديها os_telegram_pump
--   os_lane_report             → مفيش نداء معروف، وبلا توكن خالص
-- السحب من public + anon + authenticated، service_role/postgres زي ما هما.

create table if not exists public.os_acl_bak_20270102_04 as
select p.oid::regprocedure::text as fn, p.proacl, p.proconfig, now() as taken_at
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public'
   and p.proname in ('os_call_dispatch','os_ddl_capture','os_publish_mark_unverified','os_telegram_flush','os_lane_report');

revoke execute on function public.os_call_dispatch(integer)                                   from public, anon, authenticated;
revoke execute on function public.os_ddl_capture()                                            from public, anon, authenticated;
revoke execute on function public.os_publish_mark_unverified(text,text,text)                  from public, anon, authenticated;
revoke execute on function public.os_telegram_flush(integer)                                  from public, anon, authenticated;
revoke execute on function public.os_lane_report(text,text,uuid,text,uuid)                    from public, anon, authenticated;

-- os_lane_report: السحب من PUBLIC شال الجرانت الافتراضي كله، فسيرفس رول كان هيقف.
grant execute on function public.os_lane_report(text,text,uuid,text,uuid) to service_role;
