-- ============================================================
-- 再承認の請求書：番号の枝番・修正版の文（段階4-6）
--
--   このファイルですること（1 つのトランザクション）:
--     1. 計算の関数 private.kintai_invoice_build を置き換える
--          ・その月に無効の控え（差し戻した控え）があれば、そのうち seq が一番大きいもの（直前の請求書）の
--            番号・請求日で、備考（note）の先頭に次の文を入れる。文と備考の間は改行
--              本書は、2027年1月5日付 請求書No.202612-001 の修正版です。
--            日付は年・月・日を 0 で埋めない。備考が空なら、既定の文の前に入る（checks.note_default は今と同じ意味）
--          ・そのときは jsonb に revision = { of_invoice_no, of_issue_date }（直前の控えの番号・請求日）を足す
--          ・無効の控えがない（初回）ときは、今までと全く同じ jsonb（revision の項目もない）
--          ・見込み（public.preview_kintai_invoice）も同じ関数を使うので、差し戻しのあとの見込みにも同じ文が入る
--     2. 承認の関数 private.kintai_closing_approve を置き換え、請求書番号の形だけ変える
--          ・初回は YYYYMM-001（今と同じ）、再承認は YYYYMM-001-2、YYYYMM-001-3 …（seq をそのまま。0 で埋めない）
--          ・seq の数え方（無効の控えも数える）・請求日・期限・金額・控えの入れ方は今と同じ
--     3. 控えの列 seq・invoice_no の説明を直す
--
--   変えないもの:
--     ・控えのテーブルの列・制約・RLS・権限、差し戻し・提出の関数、public の関数、Edge Function
--     ・計算の決まり（calc_version は 1 のまま。金額は変わらない）
--     ・今ある控え（このファイルでは控えの行を足さない・変えない）
--
-- 反映の順番（いつもの順）:
--   1. 本番の控えの件数を見る（再承認の控え seq > 1 があると、このファイルは止まる）
--   2. このファイルを SQL Editor で実行する
--   3. 確認用 SQL を実行する（supabase/checks/kintai_invoice_revision_verify.sql と
--      supabase/checks/kintai_invoice_snapshot_verify.sql）
--   4. ローカルの画面で確かめてから、画面（index.html）をコミット・push する
--   画面が前の版（段階4-5）のままでも動く: 請求書の番号（001-2）と備考の修正版の文は、控えの値なのでそのまま出る。
--   前の版の画面では、PDF のファイル名の「_修正版」と、管理者の承認の帯の「修正版」の 1 行だけが出ない
--
-- 実行方法:
--   Supabase Dashboard > SQL Editor にこのファイル全体を貼り、まとめて 1 回実行する。
--   BEGIN〜COMMIT で囲んであるので、途中でエラーになったら全部取り消される。
--   20261209_kintai_invoice_snapshot.sql（段階4-4）を先に実行しておくこと
--   関数の中身は 20261209_kintai_invoice_snapshot.sql の 3.・4. を写し、上の 1.・2. の所だけ変えたもの
--
-- 実行後の確認: supabase/checks/kintai_invoice_revision_verify.sql
--               supabase/checks/kintai_invoice_snapshot_verify.sql（再承認の番号の期待を 209901-001-2 に直したもの）
-- 戻す場合    : supabase/rollbacks/20261217_kintai_invoice_revision_rollback.sql
-- ============================================================

BEGIN;

-- 他の処理がテーブルを使っていたら、待ち続けずにエラーで止める
SET LOCAL lock_timeout = '5s';

-- 前提の確認（違えば全部取り消し）
DO $$
BEGIN
  IF to_regclass('public.kintai_invoice_snapshot') IS NULL
     OR to_regprocedure('private.kintai_invoice_build(uuid, date, integer, integer, integer)') IS NULL
     OR to_regprocedure('private.kintai_closing_approve(uuid, date, uuid)') IS NULL THEN
    RAISE EXCEPTION '控えのテーブル・関数がありません（20261209_kintai_invoice_snapshot.sql を先に実行してください）';
  END IF;
  IF (SELECT prosrc FROM pg_proc WHERE oid = 'private.kintai_invoice_build(uuid, date, integer, integer, integer)'::regprocedure)
       LIKE '%修正版%' THEN
    RAISE EXCEPTION '計算の関数に修正版の文がすでにあります。このファイルは実行済みの可能性があります';
  END IF;
  -- 今の形の再承認の控え（YYYYMM-002 など）があると、番号の形が混ざるので止める
  IF EXISTS (SELECT 1 FROM public.kintai_invoice_snapshot WHERE seq > 1) THEN
    RAISE EXCEPTION '再承認の控え（seq が 2 以上）がすでにあります。番号の形が混ざるため止めます';
  END IF;
END;
$$;


-- ------------------------------------------------------------
-- 1. 計算の関数（書き込みはしない。承認と見込みの両方が使う）
--    返す jsonb は 20261209 の 3. と同じ。再承認のときだけ note の先頭に修正版の文が入り、
--    revision{of_invoice_no, of_issue_date} が足される
-- ------------------------------------------------------------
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
  v_prev_no      text;
  v_prev_issue   date;
BEGIN
  SELECT * INTO p FROM public.profiles pr WHERE pr.id = p_user_id;

  v_tax_rate     := coalesce(p.inv_tax_rate, 10);
  v_main_taxable := coalesce(p.inv_main_taxable, true);
  v_wh           := coalesce(p.inv_withholding, false);
  v_note         := CASE WHEN nullif(btrim(p.inv_note), '') IS NULL THEN c_note_default ELSE p.inv_note END;
  v_work         := (p_work_min::bigint * p_rate) / 60;   -- 承認の金額と同じ（どちらも 0 以上なので切り捨て）

  -- 再承認：その月の無効の控えのうち seq が一番大きいもの（＝直前の請求書）の番号・請求日で、
  --   備考の先頭に修正版の文を入れる（文と備考の間は改行。備考が空なら既定の文の前に入る）
  --   承認は差し戻しのあと（有効な控えがない状態）で呼ばれる。初回は無効の控えがないので今までと同じ
  SELECT s.invoice_no, s.issue_date INTO v_prev_no, v_prev_issue
  FROM public.kintai_invoice_snapshot s
  WHERE s.user_id = p_user_id AND s.month = p_month AND s.voided_at IS NOT NULL
  ORDER BY s.seq DESC
  LIMIT 1;
  IF v_prev_no IS NOT NULL THEN
    v_note := '本書は、' || extract(year FROM v_prev_issue)::integer::text || '年'
              || extract(month FROM v_prev_issue)::integer::text || '月'
              || extract(day FROM v_prev_issue)::integer::text || '日付 請求書No.'
              || v_prev_no || ' の修正版です。' || E'\n' || v_note;
  END IF;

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
  ) || CASE WHEN v_prev_no IS NULL THEN '{}'::jsonb   -- 初回は revision を入れない（今までと同じ jsonb）
           ELSE jsonb_build_object('revision', jsonb_build_object(
                  'of_invoice_no', v_prev_no, 'of_issue_date', v_prev_issue)) END;
END;
$$;

-- ------------------------------------------------------------
-- 2. 承認（提出済のときだけ）。番号の形だけ 20261209 の 4. から変える
-- ------------------------------------------------------------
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

  -- 控え：seq はその締めで何回目の承認か（無効にした控えも数える）。請求日は日本時間の今日、期限は翌月末
  --   番号は初回 YYYYMM-001、再承認は YYYYMM-001-<seq>（例 202612-001-2）
  SELECT coalesce(max(s.seq), 0) + 1 INTO v_seq
  FROM public.kintai_invoice_snapshot s
  WHERE s.closing_id = v_row.id;
  v_no    := to_char(p_month, 'YYYYMM') || '-001' || CASE WHEN v_seq > 1 THEN '-' || v_seq::text ELSE '' END;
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

-- CREATE OR REPLACE では権限は変わらないが、念のため同じ形にそろえる
REVOKE ALL ON FUNCTION private.kintai_invoice_build(uuid, date, integer, integer, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.kintai_closing_approve(uuid, date, uuid) FROM PUBLIC, anon, authenticated;


-- ------------------------------------------------------------
-- 3. 列の説明
-- ------------------------------------------------------------
COMMENT ON COLUMN public.kintai_invoice_snapshot.seq IS
  'その締めで何回目の承認か（1 から）。2 以上は請求書番号の枝番';
COMMENT ON COLUMN public.kintai_invoice_snapshot.invoice_no IS
  '請求書番号（初回は締めの月の YYYYMM-001、再承認は YYYYMM-001-<seq>）。本人ごとに重ならない';
COMMENT ON COLUMN public.kintai_invoice_snapshot.data IS
  '控えの全部の中身（請求先・発行者・振込先・備考・税の設定・業務委託費・明細・計算結果・注意。再承認は revision も）。private.kintai_invoice_build の結果に番号・請求日・期限を足したもの';


-- 後の確認（違えば全部取り消し）
DO $$
BEGIN
  IF (SELECT prosrc FROM pg_proc WHERE oid = 'private.kintai_invoice_build(uuid, date, integer, integer, integer)'::regprocedure)
       NOT LIKE '%修正版%'
     OR (SELECT prosrc FROM pg_proc WHERE oid = 'private.kintai_closing_approve(uuid, date, uuid)'::regprocedure)
       NOT LIKE '%''-001''%' THEN
    RAISE EXCEPTION '計算・承認の関数が置き換わっていません';
  END IF;
  IF has_function_privilege('authenticated', 'private.kintai_invoice_build(uuid, date, integer, integer, integer)', 'EXECUTE')
     OR has_function_privilege('anon', 'private.kintai_invoice_build(uuid, date, integer, integer, integer)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'private.kintai_closing_approve(uuid, date, uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'private.kintai_closing_approve(uuid, date, uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION '計算・承認の関数の実行権限が想定と違います';
  END IF;
END;
$$;

COMMIT;
