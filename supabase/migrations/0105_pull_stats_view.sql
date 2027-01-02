-- 0105_pull_stats_view.sql
-- 2027-01-02 · أمر main ٤:٣٧م — إصلاح القياس بس، مفيش تغيير سلوك.
-- (١) pull_count بطّل يتكتب في os_lane_pull_all (العدّاد اليدوي المهجور).
-- (٢) v_lane_pull_stats: الحقيقة من os_lane_pulls اللي الجسر بيكتبه فعلًا.
-- (٣) توثيق إن عدّ النداء الواحد = count(*) من os_channel_signals اللي presented_at مش null،
--     مش عدّاد جديد على os_item_calls.
-- مفيش حذف لعمود pull_count في الدورة دي — بيتعلّم مهجور بس.

-- ===== ١) بطّلنا كتابة pull_count =====
CREATE OR REPLACE FUNCTION public.os_lane_pull_all(p_token text, p_msgs integer DEFAULT 10, p_tasks integer DEFAULT 10, p_mark_delivered boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_lane record; v_payload jsonb; v_calls jsonb;
  v_lanes jsonb := '[]'::jsonb; v_lanes_n int := 0; v_calls_n int := 0;
  v_deliv int := 0; v_marked int := 0;
begin
  if not public.os_puller_token_ok(p_token) then
    raise exception 'invalid_puller_token: الساحب محتاج service_role أو توكن الساحب (os.puller_token_hash).' using errcode='28000';
  end if;
  perform set_config('os.agent_ref','agent:system:os_lane_pull_cycle',true);
  perform set_config('os.actor_name','cron:os_lane_pull_cycle',true);
  perform set_config('os.actor_kind','agent',true);

  for v_lane in
    select distinct v.name, v.channel_id, v.status
      from public.v_os_lane v
     where v.channel_id is not null
       and coalesce(v.status,'') <> 'مؤرشف'
     order by v.name
  loop
    select coalesce(jsonb_agg(to_jsonb(x) order by x.due_at), '[]'::jsonb) into v_calls
      from (
        select c.id as call_id,
               c.issue_identifier as item,
               i.title,
               c.call_kind, c.attempt_no, c.due_at, c.delivered_at, c.pull_count,
               coalesce(i.evidence_check_kind,'none') as evidence_kind,
               case when coalesce(i.evidence_check_kind,'none') = 'none'
                    then 'رد بحالة البند: done + دليل، أو not_done + سبب'
                    else 'الرد لازم يكون بدليل على البند' end as what_is_asked,
               format('select public.os_call_answer(p_token := ''<توكن اللين>'', p_call_id := ''%s'', p_outcome := ''done'', p_evidence_ref := ''<دليل>'');', c.id) as answer_call,
               (c.delivered_at is null) as first_delivery
          from public.os_item_calls c
          left join public.pgos_issues i on i.identifier = c.issue_identifier
         where c.closed_at is null and c.answered_at is null
           and public.os_lane_norm(coalesce(public.os_lane_resolve(c.lane), c.lane))
               = public.os_lane_norm(v_lane.name)
         order by c.due_at
         limit 20) x;

    v_payload := public.os_lane_wake(v_lane.name,
                    greatest(1, least(coalesce(p_msgs,10),20)),
                    greatest(1, least(coalesce(p_tasks,10),20)));

    if p_mark_delivered then
      with d as (
        update public.os_item_calls c
           set delivered_at = coalesce(c.delivered_at, now()),
               /* 2027-01-02 (أمر main ٤:٣٧م): العدّاد اليدوي مهجور. كان بيتكتب هنا بس،
                  والدالة دي مالهاش أي نداء (لا كرون ولا وركر) — ففضل صفر على ٢١٣٩ صف.
                  المصدر الجديد: public.v_lane_pull_stats (من os_lane_pulls). */
               /* الميعاد بيتمدد أول تسليم أو بعد ما يفوّت — مش كل سحب، وإلا لينة بتسحب كل ١٥ دقيقة
                  تفضل تمدد الميعاد للأبد والنداء مايتأخرش أبدًا. */
               due_at = case when c.delivered_at is null or c.due_at < now()
                             then greatest(c.due_at, now() + interval '2 hours') else c.due_at end,
               delivery_state = case when coalesce(c.delivery_state,'') in ('queued','sent','outbox','pullable')
                                     then 'delivered' else c.delivery_state end,
               delivery_reason = left(coalesce(c.delivery_reason,'') || ' | pulled:' || v_lane.name, 300)
         where c.closed_at is null and c.answered_at is null
           and public.os_lane_norm(coalesce(public.os_lane_resolve(c.lane), c.lane))
               = public.os_lane_norm(v_lane.name)
        returning c.id, c.issue_identifier, c.delivered_at
      )
      insert into public.os_lane_deliveries(lane, call_id, issue_identifier, channel_id, kind, delivered_at)
      select v_lane.name, d.id, d.issue_identifier, v_lane.channel_id, 'pull', d.delivered_at from d;
      get diagnostics v_marked = row_count;
      v_deliv := v_deliv + v_marked;

      /* التسليم مش استهلاك (2027-01-02): قبل كده os_lane_ack_ids كان بيحرق الإشارة وقت العرض،
         فالنداء كان بيختفي من الطابور قبل ما حد يرد عليه، وopen_count كان بيقرا صفر. */
      update public.os_channel_signals s
         set delivered_at = coalesce(s.delivered_at, now())
       where s.consumed_at is null
         and s.from_ref in (select 'call:'||c.id::text
                              from public.os_item_calls c
                             where c.closed_at is null and c.answered_at is null
                               and public.os_lane_norm(coalesce(public.os_lane_resolve(c.lane), c.lane))
                                   = public.os_lane_norm(v_lane.name));
    end if;

    if jsonb_array_length(v_calls) > 0 or coalesce((v_payload->>'open_tasks_total')::int, 0) > 0 then
      v_lanes_n := v_lanes_n + 1;
      v_calls_n := v_calls_n + jsonb_array_length(v_calls);
      v_lanes := v_lanes || jsonb_build_array(jsonb_build_object(
        'lane', v_lane.name,
        'status', v_lane.status,
        'channel_id', v_lane.channel_id,
        'calls', v_calls,
        'tasks', v_payload->'tasks',
        'signals', v_payload->'open_signals',
        'recent', v_payload->'recent',
        'open_tasks', v_payload->'open_tasks_total',
        'blocked', v_payload->'blocked_count'));
    end if;
  end loop;

  return jsonb_build_object(
    'ok', true, 'generated_at', now(),
    'lanes', v_lanes, 'lane_count', v_lanes_n, 'call_count', v_calls_n,
    'delivered_marks', v_deliv,
    'answer_contract', public.os_call_answer_contract(),
    'how_to_answer_as', 'public.os_call_answer_as(p_token := ''<توكن الساحب>'', p_lane := ''<اللينة>'', p_call_id := ''<call_id>'', p_outcome := ''done'', p_evidence_ref := ''<دليل>'')');
end $function$;


-- ===== ٢) الإحصاء من المصدر الحقيقي =====
create or replace view public.v_lane_pull_stats as
select p.lane,
       count(*)                                                                   as pulls_total,
       count(*) filter (where p.signals_open > 0)                                 as pulls_with_signals,
       coalesce(sum(p.signals_open), 0)                                           as signals_seen,
       coalesce(sum(p.acked), 0)                                                  as acked_total,
       max(p.at)                                                                  as last_pull_at,
       count(*) filter (where p.at > now() - interval '7 days')                   as pulls_7d,
       count(*) filter (where p.at > now() - interval '7 days'
                          and p.signals_open > 0)                                 as pulls_with_signals_7d,
       coalesce(sum(p.signals_open) filter (where p.at > now() - interval '7 days'), 0) as signals_7d,
       coalesce(sum(p.acked) filter (where p.at > now() - interval '7 days'), 0)  as acked_7d
  from public.os_lane_pulls p
 group by p.lane;

comment on view public.v_lane_pull_stats is
 'إحصاء السحب لكل لينة من os_lane_pulls (اللي بيكتبه os_lane_pull_log من الجسر). '
 'acked = لحظة العرض (presented_at) مش قراءة الوكيل، وكل سحب بيعرض إشارة واحدة بس (ids.slice(0,1)). '
 'أي نسبة عرض مقامها pulls_with_signals مش pulls_total.';

comment on column public.os_item_calls.pull_count is
 'مهجور من 2027-01-02 (0105). كان بيتكتب في os_lane_pull_all اللي مالهاش نداء، ففضل صفر. '
 'البديل: v_lane_pull_stats للينة، وcount(*) من os_channel_signals where from_ref=''call:''||id and presented_at is not null للنداء.';
