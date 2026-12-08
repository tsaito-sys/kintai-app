-- ============================================================
-- 20261207_kintai_invoice_item.sql（月ごとの追加明細を DB に保存する）を戻す SQL
--
--   先にすること（この順番で）:
--     1. 画面（index.html）を前の版に戻して push する
--        （新しい画面は、ここで消すテーブルと関数を使うため、先に戻さないと追加明細の読み込み・保存・請求書の作成が失敗する）
--     2. このファイルを実行する
--
--   このファイルですること（1 つのトランザクション）:
--     ・トリガー → 関数（保存・トリガー・確認）→ テーブルの順に消す
--
--   注意: 追加明細はすべて消え、戻せない。
--         残したい場合は、実行の前に次の SELECT で控えておく:
--           SELECT i.user_id, p.name, i.month, i.sort_order, i.kind, i.name AS item_name,
--                  i.qty, i.unit_price, i.taxable, i.created_at, i.updated_at
--           FROM public.kintai_invoice_item i
--           LEFT JOIN public.profiles p ON p.id = i.user_id
--           ORDER BY i.user_id, i.month, i.sort_order;
--
-- 実行方法:
--   Supabase Dashboard > SQL Editor にこのファイル全体を貼り、まとめて 1 回実行する。
-- ============================================================

BEGIN;

SET LOCAL lock_timeout = '5s';

-- 前の確認と、消える行の数（参考）
DO $$
DECLARE
  v_rows  bigint;
  v_users bigint;
BEGIN
  IF to_regclass('public.kintai_invoice_item') IS NULL THEN
    RAISE EXCEPTION 'kintai_invoice_item がありません。戻す必要はないか、すでに戻してあります';
  END IF;

  SELECT count(*), count(DISTINCT user_id) INTO v_rows, v_users FROM public.kintai_invoice_item;
  RAISE NOTICE '消える追加明細: % 行（% 人分）', v_rows, v_users;
END;
$$;

-- 1. トリガー
DROP TRIGGER IF EXISTS kintai_invoice_item_guard ON public.kintai_invoice_item;

-- 2. 関数
DROP FUNCTION IF EXISTS public.save_kintai_invoice_items(date, jsonb);
DROP FUNCTION IF EXISTS public.kintai_invoice_item_guard();
DROP FUNCTION IF EXISTS private.kintai_invoice_item_assert_month_open(uuid, date);

-- 3. テーブル（ポリシー・索引・自動採番も一緒に消える）
DROP TABLE IF EXISTS public.kintai_invoice_item;

-- 後の確認（違えば全部取り消し）
DO $$
BEGIN
  IF to_regclass('public.kintai_invoice_item') IS NOT NULL THEN
    RAISE EXCEPTION 'kintai_invoice_item が消えていません';
  END IF;
  IF to_regprocedure('public.save_kintai_invoice_items(date, jsonb)') IS NOT NULL
     OR to_regprocedure('public.kintai_invoice_item_guard()') IS NOT NULL
     OR to_regprocedure('private.kintai_invoice_item_assert_month_open(uuid, date)') IS NOT NULL THEN
    RAISE EXCEPTION '追加明細の関数が消えていません';
  END IF;
  -- 締めのテーブル・関数は残っている（このファイルでは触らない）
  IF to_regclass('public.kintai_closing') IS NULL
     OR to_regprocedure('private.kintai_month_is_closed(uuid, text)') IS NULL THEN
    RAISE EXCEPTION '締めのテーブル・関数が見つかりません（このファイルでは消さないはず）';
  END IF;
END;
$$;

COMMIT;
