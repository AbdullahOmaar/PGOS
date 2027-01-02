-- 0012_lane_wake_open_count_calls_only.sql
-- 2027-01-02 — أمر main ١:٠٩ظ: «open_count لازم يعدّ النداءات بس ... لو الـpoke محتاجة تبان،
-- تبقى عدّاد منفصل باسمها — «تنبيهات» مش «نداءات».»
--
-- المقيس: إشارة lane_poke واحدة (١٠:١٥Z) خلّت open_count = ١ على لينة «منفّذ بناء» وهي مفيش
-- عندها ولا نداء مفتوح. os_signal_triage بيتجاهل الـpoke الأحدث من ٤٨ ساعة عمدًا، يعني الرقم
-- كان هيفضل ١ يومين. الرقم اللي على الشاشة هو اللي بيتقرا، فبيوهم بنداء مش موجود.
--
-- التغيير: open_count = الإشارات اللي source='call' بس · وopen_alerts = الباقي.
-- open_signals زي ما هو (بيسرد الكل).
--
-- النسخة الاحتياطية: public.os_lane_wake_bak_20270102_01 (taken_at, def).
-- التراجع: select def from public.os_lane_wake_bak_20270102_01 order by taken_at asc limit 1;  -- نفّذه

begin;

create table if not exists public.os_lane_wake_bak_20270102_01 as
  select now() as taken_at, pg_get_functiondef('public.os_lane_wake'::regproc) as def;

CREATE OR REPLACE FUNCTION public.os_lane_wake(p_lane text, p_msgs integer DEFAULT 5, p_tasks integer DEFAULT 5)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with l as materialized (select * from public.v_os_lane where name = public.os_lane_require(p_lane) limit 1),
  /* 2026-12-31 (سند 9:17م): blocked بقى ظاهر ومتوسّم (is_blocked) وآخر الترتيب · candidate لسه مخفي ·
     ومعاه رقمين: open_tasks_total (الإجمالي) وopen_tasks_shown (الظاهر) + open_tasks_note.
  2026-12-31 (سند 9:12م): اللينة كانت شايفة ٦ من ١٥ — شرط (metric/sprint) كان بيخفي البنود اللي مش في سبرنت.
     اتشال، والربط بقى بالهوية (اسم اللينة + أسماؤها البديلة + owner_ref) مش بمطابقة اسم حرفية. */
  own as (select distinct o.owner_ref from public.os_lane_owner o, l
           where public.os_lane_norm(o.assignee_ref) = public.os_lane_norm(l.name)
              or public.os_lane_norm(o.owner_ref)    = public.os_lane_norm(l.name)),
  refs as (select public.os_lane_norm(x.ref) as nr from (
             select l.name as ref from l
             union select o.assignee_ref from public.os_lane_owner o where o.owner_ref in (select owner_ref from own)
             union select o.owner_ref   from public.os_lane_owner o where o.owner_ref in (select owner_ref from own)
             union select a.name        from public.os_lane_alias a where a.owner_ref in (select owner_ref from own)
             union select p.lane        from public.core_pulses p where p.owner_ref in (select owner_ref from own)
           ) x),
  cur as (select id, code from public.core_sprints where status='active' order by starts_at desc limit 1),
  pr as (select * from public.v_os_sprint_progress where is_current and scope='sprint' limit 1),
  sig as (select s.id::text as signal_id, coalesce(s.from_ref,'?') as from_ref, s.source, s.depth,
                 coalesce(s.body_head,'') as head, s.created_at as at
          from public.os_channel_signals s, l
          where s.channel_id = l.channel_id and s.consumed_at is null and s.stale_at is null
            /* 2027-01-02 (أمر main ٨:٢٤ص): العرض مرة واحدة لكل نداء لكل لينة.
               الجسر بيقرر «يعرض» من os_lane_wake بس (مابيقراش consumed_at بنفسه)، وبعد 0008
               الـack مابقاش يحرق — فمن غير الشرط ده نفس النداء كان هيتعرض كل دورة (spam).
               التكرار مسموح مرة واحدة بس بعد فوات الميعاد (presented_at أقدم من due_at). */
            and (s.presented_at is null
                 or (s.source = 'call'
                     and exists (select 1 from public.os_item_calls c
                                  where c.id::text = substr(s.from_ref, 6)
                                    and c.closed_at is null
                                    and c.due_at < now()
                                    and s.presented_at < c.due_at)))
          order by s.created_at limit 10),
  msg as (select coalesce(m.author_name,'?') as author,
                 left(regexp_replace(coalesce(m.body,''), E'[\n\r]+', ' ', 'g'),2000) as body,
                 m.created_at as at
          from public.os_channel_messages m, l
          where m.channel_id = l.channel_id
          order by m.created_at desc limit greatest(1, least(p_msgs, 20))),
  tsk as (select i.id, i.identifier, i.title as title, i.status_name, i.status_type, i.url,
                 i.sprint_id, sc.code as sprint_code, i.due_date, i.lane_status, i.unit_id, i.evidence_url, i.metric,
                 (i.status_type = 'blocked') as is_blocked,
                 (i.sprint_id is not null and i.sprint_id is distinct from (select id from cur)) as carried_over,
                 public.os_task_is_late(i.status_type, i.completed_at, i.due_date) as is_late,
                 public.os_task_is_open(i.status_type, i.completed_at) as is_open
          from public.pgos_issues i
          cross join l
          left join public.core_sprints sc on sc.id = i.sprint_id
          where i.archived_at is null and i.status_type in ('backlog','unstarted','started','blocked')
            and public.os_lane_norm(i.assignee_ref) in (select nr from refs)
          order by case i.status_type when 'started' then 0 when 'blocked' then 2 else 1 end, nullif(i.priority_value,0), i.created_at desc
          limit greatest(1, least(p_tasks, 20)))
  , cnt as (select count(*) as total,
                 count(*) filter (where i.status_type = 'blocked') as blocked
          from public.pgos_issues i
          cross join l
          where i.archived_at is null and i.status_type in ('backlog','unstarted','started','blocked')
            and public.os_lane_norm(i.assignee_ref) in (select nr from refs))
  select jsonb_build_object(
    'lane', (select name from l),
    'status', (select status from l),
    'status_note', (select status_note from l),
    'channel_id', (select channel_id from l),
    'last_activity_at', (select last_activity_at from l),
    'sprint', (select code from cur),
    'progress_pct', (select progress_pct from pr),
    'progress_total', (select total from pr),
    'progress_done', (select done from pr),
    'progress_definition', (select definition from pr),
    /* 2027-01-02 (أمر main ١:٠٩ظ): open_count يعدّ النداءات بس.
       كان بيعدّ كل الإشارات غير المحروقة، فـlane_poke بتخلي الرقم ١ لحد ٤٨ ساعة
       (os_signal_triage بيتجاهل الـpoke الأحدث من ٤٨ ساعة عمدًا) — واللي بيقرا الشاشة
       بيفتكر فيه نداء مفتوح. التنبيهات بقت عدّاد منفصل باسمها. */
    'open_count', (select count(*) from sig where source = 'call'),
    'open_alerts', (select count(*) from sig where source is distinct from 'call'),
    'open_tasks', (select count(*) from tsk),
    'open_tasks_shown', (select count(*) from tsk),
    'open_tasks_total', (select total from cnt),
    'blocked_count', (select blocked from cnt),
    'open_tasks_note', case
        when (select total from cnt) > (select count(*) from tsk)
          then format('عندك %s بند شغال، بتشوف أول %s', (select total from cnt), (select count(*) from tsk))
        else format('عندك %s بند شغال، كلهم ظاهرين', (select total from cnt)) end,
    'open_signals', coalesce((select jsonb_agg(to_jsonb(sig)) from sig), '[]'::jsonb),
    'tasks', coalesce((select jsonb_agg(to_jsonb(tsk)) from tsk), '[]'::jsonb),
    'recent', coalesce((select jsonb_agg(to_jsonb(msg)) from msg), '[]'::jsonb)
  )
$function$;
commit;
