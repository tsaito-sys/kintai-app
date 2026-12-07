-- ============================================================
-- 20261207_kintai_invoice_profile.sql（請求書の設定を DB に移す）を戻す SQL
--
--   先にすること（この順番で）:
--     1. 画面（index.html）を前の版に戻して push する
--        （新しい画面は、ここで消す列を読み書きするため、先に戻さないと請求書の設定を保存できなくなる）
--     2. このファイルを実行する
--
--   このファイルですること（1 つのトランザクション）:
--     ・源泉徴収の関数 2 つを消す
--     ・authenticated の profiles の INSERT・UPDATE を、テーブル単位に戻す（実行前と同じ）
--     ・足した 7 列を消す
--
--   注意: 消す列の値（請求先・税率・課税区分・備考・源泉徴収）は戻せない。
--         残したい場合は、実行の前に次の SELECT で控えておく:
--           SELECT id, name, inv_client, inv_tax_rate, inv_main_taxable, inv_note,
--                  inv_withholding, inv_withholding_updated_at, inv_withholding_updated_by
--           FROM public.profiles ORDER BY created_at;
--
-- 実行方法:
--   Supabase Dashboard > SQL Editor にこのファイル全体を貼り、まとめて 1 回実行する。
-- ============================================================

BEGIN;

SET LOCAL lock_timeout = '5s';

-- 前の確認と、消える値の数（参考）
DO $$
DECLARE
  v_client  bigint;
  v_note    bigint;
  v_with    bigint;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_attribute
                  WHERE attrelid = 'public.profiles'::regclass AND attname = 'inv_withholding' AND NOT attisdropped) THEN
    RAISE EXCEPTION '列 inv_withholding がありません。戻す必要はないか、すでに戻してあります';
  END IF;

  SELECT count(*) FILTER (WHERE inv_client IS NOT NULL),
         count(*) FILTER (WHERE inv_note IS NOT NULL),
         count(*) FILTER (WHERE inv_withholding)
    INTO v_client, v_note, v_with
  FROM public.profiles;
  RAISE NOTICE '消える値: 請求先 % 件・備考 % 件・源泉徴収「あり」% 件', v_client, v_note, v_with;
END;
$$;

-- 1. 関数（画面から呼ぶ関数 → 本体の順）
DROP FUNCTION IF EXISTS public.set_invoice_withholding(uuid, boolean);
DROP FUNCTION IF EXISTS private.invoice_set_withholding(uuid, boolean, uuid);

-- 2. 権限をテーブル単位に戻す（REVOKE で列ごとの権限も外れる）
REVOKE INSERT, UPDATE ON TABLE public.profiles FROM authenticated;
GRANT  INSERT, UPDATE ON TABLE public.profiles TO authenticated;

-- 3. 列（CHECK 制約も一緒に消える）
ALTER TABLE public.profiles
  DROP COLUMN IF EXISTS inv_client,
  DROP COLUMN IF EXISTS inv_tax_rate,
  DROP COLUMN IF EXISTS inv_main_taxable,
  DROP COLUMN IF EXISTS inv_note,
  DROP COLUMN IF EXISTS inv_withholding,
  DROP COLUMN IF EXISTS inv_withholding_updated_at,
  DROP COLUMN IF EXISTS inv_withholding_updated_by;

-- 後の確認（違えば全部取り消し）
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_attribute
              WHERE attrelid = 'public.profiles'::regclass AND NOT attisdropped
                AND attname IN ('inv_client', 'inv_tax_rate', 'inv_main_taxable', 'inv_note',
                                'inv_withholding', 'inv_withholding_updated_at', 'inv_withholding_updated_by')) THEN
    RAISE EXCEPTION '列が消えていません';
  END IF;
  IF to_regprocedure('public.set_invoice_withholding(uuid, boolean)') IS NOT NULL
     OR to_regprocedure('private.invoice_set_withholding(uuid, boolean, uuid)') IS NOT NULL THEN
    RAISE EXCEPTION '関数が消えていません';
  END IF;
  IF NOT has_table_privilege('authenticated', 'public.profiles', 'UPDATE')
     OR NOT has_table_privilege('authenticated', 'public.profiles', 'INSERT') THEN
    RAISE EXCEPTION 'authenticated のテーブル単位の INSERT・UPDATE が戻っていません';
  END IF;
  IF has_table_privilege('anon', 'public.profiles', 'SELECT') THEN
    RAISE EXCEPTION 'anon が profiles を読める状態になっています';
  END IF;
END;
$$;

COMMIT;
