-- 0016 — الطابور المخفي بيشوف blocked_by_guard (أمر main ٢ يناير ٢٠٢٧ ٤:٤٧م)
-- العيب: 0014 خلّى النداء اللي الوسم عليه فشل يتحول blocked_by_guard ويفضل مفتوح — لكن
-- v_os_hidden_queue كانت بتشترط open_calls = 0، فالنداء ده كان بيخرج من الـview ويبقى
-- طابور تالت مخفي. الإصلاح: الـview بيشوف النداءات اللي كل المفتوح منها blocked_by_guard،
-- وعمود جديد blocked_guard_calls.
-- تراجع: إعادة تعريف v_os_hidden_queue بالنسخة قبل 0016.

CREATE OR REPLACE VIEW public.v_os_hidden_queue AS
WITH g AS (
  SELECT issue_identifier,
         max(lane) AS lane,
         count(*) AS calls,
         count(*) FILTER (WHERE closed_at IS NULL) AS open_calls,
         count(*) FILTER (WHERE answered_at IS NOT NULL) AS answered_calls,
         max(created_at) AS last_call_at,
         (array_agg(delivery_state ORDER BY created_at DESC))[1] AS last_state,
         (array_agg(btrim(coalesce(delivery_reason, '')) ORDER BY created_at DESC))[1] AS last_reason,
         count(*) FILTER (WHERE closed_at IS NULL AND delivery_state = 'blocked_by_guard') AS blocked_guard_calls
    FROM public.os_item_calls
   GROUP BY issue_identifier
)
SELECT i.identifier,
       i.status_name,
       i.status_type,
       g.lane,
       g.calls,
       g.answered_calls,
       g.last_state,
       g.last_reason,
       g.last_call_at,
       round(extract(epoch FROM now() - g.last_call_at) / 3600.0, 1) AS hours_since_last_call,
       coalesce(i.move_reason, '') AS move_reason,
       g.blocked_guard_calls
  FROM g
  JOIN public.pgos_issues i ON i.identifier = g.issue_identifier
 WHERE i.archived_at IS NULL
   AND i.status_type NOT IN ('completed', 'canceled', 'duplicate')
   AND g.answered_calls = 0
   /* مقفول بالكامل، أو المفتوح الوحيد فيه هو blocked_by_guard (وسم فشل — لسه محتاج شغل) */
   AND (g.open_calls = 0 OR g.open_calls = g.blocked_guard_calls);

comment ON view public.v_os_hidden_queue IS 'الطابور الحقيقي: بنود مفتوحة كل نداءاتها مقفولة من غير جواب، أو المفتوح منها blocked_by_guard. (0016 · ٢ يناير ٢٠٢٧)';
