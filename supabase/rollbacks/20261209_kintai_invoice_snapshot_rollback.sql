-- ============================================================
-- 20261209_kintai_invoice_snapshot.sql（承認の時点で請求書の控えを作る）を戻す SQL
--
--   先にすること（この順番で）:
--     1. 画面（index.html）を前の版（4-3 の版）に戻して push する
--        （新しい画面は、ここで消す列・テーブル・関数を使うため、先に戻さないと
--          追加明細の読み込み・保存と、管理者の承認の帯の見込みが失敗する）
--     2. このファイルを実行する
--
--   このファイルですること（1 つのトランザクション）:
--     ・承認・差し戻しの関数を、4-3 の時点の中身に戻す（控えを作らない・無効にしない）
--     ・見込みの関数・計算の関数・控えのテーブルを消す
--     ・追加明細の保存の関数を 4-3 の中身に戻し、withholding_exempt の列と CHECK を消す
--       （列を消すと、その列の権限も一緒に消える）
--
--   注意: 控えと「源泉の対象外」の印はすべて消え、戻せない。締め（kintai_closing）の承認の値は残る。
--         残したい場合は、実行の前に次の SELECT で控えておく:
--           SELECT s.user_id, p.name, s.month, s.seq, s.invoice_no, s.issue_date, s.due_date, s.total,
--                  s.withholding_tax, s.billed, s.created_at, s.voided_at, s.data
--           FROM public.kintai_invoice_snapshot s
--           LEFT JOIN public.profiles p ON p.id = s.user_id
--           ORDER BY s.user_id, s.month, s.seq;
--           SELECT user_id, month, sort_order, name FROM public.kintai_invoice_item WHERE withholding_exempt;
--
-- 実行方法:
--   Supabase Dashboard > SQL Editor にこのファイル全体を貼り、まとめて 1 回実行する。
-- ============================================================

BEGIN;

SET LOCAL lock_timeout = '5s';

-- 前の確認と、消える行の数（参考）
DO $$
DECLARE
  v_snap   bigint;
  v_exempt bigint;
BEGIN
  IF to_regclass('public.kintai_invoice_snapshot') IS NULL THEN
    RAISE EXCEPTION 'kintai_invoice_snapshot がありません。戻す必要はないか、すでに戻してあります';
  END IF;
  SELECT count(*) INTO v_snap FROM public.kintai_invoice_snapshot;
  SELECT count(*) INTO v_exempt FROM public.kintai_invoice_item WHERE withholding_exempt;
  RAISE NOTICE '消える控え: % 行。消える「源泉の対象外」の印: % 行', v_snap, v_exempt;
END;
$$;


-- 1. 承認（4-3 の時点の中身）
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

  RETURN v_row;
END;
$$;

-- 2. 差し戻し（4-3 の時点の中身）
CREATE OR REPLACE FUNCTION private.kintai_closing_return(
  p_user_id uuid, p_month date, p_actor uuid)
RETURNS public.kintai_closing
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row  public.kintai_closing;
  v_prev text;
BEGIN
  IF p_user_id IS NULL OR p_month IS NULL THEN
    RAISE EXCEPTION 'ユーザーと月を指定してください（kintai_closing_month_invalid）'
      USING ERRCODE = '22023';
  END IF;
  IF p_actor = p_user_id THEN
    RAISE EXCEPTION '自分の締めは差し戻しできません（kintai_closing_self_operation）'
      USING ERRCODE = '42501';
  END IF;

  PERFORM pg_advisory_xact_lock(private.kintai_closing_lock_key(p_user_id, p_month));

  SELECT * INTO v_row
  FROM public.kintai_closing c
  WHERE c.user_id = p_user_id AND c.month = p_month
  FOR UPDATE;

  IF v_row.id IS NULL OR v_row.status NOT IN ('submitted', 'approved') THEN
    RAISE EXCEPTION '差し戻しできるのは提出済・承認済の締めだけです（kintai_closing_bad_status）'
      USING ERRCODE = '55000';
  END IF;
  v_prev := v_row.status;

  UPDATE public.kintai_closing c
     SET status = 'returned', returned_at = now(), returned_by = p_actor,
         approved_at = NULL, approved_by = NULL, rate = NULL, amount = NULL,
         updated_at = now()
   WHERE c.id = v_row.id
  RETURNING * INTO v_row;

  INSERT INTO public.kintai_closing_log (
    closing_id, user_id, month, action, from_status, to_status, actor, work_days, total_work_min)
  VALUES (v_row.id, p_user_id, p_month, 'return', v_prev, 'returned', p_actor,
          v_row.work_days, v_row.total_work_min);

  RETURN v_row;
END;
$$;

REVOKE ALL ON FUNCTION private.kintai_closing_approve(uuid, date, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.kintai_closing_return(uuid, date, uuid)  FROM PUBLIC, anon, authenticated;

-- 3. 見込み・計算の関数と、控えのテーブル（ポリシー・索引・自動採番も一緒に消える）
DROP FUNCTION IF EXISTS public.preview_kintai_invoice(uuid, date);
DROP FUNCTION IF EXISTS private.kintai_invoice_build(uuid, date, integer, integer, integer);
DROP TABLE IF EXISTS public.kintai_invoice_snapshot;

-- 4. 追加明細の保存の関数（4-3 の時点の中身）
CREATE OR REPLACE FUNCTION public.save_kintai_invoice_items(p_month date, p_items jsonb)
RETURNS integer
LANGUAGE plpgsql
VOLATILE
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  v_uid   uuid := auth.uid();
  v_count integer;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'ログインしていません。再ログインしてください'
      USING ERRCODE = '42501';
  END IF;
  IF p_month IS NULL OR extract(day FROM p_month) <> 1 THEN
    RAISE EXCEPTION '追加明細の月を、その月の1日で指定してください（invoice_item_month_invalid）'
      USING ERRCODE = '22023';
  END IF;
  -- OR の評価順は決まっていないため、配列かどうかを確かめてから長さ・中身を見る
  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' THEN
    RAISE EXCEPTION '追加明細の形式が正しくありません（配列ではありません）（invoice_item_invalid）'
      USING ERRCODE = '22023';
  END IF;
  IF jsonb_array_length(p_items) > 50 THEN
    RAISE EXCEPTION '追加明細は 1 か月 50 行までです（invoice_item_too_many）'
      USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_items) AS e(v) WHERE jsonb_typeof(e.v) <> 'object') THEN
    RAISE EXCEPTION '追加明細の形式が正しくありません（行がオブジェクトではありません）（invoice_item_invalid）'
      USING ERRCODE = '22023';
  END IF;

  -- その月の自分の明細を消す（締めた月なら、行があればトリガーで止まる）
  DELETE FROM public.kintai_invoice_item AS i
  WHERE i.user_id = v_uid AND i.month = p_month;

  -- 入れる（締めた月なら、トリガーで止まる）
  INSERT INTO public.kintai_invoice_item (user_id, month, kind, name, qty, unit_price, taxable, sort_order)
  SELECT v_uid, p_month, r.kind, coalesce(r.name, ''), r.qty, r.unit_price, r.taxable, (t.ord - 1)::integer
  FROM jsonb_array_elements(p_items) WITH ORDINALITY AS t(v, ord)
  CROSS JOIN LATERAL jsonb_to_record(t.v) AS r(
    kind       text,
    name       text,
    qty        numeric,
    unit_price numeric,
    taxable    boolean
  )
  ORDER BY t.ord;

  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

-- 5. 追加明細の「源泉の対象外」の列（ALTER TABLE ではトリガーは動かないので、締めた月の行でも消せる）
ALTER TABLE public.kintai_invoice_item DROP CONSTRAINT IF EXISTS kintai_invoice_item_exempt_chk;
ALTER TABLE public.kintai_invoice_item DROP COLUMN IF EXISTS withholding_exempt;

-- 後の確認（違えば全部取り消し）
DO $$
BEGIN
  IF to_regclass('public.kintai_invoice_snapshot') IS NOT NULL THEN
    RAISE EXCEPTION 'kintai_invoice_snapshot が消えていません';
  END IF;
  IF to_regprocedure('public.preview_kintai_invoice(uuid, date)') IS NOT NULL
     OR to_regprocedure('private.kintai_invoice_build(uuid, date, integer, integer, integer)') IS NOT NULL THEN
    RAISE EXCEPTION '控えの関数が消えていません';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_attribute
              WHERE attrelid = 'public.kintai_invoice_item'::regclass AND attname = 'withholding_exempt' AND NOT attisdropped) THEN
    RAISE EXCEPTION 'kintai_invoice_item.withholding_exempt が消えていません';
  END IF;
  IF (SELECT prosrc FROM pg_proc WHERE oid = 'private.kintai_closing_approve(uuid, date, uuid)'::regprocedure)
       LIKE '%kintai_invoice%'
     OR (SELECT prosrc FROM pg_proc WHERE oid = 'private.kintai_closing_return(uuid, date, uuid)'::regprocedure)
       LIKE '%kintai_invoice%'
     OR (SELECT prosrc FROM pg_proc WHERE oid = 'public.save_kintai_invoice_items(date, jsonb)'::regprocedure)
       LIKE '%withholding_exempt%' THEN
    RAISE EXCEPTION '承認・差し戻し・保存の関数が戻っていません';
  END IF;
  -- 4-3 までのものは残っている
  IF to_regclass('public.kintai_invoice_item') IS NULL
     OR to_regclass('public.kintai_closing') IS NULL
     OR has_function_privilege('authenticated', 'private.kintai_closing_approve(uuid, date, uuid)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.save_kintai_invoice_items(date, jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION '4-3 までのテーブル・関数・権限が想定と違います';
  END IF;
END;
$$;

COMMIT;
