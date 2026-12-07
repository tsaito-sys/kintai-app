-- ============================================================
-- 請求書の設定を DB に移す（段階4-2）
--   請求先会社名・消費税率・業務委託費の課税区分・いつもの備考・源泉徴収の有無を profiles に置く
--
--   このファイルですること（1 つのトランザクション）:
--     ・public.profiles に列を足す（すでにある行は、源泉徴収「なし」、ほかは NULL＝未設定）
--         inv_client                 text        請求先会社名（200 文字以内）
--         inv_tax_rate               integer     消費税率（0〜100 の整数）
--         inv_main_taxable           boolean     業務委託費の課税区分（true＝課税、false＝非課税）
--         inv_note                   text        いつもの備考（1000 文字以内）
--         inv_withholding            boolean     源泉徴収の有無（NOT NULL・既定値 false＝なし）。管理者だけが書く
--         inv_withholding_updated_at timestamptz 源泉徴収を最後に変えた日時
--         inv_withholding_updated_by uuid        源泉徴収を最後に変えた管理者（別システムからの操作に備え、参照なし）
--     ・authenticated の profiles の INSERT・UPDATE を、テーブル単位から列ごとにする
--         INSERT: id・name だけ（画面の新規登録が使う列）
--         UPDATE: name・今の inv_* 13 列・上の 4 列（請求先・税率・課税区分・備考）
--         → 本人は、源泉徴収の 3 列を書けない。SELECT・DELETE は今のまま（本人は自分の源泉徴収を読める）
--     ・源泉徴収を書く関数を作る
--         private.invoice_set_withholding(p_user_id, p_withholding, p_actor)  処理の本体
--         public.set_invoice_withholding(p_user_id, p_withholding)            画面から呼ぶ（管理者だけ）
--
--   変えないもの:
--     ・profiles の RLS ポリシー（本人と管理者が読める。本人だけが自分の行を足せる・書ける）
--     ・締めのテーブル・承認の関数（承認が profiles から読むのは inv_rate だけ）
--
--   エラーの名前（メッセージの括弧内。画面はこの名前で見分ける）:
--     invoice_admin_only           管理者でない人が源泉徴収を変えようとした（42501）
--     invoice_profile_not_found    その人の profiles の行がない（P0002）
--     invoice_withholding_invalid  ユーザーか値が指定されていない（22023）
--
--   注意:
--     ・あとで profiles に列を足して本人に書かせるときは、GRANT UPDATE (列) も足すこと
--       （テーブル単位の UPDATE がなくなるため、足さないと本人の保存が権限エラーになる）
--
-- 実行方法:
--   Supabase Dashboard > SQL Editor にこのファイル全体を貼り、まとめて 1 回実行する。
--   BEGIN〜COMMIT で囲んであるので、途中でエラーになったら全部取り消される。
--   画面（index.html）より先に実行する。前の画面のままでも動く（前の画面が書く列の UPDATE は残す）
--
-- 実行後の確認: supabase/checks/kintai_invoice_profile_verify.sql
-- 戻す場合    : supabase/rollbacks/20261207_kintai_invoice_profile_rollback.sql
--               （先に画面を前の版に戻してから）
-- ============================================================

BEGIN;

-- 他の処理がテーブルを使っていたら、待ち続けずにエラーで止める
SET LOCAL lock_timeout = '5s';

-- 前提の確認（違えば全部取り消し）
DO $$
DECLARE
  v_extra text;
  v_rows  bigint;
BEGIN
  IF to_regclass('public.profiles') IS NULL THEN
    RAISE EXCEPTION 'public.profiles がありません';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_attribute
              WHERE attrelid = 'public.profiles'::regclass AND NOT attisdropped
                AND attname IN ('inv_client', 'inv_tax_rate', 'inv_main_taxable', 'inv_note',
                                'inv_withholding', 'inv_withholding_updated_at', 'inv_withholding_updated_by')) THEN
    RAISE EXCEPTION '足す列がすでにあります。このファイルは実行済みの可能性があります';
  END IF;
  -- 列ごとの権限にすると、ここにない列は本人が書けなくなる。知らない列があれば止めて確かめる
  SELECT string_agg(attname::text, ', ' ORDER BY attnum) INTO v_extra
  FROM pg_attribute
  WHERE attrelid = 'public.profiles'::regclass AND attnum > 0 AND NOT attisdropped
    AND attname NOT IN ('id', 'name', 'created_at',
                        'inv_issuer', 'inv_zip', 'inv_address', 'inv_tel', 'inv_email', 'inv_invoice_reg',
                        'inv_rate', 'inv_bank', 'inv_branch', 'inv_branch_no', 'inv_account_type',
                        'inv_account_no', 'inv_account_name');
  IF v_extra IS NOT NULL THEN
    RAISE EXCEPTION 'profiles に想定していない列があります: %（列ごとの権限にすると本人が書けなくなるため止めました）', v_extra;
  END IF;
  IF NOT has_table_privilege('authenticated', 'public.profiles', 'UPDATE')
     OR NOT has_table_privilege('authenticated', 'public.profiles', 'INSERT') THEN
    RAISE EXCEPTION 'authenticated にテーブル単位の INSERT・UPDATE がありません（今の状態と違います。実行済みの可能性があります）';
  END IF;
  IF to_regprocedure('public.set_invoice_withholding(uuid, boolean)') IS NOT NULL
     OR to_regprocedure('private.invoice_set_withholding(uuid, boolean, uuid)') IS NOT NULL THEN
    RAISE EXCEPTION '源泉徴収の関数がすでにあります。このファイルは実行済みの可能性があります';
  END IF;

  SELECT count(*) INTO v_rows FROM public.profiles;
  RAISE NOTICE 'profiles の行の数: %（すべて源泉徴収「なし」、請求先・税率・課税区分・備考は未設定で始まる）', v_rows;
END;
$$;


-- ------------------------------------------------------------
-- 1. 列
-- ------------------------------------------------------------
ALTER TABLE public.profiles
  ADD COLUMN inv_client                 text,
  ADD COLUMN inv_tax_rate               integer,
  ADD COLUMN inv_main_taxable           boolean,
  ADD COLUMN inv_note                   text,
  ADD COLUMN inv_withholding            boolean NOT NULL DEFAULT false,
  ADD COLUMN inv_withholding_updated_at timestamptz,
  ADD COLUMN inv_withholding_updated_by uuid,
  ADD CONSTRAINT profiles_inv_client_len_chk   CHECK (char_length(inv_client) <= 200),
  ADD CONSTRAINT profiles_inv_tax_rate_chk     CHECK (inv_tax_rate BETWEEN 0 AND 100),
  ADD CONSTRAINT profiles_inv_note_len_chk     CHECK (char_length(inv_note) <= 1000);

COMMENT ON COLUMN public.profiles.inv_client IS
  '請求先会社名（1人1社）。NULL は未設定';
COMMENT ON COLUMN public.profiles.inv_tax_rate IS
  '消費税率（%。0〜100 の整数）。NULL は未設定（画面は 10 を出す）';
COMMENT ON COLUMN public.profiles.inv_main_taxable IS
  '業務委託費の課税区分（true＝課税、false＝非課税）。NULL は未設定（画面は課税を出す）';
COMMENT ON COLUMN public.profiles.inv_note IS
  '請求書のいつもの備考。NULL は未設定';
COMMENT ON COLUMN public.profiles.inv_withholding IS
  '源泉徴収の有無（true＝あり）。管理者だけが set_invoice_withholding で書く。本人は読むだけ';
COMMENT ON COLUMN public.profiles.inv_withholding_updated_at IS
  '源泉徴収を最後に変えた日時（set_invoice_withholding が書く。値が変わったときだけ）';
COMMENT ON COLUMN public.profiles.inv_withholding_updated_by IS
  '源泉徴収を最後に変えた管理者（set_invoice_withholding が書く。参照なし）';


-- ------------------------------------------------------------
-- 2. 権限（INSERT・UPDATE を列ごとにする）
--    REVOKE はテーブル単位の権限と、すでにある列ごとの権限を両方外す
-- ------------------------------------------------------------
REVOKE INSERT, UPDATE ON TABLE public.profiles FROM authenticated;

GRANT INSERT (id, name) ON public.profiles TO authenticated;
GRANT UPDATE (name,
              inv_issuer, inv_zip, inv_address, inv_tel, inv_email, inv_invoice_reg, inv_rate,
              inv_bank, inv_branch, inv_branch_no, inv_account_type, inv_account_no, inv_account_name,
              inv_client, inv_tax_rate, inv_main_taxable, inv_note)
  ON public.profiles TO authenticated;


-- ------------------------------------------------------------
-- 3. 源泉徴収を書く関数
-- ------------------------------------------------------------

-- 処理の本体（あとで別システムからも使えるよう、操作する人を引数で受け取る）
--   値が変わったときだけ、変えた日時と人を書く。戻り値は変えた後の値
CREATE FUNCTION private.invoice_set_withholding(
  p_user_id uuid, p_withholding boolean, p_actor uuid)
RETURNS boolean
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_now boolean;
BEGIN
  IF p_user_id IS NULL OR p_withholding IS NULL THEN
    RAISE EXCEPTION 'ユーザーと源泉徴収の有無を指定してください（invoice_withholding_invalid）'
      USING ERRCODE = '22023';
  END IF;

  SELECT p.inv_withholding INTO v_now
  FROM public.profiles p
  WHERE p.id = p_user_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'このユーザーはプロフィール（名前）が未登録のため、源泉徴収を設定できません（invoice_profile_not_found）'
      USING ERRCODE = 'P0002';
  END IF;

  IF v_now IS DISTINCT FROM p_withholding THEN
    UPDATE public.profiles p
       SET inv_withholding = p_withholding,
           inv_withholding_updated_at = now(),
           inv_withholding_updated_by = p_actor
     WHERE p.id = p_user_id;
  END IF;

  RETURN p_withholding;
END;
$$;

-- 画面から呼ぶ（管理者だけ）
CREATE FUNCTION public.set_invoice_withholding(p_user_id uuid, p_withholding boolean)
RETURNS boolean
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'ログインしていません。再ログインしてください' USING ERRCODE = '42501';
  END IF;
  IF (auth.jwt() -> 'app_metadata' ->> 'role') IS DISTINCT FROM 'admin' THEN
    RAISE EXCEPTION '管理者だけが源泉徴収を設定できます（invoice_admin_only）' USING ERRCODE = '42501';
  END IF;
  RETURN private.invoice_set_withholding(p_user_id, p_withholding, v_uid);
END;
$$;

REVOKE ALL ON FUNCTION private.invoice_set_withholding(uuid, boolean, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.set_invoice_withholding(uuid, boolean)        FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_invoice_withholding(uuid, boolean)     TO authenticated;


-- 後の確認（違えば全部取り消し）
DO $$
BEGIN
  -- 列
  IF (SELECT count(*) FROM pg_attribute
       WHERE attrelid = 'public.profiles'::regclass AND NOT attisdropped
         AND attname IN ('inv_client', 'inv_tax_rate', 'inv_main_taxable', 'inv_note',
                         'inv_withholding', 'inv_withholding_updated_at', 'inv_withholding_updated_by')) <> 7 THEN
    RAISE EXCEPTION '列が 7 つできていません';
  END IF;
  IF EXISTS (SELECT 1 FROM public.profiles WHERE inv_withholding) THEN
    RAISE EXCEPTION '源泉徴収「あり」の行があります（すべて「なし」で始まるはず）';
  END IF;

  -- 本人は源泉徴収の 3 列を書けない
  IF has_table_privilege('authenticated', 'public.profiles', 'UPDATE')
     OR has_table_privilege('authenticated', 'public.profiles', 'INSERT')
     OR has_column_privilege('authenticated', 'public.profiles', 'inv_withholding', 'UPDATE')
     OR has_column_privilege('authenticated', 'public.profiles', 'inv_withholding', 'INSERT')
     OR has_column_privilege('authenticated', 'public.profiles', 'inv_withholding_updated_at', 'UPDATE')
     OR has_column_privilege('authenticated', 'public.profiles', 'inv_withholding_updated_by', 'UPDATE') THEN
    RAISE EXCEPTION 'authenticated が源泉徴収の列を書ける状態になっています';
  END IF;

  -- 前の画面が書く列（name と今の inv_* 13 列）と新しい 4 列は書ける。新規登録の id・name は足せる
  IF NOT (has_column_privilege('authenticated', 'public.profiles', 'name',             'UPDATE')
      AND has_column_privilege('authenticated', 'public.profiles', 'inv_issuer',       'UPDATE')
      AND has_column_privilege('authenticated', 'public.profiles', 'inv_zip',          'UPDATE')
      AND has_column_privilege('authenticated', 'public.profiles', 'inv_address',      'UPDATE')
      AND has_column_privilege('authenticated', 'public.profiles', 'inv_tel',          'UPDATE')
      AND has_column_privilege('authenticated', 'public.profiles', 'inv_email',        'UPDATE')
      AND has_column_privilege('authenticated', 'public.profiles', 'inv_invoice_reg',  'UPDATE')
      AND has_column_privilege('authenticated', 'public.profiles', 'inv_rate',         'UPDATE')
      AND has_column_privilege('authenticated', 'public.profiles', 'inv_bank',         'UPDATE')
      AND has_column_privilege('authenticated', 'public.profiles', 'inv_branch',       'UPDATE')
      AND has_column_privilege('authenticated', 'public.profiles', 'inv_branch_no',    'UPDATE')
      AND has_column_privilege('authenticated', 'public.profiles', 'inv_account_type', 'UPDATE')
      AND has_column_privilege('authenticated', 'public.profiles', 'inv_account_no',   'UPDATE')
      AND has_column_privilege('authenticated', 'public.profiles', 'inv_account_name', 'UPDATE')
      AND has_column_privilege('authenticated', 'public.profiles', 'inv_client',       'UPDATE')
      AND has_column_privilege('authenticated', 'public.profiles', 'inv_tax_rate',     'UPDATE')
      AND has_column_privilege('authenticated', 'public.profiles', 'inv_main_taxable', 'UPDATE')
      AND has_column_privilege('authenticated', 'public.profiles', 'inv_note',         'UPDATE')
      AND has_column_privilege('authenticated', 'public.profiles', 'id',               'INSERT')
      AND has_column_privilege('authenticated', 'public.profiles', 'name',             'INSERT')
      AND has_table_privilege('authenticated', 'public.profiles', 'SELECT')) THEN
    RAISE EXCEPTION 'authenticated が書けるはずの列を書けません（前の画面の保存が失敗する）';
  END IF;

  -- anon は何もできない（20261116 で外したまま）
  IF has_table_privilege('anon', 'public.profiles', 'SELECT')
     OR has_column_privilege('anon', 'public.profiles', 'inv_withholding', 'SELECT')
     OR has_column_privilege('anon', 'public.profiles', 'inv_client', 'UPDATE') THEN
    RAISE EXCEPTION 'anon が profiles を読める、または書ける状態になっています';
  END IF;

  -- 関数の権限
  IF NOT has_function_privilege('authenticated', 'public.set_invoice_withholding(uuid, boolean)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.set_invoice_withholding(uuid, boolean)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'private.invoice_set_withholding(uuid, boolean, uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'private.invoice_set_withholding(uuid, boolean, uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION '源泉徴収の関数の実行権限が想定と違います';
  END IF;
END;
$$;

COMMIT;
