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
revoke execute on function public.os_call_mark_picked_up from public;
revoke execute on function public.os_commit_main_verify from public;
revoke execute on function public.os_commit_sync_cycle from public;
revoke execute on function public.os_db_evidence_reopen from public;
revoke execute on function public.os_guard_reject from public;
revoke execute on function public.os_meta_cancel_result from public;
revoke execute on function public.os_number_free_reject from public;
revoke execute on function public.os_outbox_stale_check from public;
revoke execute on function public.os_overdue_plan_alert from public;
revoke execute on function public.os_watch_record_external_post from public;

-- (٢) دوال بتقرا داتا بلا أي تحقق
revoke execute on function public.os_asset_is_video from public;
revoke execute on function public.os_bridge_ready_to_plan from public;
revoke execute on function public.os_code_evidence_check from public;
revoke execute on function public.os_cron_actor from public;
revoke execute on function public.os_evidence_pending from public;
revoke execute on function public.os_evidence_recheck from public;
revoke execute on function public.os_fill_ig_captions from public;
revoke execute on function public.os_is_assign_write from public;
revoke execute on function public.os_keepalive_targets from public;
revoke execute on function public.os_lane_ack from public;
revoke execute on function public.os_lane_wake from public;
revoke execute on function public.os_media_batch_tag from public;
revoke execute on function public.os_media_number_free from public;
revoke execute on function public.os_meta_cancel_pending from public;
revoke execute on function public.os_publish_claim_as from public;
revoke execute on function public.os_publish_dup_local from public;
revoke execute on function public.os_publish_lease from public;
revoke execute on function public.os_publish_report from public;
revoke execute on function public.os_quota_next_free_slot from public;
revoke execute on function public.os_quota_overflow_rebalance from public;
revoke execute on function public.os_release_stale_publish_claims from public;
revoke execute on function public.os_resolve_actor_ref from public;
revoke execute on function public.os_series_approved from public;
revoke execute on function public.os_series_approved_by_id from public;
revoke execute on function public.os_stall_baseline from public;
revoke execute on function public.os_telegram_confirm from public;
revoke execute on function public.os_telegram_pump from public;
revoke execute on function public.os_test_call from public;
revoke execute on function public.os_weekly_cycle_check from public;

-- (٣) OS-64: 20 جدول في مستر برودكشن عليهم GRANT SELECT لـanon وبلا أي policy ليه.
-- القياس 2026-12-24: RLS مفعّل على 101/101 جدول، وصفر policy معمولة لـanon،
-- وكل العشرين بيرجعوا صفر صفوف لـanon دلوقتي. المنحة نفسها دين: أول policy permissive
-- على واحد منهم تفتح الداتا. anon مش محتاج يقرأ ولا واحد فيهم — كل مسارات البورتال عبر RPC.

revoke select on table public._backup_e2e_20261211 from anon;
revoke select on table public._backup_enrollments_20261211 from anon;
revoke select on table public._backup_groups_20261211 from anon;
revoke select on table public._backup_invoices_20261211 from anon;
revoke select on table public._backup_member_has_permission_20261211 from anon;
revoke select on table public._backup_teacher_members_20261211 from anon;
revoke select on table public.backup_runs from anon;
revoke select on table public.backup_watched_sources from anon;
revoke select on table public.device_push_tokens from anon;
revoke select on table public.exam_start_throttle from anon;
revoke select on table public.guardian_notification_deliveries from anon;
revoke select on table public.platform_indicators_cache from anon;
revoke select on table public.portal_identities from anon;
revoke select on table public.portal_identity_links from anon;
revoke select on table public.portal_sessions from anon;
revoke select on table public.teacher_feature_seen from anon;
revoke select on table public.teacher_whatsapp_config from anon;
revoke select on table public.teacher_whatsapp_templates from anon;
revoke select on table public.whatsapp_message_log from anon;
revoke select on table public.whatsapp_recovery_codes from anon;
