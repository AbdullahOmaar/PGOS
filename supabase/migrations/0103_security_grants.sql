-- 0103_security_grants.sql
-- 2027-01-02 · أمر main ٢:١٣م — تعرّض anon على دوال بتكتب في القاعدة.
-- ٥٦ دالة SECURITY DEFINER بتكتب وanon بيقدر ينفّذها؛ ٢١ منهم بلا أي حارس توكن/فاعل.
-- القاعدة: دالة بتكتب ومفتوحة لـanon بلا حارس = عيب. الحل: سحب anon/authenticated،
-- وإبقاء service_role وpostgres (الكرون والجسر والساحب كلهم service_role/postgres).
-- + تثبيت search_path للتلاتة الفاضلين اللي كانوا بلا search_path.

-- ===== ٠) نسخة احتياطية من الصلاحيات والإعدادات =====
create table if not exists public.os_fn_acl_bak_20270102_03 as
select p.oid::regprocedure::text as fn, p.proacl, p.proconfig, now() as taken_at
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public'
   and p.proname in (
     'os_beat_alert_forward','os_block_answer','os_blocked_inquiry_run','os_bridge_inbound',
     'os_call_answer_core','os_call_reply_link','os_calls_health_check','os_calls_overdue_detect',
     'os_calls_reconcile','os_calls_reroute','os_commit_freshness_check','os_engine_guard',
     'os_lane_alerts_notify','os_lane_beat','os_lane_pull_cycle','os_lanes_mark_dormant',
     'os_morning_brief','os_outbox_no_message_check','os_post_id_video_leak_detect',
     'os_record_series_approval','os_watch_match_plan',
     'os_call_open_items','os_calls_sweep','os_lane_next_work');

-- ===== ١) سحب anon/authenticated من الـ٢١ =====
revoke execute on function public.os_beat_alert_forward()                       from public, anon, authenticated;
revoke execute on function public.os_block_answer(text,text,text)               from public, anon, authenticated;
revoke execute on function public.os_blocked_inquiry_run(integer,boolean)       from public, anon, authenticated;
revoke execute on function public.os_bridge_inbound(text,text,bigint,text)      from public, anon, authenticated;
revoke execute on function public.os_call_answer_core(text,uuid,text,text,text,text) from public, anon, authenticated;
revoke execute on function public.os_call_reply_link(boolean)                   from public, anon, authenticated;
revoke execute on function public.os_calls_health_check(boolean,interval)       from public, anon, authenticated;
revoke execute on function public.os_calls_overdue_detect(boolean)              from public, anon, authenticated;
revoke execute on function public.os_calls_reconcile()                          from public, anon, authenticated;
revoke execute on function public.os_calls_reroute()                            from public, anon, authenticated;
revoke execute on function public.os_commit_freshness_check()                   from public, anon, authenticated;
revoke execute on function public.os_engine_guard(boolean,interval)             from public, anon, authenticated;
revoke execute on function public.os_lane_alerts_notify(boolean)                from public, anon, authenticated;
revoke execute on function public.os_lane_beat(text,text,text)                  from public, anon, authenticated;
revoke execute on function public.os_lane_pull_cycle(boolean,integer)           from public, anon, authenticated;
revoke execute on function public.os_lanes_mark_dormant()                       from public, anon, authenticated;
revoke execute on function public.os_morning_brief(boolean)                     from public, anon, authenticated;
revoke execute on function public.os_outbox_no_message_check()                  from public, anon, authenticated;
revoke execute on function public.os_post_id_video_leak_detect(boolean)         from public, anon, authenticated;
revoke execute on function public.os_record_series_approval(text,text,text,timestamptz,text,text,text,text,text) from public, anon, authenticated;
revoke execute on function public.os_watch_match_plan(boolean)                  from public, anon, authenticated;

-- ===== ٢) search_path للتلاتة الفاضلين =====
alter function public.os_call_open_items(integer,boolean) set search_path = public, pg_temp;
alter function public.os_calls_sweep(boolean)             set search_path = public, pg_temp;
alter function public.os_lane_next_work(text)             set search_path = public, pg_temp;

-- ===== ٣) نسخة os_bridge_inbound القديمة (٢ باراميتر) — نفس العيب =====
revoke execute on function public.os_bridge_inbound(text,text) from public, anon, authenticated;
