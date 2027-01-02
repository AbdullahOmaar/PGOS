-- 0101_lane_view_idle_clock.sql
-- (اترقّم 0012 الأول — و0012 بقى ملك منفّذ بناء لملف open_count — فده 0101 من ٢ يناير ١:١١م.)
-- 2027-01-02 — أمر main ١١:١٦ص: عيبين بيانات في v_os_lane بيغلّطوا كل قراءة خمول.
-- **متطبّق على الإنتاج ٢ يناير ١١:١٩ص** (وقبله نسخة أقدم اترجعت، وبودي اترجع).
--
-- ١) epoch zero بدل NULL: last_activity_at كان
--    GREATEST(COALESCE(x,'1970-01-01'), …) — والـCOALESCE كان بيحوّل «مفيش نشاط» لـ١٩٧٠-٠١-٠١،
--    فـhours_idle بيقول ٥٧ سنة على لينات مالهاش نشاط. القياس قبل: ٨ لينات بـ1970-01-01.
--    GREATEST في Postgres بيتجاهل NULL وبيرجّع NULL لو الكل NULL — فالـCOALESCE هو العيب نفسه، مش الحل.
--
-- ٢) تلات ساعات لخمول واحد: hours_idle كانت من last_lane_msg_at وحدها، وlast_activity_at من
--    GREATEST(act_at, last_beat_at, lane_msg_at). استوديو مثلاً: hours_idle ٢٦٦٫٣ ساعة ·
--    last_activity_at ٢٠٢٧-٠١-٠١ ٠٥:٤٥Z · آخر كتابة ٢٩ ديسمبر. تلات أرقام لحاجة واحدة.
--
--    **القرار: last_activity_at هو المصدر الوحيد، وhours_idle مشتقة منه (now() - last_activity_at).**
--    السبب: نفس العمود هو اللي بيحدد status («شغال» لو النشاط خلال ٢٤ ساعة)، فأي رقم خمول مختلف عنه
--    بيكذّب شاشة الحالة. ولو خمولنا اتحسب من last_lane_msg_at بس، لينة شغالة بتكتب في البنود
--    من غير رسايل قناة كانت هتبان نايمة. المصدر الأوسع + العمود اللي الحالة بتقراه = واحد.
--    ومفيش نشاط = NULL (مش صفر، ومش ١٩٧٠).
--
-- auto_stop_12h كمان بقى على نفس الساعة (كان بيكرر تعبير epoch-zero جوه نفسه).
--
-- الرجوع: drop view public.v_os_lane; ثم نفّذ التعريف المحفوظ في public.v_os_lane_bak_20270102g.

begin;

create table if not exists public.v_os_lane_bak_20270102g as
  select now() as taken_at, pg_get_viewdef('public.v_os_lane'::regclass, true) as def;

create or replace view public.v_os_lane as
 WITH base AS (
         SELECT s.owner_ref,
            s.lane,
            s.assignee_ref,
            s.human,
            s.stopped_at,
            s.stopped_by,
            s.stopped_reason,
            s.last_activity_at,
            s.activity_events,
            s.last_slack_at,
            s.last_drive_at,
            s.last_self_at,
            s.hours_idle,
            s.stopped,
            s.candidate_6h,
            s.auto_stop_12h,
            s.external,
            s.no_artifact_6h,
            s.no_artifact_24h,
            s.last_beat_at,
            s.last_artifact_at,
            s.proposal,
            s.last_issue_at,
            s.last_project_at,
            s.moves_by,
            s.assigner_silent_hours
           FROM v_os_lane_stage s
        ), act AS (
         SELECT b.owner_ref,
            ( SELECT max(m_1.created_at) AS max
                   FROM os_channel_messages m_1
                     JOIN os_channels c2 ON c2.id = m_1.channel_id
                  WHERE c2.kind = 'agent'::text AND c2.name = b.assignee_ref AND m_1.author_name = b.assignee_ref) AS last_lane_msg_at,
            ( SELECT max(w.created_at) AS max
                   FROM os_write_log w
                     JOIN pgos_issues i ON w.row_ref = i.identifier OR i.id::text = w.row_id
                  WHERE w.tbl = 'pgos_issues'::text AND (w.changed ->> 'via'::text) = 'os_lane_task_update'::text AND i.assignee_ref = b.assignee_ref) AS last_task_at
           FROM base b
        ), lanemsg AS (
         SELECT lc.owner_ref,
            max(mm.created_at) AS t
           FROM os_channel_messages mm
             JOIN os_lane_channel lc ON lc.channel_id = mm.channel_id AND lc.active
          WHERE (mm.author_name <> ALL (ARRAY['نبضة اللينات'::text, 'اوس'::text])) AND NOT (lc.channel_id IN ( SELECT lc5.channel_id
                   FROM os_lane_channel lc5
                  GROUP BY lc5.channel_id
                 HAVING count(DISTINCT lc5.owner_ref) > 1))
          GROUP BY lc.owner_ref
        ), m AS (
         SELECT b.owner_ref,
            b.assignee_ref,
            b.human,
            b.external,
            b.moves_by,
            b.stopped,
            b.stopped_at,
            b.stopped_reason,
            b.proposal,
            b.candidate_6h,
            b.auto_stop_12h,
            b.no_artifact_6h,
            b.no_artifact_24h,
            b.last_slack_at,
            b.last_drive_at,
            b.last_self_at,
            b.last_beat_at,
            b.last_artifact_at,
            b.assigner_silent_hours,
            b.activity_events,
            a.last_lane_msg_at,
            lm.t AS lane_msg_at,
            a.last_task_at,
            NULLIF(GREATEST(COALESCE(b.last_activity_at, '1970-01-01 00:00:00+00'::timestamp with time zone), COALESCE(a.last_lane_msg_at, '1970-01-01 00:00:00+00'::timestamp with time zone), COALESCE(a.last_task_at, '1970-01-01 00:00:00+00'::timestamp with time zone)), '1970-01-01 00:00:00+00'::timestamp with time zone) AS act_at
           FROM base b
             JOIN act a ON a.owner_ref = b.owner_ref
             LEFT JOIN lanemsg lm ON lm.owner_ref = b.owner_ref
        )
 SELECT m.owner_ref,
    m.assignee_ref AS name,
    COALESCE(( SELECT array_agg(a.name ORDER BY a.name) AS array_agg
           FROM os_lane_alias a
          WHERE a.owner_ref = m.owner_ref), '{}'::text[]) AS aliases,
    c.id AS channel_id,
    c.channel_key,
    m.human,
    m.external,
    m.moves_by,
        CASE
            WHEN ar.archived_at IS NOT NULL THEN 'مؤرشف'::text
            WHEN c.id IS NULL THEN 'مش موجود'::text
            WHEN m.stopped THEN 'واقف'::text
            WHEN m.act_at IS NOT NULL AND m.act_at >= (now() - '24:00:00'::interval) THEN 'شغال'::text
            WHEN (( SELECT max(COALESCE(i4.evidence_at, i4.completed_at, i4.updated_at)) AS max
               FROM pgos_issues i4
              WHERE i4.assignee_ref = m.assignee_ref AND i4.archived_at IS NULL AND (i4.evidence_ref IS NOT NULL OR i4.evidence_url IS NOT NULL))) >= (now() - '24:00:00'::interval) THEN 'شغال'::text
            WHEN (( SELECT count(*) AS count
               FROM pgos_issues i
              WHERE i.assignee_ref = m.assignee_ref AND i.archived_at IS NULL AND i.status_type = 'started'::text)) >= 1 THEN 'مفيش حركة'::text
            ELSE 'واقف'::text
        END AS status,
        CASE
            WHEN ar.archived_at IS NOT NULL THEN COALESCE(ar.reason, 'مؤرشف'::text)
            WHEN c.id IS NULL THEN 'مفيش قناة على اوس'::text
            WHEN m.stopped THEN COALESCE(m.stopped_reason, 'متوقف بقرار صريح'::text)
            WHEN m.act_at IS NULL THEN 'مفيش نشاط مسجل'::text
            WHEN m.act_at < (now() - '24:00:00'::interval) THEN 'آخر نشاط '::text || to_char((m.act_at AT TIME ZONE 'Africa/Cairo'::text), 'DD Mon HH24:MI'::text)
            ELSE NULL::text
        END AS status_note,
    GREATEST(m.act_at, m.last_beat_at, m.lane_msg_at) AS last_activity_at,
        /* 2027-01-02 (أمر main ١١:١٦ص): ساعة واحدة للخمول، وهي نفسها اللي بيقراها status.
           قبل كده hours_idle كانت من last_lane_msg_at وحدها وlast_activity_at من ٥ مصادر،
           فطلعت ٣ أرقام لحاجة واحدة (studio: ٢٦٦ ساعة · آخر نشاط ٢٠٢٧-٠١-٠١ ٠٥:٤٥Z · آخر كتابة ٢٩ ديسمبر).
           القاعدة: الخمول = now() - last_activity_at. مفيش نشاط = NULL مش صفر ومش ١٩٧٠. */
        round(EXTRACT(epoch FROM now() - GREATEST(m.act_at, m.last_beat_at, m.lane_msg_at)) / 3600::numeric, 1) AS hours_idle,
    ( SELECT count(*) AS count
           FROM pgos_issues i
          WHERE i.assignee_ref = m.assignee_ref AND i.archived_at IS NULL AND (i.status_type = ANY (ARRAY['unstarted'::text, 'backlog'::text, 'candidate'::text, 'blocked'::text]))) AS open_tasks,
    ( SELECT count(*) AS count
           FROM pgos_issues i
          WHERE i.assignee_ref = m.assignee_ref AND i.archived_at IS NULL AND i.status_type = 'started'::text) AS active_tasks,
    ( SELECT count(*) AS count
           FROM os_channel_signals g
          WHERE g.consumed_at IS NULL AND g.stale_at IS NULL AND g.channel_id = c.id) AS open_signals,
    ( SELECT max(g.created_at) AS max
           FROM os_channel_signals g
          WHERE g.channel_id = c.id) AS last_signal_at,
    ( SELECT max(x.created_at) AS max
           FROM os_channel_messages x
          WHERE x.channel_id = c.id) AS last_message_at,
    m.proposal,
    m.candidate_6h,
    m.no_artifact_24h,
    m.last_slack_at,
    m.last_beat_at,
    m.last_artifact_at,
    m.assigner_silent_hours,
    m.activity_events,
    m.last_task_at,
    m.last_lane_msg_at,
    m.stopped_at,
        CASE
            WHEN round(EXTRACT(epoch FROM now() - GREATEST(m.act_at, m.last_beat_at, m.lane_msg_at)) / 3600::numeric, 1) >= 12::numeric
            THEN m.auto_stop_12h
            ELSE false
        END AS auto_stop_12h,
    m.no_artifact_6h,
    m.last_drive_at,
    m.last_self_at,
    ( SELECT max(w.created_at) AS max
           FROM os_write_log w
          WHERE w.tbl = 'pgos_issues'::text AND (w.row_ref IN ( SELECT i3.identifier
                   FROM pgos_issues i3
                  WHERE i3.assignee_ref = m.assignee_ref AND i3.archived_at IS NULL AND i3.status_type = 'started'::text))) AS started_last_move_at,
    ( SELECT max(COALESCE(i4.evidence_at, i4.completed_at, i4.updated_at)) AS max
           FROM pgos_issues i4
          WHERE i4.assignee_ref = m.assignee_ref AND i4.archived_at IS NULL AND (i4.evidence_ref IS NOT NULL OR i4.evidence_url IS NOT NULL)) AS last_evidence_at,
    ( SELECT count(*) AS count
           FROM pgos_issues io
          WHERE io.assignee_ref = m.assignee_ref AND io.archived_at IS NULL AND (io.status_type = ANY (ARRAY['unstarted'::text, 'backlog'::text, 'candidate'::text, 'blocked'::text])) AND io.due_date IS NOT NULL AND io.due_date < now()) AS overdue_count
   FROM m
     LEFT JOIN LATERAL ( SELECT ch.id,
            ch.channel_key,
            ch.kind,
            ch.name,
            ch.project_id,
            ch.agent_ref,
            ch.created_at,
            ch.tg_chat_id,
            ch.tg_thread_id,
            ch.alert
           FROM os_lane_channel lc2
             JOIN os_channels ch ON ch.id = lc2.channel_id
          WHERE lc2.active AND (lc2.owner_ref = m.owner_ref OR os_lane_norm(lc2.lane) = os_lane_norm(m.assignee_ref))
          ORDER BY lc2.created_at
         LIMIT 1) c ON true
     LEFT JOIN os_lane_archive ar ON ar.owner_ref = m.owner_ref;

-- ٣) os_lanes_mark_dormant: المالك والبشري مش خاملين
CREATE OR REPLACE FUNCTION public.os_lanes_mark_dormant()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_n int := 0; v_names text[] := '{}'; v_rev int := 0;
begin
  /* رجوع تلقائي: لينة dormant كتبت تاني → ترجع شغالة لوحدها. */
  with rv as (
    update public.os_lane_owner o
       set stopped_at = null, stopped_by = null, stopped_reason = null
      from public.v_os_lane l
     where l.owner_ref = o.owner_ref
       and o.stopped_reason like 'dormant:%'
       and l.last_activity_at is not null
       and l.last_activity_at > o.stopped_at
    returning 1
  ) select count(*) into v_rev from rv;

  with d as (
    update public.os_lane_owner o
       set stopped_at = now(), stopped_by = 'system:lane-unify',
           stopped_reason = 'dormant:72h_silent_zero_open_items'
      from public.v_os_lane l
     where l.owner_ref = o.owner_ref
       and o.stopped_at is null
       and coalesce(l.hours_idle, 0) >= 72
       and coalesce(o.owner_ref,'') not in ('pgos-core-build','sanad','ops')
       /* 2027-01-02 (أمر main ١١:١٨ص): المالك والبشري مش «لينات خاملة».
          بودي human=true — تعليمه dormant مالهاش معنى، وhours_idle بتاعه مش دليل نوم.
          ونفس الاستثناء لأي لينة kind='owner' (مش مستخدمة دلوقتي بس القاعدة تتكتب). */
       and not coalesce(l.human, false)
       and coalesce((select k.kind from public.os_lane_kind k
                      where public.os_lane_norm(k.lane) = public.os_lane_norm(l.name)
                      order by k.set_at desc nulls last limit 1), '') <> 'owner'
       and not exists (select 1 from public.pgos_issues p where p.lane_ref = l.name and p.closed_at is null)
    returning o.owner_ref
  ) select count(*), coalesce(array_agg(owner_ref), '{}') into v_n, v_names from d;
  return jsonb_build_object('dormant_marked', v_n, 'lanes', to_jsonb(v_names), 'revived', v_rev);
end $function$;

-- ٤) os_lane_auto_stop: نفس استثناء المالك والبشري
CREATE OR REPLACE FUNCTION public.os_lane_auto_stop(p_dry boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare r record; v_out jsonb := '[]'::jsonb; v_res jsonb; v_moved int; v_to text;
begin
  perform set_config('os.actor_name', 'cron:os_lane_auto_stop', true);
  for r in select s.owner_ref, s.lane, s.assignee_ref, s.hours_idle
             from v_os_lane_stage s
            where s.auto_stop_12h
              /* 2027-01-02 (أمر main ١١:٢١ص): المالك والبشري مش «خط خامل».
                 نفس استثناء os_lanes_mark_dormant — التوقف الآلي للينات الشغالة بس. */
              and not coalesce(s.human, false)
              and coalesce((select k.kind from public.os_lane_kind k
                             where public.os_lane_norm(k.lane) = public.os_lane_norm(s.lane)
                             order by k.set_at desc nulls last limit 1), '') <> 'owner'
            order by s.owner_ref
  loop
    -- استثناء تشغيلي مش تصنيف بشري: بوس ورفعت حسابات ميوز (agents) بس خطوط إدارة،
    -- فالتوقف التلقائي مقفول عليهم بقرار بودي 2026-12-07 12:46. الفيو بيستثنيهم بالـowner_ref،
    -- والسطر ده حماية تانية لو الفيو اتغير يومًا.
    if r.owner_ref = any (array['boss','rifaat']) then
      continue;
    end if;
    if p_dry then
      v_out := v_out || jsonb_build_object('owner_ref', r.owner_ref, 'lane', r.lane,
        'hours_idle', r.hours_idle,
        'backup', (select backup_owner from os_lane_owner where owner_ref = r.owner_ref),
        'open_items', (select count(*) from pgos_issues i where i.assignee_ref = r.assignee_ref
                        and i.status_type not in ('completed','canceled') and i.archived_at is null));
    else
      begin
        update os_lane_owner
           set stopped_at = now(), stopped_by = 'auto:12h',
               stopped_reason = case
                 when r.hours_idle is null then 'من غير أثر مسجّل — توقف تلقائي'
                 else 'صفر نشاط ' || round(coalesce(r.hours_idle, 0)) || ' ساعة — توقف تلقائي'
               end
         where owner_ref = r.owner_ref and stopped_at is null;
        if not found then continue; end if;
        insert into os_write_log(tbl, row_id, row_ref, action, actor_name, screen, changed)
          values ('os_lane_owner', r.owner_ref, r.lane, 'update', 'اوس', 'pulse',
                  jsonb_build_object('auto_stop_12h', true, 'hours_idle', r.hours_idle));
        -- النقل الأول. لو رفع خطأ، البلوك كله بيترجع (بما فيه قفل الخط) —
        -- الخط مايتقفلش وبند ضايع عليه.
        v_res := public.os_lane_failover_run(r.owner_ref, false);
        v_moved := coalesce((v_res->>'moved')::int, 0);
        v_to := v_res->>'to';
        v_out := v_out || jsonb_build_object('owner_ref', r.owner_ref, 'lane', r.lane,
          'stopped', true, 'moved', v_moved, 'to', v_to);
      exception when others then
        insert into os_write_log(tbl, row_id, row_ref, action, actor_name, screen, changed)
          values ('os_lane_owner', r.owner_ref, r.lane, 'update', 'اوس', 'pulse',
                  jsonb_build_object('stop_deferred', true, 'move_failed', sqlerrm));
        v_out := v_out || jsonb_build_object('owner_ref', r.owner_ref, 'lane', r.lane,
          'stopped', false, 'deferred', true, 'error', sqlerrm);
      end;
    end if;
  end loop;
  return jsonb_build_object('dry', p_dry, 'count', jsonb_array_length(v_out), 'lanes', v_out,
    'rule', 'توقف تلقائي بعد ١٢ ساعة بلا نشاط — والعدّاد بيبدأ من آخر أثر أو آخر نبضة «أنا شغال» أو آخر تكليف جديد على الخط. مستثنى: بوس ورفعت (استثناء تشغيلي لأنهم خطوط إدارة — حسابات ميوز مش بشر) والخطوط الخارجية (شغل بره اوس). بنوده تتنقل لخط النسخ الاحتياطي (١٠ في المرة) وبيتسجل صف في os_lane_failover. لو النقل فشل، الخط مايتقفلش والنقل بيتأجل للدورة اللي بعدها.');
end $function$;

commit;
