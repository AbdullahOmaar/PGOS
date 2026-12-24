-- 0003 — OS-243: سحب EXECUTE على 39 دالة كانت مفتوحة لـanon بلا أي تحقق
--
-- المصدر: فحص pg_proc + has_function_privilege على 2026-12-24.
--   كل دوال public اللي عليها EXECUTE لـanon: 142
--   بعد استبعاد دوال التريجر (مش بتنادي من الـAPI): 138
--   منها 39 بلا أي شكل تحقق (لا token ولا auth.uid() ولا assert ولا owner ولا role)
--
-- دليل حيّ على التسريب قبل الإصلاح:
--   POST /rest/v1/rpc/os_keepalive_targets بمفتاح anon → HTTP 200 ورجّع
--   عناوين مشروعي سوبابيز (cxnbhixbcpjlqjejalhb · qkwdyqocazwhojpyifbv) وأسماء الأسرار.
--
-- النطاق: anon فقط. authenticated مش متلمس — اللينات بتستخدم توكنها، وسحبها منهم بيقفل الشغل كله.
-- فحص قبل السحب: أسماء الـ39 دي مفيش ولا واحدة منها متستدعاة من كود pgos-site ولا teacher-app.
--
-- الرجوع: GRANT EXECUTE ON FUNCTION public.<name> TO anon; لكل واحدة في القايمة تحت.

-- (١) الأخطر: دوال بتكتب في القاعدة بلا أي تحقق
revoke execute on function public.os_call_mark_picked_up from anon;
revoke execute on function public.os_commit_main_verify from anon;
revoke execute on function public.os_commit_sync_cycle from anon;
revoke execute on function public.os_db_evidence_reopen from anon;
revoke execute on function public.os_guard_reject from anon;
revoke execute on function public.os_meta_cancel_result from anon;
revoke execute on function public.os_number_free_reject from anon;
revoke execute on function public.os_outbox_stale_check from anon;
revoke execute on function public.os_overdue_plan_alert from anon;
revoke execute on function public.os_watch_record_external_post from anon;

-- (٢) دوال بتقرا داتا بلا أي تحقق
revoke execute on function public.os_asset_is_video from anon;
revoke execute on function public.os_bridge_ready_to_plan from anon;
revoke execute on function public.os_code_evidence_check from anon;
revoke execute on function public.os_cron_actor from anon;
revoke execute on function public.os_evidence_pending from anon;
revoke execute on function public.os_evidence_recheck from anon;
revoke execute on function public.os_fill_ig_captions from anon;
revoke execute on function public.os_is_assign_write from anon;
revoke execute on function public.os_keepalive_targets from anon;
revoke execute on function public.os_lane_ack from anon;
revoke execute on function public.os_lane_wake from anon;
revoke execute on function public.os_media_batch_tag from anon;
revoke execute on function public.os_media_number_free from anon;
revoke execute on function public.os_meta_cancel_pending from anon;
revoke execute on function public.os_publish_claim_as from anon;
revoke execute on function public.os_publish_dup_local from anon;
revoke execute on function public.os_publish_lease from anon;
revoke execute on function public.os_publish_report from anon;
revoke execute on function public.os_quota_next_free_slot from anon;
revoke execute on function public.os_quota_overflow_rebalance from anon;
revoke execute on function public.os_release_stale_publish_claims from anon;
revoke execute on function public.os_resolve_actor_ref from anon;
revoke execute on function public.os_series_approved from anon;
revoke execute on function public.os_series_approved_by_id from anon;
revoke execute on function public.os_stall_baseline from anon;
revoke execute on function public.os_telegram_confirm from anon;
revoke execute on function public.os_telegram_pump from anon;
revoke execute on function public.os_test_call from anon;
revoke execute on function public.os_weekly_cycle_check from anon;
