-- 0017 — النداء مايتقفلش قبل ما اللينة تلحق ترد + كل قفل له سبب (أمر main ٢ يناير ٢٠٢٧ ٤:٤٨م)
-- الدليل: نداء a0230218 على بوس — اتعرض ١٣:٠٦ واتقفل ١٣:١٥ (٩ دقايق). بوس سحب وشاف، والنداء اختفى.
-- العيوب: (أ) مسار القفل بيسيب delivery_reason فاضي (٤٩٥ نداء مقفول بلا سبب).
--         (ب) مسح البند الميت بيقفل النداء فورًا مهما كان عمر العرض.
--         (ج) البوابة ماكانتش بتمنع نداء على بند متجمّع (consolidated_into).
-- تراجع: drop trigger/function الجداد، وإعادة تعريف os_calls_sweep وos_call_gate بالنسخة قبل 0017.

-- (أ) presented_at — لحظة عرض النداء على اللينة
alter table public.os_item_calls add column if not exists presented_at timestamptz;
update public.os_item_calls
   set presented_at = coalesce(delivered_at, sent_at, dispatched_at, created_at)
 where presented_at is null;
comment on column public.os_item_calls.presented_at is 'لحظة عرض النداء على اللينة — أساس مهلة الـ٢٤ ساعة. (0017)';

create or replace function public.os_call_presented_fill()
returns trigger language plpgsql security definer set search_path to 'public' as $fn$
begin
  if new.presented_at is null then
    new.presented_at := coalesce(new.delivered_at, new.sent_at, new.dispatched_at, new.created_at, now());
  end if;
  return new;
end $fn$;
drop trigger if exists trg_os_call_presented_fill on public.os_item_calls;
create trigger trg_os_call_presented_fill before insert or update on public.os_item_calls
for each row execute function public.os_call_presented_fill();

-- (ب) قواعد القفل: كل قفل له سبب + مهلة ٢٤ ساعة بعد العرض
create or replace function public.os_call_close_rules()
returns trigger language plpgsql security definer set search_path to 'public' as $fn$
begin
  if new.closed_at is not null and old.closed_at is null then
    /* كل قفل له سبب مكتوب — مش في note */
    if coalesce(btrim(new.delivery_reason), '') = '' then
      new.delivery_reason := coalesce(nullif(btrim(coalesce(new.delivery_state,'')), ''), 'closed');
    end if;

    /* مهلة ٢٤ ساعة بعد العرض — إلا لو الرد وصل، أو البند كان مقفول/ملغي/متجمّع قبل العرض */
    if new.answered_at is null
       and new.presented_at is not null
       and new.presented_at >= now() - interval '24 hours' then
      if not exists (
        select 1 from public.pgos_issues i
         where i.identifier = new.issue_identifier
           and ((i.status_type in ('completed','canceled','duplicate')
                 and i.completed_at is not null and i.completed_at < new.presented_at)
                or (i.raw_data ? 'consolidated_into'))
      ) then
        raise exception 'call_close_within_grace: النداء اتعرض % ومهلة الـ٢٤ ساعة ما خلصتش — ميتقفلش', to_char(new.presented_at, 'YYYY-MM-DD HH24:MI')
          using errcode = '42501';
      end if;
    end if;
  end if;
  return new;
end $fn$;
drop trigger if exists trg_os_call_close_rules on public.os_item_calls;
create trigger trg_os_call_close_rules before update of closed_at on public.os_item_calls
for each row execute function public.os_call_close_rules();

-- الرصيد القديم: ٤٩٥ قفل بلا سبب — يتوسم legacy_unknown مش يفضل null
update public.os_item_calls
   set delivery_reason = 'legacy_unknown'
 where closed_at is not null and coalesce(btrim(delivery_reason), '') = '';

-- (ج) البوابة: بند متجمّع مايتفتحش عليه نداء
CREATE OR REPLACE FUNCTION public.os_call_gate()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_blocker text;
begin
  -- (٠) (0017 · ٢ يناير ٢٠٢٧) بند متجمّع مايتفتحش عليه نداء — ده اللي حصل في OS-76
  if exists (select 1 from public.pgos_issues i
              where i.identifier = new.issue_identifier
                and i.raw_data ? 'consolidated_into') then
    insert into public.os_write_log(id,tbl,row_id,row_ref,action,actor_name,screen,changed)
    values (gen_random_uuid(), 'os_item_calls', null, new.issue_identifier, 'insert',
            'system:os_call_gate', 'call_gate_skip',
            jsonb_build_object('reason','consolidated','lane',new.lane,
                               'created_by',new.created_by,'call_kind',new.call_kind));
    return null;
  end if;

  -- (١) بلوكر مفتوح = البند مستني قرار، مش مستني مندوب
  select b.kind into v_blocker
    from public.os_blockers b
   where b.ref = new.issue_identifier
     and b.kind in ('needs_owner','needs_sanad')
     and b.resolved_at is null
   limit 1;

  if v_blocker is not null then
    insert into public.os_write_log(id,tbl,row_id,row_ref,action,actor_name,screen,changed)
    values (gen_random_uuid(), 'os_item_calls', null, new.issue_identifier, 'insert',
            'system:os_call_gate', 'call_gate_skip',
            jsonb_build_object('reason','open_blocker','blocker',v_blocker,'lane',new.lane,
                               'created_by',new.created_by,'call_kind',new.call_kind));
    return null;
  end if;

  -- (٢) لينة مش قابلة للنداء
  if not (public.os_lane_callable(new.lane) or public.os_lane_can_pull(new.lane)) then
    insert into public.os_write_log(id,tbl,row_id,row_ref,action,actor_name,screen,changed)
    values (gen_random_uuid(), 'os_item_calls', null, new.issue_identifier, 'insert',
            'system:os_call_gate', 'call_gate_skip',
            jsonb_build_object('reason','lane_not_callable','lane',new.lane,
                               'created_by',new.created_by,'call_kind',new.call_kind));
    return null;
  end if;

  return new;
end $function$;


-- (د) os_calls_sweep: مهلة العرض + السبب على كل قفل
CREATE OR REPLACE FUNCTION public.os_calls_sweep(p_dry boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare r record; v_new uuid; v_ret int := 0; v_esc int := 0; v_me uuid; v_chan uuid;
        v_unsent int := 0; v_noreach int := 0; v_unreach jsonb := '[]'::jsonb;
        v_stale_pickup int := 0; v_coord uuid; v_ids text; v_pickup_escalated boolean := false;
        v_first timestamptz; v_final int := 0; v_exempt boolean; v_pending int := 0; v_row int := 0;
        v_no_exec int := 0;
        v_undel int := 0;   -- 2027-01-02 (أمر main ٨:٠٤ص): نداء عمره ما اتحط قدام الوكيل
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
    /* 2027-01-02 (أمر main ٤:٥٨ص · تصحيح ٥:٠١ص): قفل النداء الميت لازم يحرق إشارته.
       المحاولة الأولى استخدمت v_os_calls_dead_open بعد القفل — والview أصلاً بيفلتر
       closed_at is null، فالنداء بيخرج منه بمجرد قفله والـupdate طلع no-op (UPDATE 0).
       الحل: RETURNING — نقفل ونجمع الـids في نفس الجملة، وبعدها نحرق إشاراتهم.
       row_count بيتقاس على الـselect الأخير = عدد النداءات اللي اتقفلت (نفس العدّاد القديم). */
    with closed_calls as (
      update public.os_item_calls c
         set closed_at = now(),
             note = coalesce(c.note,'') || ' [dead_issue: ' || v.dead_reason || ' @' ||
                    to_char(now() at time zone 'UTC','YYYY-MM-DD HH24:MI') || 'Z]'
        from public.v_os_calls_dead_open v
       where v.id = c.id and c.closed_at is null
         and coalesce(c.delivery_state,'') <> 'delivery_pending'
      returning c.id
    ), consumed as (
      update public.os_channel_signals s
         set consumed_at = now()
        from closed_calls cc
       where s.from_ref = 'call:'||cc.id::text and s.consumed_at is null
      returning s.id
    )
    /* 2027-01-02: العدد جاي من count(*) نفسه. `get diagnostics ... row_count` بعد
       `select ... into` بيرجّع ١ دايمًا (صف واحد للـselect)، فكان بيحوّل العدّاد لـ١
       مهما كان عدد النداءات الميتة اللي اتقفلت. */
    select count(*) into v_row from closed_calls cc;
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

    /* 2027-01-02 (أمر main ٨:٠٤ص — الساحب الواحد): الساعة بتبدأ من التسليم مش من الإنشاء.
       النداء اللي عمره ما اتحط قدام الوكيل مايتصعّدش ومايتقفلش stopped_no_reply:
       يتعلّم never_delivered ويفضل مفتوح للساحب يوصّله. قبل كده ١٥٤ من ١٦٥ نداء في ٧ أيام
       ما وصلوش سطح سحب اللينة، واتقفلوا كأن اللينة «مردّتش». */
    if r.delivered_at is null then
      if not p_dry then
        update public.os_item_calls
           set delivery_reason = left(coalesce(delivery_reason,'') || ' | never_delivered', 300)
         where id = r.id
           and coalesce(delivery_reason,'') not like '%never_delivered%';
      end if;
      v_undel := v_undel + 1;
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
         ويتكتب عليه «موقوف — مفيش رد بعد محاولتين».
         (0014 · ٢ يناير ٢٠٢٧) الوسم عبر os_item_mark_stalled، وفشله ظاهر مش مبلوع.
         (0017 · ٢ يناير ٢٠٢٧) مهلة ٢٤ ساعة بعد العرض: النداء مايتقفلش واللينة لسه بتقراه. */
      if not p_dry then
        if r.presented_at is not null and r.presented_at >= now() - interval '24 hours' then
          null;  /* داخل المهلة — النداء يفضل مفتوح */
        else
          declare
            v_mark jsonb;
          begin
            v_mark := public.os_item_mark_stalled(
                        r.issue_identifier,
                        'موقوف — مفيش رد بعد محاولتين ('||to_char(now() at time zone 'Africa/Cairo','YYYY-MM-DD HH24:MI')||' القاهرة)');
          exception when others then
            v_mark := jsonb_build_object('ok', false, 'reason', sqlerrm);
          end;

          if coalesce((v_mark->>'ok')::boolean, false) then
            update os_item_calls set closed_at=now(), delivery_state='stopped_no_reply',
                   delivery_reason='stopped_no_reply',
                   note=coalesce(note,'')||' [stopped_no_reply: سقف محاولتين — مفيش رد بعد محاولتين @'||to_char(now() at time zone 'UTC','YYYY-MM-DD HH24:MI')||'Z]'
             where id=r.id;

            update public.os_channel_signals set consumed_at = now()
             where from_ref = 'call:'||r.id::text and consumed_at is null;
          else
            insert into public.os_call_errors(call_id, issue_identifier, lane, code, message, source)
            values (r.id, r.issue_identifier, r.fresh_lane, 'stalled_mark_failed',
                    left(coalesce(v_mark->>'reason','unknown'), 300), 'os_calls_sweep');

            update os_item_calls
               set delivery_state = 'blocked_by_guard',
                   delivery_reason = left(coalesce(nullif(delivery_reason,''),'')||' | blocked_by_guard: stalled_mark_failed', 300),
                   closed_at = null
             where id = r.id;
          end if;
        end if;

        if v_me is not null and (r.presented_at is null or r.presented_at < now() - interval '24 hours') then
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
                             'never_delivered',v_undel,
                             'undelivered_reconciled',0,'undelivered_requeued',v_unsent,'delivery_pending',v_pending,'no_deliverable_channel',v_noreach,'no_executor_lane',v_no_exec,
                             'no_deliverable_channel_detail',v_unreach,
                             'stale_pickup',v_stale_pickup,'stale_pickup_escalated',v_pickup_escalated));
  return jsonb_build_object('ok',true,'returned',v_ret,'escalated',v_esc,'escalated_final',v_final,'dry',p_dry,
                            'never_delivered',v_undel,
                            'undelivered_reconciled',0,'undelivered_requeued',v_unsent,'delivery_pending',v_pending,'no_deliverable_channel',v_noreach,'no_executor_lane',v_no_exec,
                            'no_deliverable_channel_detail',v_unreach,
                            'stale_pickup',v_stale_pickup,'stale_pickup_escalated',v_pickup_escalated);
end $function$;
