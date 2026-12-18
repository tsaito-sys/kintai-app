-- ============================================================
-- 20261217_kintai_invoice_revision.sql（再承認の請求書：番号の枝番・修正版の文）を戻す SQL
--
--   このファイルですること（1 つのトランザクション）:
--     ・計算の関数 private.kintai_invoice_build と承認の関数 private.kintai_closing_approve を、
--       20261209_kintai_invoice_snapshot.sql の中身（段階4-4）に戻す
--     ・控えの列 seq・invoice_no・data の説明を 4-4 に戻す
--
--   画面（index.html）は戻さなくてよい（revision のない控えは、前と同じに出す）
--
--   注意:
--     ・すでにできた再承認の控え（番号 YYYYMM-001-2 と、備考の修正版の文）は残る。消さない
--     ・戻したあとに再承認すると、番号は 4-4 の形（例 YYYYMM-003）になり、YYYYMM-001-2 と混ざる
--     ・控えを見ておく場合（実行の前に）:
--         SELECT month, seq, invoice_no, issue_date, voided_at IS NOT NULL AS voided, data -> 'revision' AS revision
--         FROM public.kintai_invoice_snapshot ORDER BY month, seq;
--
-- 実行方法:
--   Supabase Dashboard > SQL Editor にこのファイル全体を貼り、まとめて 1 回実行する。
-- ============================================================

BEGIN;

SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
  IF to_regprocedure('private.kintai_invoice_build(uuid, date, integer, integer, integer)') IS NULL
     OR to_regprocedure('private.kintai_closing_approve(uuid, date, uuid)') IS NULL THEN
    RAISE EXCEPTION '計算・承認の関数がありません';
  END IF;
  IF (SELECT prosrc FROM pg_proc WHERE oid = 'private.kintai_invoice_build(uuid, date, integer, integer, integer)'::regprocedure)
       NOT LIKE '%修正版%' THEN
    RAISE EXCEPTION '計算の関数に修正版の文がありません。戻す必要はないか、すでに戻してあります';
  END IF;
END;
$$;

-- 20261209_kintai_invoice_snapshot.sql の 3. と同じ中身
CREATE OR REPLACE FUNCTION private.kintai_invoice_build(
  p_user_id uuid, p_month date, p_work_days integer, p_work_min integer, p_rate integer)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  -- 画面の請求書の既定の備考と同じ文（index.html の buildInvoiceHTML）
  c_note_default constant text :=
    E'いつもお世話になっております。来月度もよろしくお願いいたします。\nなお、振込手数料は貴社にてご負担いただけますと幸いです。';
  c_wh_bp        constant integer := 1021;      -- 源泉の税率（10.21% を 1 万分の 1 で）
  c_wh_limit     constant bigint  := 1000000;   -- これを超えたら承認を止める
  p              public.profiles;
  v_tax_rate     integer;
  v_main_taxable boolean;
  v_wh           boolean;
  v_note         text;
  v_work         bigint;
  v_items        jsonb;
  v_it_taxable   bigint;
  v_it_nontax    bigint;
  v_it_wh        bigint;
  v_taxable      bigint;
  v_nontaxable   bigint;
  v_tax          bigint;
  v_total        bigint;
  v_base         bigint;
  v_wtax         bigint;
  v_missing      text[];
BEGIN
  SELECT * INTO p FROM public.profiles pr WHERE pr.id = p_user_id;

  v_tax_rate     := coalesce(p.inv_tax_rate, 10);
  v_main_taxable := coalesce(p.inv_main_taxable, true);
  v_wh           := coalesce(p.inv_withholding, false);
  v_note         := CASE WHEN nullif(btrim(p.inv_note), '') IS NULL THEN c_note_default ELSE p.inv_note END;
  v_work         := (p_work_min::bigint * p_rate) / 60;   -- 承認の金額と同じ（どちらも 0 以上なので切り捨て）

  -- 明細（並び順の順）
  WITH i AS (
    SELECT it.id, it.sort_order, it.kind, it.name, it.qty, it.unit_price, it.taxable, it.withholding_exempt,
           floor(it.qty * it.unit_price)::bigint AS amount
    FROM public.kintai_invoice_item it
    WHERE it.user_id = p_user_id AND it.month = p_month
  ), j AS (
    SELECT i.*,
           -- 源泉ありで業務委託費が課税の人の交通費は、税抜にして課税で載せる（金額は 0 以上なので / は切り捨て）
           (i.kind = 'transport' AND v_wh AND v_main_taxable) AS conv,
           (v_wh AND (i.kind = 'transport' OR NOT i.withholding_exempt)) AS wh_target
    FROM i
  ), k AS (
    SELECT j.*,
           CASE WHEN j.conv THEN (j.amount * 100) / (100 + v_tax_rate) ELSE j.amount END AS invoice_amount,
           CASE WHEN j.conv THEN true ELSE j.taxable END AS invoice_taxable
    FROM j
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object(
           'kind',               k.kind,
           'name',               k.name,
           'qty',                k.qty::text,
           'unit_price',         k.unit_price::text,
           'taxable',            k.taxable,
           'withholding_exempt', k.withholding_exempt,
           'amount',             k.amount,
           'invoice_amount',     k.invoice_amount,
           'invoice_taxable',    k.invoice_taxable,
           'withholding_target', k.wh_target,
           'withholding_amount', CASE WHEN k.wh_target THEN k.invoice_amount END)
           ORDER BY k.sort_order, k.id), '[]'::jsonb),
         coalesce(sum(k.invoice_amount) FILTER (WHERE k.invoice_taxable), 0)::bigint,
         coalesce(sum(k.invoice_amount) FILTER (WHERE NOT k.invoice_taxable), 0)::bigint,
         coalesce(sum(k.invoice_amount) FILTER (WHERE k.wh_target), 0)::bigint
    INTO v_items, v_it_taxable, v_it_nontax, v_it_wh
  FROM k;

  v_taxable    := CASE WHEN v_main_taxable THEN v_work ELSE 0 END + v_it_taxable;
  v_nontaxable := CASE WHEN v_main_taxable THEN 0 ELSE v_work END + v_it_nontax;
  v_tax        := floor(v_taxable::numeric * v_tax_rate / 100)::bigint;   -- マイナスも −∞ の方へ（画面と同じ）
  v_total      := v_taxable + v_nontaxable + v_tax;
  v_base       := CASE WHEN v_wh THEN v_work + v_it_wh ELSE 0 END;
  v_wtax       := CASE WHEN v_base > 0 THEN (v_base * c_wh_bp) / 10000 ELSE 0 END;

  -- 空の文字の項目（承認は止めない。画面の必須の欄と同じ並び）
  SELECT coalesce(array_agg(m.label ORDER BY m.ord), ARRAY[]::text[]) INTO v_missing
  FROM (VALUES
    (1,  '請求先会社名', p.inv_client),
    (2,  '氏名・会社名', p.inv_issuer),
    (3,  '郵便番号',     p.inv_zip),
    (4,  '住所',         p.inv_address),
    (5,  'TEL',          p.inv_tel),
    (6,  '銀行名',       p.inv_bank),
    (7,  '支店名',       p.inv_branch),
    (8,  '口座種別',     p.inv_account_type),
    (9,  '口座番号',     p.inv_account_no),
    (10, '口座名義',     p.inv_account_name)
  ) AS m(ord, label, val)
  WHERE nullif(btrim(m.val), '') IS NULL;

  RETURN jsonb_build_object(
    'calc_version',        1,
    'period_from',         p_month,
    'period_to',           ((p_month + interval '1 month')::date - 1),
    'client',              p.inv_client,
    'issuer', jsonb_build_object(
      'name',        p.inv_issuer,
      'zip',         p.inv_zip,
      'address',     p.inv_address,
      'tel',         p.inv_tel,
      'email',       p.inv_email,
      'invoice_reg', p.inv_invoice_reg),
    'bank', jsonb_build_object(
      'bank',         p.inv_bank,
      'branch',       p.inv_branch,
      'branch_no',    p.inv_branch_no,
      'account_type', p.inv_account_type,
      'account_no',   p.inv_account_no,
      'account_name', p.inv_account_name),
    'note',                v_note,
    'tax_rate',            v_tax_rate,
    'main_taxable',        v_main_taxable,
    'withholding',         v_wh,
    'withholding_rate_bp', c_wh_bp,
    'work', jsonb_build_object(
      'work_days',      p_work_days,
      'total_work_min', p_work_min,
      'rate',           p_rate,
      'amount',         v_work),
    'items',               v_items,
    'totals', jsonb_build_object(
      'taxable_subtotal',    v_taxable,
      'nontaxable_subtotal', v_nontaxable,
      'tax',                 v_tax,
      'total',               v_total,
      'withholding_base',    v_base,
      'withholding_tax',     v_wtax,
      'billed',              v_total - v_wtax),
    'checks', jsonb_build_object(
      'missing',                to_jsonb(v_missing),
      'tax_rate_default',       p.inv_tax_rate IS NULL,
      'main_taxable_default',   p.inv_main_taxable IS NULL,
      'note_default',           nullif(btrim(p.inv_note), '') IS NULL,
      'withholding_negative',   v_base < 0,
      'withholding_over_limit', v_base > c_wh_limit)
  );
END;
$$;

-- 20261209_kintai_invoice_snapshot.sql の 4. と同じ中身
CREATE OR REPLACE FUNCTION private.kintai_closing_approve(
  p_user_id uuid, p_month date, p_actor uuid)
RETURNS public.kintai_closing
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row    public.kintai_closing;
  v_days   integer;
  v_min    integer;
  v_rows   integer;
  v_rate   integer;
  v_amount bigint;
  v_inv    jsonb;
  v_seq    integer;
  v_no     text;
  v_issue  date;
  v_due    date;
BEGIN
  IF p_user_id IS NULL OR p_month IS NULL THEN
    RAISE EXCEPTION 'ユーザーと月を指定してください（kintai_closing_month_invalid）'
      USING ERRCODE = '22023';
  END IF;
  IF p_actor = p_user_id THEN
    RAISE EXCEPTION '自分の締めは承認できません（kintai_closing_self_operation）'
      USING ERRCODE = '42501';
  END IF;

  PERFORM pg_advisory_xact_lock(private.kintai_closing_lock_key(p_user_id, p_month));

  SELECT * INTO v_row
  FROM public.kintai_closing c
  WHERE c.user_id = p_user_id AND c.month = p_month
  FOR UPDATE;

  IF v_row.id IS NULL OR v_row.status <> 'submitted' THEN
    RAISE EXCEPTION '承認できるのは提出済の締めだけです（kintai_closing_bad_status）'
      USING ERRCODE = '55000';
  END IF;

  SELECT count(DISTINCT k.date)::integer, coalesce(sum(k.work_min), 0)::integer, count(*)::integer
    INTO v_days, v_min, v_rows
  FROM public.kintai k
  WHERE k.user_id = p_user_id
    AND left(k.date, 7) = to_char(p_month, 'YYYY-MM');

  IF v_rows = 0 THEN
    -- 提出後は行を消せないので、ふつうは起きない
    RAISE EXCEPTION 'この月の勤怠がないため承認できません（kintai_closing_no_rows）'
      USING ERRCODE = '55000';
  END IF;

  SELECT p.inv_rate INTO v_rate FROM public.profiles p WHERE p.id = p_user_id;
  IF v_rate IS NULL OR v_rate <= 0 THEN
    RAISE EXCEPTION '単価（時給）が登録されていないため承認できません（kintai_closing_no_rate）'
      USING ERRCODE = '55000';
  END IF;

  -- 時間 × 単価 の切り捨て（請求書の小計 Math.floor(合計分 / 60 × 単価) と同じ）
  v_amount := (v_min::bigint * v_rate) / 60;

  -- 請求書の中身と金額（追加明細は締めた月なので、この間に変わらない。鍵は上で排他に取っている）
  v_inv := private.kintai_invoice_build(p_user_id, p_month, v_days, v_min, v_rate);
  IF (v_inv #>> '{checks,withholding_negative}')::boolean THEN
    RAISE EXCEPTION '源泉徴収の対象の金額がマイナス（%円）のため承認できません。追加明細を確かめてください（invoice_withholding_negative）',
      to_char((v_inv #>> '{totals,withholding_base}')::bigint, 'FM999,999,999,999,990')
      USING ERRCODE = '55000';
  END IF;
  IF (v_inv #>> '{checks,withholding_over_limit}')::boolean THEN
    RAISE EXCEPTION '源泉徴収の対象の金額が100万円を超える（%円）ため承認できません（invoice_withholding_over_limit）',
      to_char((v_inv #>> '{totals,withholding_base}')::bigint, 'FM999,999,999,999,990')
      USING ERRCODE = '55000';
  END IF;

  UPDATE public.kintai_closing c
     SET status = 'approved', work_days = v_days, total_work_min = v_min, row_count = v_rows,
         approved_at = now(), approved_by = p_actor, rate = v_rate, amount = v_amount,
         updated_at = now()
   WHERE c.id = v_row.id
  RETURNING * INTO v_row;

  INSERT INTO public.kintai_closing_log (
    closing_id, user_id, month, action, from_status, to_status, actor,
    work_days, total_work_min, rate, amount)
  VALUES (v_row.id, p_user_id, p_month, 'approve', 'submitted', 'approved', p_actor,
          v_days, v_min, v_rate, v_amount);

  -- 控え：番号はその締めで何回目の承認か（無効にした控えも数える）。請求日は日本時間の今日、期限は翌月末
  SELECT coalesce(max(s.seq), 0) + 1 INTO v_seq
  FROM public.kintai_invoice_snapshot s
  WHERE s.closing_id = v_row.id;
  v_no    := to_char(p_month, 'YYYYMM') || '-' || lpad(v_seq::text, greatest(3, length(v_seq::text)), '0');
  v_issue := (now() AT TIME ZONE 'Asia/Tokyo')::date;
  v_due   := (p_month + interval '2 month')::date - 1;

  INSERT INTO public.kintai_invoice_snapshot (
    closing_id, user_id, month, seq, invoice_no, issue_date, due_date, withholding,
    work_amount, taxable_subtotal, nontaxable_subtotal, tax, total,
    withholding_base, withholding_tax, billed, data, calc_version, created_by)
  VALUES (
    v_row.id, p_user_id, p_month, v_seq, v_no, v_issue, v_due, (v_inv ->> 'withholding')::boolean,
    v_amount,
    (v_inv #>> '{totals,taxable_subtotal}')::bigint,
    (v_inv #>> '{totals,nontaxable_subtotal}')::bigint,
    (v_inv #>> '{totals,tax}')::bigint,
    (v_inv #>> '{totals,total}')::bigint,
    (v_inv #>> '{totals,withholding_base}')::bigint,
    (v_inv #>> '{totals,withholding_tax}')::bigint,
    (v_inv #>> '{totals,billed}')::bigint,
    v_inv || jsonb_build_object('invoice_no', v_no, 'issue_date', v_issue, 'due_date', v_due),
    (v_inv ->> 'calc_version')::smallint,
    p_actor);

  RETURN v_row;
END;
$$;

REVOKE ALL ON FUNCTION private.kintai_invoice_build(uuid, date, integer, integer, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.kintai_closing_approve(uuid, date, uuid) FROM PUBLIC, anon, authenticated;

COMMENT ON COLUMN public.kintai_invoice_snapshot.seq IS
  'その締めで何回目の承認か（1 から）。請求書番号の末尾の 3 桁';
COMMENT ON COLUMN public.kintai_invoice_snapshot.invoice_no IS
  '請求書番号（締めの月の YYYYMM-seq 3 桁）。本人ごとに重ならない';
COMMENT ON COLUMN public.kintai_invoice_snapshot.data IS
  '控えの全部の中身（請求先・発行者・振込先・備考・税の設定・業務委託費・明細・計算結果・注意）。private.kintai_invoice_build の結果に番号・請求日・期限を足したもの';

DO $$
BEGIN
  IF (SELECT prosrc FROM pg_proc WHERE oid = 'private.kintai_invoice_build(uuid, date, integer, integer, integer)'::regprocedure)
       LIKE '%修正版%'
     OR (SELECT prosrc FROM pg_proc WHERE oid = 'private.kintai_closing_approve(uuid, date, uuid)'::regprocedure)
       NOT LIKE '%lpad(v_seq::text%' THEN
    RAISE EXCEPTION '計算・承認の関数が戻っていません';
  END IF;
  IF has_function_privilege('authenticated', 'private.kintai_invoice_build(uuid, date, integer, integer, integer)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'private.kintai_closing_approve(uuid, date, uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION '計算・承認の関数の実行権限が想定と違います';
  END IF;
END;
$$;

COMMIT;
