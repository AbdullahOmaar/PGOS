-- 0102_open_not_silent.sql
-- (اترقّم 0013 وقت التطبيق ١٢:٠٦م، واتغيّر لـ0102 في ١:١١م. صفوف os_write_log للفك اتكتبت بـscreen='os_migration_0013' — مسيبة زي ما هي عشان تطابق اللي في القاعدة.)
-- 2027-01-02 · أمر main ١٢:٠١م — «صفر نداء كان سكوت مش نظافة»
-- (١) سقف المحاولتين يعد النداءات اللي اتعرضت فعلًا (presented_at) بس
-- (٢) رفض التجميع في بند canceled/archived + فك الـ٨ بنود المتجمّعة في OS-165 الملغي
-- (٣) تصحيح تعريفات «المفتوح» اللي كانت بتعدّ الملغي مفتوح
-- الملف ده مافيهوش begin/commit — بيتطبق جوّه معاملة واحدة.

-- ===== ٠) نسخ احتياطية =====
create table if not exists public.os_call_open_items_bak_20270102_02 as
select p.oid::text as fn_oid, pg_get_functiondef(p.oid) as def
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
 where n.nspname='public' and p.proname='os_call_open_items';

create table if not exists public.os_metric_commands_bak_20270102_02 as
select p.oid::text as fn_oid, pg_get_functiondef(p.oid) as def
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
 where n.nspname='public' and p.proname='os_metric_commands';

create table if not exists public.os_work_report_bak_20270102_02 as
select p.oid::text as fn_oid, pg_get_functiondef(p.oid) as def
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
 where n.nspname='public' and p.proname='os_work_report';

create table if not exists public.v_os_calls_stale_pickup_bak_20270102_02 as
select view_definition from information_schema.views where table_name='v_os_calls_stale_pickup';

create table if not exists public.pgos_issues_consolidated_bak_20270102_02 as
select i.* from public.pgos_issues i
 where i.identifier in ('3A-396','3A-397','3A-399','3A-400','3A-404','3A-406','OS-8','OS-9')
   and coalesce(i.raw_data,'{}'::jsonb) ? 'consolidated_into';

-- ===== ١) المولّد: المحاولة = نداء اتعرض =====
CREATE OR REPLACE FUNCTION public.os_call_open_items(p_limit integer DEFAULT 20, p_dry boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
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
                              and s2.presented_at is not null)) < 2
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
                              and s2.presented_at is not null)) < 2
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

-- ===== ٢) حارس: ممنوع التجميع في بند ملغي أو مؤرشف =====
create or replace function public.os_issue_reject_consolidation_into_dead()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $fn$
declare
  v_target text;
  v_st text;
  v_arch timestamptz;
begin
  if not (coalesce(new.raw_data,'{}'::jsonb) ? 'consolidated_into') then
    return new;
  end if;
  v_target := nullif(btrim(coalesce(new.raw_data->>'consolidated_into','')),'');
  if v_target is null then
    return new;
  end if;
  -- التجميع اللي مش بيتغيّر في التحديث ده مش شغلنا (بنود قديمة متجمّعة في بند شغّال)
  if tg_op = 'UPDATE'
     and (coalesce(old.raw_data,'{}'::jsonb)->>'consolidated_into') is not distinct from v_target then
    return new;
  end if;

  select i.status_type, i.archived_at into v_st, v_arch
    from public.pgos_issues i where i.identifier = v_target;

  if not found then
    raise exception 'consolidation_target_missing: البند «%» بيتجمّع في «%» وهو مش موجود — الشغل كده بيضيع',
      new.identifier, v_target using errcode='23514';
  end if;
  if coalesce(v_st,'') = 'canceled' then
    raise exception 'consolidation_into_canceled: البند «%» بيتجمّع في «%» وهو ملغي — التجميع في بند ميت بيضيّع الشغل',
      new.identifier, v_target using errcode='23514';
  end if;
  if v_arch is not null then
    raise exception 'consolidation_into_archived: البند «%» بيتجمّع في «%» وهو مؤرشف — التجميع في بند ميت بيضيّع الشغل',
      new.identifier, v_target using errcode='23514';
  end if;
  return new;
end $fn$;

drop trigger if exists trg_zzz_reject_consolidation_into_dead on public.pgos_issues;
create trigger trg_zzz_reject_consolidation_into_dead
  before insert or update on public.pgos_issues
  for each row execute function public.os_issue_reject_consolidation_into_dead();

-- ===== ٢ب) فك الـ٨ بنود المتجمّعة في OS-165 (اتلغى evidence_missing) =====
do $blk$
declare
  v record;
  v_before jsonb;
  v_n int := 0;
begin
  perform set_config('os.actor_name','سند',true);
  perform set_config('os.actor_kind','agent',true);
  perform set_config('os.agent_ref','agent:سند',true);
  perform set_config('os.unmerge_move','on',true);
  for v in
    select i.id, i.identifier, i.assignee_ref, i.raw_data->'consolidated_into' as tgt
      from public.pgos_issues i
     where i.identifier in ('3A-396','3A-397','3A-399','3A-400','3A-404','3A-406','OS-8','OS-9')
       and coalesce(i.raw_data,'{}'::jsonb) ? 'consolidated_into'
  loop
    v_before := v.tgt;
    update public.pgos_issues
       set raw_data = coalesce(raw_data,'{}'::jsonb) - 'consolidated_into'
     where id = v.id;

    insert into public.os_write_log(tbl, row_id, row_ref, action, actor_name, screen, changed)
    values ('pgos_issues', v.id::text, v.identifier, 'update', 'سند', 'os_migration_0013',
            jsonb_build_object('consolidated_into_before', v_before,
                               'consolidated_into_after', null,
                               'reason','البند الحاضن OS-165 اتلغى evidence_missing — البند رجع مستقل'));
    v_n := v_n + 1;
  end loop;
  perform set_config('os.unmerge_move','off',true);
  raise notice '0013: un-consolidated %', v_n;
end $blk$;

-- ===== ٣) تعريفات «المفتوح» =====
CREATE OR REPLACE FUNCTION public.os_metric_commands()
 RETURNS TABLE(name text, description text, command text)
 LANGUAGE sql
 STABLE
AS $function$
  values
    ('closed_with_evidence_yesterday', 'بنود اتقفلت بدليل امبارح (توقيت القاهرة)',
     'select count(*) from v_os_closed_evidence where day = (now() at time zone ''Africa/Cairo'')::date - 1'),
    ('closed_with_evidence_today', 'بنود اتقفلت بدليل النهاردة (توقيت القاهرة)',
     'select count(*) from v_os_closed_evidence where day = (now() at time zone ''Africa/Cairo'')::date'),
    ('closed_all', 'إجمالي البنود المقفولة (غير المؤرشفة)',
     'select count(*) from pgos_issues where archived_at is null and status_type = ''completed'''),
    ('closed_live', 'المقفولة اللي دليلها لسه حي',
     'select count(*) from pgos_issues where archived_at is null and status_type = ''completed'' and public.os_evidence_is_live(evidence_url)'),
    ('opened_yesterday', 'بنود اتفتحت امبارح من اوس',
     'select count(*) from pgos_issues where origin = ''os'' and created_at at time zone ''Africa/Cairo'' >= (now() at time zone ''Africa/Cairo'')::date - 1 and created_at at time zone ''Africa/Cairo'' < (now() at time zone ''Africa/Cairo'')::date'),
    ('gaps_closed_24h', 'فجوات اتقفلت في ٢٤ ساعة',
     'select count(*) from os_write_log where row_ref like ''gap closed:%'' and created_at > now() - interval ''24 hours'''),
    ('moved_24h', 'بنود اتحركت فعليًا في ٢٤ ساعة (كتابة على الصف بفاعل معروف)',
     'select count(distinct w.row_id) from os_write_log w join pgos_issues i on i.id::text = w.row_id where w.tbl = ''pgos_issues'' and w.created_at > now() - interval ''24 hours'' and coalesce(w.actor_name,'''') not in ('''',''anonymous'',''غير معروف'') and coalesce(w.actor_name,'''') not like ''trigger:%'' and coalesce(w.screen,'''') not in (''pre-gate'',''owner_url_clear'',''project_move'',''cancel_rollback'',''lane_ref_backfill'',''assign-38-no-owner'',''os:dispatch_rehome'') and coalesce(w.screen,'''') not like ''d1xx%'' and coalesce(w.screen,'''') <> ''os:stale_mark'' and coalesce(w.actor_name,'''') <> ''cron:os_stale_mark'''),
    ('moved_5h', 'بنود اتحركت فعليًا في ٥ ساعات',
     'select count(distinct w.row_id) from os_write_log w join pgos_issues i on i.id::text = w.row_id where w.tbl = ''pgos_issues'' and w.created_at > now() - interval ''5 hours'' and coalesce(w.actor_name,'''') not in ('''',''anonymous'',''غير معروف'') and coalesce(w.actor_name,'''') not like ''trigger:%'' and coalesce(w.screen,'''') not in (''pre-gate'',''owner_url_clear'',''project_move'',''cancel_rollback'',''lane_ref_backfill'',''assign-38-no-owner'',''os:dispatch_rehome'') and coalesce(w.screen,'''') not like ''d1xx%'' and coalesce(w.screen,'''') <> ''os:stale_mark'' and coalesce(w.actor_name,'''') <> ''cron:os_stale_mark'''),
    ('closed_with_evidence_5h', 'بنود اتقفلت بدليل في ٥ ساعات',
     'select count(*) from pgos_issues where status_type = ''completed'' and closed_at > now() - interval ''5 hours'' and public.os_evidence_is_live(evidence_url)'),
    ('stuck_over_24h', 'بنود مفتوحة مالها حركة أكتر من ٢٤ ساعة',
     'select count(*) from v_os_issue_movement m where m.is_open and not m.legacy_imported and m.last_movement < now() - interval ''24 hours'''),
    ('lanes_idle_7d', 'لينات مالهاش أي كتابة في ٧ أيام',
     'select count(*) from os_lane_owner lo where coalesce(lo.human,false) = false and lo.stopped_at is null and not exists (select 1 from os_write_log w where w.actor_name = lo.assignee_ref and w.created_at > now() - interval ''7 days'')'),
    ('bulk_sweeps_24h', 'بنود اتلمست في ٢٤ ساعة بسويبة جماعية (مش حركة عمل)',
     'select count(distinct w.row_id) from os_write_log w join pgos_issues i on i.id::text = w.row_id where w.tbl = ''pgos_issues'' and w.created_at > now() - interval ''24 hours'' and (coalesce(w.screen,'''') in (''pre-gate'',''owner_url_clear'',''project_move'',''cancel_rollback'',''lane_ref_backfill'',''assign-38-no-owner'',''os:dispatch_rehome'') or coalesce(w.screen,'''') like ''d1xx%'')'),
    ('moved_24h_old_definition', 'التعريف القديم (سجل النقل لعامل) — محفوظ للمقارنة بس',
     'select count(*) from os_write_log where screen = ''نقل لعامل'' and created_at > now() - interval ''24 hours'''),
    ('moved_all', 'إجمالي صفوف النقل لعامل',
     'select count(*) from os_write_log where screen = ''نقل لعامل'''),
    ('moved_tasks', 'بنود اتعمل عليها نقل لعامل (متميزة)',
     'select count(distinct row_ref) from os_write_log where screen = ''نقل لعامل'''),
    ('open_gaps', 'فجوات مفتوحة محتاجة تنبيه',
     'select count(*) from v_os_gaps where is_alert'),
    ('open_issues', 'بنود مفتوحة غير مؤرشفة',
     'select count(*) from pgos_issues where archived_at is null and status_type not in (''completed'',''canceled'')'),
    ('started_issues', 'بنود قيد التنفيذ',
     'select count(*) from pgos_issues where archived_at is null and status_type = ''started'''),
    ('evidence_today', 'ملخص دليل النهاردة',
     'select to_jsonb(e) from v_os_evidence_today e')
$function$;

CREATE OR REPLACE FUNCTION public.os_work_report(p_hours integer DEFAULT 5)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v jsonb; v_projects jsonb; v_wait text;
begin
  select coalesce(jsonb_agg(jsonb_build_object(
      'project', p.name,
      'phase', coalesce(nullif(p.status_name,''), 'بلا مرحلة'),
      'total', s.total,
      'closed', s.closed,
      'pct', case when (s.total - s.cancelled) > 0 then round(100.0 * s.closed / (s.total - s.cancelled)) else 0 end,
      'total_all', s.total,
      'denominator', s.total - s.cancelled,
      'cancelled', s.cancelled,
      'moved_in_window', s.moved,
      'verdict', case
                   when s.total = 0 then 'مفيش بنود'
                   when s.moved = 0 then 'صفر حركة في النافذة'
                   else 'فيه حركة'
                 end
    ) order by (case when s.moved > 0 then 0 else 1 end), p.name), '[]'::jsonb)
    into v_projects
    from public.pgos_projects p
    join lateral (
      select count(*) total,
             count(*) filter (where i.status_type = 'canceled') cancelled,
             count(*) filter (where i.status_type = 'completed') closed,
             count(*) filter (where exists (
                select 1 from public.os_write_log w
                 where w.tbl = 'pgos_issues' and w.row_id = i.id::text
                   and w.created_at > now() - make_interval(hours => p_hours)
                   and coalesce(w.actor_name,'') not in ('','anonymous','غير معروف')
                   and coalesce(w.actor_name,'') not like 'trigger:%')) moved
        from public.pgos_issues i
       where i.project_id = p.id and i.archived_at is null
    ) s on true
   where coalesce(p.metadata->>'status','') <> 'archived'
     and coalesce(p.status_name,'') not in ('Archived','Backlog');

  select string_agg(x.line, E'\n' order by x.line) into v_wait from (
    select '• ' || coalesce(i.assignee_ref,'بلا مسؤول') || ': ' || i.identifier || ' «' || i.title || '»' as line
      from public.v_os_issue_movement m join public.pgos_issues i on i.id = m.id
     where m.is_open and not m.legacy_imported and i.status_type = 'blocked'
       and public.os_lane_resolve(coalesce(i.assignee_ref,'')) not in ('سند','sanad','سند — إشراف')
     order by m.last_movement limit 5) x;

  v := jsonb_build_object(
    'ok', true,
    'hours', p_hours,
    'window_from', now() - make_interval(hours => p_hours),
    'computed_at', now(),
    /* 2026-12-11 05:29 (سند): تلات أرقام بدل رقم واحد — شغال · خلص مستني نشر · مقفول.
       والمقفول مقسوم: المستورد من لينير مش إقفال جوه اوس، ومايتحسبش مع الإقفالات اللي لينا.
       «بدليل» = evidence_source أو evidence_url أو evidence_ref أو evidence_hash مسجّل،
       أو ربط دليل في os_issue_evidence_link — نفس اللي بوابة الإقفال بتقبله. */
    'progress', (
      select jsonb_build_object(
        'started', count(*) filter (where i.status_type = 'started' and i.archived_at is null),
        'ready_for_deploy', count(*) filter (where i.status_type = 'ready_for_deploy' and i.archived_at is null),
        'completed_total', count(*) filter (where i.status_type = 'completed'),
        'completed_imported_linear', count(*) filter (where i.status_type = 'completed' and i.origin = 'linear'),
        'completed_in_os', count(*) filter (where i.status_type = 'completed' and i.origin is distinct from 'linear'),
        'completed_in_os_with_evidence', count(*) filter (where i.status_type = 'completed' and i.origin is distinct from 'linear'
            and (i.evidence_source is not null
                 or nullif(btrim(coalesce(i.evidence_url,'')),'') is not null
                 or nullif(btrim(coalesce(i.evidence_ref,'')),'') is not null
                 or nullif(btrim(coalesce(i.evidence_hash,'')),'') is not null
                 or exists (select 1 from public.os_issue_evidence_link l where l.issue_id = i.id))),
        'completed_in_os_without_evidence', count(*) filter (where i.status_type = 'completed' and i.origin is distinct from 'linear'
            and not (i.evidence_source is not null
                 or nullif(btrim(coalesce(i.evidence_url,'')),'') is not null
                 or nullif(btrim(coalesce(i.evidence_ref,'')),'') is not null
                 or nullif(btrim(coalesce(i.evidence_hash,'')),'') is not null
                 or exists (select 1 from public.os_issue_evidence_link l where l.issue_id = i.id))),
        'rule', 'دليل = evidence_source أو evidence_url أو evidence_ref أو evidence_hash مسجّل، أو ربط في os_issue_evidence_link'
      ) from public.pgos_issues i
    ),
    'moved', (public.os_metric('moved_5h')->'value'->>'count')::int,
    'moved_24h', (public.os_metric('moved_24h')->'value'->>'count')::int,
    'moved_24h_old_definition', (public.os_metric('moved_24h_old_definition')->'value'->>'count')::int,
    'closed_with_evidence', (public.os_metric('closed_with_evidence_5h')->'value'->>'count')::int,
    'closed_with_evidence_today', (public.os_metric('closed_with_evidence_today')->'value'->>'count')::int,
    'opened', (select count(*) from public.pgos_issues where created_at > now() - make_interval(hours => p_hours)),
    'stuck_over_24h', (public.os_metric('stuck_over_24h')->'value'->>'count')::int,
    'gaps', (public.os_metric('open_gaps')->'value'->>'count')::int,
    'lanes_idle_7d', (public.os_metric('lanes_idle_7d')->'value'->>'count')::int,
    'stalled', (select count(*) from public.pgos_issues i
                 where i.lane_status = 'stalled' and i.archived_at is null
                   and i.status_type not in ('completed','canceled')),
    'stalled_items', coalesce((select jsonb_agg(jsonb_build_object(
          'identifier', i.identifier,
          'assignee', coalesce(i.assignee_ref, 'بلا مسؤول'),
          'title', i.title) order by i.identifier)
        from public.pgos_issues i
       where i.lane_status = 'stalled' and i.archived_at is null
         and i.status_type not in ('completed','canceled')), '[]'::jsonb),
    'projects', v_projects,
    'waiting_on_you', coalesce(v_wait, 'مفيش حاجة واقفة عليك'),
    'known_defect', 'باب باتجاه واحد: الخطة اللي بتبقى blocked_no_media بتخلي السلوت الاجتماعي skipped، ومفيش مسار رجوع أوتوماتيك — os_slot_reopen بيدوية بس.',
    'commands', jsonb_build_object(
      'moved', 'select public.os_metric(''moved_5h'')',
      'stuck', 'select public.os_metric(''stuck_over_24h'')',
      'stalled', 'select count(*) from public.pgos_issues where lane_status = ''stalled'' and archived_at is null',
      'report', 'select public.os_work_report(' || p_hours || ')')
  );
  return v;
end $function$;


create or replace view public.v_os_calls_stale_pickup as  SELECT c.id AS call_id,
    c.issue_identifier,
    c.lane,
    w.created_at AS picked_up_at,
    (now() - w.created_at) AS age,
    i.status_type,
    COALESCE(i.evidence_source, ''::text) AS evidence_source
   FROM ((os_item_calls c
     JOIN LATERAL ( SELECT w2.created_at
           FROM os_write_log w2
          WHERE ((w2.screen = 'os_lane_next_work'::text) AND ((w2.changed ->> 'event'::text) = 'pickup'::text) AND (w2.row_id = (c.id)::text))
          ORDER BY w2.created_at
         LIMIT 1) w ON (true))
     JOIN pgos_issues i ON ((i.identifier = c.issue_identifier)))
  WHERE ((c.closed_at IS NULL) AND (w.created_at < (now() - '48:00:00'::interval)) AND (i.status_type <> ALL (ARRAY['completed'::text, 'blocked'::text, 'canceled'::text])) AND (COALESCE(i.evidence_source, ''::text) = ''::text));
