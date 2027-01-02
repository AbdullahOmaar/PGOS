-- 0106_attempts_presented_or_consumed.sql
-- 2027-01-02 · أمر main ٤:٤٤م — الحقيقة واحدة والمسارين مختلفين.
-- (١) قاعدة المحاولتين في os_call_open_items تقرا presented_at أو consumed_at.
-- (٢) backfill مرة واحدة للـ٩٤ إشارة اللي الجسر عملها ack فعلًا (present_count=1,
--     presented_at = coalesce(presented_at, consumed_at)) — بشرط present_count=0 عشان idempotent.
--     الـ٦٤٢ الواسعة مرفوضة: أغلبها pulse_restart/ceo/idle_escalate استهلاك كرون مش عرض للينة.
-- (٣) v_os_attempt_capped: البنود اللي وقفت عن النداء بسبب سقف المحاولات تفضل ظاهرة.
--     ملاحظة: اسم v_os_hidden_queue محجوز لـview موجود بالفعل (البنود اللي كل نداءاتها مقفولة وبلا رد)،
--     فده اسم تاني عشان مفيش تعارض في الأسماء.

create table if not exists public.os_signals_presented_bak_20270102_06 as
select id, source, from_ref, present_count, presented_at, consumed_at, now() as taken_at
  from public.os_channel_signals
 where coalesce(present_count,0) = 0 and consumed_at is not null
   and id in (select distinct (jsonb_array_elements_text(w.changed->'ids'))::uuid
                from public.os_write_log w
               where w.screen = 'lane inbox' and w.changed ? 'ids');

-- ===== ١) الدالة =====
CREATE OR REPLACE FUNCTION public.os_call_open_items(p_limit integer DEFAULT 20, p_dry boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  r record;
  v_id uuid;
  v_msg uuid;
  v_chan uuid;
  v_due timestamptz;
  v_n int := 0;
  v_nolane int := 0;
  v_blocked int := 0;
  v_blocked_cap constant int := 10;
  v_lane text;
  v_owner text;
  v_skipped jsonb := '[]'::jsonb;
  v_lane_open int;
  v_target text;
  v_no_exec int := 0;
  v_noreach int := 0;
  v_noreach_list jsonb := '[]'::jsonb;
  v_overflow jsonb := '{}'::jsonb;
  v_cap constant int := 5;
  v_of_lane text;
  v_of_list jsonb;
  v_of_n int;
  v_of_ids text;
  v_overflow_esc jsonb := '{}'::jsonb;
  v_cool int := 0;
  v_transfers jsonb := '[]'::jsonb;
begin
  perform set_config('os.actor_name','cron:os_call_open_items',true);
  perform pg_advisory_xact_lock(918273645);  /* (سند 2026-12-11 06:30) قفل واحد للمولّد والدايجست */


  for r in
    select i.identifier, i.assignee_ref, i.lane_ref, i.due_date,
           i.evidence_check_kind,
           coalesce(nullif(i.priority_value,0),9) pr
      from public.pgos_issues i
     where nullif(btrim(coalesce(i.assignee_ref,'')),'') is not null
       and coalesce(i.status_type,'') not in ('completed','canceled','candidate')
       -- 2026-12-23 (أمر سند 18:39): ممنوع فتح نداء جديد لو البند استهلك محاولتين بلا رد ولا دليل.
       and (select count(*) from public.os_item_calls c2
             where c2.issue_identifier = i.identifier
               and c2.answered_at is null and c2.evidence_ref is null
               /* 2026-12-31: السقف دورة ٧٢ ساعة، مش عمر البند كله. */
               and c2.created_at > now() - interval '72 hours'
               /* 2027-01-02 (أمر main ١٢:٠١م): السقف بيعد النداءات اللي **اتعرضت** فعلًا بس.
                  الـ٨٣ نداء اللي استهلكوا سقف ٤١ بند كانوا بلا signal وبلا عرض — القاعدة كانت
                  بتسكّت بنود على نداءات الجسر رماها. presented_at على إشارة from_ref='call:<id>'. */
               and exists (select 1 from public.os_channel_signals s2
                            where s2.from_ref = 'call:'||c2.id::text
                              /* 2027-01-02 (أمر main ٤:٤٤م): الحقيقة هي «الإشارة وصلت للينة».
                                 المسار القديم سجّلها في consumed_at والجديد في presented_at —
                                 الاتنين نفس الحقيقة، وقاعدة بتقرا واحد بس بتسكّت بنود. */
                              and (s2.presented_at is not null or s2.consumed_at is not null))) < 2
       and not exists (
             select 1 from public.os_item_calls c
              where c.issue_identifier = i.identifier and c.closed_at is null)
       -- 2026-12-10 · مالك واحد للفتح: المنتج بيفتح بس للبنود اللي ليها قناة قادرة.
       -- البنود اللي ملهاش قناة ملك os_calls_digest وحده.
       /* 2026-12-24 (سند 12:48م): النداء بيروح للمنفّذ (lane_ref) مش للمالك (assignee_ref). */
       and nullif(btrim(coalesce(i.lane_ref,'')),'') is not null
       and public.os_lane_can_pull(i.lane_ref)
       /* 2027-01-02 (أمر main ٤:٥٨ص): بند عليه بلوكر needs_owner مفتوح = مستني قرار بودي،
          مش محتاج حد ينده عليه. بيخرج من لوب البنود المفتوحة بس.
          لوب البنود المتوقفة (status_type='blocked') زي ما هو — ده مسار مختلف.
          ولما البلوكر يتقفل (resolved_at)، البند يرجع يتنده عليه طبيعي. */
       and not exists (select 1 from public.os_blockers b
                        where b.ref = i.identifier
                          and b.kind in ('needs_owner','needs_sanad')
                          and b.resolved_at is null)
       /* (سند 2026-12-11 06:14) مفيش نداء على بند ميت: مؤرشف/متجمّع/واقف/محجوب.
          كان بيفتح نداء على بند محدش يقدر يشتغل عليه، والنداء يفضل مفتوح للأبد
          ويعدّي في التقارير كأنه شغل مستني. */
       and i.archived_at is null
       and not (i.evidence_checked_at is not null and coalesce(i.evidence_missing,false) = false)
       and not (i.raw_data ? 'consolidated_into')
       and i.status_type <> 'blocked'
       and coalesce(i.lane_status, '') not in ('stalled', 'frozen', 'blocked', 'done')
       /* 2026-12-27 (أمر سند ٧:١٦م): الإقفال لازم يبقى إقفال. بند اتقفل stopped_no_reply
          مايتفتحش عليه نداء جديد إلا لو البند نفسه اتحرك بعده (حالة · مالك · دليل · ميعاد) —
          نفس قاعدة os_calls_overdue_detect بالحرف. قبل كده كان الجوب بيفتح نداء جديد بعد ٤٣ ثانية. */
       and (
         not exists (select 1 from public.os_item_calls cs
                      where cs.issue_identifier = i.identifier
                        and cs.delivery_state = 'stopped_no_reply')
         or exists (select 1 from public.os_write_log w
                     where w.row_ref = i.identifier
                       and w.created_at > (select max(c2.closed_at) from public.os_item_calls c2
                                            where c2.issue_identifier = i.identifier
                                              and c2.delivery_state = 'stopped_no_reply')
                       and (w.changed ? 'status_type' or w.changed ? 'assignee_ref'
                            or w.changed ? 'evidence_hash' or w.changed ? 'evidence_ref'
                            or w.changed ? 'due_date'))
         /* 2026-12-31: إعادة تسليح — بند قافل stopped_no_reply من أكتر من ٧٢ ساعة
            من غير أي حركة عليه بيرجع دورة نداء جديدة بدل ما يفضل صامت للأبد. */
         or (select max(c5.closed_at) from public.os_item_calls c5
              where c5.issue_identifier = i.identifier
                and c5.delivery_state = 'stopped_no_reply') < now() - interval '72 hours'
       )
       /* (سند 2026-12-11 06:27) البوابة اللي كانت مقصورة على «منفّذ بناء» اتشالت:
          النداء حق كل بند مفتوح له مالك، والتوصيل هو اللي يتنظّم مش النداء. */
     order by (i.due_date is null), i.due_date asc,
              coalesce(nullif(i.priority_value,0),9) asc, i.created_at asc
     limit greatest(1, least(coalesce(p_limit,20),50))
  loop
    -- المستحق: تاريخ البند لو في المستقبل، وإلا ساعتين من دلوقتي (ميعاد حقيقي مش ميعاد فات)
    v_due := r.due_date;
    if v_due is null or v_due < now() + interval '2 hours' then
      v_due := now() + interval '2 hours';
    end if;

    /* 2026-12-24 (سند 12:48م): الوجهة = لينة التنفيذ. لو مفيش لينة تنفيذ مختلفة عن المالك،
       مفيش نداء خالص — البند بيتكتب في تقرير نبضة، مش بيتنده على المالك على نفسه. */
    /* 2027-01-01 (أمر main ١٠ص): النداء يروح **مالك البند** (assignee_ref) مش منفّذه.
       كان lane_ref — يعني بند مالكه رفعت بيتنده على سند، وبند مالكه بودي بيتنده على بوس. */
    v_target := nullif(btrim(coalesce(r.assignee_ref,'')),'');
    /* 2027-01-01 (أمر main): تحويل مسجّل للينة اللي بتُقرا (الاستوديو → انستنكت) */
    if v_target is not null and public.os_lane_route(v_target) is distinct from v_target then
      v_transfers := v_transfers || jsonb_build_object('issue', r.identifier, 'owner', v_target, 'routed_to', public.os_lane_route(v_target));
      v_target := public.os_lane_route(v_target);
    end if;
    if v_target is not null
       and nullif(btrim(coalesce(r.lane_ref,'')),'') is not null
       and public.os_lane_norm(r.lane_ref) <> public.os_lane_norm(v_target) then
      v_transfers := v_transfers || jsonb_build_object('issue', r.identifier, 'owner', v_target, 'was_lane_ref', r.lane_ref);
    end if;
    /* 2026-12-26 (تصحيح سند 6:43 م): المنفّذ = المالك مش عيب. النداء يطلع لو lane_ref موجود
       وقابل للنداء، حتى لو هو نفسه المالك. الغلط كان الرجوع للمالك لما lane_ref فاضي. */
    if v_target is null then
      v_no_exec := v_no_exec + 1;
      continue;
    end if;

    /* 2026-12-26 (أمر سند 3:52 م): بوابة اللينة — لينة ورقية/موقوفة/بلا alert = صفر صف نداء.
       قبل كده كان بيتكتب صف undeliverable/pullable على لينة ورقية، والعداد يقول «اتنادى». */
    if not public.os_lane_callable(v_target) then
      v_noreach := v_noreach + 1;
      v_noreach_list := v_noreach_list || jsonb_build_object('issue', r.identifier, 'lane', v_target, 'reason','no_reachable_lane');
      continue;
    end if;

    -- قناة قادرة على إرسال تليجرام فعلاً، قبل تسجيل أي حاجة
    select lc.channel_id into v_chan
      from public.os_lane_channel lc
      join public.os_channels ch on ch.id = lc.channel_id
     where coalesce(public.os_lane_resolve(lc.lane), lc.lane)
           = coalesce(public.os_lane_resolve(v_target), v_target)
       and lc.active
       and nullif(btrim(coalesce(ch.tg_chat_id,'')),'') is not null
     limit 1;

    if p_dry then
      v_n := v_n + 1;
      if v_chan is null then v_nolane := v_nolane + 1; end if;
      continue;
    end if;

    /* (سند 2026-12-11 06:26) مفيش قناة = النداء بيتسجل بردو، بحالة undeliverable وسبب مكتوب.
       قبل كده كان بيعدّي في صمت: البند مؤهل للأبد ومحدش بيتنده عليه. */
    if v_chan is null then
      v_nolane := v_nolane + 1;
      v_skipped := v_skipped || to_jsonb(r.identifier);
    end if;

    /* 2026-12-31 (أمر main ٨:٥٣م): ميزانية الرسايل لكل لينة في الساعة (نداءات + أسئلة فكّ) = ٦.
       السقف ده فوق سقف النداءات المفتوحة، عشان أسئلة الفكّ ما تاخدش من غير حساب. */
    if public.os_lane_msg_hour(v_target) >= 6 then
      v_overflow := jsonb_set(v_overflow,
        array[coalesce(v_target,'(بلا لينة)')],
        coalesce(v_overflow->coalesce(v_target,'(بلا لينة)'), '[]'::jsonb) || to_jsonb(r.identifier));
      continue;
    end if;

    /* (سند 2026-12-21) سقف ٥ نداءات مفتوحة للينة الواحدة — الزيادة بتتجمع بالمعرّفات في ملاحظة آخر نداء */
    select count(*) into v_lane_open
      from public.os_item_calls c
     where c.closed_at is null
       and coalesce(public.os_lane_resolve(c.lane), c.lane)
           = coalesce(public.os_lane_resolve(v_target), v_target);
    if v_lane_open >= v_cap then
      v_overflow := jsonb_set(v_overflow,
        array[coalesce(v_target,'(بلا لينة)')],
        coalesce(v_overflow->coalesce(v_target,'(بلا لينة)'), '[]'::jsonb) || to_jsonb(r.identifier));
      continue;
    end if;

    /* no_call_without_change (سند 2026-12-21 19:54): نفس شرط الست ساعات اللي في os_calls_sweep.
       مفيش نداء جديد على نفس البند من غير تغيير في البند أو مهلة ٦ ساعات. */
    declare
      v_last_call timestamptz;
      v_item_upd timestamptz;
    begin
      select max(c3.created_at) into v_last_call from public.os_item_calls c3 where c3.issue_identifier = r.identifier;
      select i2.updated_at into v_item_upd from public.pgos_issues i2 where i2.identifier = r.identifier;
      if v_last_call is not null
         and now() - v_last_call < interval '6 hours'
         and (v_item_upd is null or v_item_upd <= v_last_call) then
        v_cool := v_cool + 1;
        continue;
      end if;
    end;

    v_id := null;
    insert into public.os_item_calls(
      issue_identifier, lane, owner_ref, call_kind, attempt_no, due_at,
      evidence_required, note, created_by, delivery_state, delivery_reason)
    values (
      r.identifier, v_target,
      (select lc.owner_ref from public.os_lane_channel lc
        where coalesce(public.os_lane_resolve(lc.lane), lc.lane)
              = coalesce(public.os_lane_resolve(v_target), v_target)
          and lc.active limit 1),
      'new', 1, v_due, true,
      case when v_chan is null then 'نداء غير مسلّم — اللين بلا قناة تليجرام'
           else 'نداء أول — البند المفتوح وله مالك' end,
      'os_call_open_items',
      /* 2026-12-11 (سند 06:46): النداء بيتسجل queued، وبيبقى sent بس لما صف الرسالة يتكتب فعلًا. */
      case when v_chan is null and public.os_lane_has_surface(v_target) then 'pullable'
           when v_chan is null then 'undeliverable' else 'queued' end,
      case when v_chan is null and public.os_lane_has_surface(v_target) then 'pull_only:'||coalesce(v_target,'')
           when v_chan is null then 'no_lane_surface:'||coalesce(v_target,'') else null end)
    on conflict (issue_identifier) where closed_at is null do nothing
    returning id into v_id;
    -- نداء تاني اتحط في نفس اللحظة: مفيش صف جديد ومفيش رسالة (بدل 23505)
    if v_id is null then
      continue;
    end if;

    /* (سند 2026-12-11 06:26) sent_at يتكتب بس لما message_id يتوجد — قبل كده كان بيكدب. */
    if v_chan is not null then
      insert into public.os_channel_messages(channel_id, author_name, body, source_ref)
      /* 2026-12-31 (أمر main ٨:٢٣م): اسم النداء منفصل عن الدايجست عشان يبان الفرق في القناة. */
      values (v_chan, 'اوس — نداء',
        /* 2026-12-31 (أمر main ٨:٥٠م): البند اللي مالوش دليل معرّف (evidence_check_kind=none)
           مايتطالبش بدليل — النداء بيطلب حالة البند بس. */
        left('نداء: '||r.identifier||' — مستحق '||
             to_char(v_due at time zone 'Africa/Cairo','YYYY-MM-DD HH24:MI')||
             ' القاهرة.'||case when coalesce(r.evidence_check_kind,'none') = 'none'
                               then ' رد بحالة البند.'
                               else ' الرد لازم يكون بدليل على البند.' end, 300),
        'call:'||v_id::text)
      returning id into v_msg;
      /* (2026-12-18) القيد os_item_calls_sent_needs_tg بيمنع 'sent' قبل وجود tg_message_id:
         الرسالة تتسجل outbox لحد ما الجسر يبعتها ويكتب الـtg id. قبل كده كانت الدالة
         بترمي check violation على أي دورة فيها شغل، فالمولّد كان فاشل من 13 ديسمبر. */
      update public.os_item_calls set message_id = v_msg, sent_at = null, delivery_state = 'outbox', dispatched_at = now() where id = v_id;
    end if;

    v_n := v_n + 1;
  end loop;

  /* (2026-12-18) البند المتوقف مش بند ميت: البنود blocked ليها نداء برضه،
     بشرطين: عدّى عليها أكتر من 24 ساعة في الحالة دي، وبحد أقصى 10 نداءات في الدورة.
     الوجهة: مالك البند، ولو مفيش مالك → منسّق التشغيل. التسليم نفسه بيسيبه لـ os_call_dispatch. */
  for r in
    select i.identifier,
           i.lane_ref,
           nullif(btrim(coalesce(i.assignee_ref,'')),'') as owner_lane,
           i.due_date,
           coalesce(i.moved_at, i.updated_at, i.created_at) as blocked_since
      from public.pgos_issues i
     where (i.status_type = 'blocked' or coalesce(i.lane_status,'') = 'blocked')
       and coalesce(i.status_type,'') not in ('completed','canceled','candidate')
       and coalesce(i.lane_status,'') not in ('stalled','frozen','done')
       and i.archived_at is null
       and not (i.evidence_checked_at is not null and coalesce(i.evidence_missing,false) = false)
       and not (i.raw_data ? 'consolidated_into')
       and not exists (select 1 from public.os_item_calls c
                        where c.issue_identifier = i.identifier and c.closed_at is null)
       and coalesce(i.moved_at, i.updated_at, i.created_at) < now() - interval '24 hours'
       /* 2026-12-24 (أمر سند 10:45): نفس سقف اللوب الأول بيتحسب على البند عبر كل صفوفه.
          قبل كده كان السقف في اللوب الأول بس، فلوب المتوقفة كان بيفتح نداء جديد كل 24 ساعة
          على بند عمره ما اترد عليه — OS-162 عندها ١٥ صف وOS-168 عندها ١٠. */
       and (select count(*) from public.os_item_calls c2
             where c2.issue_identifier = i.identifier
               and c2.answered_at is null and c2.evidence_ref is null
               /* 2026-12-31: السقف دورة ٧٢ ساعة، مش عمر البند كله. */
               and c2.created_at > now() - interval '72 hours'
               /* 2027-01-02 (أمر main ١٢:٠١م): السقف بيعد النداءات اللي **اتعرضت** فعلًا بس.
                  الـ٨٣ نداء اللي استهلكوا سقف ٤١ بند كانوا بلا signal وبلا عرض — القاعدة كانت
                  بتسكّت بنود على نداءات الجسر رماها. presented_at على إشارة from_ref='call:<id>'. */
               and exists (select 1 from public.os_channel_signals s2
                            where s2.from_ref = 'call:'||c2.id::text
                              /* 2027-01-02 (أمر main ٤:٤٤م): الحقيقة هي «الإشارة وصلت للينة».
                                 المسار القديم سجّلها في consumed_at والجديد في presented_at —
                                 الاتنين نفس الحقيقة، وقاعدة بتقرا واحد بس بتسكّت بنود. */
                              and (s2.presented_at is not null or s2.consumed_at is not null))) < 2
       and (nullif(btrim(coalesce(i.assignee_ref,'')),'') is null
            or public.os_lane_can_pull(i.assignee_ref))
       /* 2026-12-31 (أمر main ٨:٢٠م): البند المتوقف مايتندهش على مالكه. يتنده على اللي بيفكّه
          بس: سجل مفتوح في os_blockers بـ unblocker مختلف عن المالك وقابل للنداء. لو مفيش
          حد بيفكّه، البند محتاج مراجعة مش نداء — ومكانه الدايجست والتقارير. */
       and exists (select 1 from public.os_blockers b
                    where b.ref = i.identifier
                      and b.resolved_at is null
                      and nullif(btrim(coalesce(b.unblocker,'')),'') is not null
                      and public.os_lane_norm(b.unblocker) <> public.os_lane_norm(coalesce(i.assignee_ref,''))
                      and (public.os_lane_callable(b.unblocker) or public.os_lane_can_pull(b.unblocker)))
       /* 2026-12-27 (أمر سند ٧:١٦م): الإقفال لازم يبقى إقفال. بند اتقفل stopped_no_reply
          مايتفتحش عليه نداء جديد إلا لو البند نفسه اتحرك بعده (حالة · مالك · دليل · ميعاد) —
          نفس قاعدة os_calls_overdue_detect بالحرف. قبل كده كان الجوب بيفتح نداء جديد بعد ٤٣ ثانية. */
       and (
         not exists (select 1 from public.os_item_calls cs
                      where cs.issue_identifier = i.identifier
                        and cs.delivery_state = 'stopped_no_reply')
         or exists (select 1 from public.os_write_log w
                     where w.row_ref = i.identifier
                       and w.created_at > (select max(c2.closed_at) from public.os_item_calls c2
                                            where c2.issue_identifier = i.identifier
                                              and c2.delivery_state = 'stopped_no_reply')
                       and (w.changed ? 'status_type' or w.changed ? 'assignee_ref'
                            or w.changed ? 'evidence_hash' or w.changed ? 'evidence_ref'
                            or w.changed ? 'due_date'))
         /* 2026-12-31: إعادة تسليح — بند قافل stopped_no_reply من أكتر من ٧٢ ساعة
            من غير أي حركة عليه بيرجع دورة نداء جديدة بدل ما يفضل صامت للأبد. */
         or (select max(c5.closed_at) from public.os_item_calls c5
              where c5.issue_identifier = i.identifier
                and c5.delivery_state = 'stopped_no_reply') < now() - interval '72 hours'
       )
     order by coalesce(i.priority_value,0), coalesce(i.moved_at, i.updated_at, i.created_at)
     /* 2026-12-31: ميزانية الدورة واحدة — اللوب التاني مايتعداش الباقي من p_limit. */
     limit greatest(0, least(v_blocked_cap, coalesce(p_limit,20) - v_n))
  loop
    /* 2026-12-26 (أمر سند 3:52 م): النداء بيروح للمنفّذ (lane_ref) مش للمالك.
       كان: coalesce(owner_lane,'منسّق التشغيل') — يعني نداء على حد مش هيعمل حاجة. */
    /* 2026-12-31 (أمر main): وجهة نداء البند المتوقف = اللي بيفكّه، مش منفّذ البند. */
    select nullif(btrim(coalesce(b.unblocker,'')),'') into v_lane
      from public.os_blockers b
     where b.ref = r.identifier and b.resolved_at is null
       and nullif(btrim(coalesce(b.unblocker,'')),'') is not null
       and public.os_lane_norm(b.unblocker) <> public.os_lane_norm(coalesce(r.owner_lane,''))
     order by b.created_at desc limit 1;
    if v_lane is null then
      v_no_exec := v_no_exec + 1;
      continue;
    end if;
    if not public.os_lane_callable(v_lane) and not public.os_lane_can_pull(v_lane) then
      v_no_exec := v_no_exec + 1;
      continue;
    end if;
    select lc.owner_ref into v_owner
      from public.os_lane_channel lc
     where coalesce(public.os_lane_resolve(lc.lane), lc.lane) = coalesce(public.os_lane_resolve(v_lane), v_lane)
     limit 1;
    v_owner := coalesce(v_owner, case when r.owner_lane is null then 'ops' else null end);

    v_due := r.due_date;
    if v_due is null or v_due < now() + interval '2 hours' then
      v_due := now() + interval '2 hours';
    end if;

    if p_dry then
      v_blocked := v_blocked + 1;
      continue;
    end if;

    /* (سند 2026-12-21) نفس سقف الخمسة على دورة التصعيد — والتصعيد أولى بالتجميع لأنه الأخطر */
    select count(*) into v_lane_open
      from public.os_item_calls c
     where c.closed_at is null
       and coalesce(public.os_lane_resolve(c.lane), c.lane)
           = coalesce(public.os_lane_resolve(v_lane), v_lane);
    if v_lane_open >= v_cap then
      v_overflow_esc := jsonb_set(v_overflow_esc,
        array[coalesce(v_lane,'(بلا لينة)')],
        coalesce(v_overflow_esc->coalesce(v_lane,'(بلا لينة)'), '[]'::jsonb) || to_jsonb(r.identifier));
      continue;
    end if;

    /* no_call_without_change (سند 2026-12-21 19:54): نفس شرط الست ساعات اللي في os_calls_sweep.
       مفيش نداء جديد على نفس البند من غير تغيير في البند أو مهلة ٦ ساعات. */
    declare
      v_last_call timestamptz;
      v_item_upd timestamptz;
    begin
      select max(c3.created_at) into v_last_call from public.os_item_calls c3 where c3.issue_identifier = r.identifier;
      select i2.updated_at into v_item_upd from public.pgos_issues i2 where i2.identifier = r.identifier;
      if v_last_call is not null
         and now() - v_last_call < interval '6 hours'
         and (v_item_upd is null or v_item_upd <= v_last_call) then
        v_cool := v_cool + 1;
        continue;
      end if;
    end;

    v_id := null;
    insert into public.os_item_calls(
      issue_identifier, lane, owner_ref, call_kind, attempt_no, due_at,
      evidence_required, note, created_by, delivery_state, delivery_reason)
    values (
      r.identifier, v_lane, v_owner, 'new', 1, v_due, true,
      'نداء بند متوقف من أكتر من 24 ساعة — متوجّه لمنفّذ البند مش لمالكه',
      'os_call_open_items', 'queued', 'blocked_24h')
    on conflict (issue_identifier) where closed_at is null do nothing
    returning id into v_id;
    if v_id is null then
      continue;
    end if;
    v_blocked := v_blocked + 1;
  end loop;

  /* (سند 2026-12-21) الزيادة فوق السقف: المعرّفات بتتكتب في ملاحظة آخر نداء مفتوح للينة — أول ١٠ + العدد الباقي،
     والقايمة الكاملة بتتسجل في os_write_log.changed->'overflow' في نفس الدورة. */
  for v_of_lane, v_of_list in
    select key, value from jsonb_each(v_overflow)
  loop
    v_of_n := jsonb_array_length(v_of_list);
    select string_agg(x, ', ') into v_of_ids
      from (select jsonb_array_elements_text(v_of_list) as x limit 10) s;
    update public.os_item_calls c
       /* 2026-12-31 (أمر main): الجزء المجمّع بيتستبدل مش يتلزق — قبل كده كان بيتكرر ٤ مرات. */
       set note = left(split_part(coalesce(c.note,''), ' | +', 1)
             || ' | +' || v_of_n || ' بند مستحق مجمّع: ' || coalesce(v_of_ids,'')
             || case when v_of_n > 10 then ' و' || (v_of_n - 10) || ' كمان' else '' end
             || ' (القايمة الكاملة: os_write_log.changed->''overflow'' آخر دورة)', 900)
     where c.id = (select c2.id from public.os_item_calls c2
                    where c2.closed_at is null
                      and coalesce(public.os_lane_resolve(c2.lane), c2.lane)
                          = coalesce(public.os_lane_resolve(v_of_lane), v_of_lane)
                    order by c2.created_at desc limit 1);
  end loop;

  /* (سند 2026-12-21) تجميع التصعيد فوق السقف — العدد + مفاتيح البنود، والقايمة الكاملة في os_write_log.changed->'overflow_esc' */
  for v_of_lane, v_of_list in
    select key, value from jsonb_each(v_overflow_esc)
  loop
    v_of_n := jsonb_array_length(v_of_list);
    select string_agg(x, ', ') into v_of_ids
      from (select jsonb_array_elements_text(v_of_list) as x limit 10) s;
    update public.os_item_calls c
       set note = left(split_part(coalesce(c.note,''), ' | +', 1)
             || ' | +' || v_of_n || ' بند متوقف مجمّع (تصعيد): ' || coalesce(v_of_ids,'')
             || case when v_of_n > 10 then ' و' || (v_of_n - 10) || ' كمان' else '' end
             || ' (القايمة الكاملة: os_write_log.changed->''overflow_esc'' آخر دورة)', 900)
     where c.id = (select c2.id from public.os_item_calls c2
                    where c2.closed_at is null
                      and coalesce(public.os_lane_resolve(c2.lane), c2.lane)
                          = coalesce(public.os_lane_resolve(v_of_lane), v_of_lane)
                    order by c2.created_at desc limit 1);
  end loop;

  insert into public.os_write_log(id,tbl,row_id,row_ref,action,actor_name,screen,changed)
  values (gen_random_uuid(),'os_item_calls',null,'os_call_open_items','insert',
          'cron:os_call_open_items','os_call_open_items',
          jsonb_build_object('calls',v_n,'no_lane_channel',v_nolane,'blocked_calls',v_blocked,'overflow',v_overflow,'overflow_esc',v_overflow_esc,'dry',p_dry,'skipped_unsent',v_skipped,'cooldown_skipped',v_cool,'no_exec_lane',v_no_exec,'no_reachable_lane',v_noreach,'no_reachable_lane_detail',v_noreach_list));

  return jsonb_build_object('ok',true,'calls',v_n,'no_lane_channel',v_nolane,'blocked_calls',v_blocked,'overflow',v_overflow,'overflow_esc',v_overflow_esc,'dry',p_dry,'skipped_unsent',v_skipped,'cooldown_skipped',v_cool,'no_exec_lane',v_no_exec,'no_reachable_lane',v_noreach,'no_reachable_lane_detail',v_noreach_list);
end $function$;

-- ===== ٢) الـbackfill =====
with acked as (
  select distinct (jsonb_array_elements_text(w.changed->'ids'))::uuid as id
    from public.os_write_log w
   where w.screen = 'lane inbox' and w.changed ? 'ids'
)
update public.os_channel_signals s
   set present_count = 1,
       presented_at  = coalesce(s.presented_at, s.consumed_at)
  from acked a
 where s.id = a.id
   and coalesce(s.present_count,0) = 0;

-- ===== ٣) الطابور المخفي يفضل ظاهر =====
create or replace view public.v_os_attempt_capped as
select i.identifier,
       public.os_lane_resolve(i.assignee_ref) as lane,
       i.status_type,
       i.due_date,
       (select count(*) from public.os_item_calls c
         where c.issue_identifier = i.identifier
           and c.answered_at is null and c.evidence_ref is null
           and c.created_at > now() - interval '72 hours'
           and exists (select 1 from public.os_channel_signals s
                        where s.from_ref = 'call:'||c.id::text
                          and (s.presented_at is not null or s.consumed_at is not null))) as attempts_72h,
       (select max(c.created_at) from public.os_item_calls c where c.issue_identifier = i.identifier) as last_call_at,
       case when i.title ~* 'بودي|اعتماد' then 'مستني قرار بودي'
            when i.title ~* 'زين|رندر'  then 'مستني تبعية'
            else 'مستني فكّ' end as waiting_on,
       left(i.title, 80) as title
  from public.pgos_issues i
 where coalesce(i.status_type,'') not in ('completed','canceled')
   and i.archived_at is null
   and (select count(*) from public.os_item_calls c
         where c.issue_identifier = i.identifier
           and c.answered_at is null and c.evidence_ref is null
           and c.created_at > now() - interval '72 hours'
           and exists (select 1 from public.os_channel_signals s
                        where s.from_ref = 'call:'||c.id::text
                          and (s.presented_at is not null or s.consumed_at is not null))) >= 2;

comment on view public.v_os_attempt_capped is
 'بنود مفتوحة وقفت عن استقبال نداءات لأنها استهلكت سقف المحاولتين بإشارة وصلت للينة (presented_at أو consumed_at). '
 'ظاهرة هنا بدل ما تختفي من الطابور.';
