-- 0006_blocker_gate_and_signal_cleanup.sql
-- 2027-01-02 — أمر main ٤:٥٨ص.
--
-- (أ) تنضيف ٣ إشارات ميتة: نداءاتها اتقفلت escalated يوم ٢ يناير ٠٢:٣٠Z قبل ما تتجاوب،
--     فمستحيل تتجاوب تاني وكانت قاعدة في open_signals وبتعدّ في open_count.
--     الـupdate مقيّد بالـfrom_ref بتاعهم بس، وidempotent (consumed_at is null).
--
-- (ب) os_calls_sweep: نفس إصلاح 0005 على المسارين الباقيين اللي بيقفلوا نداء —
--     dead_issue (set-based) و stopped_no_reply (صف واحد). التلات مسارات بقت تحرق الإشارة.
--
-- (ج) os_call_open_items: تستثني من لوب البنود المفتوحة أي بند عليه بلوكر
--     needs_owner مفتوح (resolved_at is null). السبب المقيس ٢ يناير: كل المرشحين
--     الأربعة كانوا مستنيين قرار بودي، والـsweep كان بيعيد عليهم كل ساعتين للأبد.
--     لوب البنود المتوقفة (status_type='blocked') ما اتلمسش.
--
-- النسخ الاحتياطية (أول تطبيق بيحفظ النسخة اللي قبله):
--   public.os_calls_sweep_bak_20270102b (taken_at, def)
--   public.os_call_open_items_bak_20270102 (taken_at, def)
--
-- التراجع (rollback):
--   select def from public.os_calls_sweep_bak_20270102b order by taken_at asc limit 1;   -- نفّذه
--   select def from public.os_call_open_items_bak_20270102 order by taken_at asc limit 1; -- نفّذه
--   update os_channel_signals set consumed_at = null
--    where from_ref in ('call:87dc9556-bc96-49dd-b142-c73e3fb811cc',
--                       'call:e23195f3-5afc-4373-a51c-93aaf51bd072',
--                       'call:bc1d053b-0f42-4b51-ba32-258256bfc815');

begin;

create table if not exists public.os_calls_sweep_bak_20270102b as
  select now() as taken_at, pg_get_functiondef('public.os_calls_sweep'::regproc) as def;
create table if not exists public.os_call_open_items_bak_20270102 as
  select now() as taken_at, pg_get_functiondef('public.os_call_open_items'::regproc) as def;

-- (أ) تنضيف الإشارات الميتة
update public.os_channel_signals set consumed_at = now()
 where source = 'call' and consumed_at is null and delivered_at is not null
   and from_ref in ('call:87dc9556-bc96-49dd-b142-c73e3fb811cc',
                    'call:e23195f3-5afc-4373-a51c-93aaf51bd072',
                    'call:bc1d053b-0f42-4b51-ba32-258256bfc815');

-- (ب)
CREATE OR REPLACE FUNCTION public.os_calls_sweep(p_dry boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
declare r record; v_new uuid; v_ret int := 0; v_esc int := 0; v_me uuid; v_chan uuid;
        v_unsent int := 0; v_noreach int := 0; v_unreach jsonb := '[]'::jsonb;
        v_stale_pickup int := 0; v_coord uuid; v_ids text; v_pickup_escalated boolean := false;
        v_first timestamptz; v_final int := 0; v_exempt boolean; v_pending int := 0; v_row int := 0;
        v_no_exec int := 0;
begin
  perform set_config('os.actor_name','cron:os_calls_sweep',true);
  select channel_id into v_me from v_os_lane where name = 'سند' limit 1;

  -- تسوية: نداء اتسجل ورسالته مامشيتش على تليجرام = مش مسلّم.
  -- (إصلاح 2026-12-18) كان بيقفل النداء هنا على أمل «يتعاد في اللفة اللي بعدها»، ومفيش حاجة بتعيده:
  -- البند كان بيختفي من المفتوح بإقفال بلا رد وبلا دليل. دلوقتي النداء يرجع الطابور ويتعاد إرساله
  -- في نفس اللفة (os_call_dispatch بيتشغّل بعدنا في نفس الكرون)، والنداء مايتقفلش غير لما ييجي رد أو دليل.
  if not p_dry then
    -- (أ) اللي استنفد سقف الإعادة: يفضل مفتوح ومعلّم «غير قابل للتسليم» بدل ما يتقفل
    update public.os_item_calls c
       set delivery_state = 'undeliverable',
           delivery_reason = 'dispatch_unsent_capped',
           note = coalesce(c.note,'') || ' [redispatch ' || to_char(now() at time zone 'UTC','YYYY-MM-DD HH24:MI') || 'Z: سقف إعادة الإرسال — الرسالة مامشيتش على تليجرام، النداء مفتوح]'
     where c.closed_at is null
       and c.delivery_state = 'outbox'
       and c.answered_at is null
       and c.evidence_ref is null
       and coalesce(c.dispatched_at, c.created_at) < now() - interval '15 minutes'
       and (length(coalesce(c.note,'')) - length(replace(coalesce(c.note,''), '[redispatch ', ''))) / 12 >= 3
       and exists (select 1 from public.os_channel_messages m
                    where m.id = c.message_id and m.tg_message_id is null);

    -- (ب) الباقي: رجوع للطابور وإعادة إرسال في نفس اللفة
    update public.os_item_calls c
       set delivery_state = 'queued',
           delivery_reason = 'redispatch',
           message_id = null,
           dispatched_at = null,
           sent_at = null,
           note = coalesce(c.note,'') || ' [redispatch ' || to_char(now() at time zone 'UTC','YYYY-MM-DD HH24:MI') || 'Z: الرسالة مامشيتش على تليجرام — إعادة جدولة]'
     where c.closed_at is null
       and c.delivery_state = 'outbox'
       and c.answered_at is null
       and c.evidence_ref is null
       and coalesce(c.dispatched_at, c.created_at) < now() - interval '15 minutes'
       and (length(coalesce(c.note,'')) - length(replace(coalesce(c.note,''), '[redispatch ', ''))) / 12 < 3
       and exists (select 1 from public.os_channel_messages m
                    where m.id = c.message_id and m.tg_message_id is null);
    get diagnostics v_unsent = row_count;
  end if;

  -- (سند 2026-12-11 06:14) نداء على بند ميت = شغل مستحيل. يتقفل بسبب مكتوب بدل ما يفضل مفتوح للأبد
  -- ويعدّي في التقارير كأنه شغل مستني. العدّاد v_os_calls_dead_open لازم يفضل صفر.
  if not p_dry then
    -- (سند 2026-12-21 00:34) النداء اللي عمره ما اتسلّم (message_id فاضي) ميتقفلش كإنه خلص:
    -- يفضل مفتوح بحالة delivery_pending، ويتفتح مرة واحدة بس، لحد ما التوصيل يشتغل.
    update public.os_item_calls c
       set delivery_state = 'delivery_pending',
           delivery_reason = 'dead_issue_undelivered',
           note = coalesce(c.note,'') || ' [delivery_pending: ' || v.dead_reason || ' — مفيش message_id، النداء مفتوح @' ||
                  to_char(now() at time zone 'UTC','YYYY-MM-DD HH24:MI') || 'Z]'
      from public.v_os_calls_dead_open v
     where v.id = c.id and c.closed_at is null and c.message_id is null
       and coalesce(c.delivery_state,'') <> 'delivery_pending';
    get diagnostics v_row := row_count;
    v_pending := v_pending + v_row;
    update public.os_item_calls c
       set closed_at = now(),
           note = coalesce(c.note,'') || ' [dead_issue: ' || v.dead_reason || ' @' ||
                  to_char(now() at time zone 'UTC','YYYY-MM-DD HH24:MI') || 'Z]'
      from public.v_os_calls_dead_open v
     where v.id = c.id and c.closed_at is null
       and coalesce(c.delivery_state,'') <> 'delivery_pending';

    /* 2027-01-02 (أمر main ٤:٥٨ص): نفس العيب في مسار البند الميت — النداء بيتقفل وإشارته
       تفضل مفتوحة للأبد. بنحرق إشارة أي نداء بقى مقفول فعلًا (مش الـdelivery_pending). */
    update public.os_channel_signals s
       set consumed_at = now()
      from public.v_os_calls_dead_open v
      join public.os_item_calls c on c.id = v.id
     where s.from_ref = 'call:'||v.id::text
       and s.consumed_at is null
       and c.closed_at is not null;
  end if;

  -- مفيش مطاردة قبل ساعتين من وقت النداء نفسه (نفس مهلة الرجوع)
  for r in select c.*, i.evidence_check_kind, nullif(btrim(coalesce(i.assignee_ref,'')),'') as owner_lane,
                   /* 2026-12-26 (أمر سند 3:52 م): المنفّذ بس. مفيش رجوع للمالك ولا للينة القديمة. */
                   /* 2027-01-01 (أمر main): مالك البند مش منفّذه */
                   public.os_lane_route(nullif(btrim(coalesce(i.assignee_ref,'')),'')) as fresh_lane
            from os_item_calls c
            left join public.pgos_issues i on i.identifier = c.issue_identifier
            where c.closed_at is null and c.due_at < now()
              and c.created_at < now() - interval '2 hours'
              -- 2026-12-11 · أمر سند 05:50 (اختيار ب): النداء لكل بند مستحق.
              -- اللي مالهوش قناة توصيل بيتسجل باسمه وسببه في no_deliverable_channel_detail بدل ما يتخطى في صمت.
              -- (main 2026-12-21 21:34) بند مجمّد = مفيش نداء جديد. الحلقة كانت بتفتح محاولة جديدة كل لفّة
              -- على بند lane_status='frozen' حتى بعد قفل النداء بدليل (OS-10081: ١٨ محاولة).
              and coalesce(i.lane_status,'') <> 'frozen'
              -- (main 2026-12-21 21:34) cooldown مربوط بالبند نفسه مش بالمحاولة: لو أي نداء لنفس البند
              -- اتقفل خلال ٦ ساعات، مفيش فتح جديد.
              and not exists (select 1 from public.os_item_calls c4
                               where c4.issue_identifier = c.issue_identifier
                                 and c4.id <> c.id
                                 and c4.closed_at is not null
                                 and c4.closed_at > now() - interval '6 hours')
            order by c.due_at
  loop
    -- (main 2026-12-19 18:40) الميعاد مربوط بأول مرة البند اتفتح، مش بآخر محاولة — عشان الساعة ما تتصفّرش.
    select min(c2.created_at) into v_first from public.os_item_calls c2 where c2.issue_identifier = r.issue_identifier;
    v_first := coalesce(v_first, r.created_at);
    -- (main 2026-12-19 18:44) استثناء مؤقت: الـ٥٧ اللي عدّوا ٣ محاولات قبل النشر — مفيش إقفال نهائي
    -- ومفيش محاولة جديدة لحد ما المالك يحسمهم. القايمة في public.os_call_attempt_exempt.
    select exists(select 1 from public.os_call_attempt_exempt e
                   where e.issue_identifier = r.issue_identifier and e.active) into v_exempt;
    if v_exempt then continue; end if;
    -- (سند 2026-12-25 10:06) النداء بيروح للمنفّذ (lane_ref) مش للمالك (assignee_ref).
    -- لو مفيش منفّذ مختلف عن المالك، مفيش نداء خالص — المالك مش بيتنده على نفسه.
    /* 2026-12-26 (تصحيح سند 6:43 م): مفيش استبعاد «المنفّذ = المالك». الاستبعاد بس لو مفيش منفّذ. */
    /* 2026-12-26 (أمر سند 3:52 م): مفيش منفّذ = no_exec_lane. مفيش نداء على المالك. */
    if r.fresh_lane is null
       or (not public.os_lane_callable(r.fresh_lane) and not public.os_lane_can_pull(r.fresh_lane)) then
      v_no_exec := v_no_exec + 1;
      continue;
    end if;
    -- (سند 2026-12-21 00:34) نداء اتفتح ومفيش message_id = التوصيل ماشتغلش. ميتقفلش وميتفتحش تاني:
    -- يفضل مفتوح بحالة delivery_pending لحد ما التوصيل يشتغل وmessage_id يبقى له قيمة.
    if coalesce(r.delivery_state,'') = 'delivery_pending' then
      continue;
    end if;
    if r.message_id is null and coalesce(r.delivery_state,'') in ('queued','sent','outbox') then
      if not p_dry then
        update os_item_calls set delivery_state='delivery_pending', delivery_reason='no_message_id',
               note=coalesce(note,'')||' [delivery_pending: النداء اتفتح ومفيش message_id — قافل لحد ما التوصيل يشتغل @'||
                    to_char(now() at time zone 'UTC','YYYY-MM-DD HH24:MI')||'Z]'
         where id=r.id;
      end if;
      v_pending := v_pending + 1;
      continue;
    end if;
    if r.attempt_no >= 2 then
      /* 2026-12-23 (أمر سند 18:39): السقف محاولتين. النداء يتقفل، البند يفضل مفتوح،
         ويتكتب عليه «موقوف — مفيش رد بعد محاولتين» بتاريخها. مفيش محاولة تالتة ومفيش تصعيد. */
      if not p_dry then
        update os_item_calls set closed_at=now(), delivery_state='stopped_no_reply',
               note=coalesce(note,'')||' [stopped_no_reply: سقف محاولتين — مفيش رد بعد محاولتين @'||to_char(now() at time zone 'UTC','YYYY-MM-DD HH24:MI')||'Z]'
         where id=r.id;

        /* 2027-01-02 (أمر main ٤:٥٨ص): قفل سقف المحاولتين يحرق إشارة النداء كمان. */
        update public.os_channel_signals set consumed_at = now()
         where from_ref = 'call:'||r.id::text and consumed_at is null;
        begin
          update pgos_issues set move_reason='موقوف — مفيش رد بعد محاولتين ('||to_char(now() at time zone 'Africa/Cairo','YYYY-MM-DD HH24:MI')||' القاهرة)'
           where identifier = r.issue_identifier and archived_at is null;
        exception when others then
          update os_item_calls set note=coalesce(note,'')||' [stop_note_on_item_failed: '||left(sqlerrm,120)||']' where id=r.id;
        end;
        if v_me is not null then
          insert into os_channel_messages(channel_id,author_name,body,source_ref)
          values (v_me,'اوس','تصعيد نهائي: '||r.issue_identifier||' — لين «'||r.fresh_lane||'» استنفدت ٣ محاولات. المستحق الأصلي '||
                 to_char(r.due_at at time zone 'UTC','YYYY-MM-DD HH24:MI')||'Z — البند مفتوح ومحتاج قرار المالك.',
                 'escalated_final:'||r.id::text);
        end if;
      end if;
      v_final := v_final + 1;
    elsif false then

    else
      if not p_dry then
        /* 2026-12-26 (أمر سند 3:52 م): نداء الرجوع مايتفتحش على لينة مش قابلة للنداء. */
        if not public.os_lane_callable(r.fresh_lane) then
          v_no_exec := v_no_exec + 1;
          continue;
        end if;
        select lc.channel_id into v_chan
          from os_lane_channel lc join os_channels ch on ch.id = lc.channel_id
         where coalesce(public.os_lane_resolve(lc.lane), lc.lane)
               = coalesce(public.os_lane_resolve(r.fresh_lane), r.fresh_lane)
           and lc.active
           and nullif(btrim(coalesce(ch.tg_chat_id,'')),'') is not null
         limit 1;
        -- لازم نقفل القديم الأول: فيه فهرس فريد على (issue_identifier) WHERE closed_at is null
        update os_item_calls set closed_at=now(), delivery_state='escalated', note=coalesce(note,'')||' [escalated: superseded by a new call at '||to_char(now() at time zone 'UTC','YYYY-MM-DD HH24:MI')||'Z]' where id=r.id;

        /* 2027-01-02 (أمر main ٤:٥٥ص): قفل النداء لازم يحرق إشارته.
           قبل كده الإشارة كانت تفضل مفتوحة للأبد: بتعدّ في open_count، وأي ساحب
           يحرق دورة على نداء مقفول ويرجع call_already_closed. الـupdate ده بيتحمّل
           صفر صفوف (نداء مالهوش إشارة) من غير أي exception. */
        update public.os_channel_signals set consumed_at = now()
         where from_ref = 'call:'||r.id::text and consumed_at is null;
        v_new := null;
        insert into os_item_calls(issue_identifier,lane,owner_ref,call_kind,attempt_no,due_at,note,created_by)
        values (r.issue_identifier,r.fresh_lane,(select lc.owner_ref from os_lane_channel lc where coalesce(public.os_lane_resolve(lc.lane),lc.lane) = coalesce(public.os_lane_resolve(r.fresh_lane),r.fresh_lane) and lc.active limit 1),'return',r.attempt_no+1,
                /* 2026-12-31 (أمر main ١١:٠٨م): ميعاد الرجوع من وقت الإنشاء مش منسوخ من أول نداء في عمر البند
                   (كان بيدي ميعاد ١١ ديسمبر فبيتصعّد تاني في نفس الدورة). */
                now() + interval '2 hours',
                'رجوع: الموعد فات بلا دليل','os_calls_sweep')
        on conflict (issue_identifier) where closed_at is null do nothing
        returning id into v_new;
        if v_new is null then continue; end if;   -- مسار تاني فتح نداء لنفس البند في نفس اللحظة
        update os_item_calls set superseded_by=v_new where id=r.id;
        if v_chan is not null then
          insert into os_channel_messages(channel_id,author_name,body,source_ref)
          /* 2026-12-31 (أمر main): بند مالوش دليل معرّف مايتقالش عليه «بلا دليل». */
          values (v_chan,'اوس — نداء','رجوع: '||r.issue_identifier||' — '||
                 case when coalesce(r.evidence_check_kind,'none') = 'none'
                      then 'الموعد فات ومفيش رد.' else 'الموعد فات بلا دليل.' end||' محاولة '||(r.attempt_no+1)||
                 ' مستحقة '||to_char((now()+interval '2 hours') at time zone 'Africa/Cairo','YYYY-MM-DD HH24:MI')||' القاهرة.',
                 'return:'||v_new::text);
        else
          v_noreach := v_noreach + 1;
          v_unreach := v_unreach || (public.os_lane_reach(r.fresh_lane) || jsonb_build_object('issue', r.issue_identifier));
        end if;
      end if;
      v_ret := v_ret + 1;
    end if;
  end loop;
  -- (سند 2026-12-11 07:38 بند ١) التصعيد على السحب الميت: نداء واحد مجمّع للمنسّق في كل لفّة، مش نداء لكل بند.
  -- ٣٦٩ نداء مفتوح؛ لو كل بند ميت ولّد نداء، العلاج بيبقى هو المرض. رسالة واحدة + عدّاد، ومرة كل ٦ ساعات كحد أقصى.
  select count(*) into v_stale_pickup from public.v_os_calls_stale_pickup;
  if v_stale_pickup > 0 and not p_dry then
    select lc.channel_id into v_coord
      from public.os_lane_channel lc
     where public.os_lane_norm(lc.lane) = public.os_lane_norm('منسّق التشغيل') and lc.active
     limit 1;
    if v_coord is not null and not exists (
        select 1 from public.os_channel_messages m
         where m.channel_id = v_coord and m.source_ref like 'stale_pickup:%'
           and m.created_at > now() - interval '6 hours') then
      select coalesce(string_agg(x.issue_identifier, ' · ' order by x.picked_up_at), '') into v_ids
        from (select issue_identifier, picked_up_at from public.v_os_calls_stale_pickup order by picked_up_at limit 40) x;
      insert into public.os_channel_messages(channel_id, author_name, body, source_ref)
      values (v_coord, 'اوس',
              format('تصعيد مجمّع: %s نداء اتسحب من غير دليل ولا block وعدّى ٤٨ ساعة. الأقدم ٤٠: %s',
                     v_stale_pickup, v_ids),
              'stale_pickup:' || to_char(now() at time zone 'UTC','YYYY-MM-DD"T"HH24'));
      v_pickup_escalated := true;
    end if;
  end if;

  insert into os_write_log(id,tbl,row_id,row_ref,action,actor_name,screen,changed)
  values (gen_random_uuid(),'os_item_calls',null,'os_calls_sweep','update','cron:os_calls_sweep','os_calls_sweep',
          jsonb_build_object('returned',v_ret,'escalated',v_esc,'escalated_final',v_final,'dry',p_dry,
                             'undelivered_reconciled',0,'undelivered_requeued',v_unsent,'delivery_pending',v_pending,'no_deliverable_channel',v_noreach,'no_executor_lane',v_no_exec,
                             'no_deliverable_channel_detail',v_unreach,
                             'stale_pickup',v_stale_pickup,'stale_pickup_escalated',v_pickup_escalated));
  return jsonb_build_object('ok',true,'returned',v_ret,'escalated',v_esc,'escalated_final',v_final,'dry',p_dry,
                            'undelivered_reconciled',0,'undelivered_requeued',v_unsent,'delivery_pending',v_pending,'no_deliverable_channel',v_noreach,'no_executor_lane',v_no_exec,
                            'no_deliverable_channel_detail',v_unreach,
                            'stale_pickup',v_stale_pickup,'stale_pickup_escalated',v_pickup_escalated);
end $function$;

-- (ج)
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
               and c2.created_at > now() - interval '72 hours') < 2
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
                          and b.kind = 'needs_owner'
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
               and c2.created_at > now() - interval '72 hours') < 2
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
commit;
