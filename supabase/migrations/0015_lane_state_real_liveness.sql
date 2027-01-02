-- 0015 — v_os_lane_state: الحياة تُقاس بالشغل، مش بالنبضة (أمر main ٢ يناير ٢٠٢٧ ٤:٣٤م)
-- العيب: pulse_state كان بيتحسب من core_pulse_beats وحدها. ٣ لينات شغالة اتكتب عليها
-- «نبض وبان ميت»: الاستوديو (فرق ٤ أيام) · بوس (مفيش نبضة خالص) · رفعت (فرق ٢٦ يوم).
-- الإصلاح: last_beat_at = GREATEST(آخر نبضة, آخر نشاط بشري, آخر نشاط آلي) من v_os_lane_reality.
-- القديم محفوظ زي ما هو في beat_state + last_pulse_beat_at للتشخيص — ومحدش يبني عليه.
-- تراجع: إعادة تعريف v_os_lane_state بالنسخة قبل 0015.

CREATE OR REPLACE VIEW public.v_os_lane_state AS
WITH beats AS (
  SELECT split_part(p.lane, ' — '::text, 1) AS lane_key,
         max(b_1.beat_at) AS last_beat_at
    FROM core_pulses p
    LEFT JOIN core_pulse_beats b_1 ON b_1.pulse_id = p.id
   GROUP BY (split_part(p.lane, ' — '::text, 1))
), acts AS (
  SELECT w.actor_name,
         max(w.created_at) AS last_write_at,
         count(*) AS writes_30d
    FROM os_write_log w
   WHERE w.created_at > (now() - '30 days'::interval) AND w.actor_name IS NOT NULL
   GROUP BY w.actor_name
), joined AS (
  SELECT i.name AS lane,
         i.human,
         i.stopped_at IS NOT NULL AS stopped,
         r.reality,
         b.last_beat_at AS last_pulse_beat_at,
         GREATEST(b.last_beat_at, r.last_human_at, r.last_machine_at) AS live_at,
         i.hours_idle, i.last_artifact_at, i.open_real, i.started_count, i.queued_count, i.aliases,
         a.last_write_at, a.writes_30d,
         r.human_writes_30d, r.machine_writes_30d,
         r.last_human_at, r.last_machine_at, r.activity_source, r.moves_30d, r.operations_30d
    FROM v_os_lane_idle i
    LEFT JOIN v_os_lane_reality r ON r.lane = i.name
    LEFT JOIN LATERAL ( SELECT max(x.last_beat_at) AS last_beat_at
                          FROM beats x
                         WHERE x.lane_key = i.name OR (x.lane_key = ANY (COALESCE(i.aliases, '{}'::text[])))) b ON true
    LEFT JOIN LATERAL ( SELECT max(y.last_write_at) AS last_write_at,
                               sum(y.writes_30d)::bigint AS writes_30d
                          FROM acts y
                         WHERE y.actor_name = i.name OR (y.actor_name = ANY (COALESCE(i.aliases, '{}'::text[])))) a ON true
   WHERE i.name <> ALL (ARRAY['أوبن راوتر'::text, 'جيميني'::text, 'شات جي بي تي'::text, 'كلود'::text, 'بناء اوس (سجل)'::text])
)
SELECT lane,
       human,
       stopped,
       reality,
       live_at AS last_beat_at,
       round(EXTRACT(epoch FROM now() - live_at) / 60::numeric) AS minutes_since_beat,
       CASE
         WHEN live_at IS NULL THEN 'ما نبضش ولا مرة'::text
         WHEN (now() - live_at) <= '24:00:00'::interval THEN 'نبض خلال ٢٤ ساعة'::text
         ELSE 'نبض وبان ميت'::text
       END AS pulse_state,
       hours_idle, last_artifact_at, open_real, started_count, queued_count, aliases,
       last_write_at, writes_30d,
       GREATEST(live_at, last_write_at) AS last_signal_at,
       CASE
         WHEN live_at IS NULL AND last_write_at IS NULL THEN 'مفيش إشارة'::text
         WHEN last_write_at IS NOT NULL AND (live_at IS NULL OR last_write_at > live_at) THEN 'كتابة بفاعل'::text
         ELSE 'نبضة'::text
       END AS last_signal_source,
       round(EXTRACT(epoch FROM now() - GREATEST(live_at, last_write_at)) / 60::numeric) AS minutes_since_signal,
       CASE
         WHEN GREATEST(live_at, last_write_at) IS NULL THEN 'مفيش إشارة'::text
         WHEN (now() - GREATEST(live_at, last_write_at)) <= '24:00:00'::interval THEN 'نشِط خلال ٢٤ ساعة'::text
         WHEN (now() - GREATEST(live_at, last_write_at)) <= '7 days'::interval THEN 'نشِط وبان ميت'::text
         ELSE 'ساكن أكتر من ٧ أيام'::text
       END AS signal_state,
       CASE
         WHEN lane = ANY (ARRAY['مراجع'::text, 'باحث'::text, 'المتابعة'::text, 'الإنتاج السوشيال'::text, 'تقرير النشر'::text, 'الأمان والإيميلات'::text]) THEN 'دور بيعمله سند'::text
         WHEN reality = ANY (ARRAY['بيتكلم'::text, 'متحرّك النهاردة'::text]) THEN 'منفّذ حقيقي'::text
         WHEN reality = 'صامت'::text THEN 'منفّذ حقيقي — صامت'::text
         ELSE 'لين بلا مُنفّذ'::text
       END AS role_state,
       CASE
         WHEN lane = 'منفّذ بناء'::text THEN round(EXTRACT(epoch FROM now() - GREATEST(live_at, last_write_at)) / 3600::numeric)
         ELSE NULL::numeric
       END AS stopped_for_hours,
       CASE
         WHEN lane = ANY (ARRAY['أوبن راوتر'::text, 'جيميني'::text, 'شات جي بي تي'::text, 'كلود'::text]) THEN 'أداة'::text
         WHEN lane = 'بناء اوس (سجل)'::text THEN 'سجل'::text
         WHEN lane = ANY (ARRAY['مراجع'::text, 'باحث'::text, 'المتابعة'::text, 'الإنتاج السوشيال'::text, 'تقرير النشر'::text, 'الأمان والإيميلات'::text]) THEN 'دور بيعمله سند'::text
         ELSE 'لين حقيقية'::text
       END AS lane_class,
       human_writes_30d, machine_writes_30d, last_human_at, last_machine_at, activity_source, moves_30d, operations_30d,
       /* ملحق: تشخيص النبضة القديمة — للقراءة بس، محدش يبني عليه */
       CASE
         WHEN last_pulse_beat_at IS NULL THEN 'ما نبضش ولا مرة'::text
         WHEN (now() - last_pulse_beat_at) <= '24:00:00'::interval THEN 'نبض خلال ٢٤ ساعة'::text
         ELSE 'نبض وبان ميت'::text
       END AS beat_state,
       last_pulse_beat_at,
       round(EXTRACT(epoch FROM now() - last_pulse_beat_at) / 60::numeric) AS minutes_since_pulse
  FROM joined;

comment on view public.v_os_lane_state is 'حالة اللينات: pulse_state من GREATEST(نبضة, نشاط بشري, نشاط آلي) — مش من النبضة وحدها. beat_state = النبضة القديمة للتشخيص بس. (0015 · ٢ يناير ٢٠٢٧)';
