-- ============================================================
-- 承認の時点で請求書の控えを作る（段階4-4）
--
--   このファイルですること（1 つのトランザクション）:
--     1. 追加明細（kintai_invoice_item）に「源泉の対象外」の印の列 withholding_exempt を足す
--          ・初期値は false（＝源泉の対象）。今ある行も対象になる
--          ・印を付けられるのは「その他」の行だけ（CHECK）
--          ・本人が書ける列に足す（列ごとの INSERT・UPDATE）。締めた月は今のトリガーで変えられない
--          ・保存の関数 public.save_kintai_invoice_items が withholding_exempt を読む
--            （送られなければ false。前の画面はこの項目を送らないので、対象として入る）
--     2. 控えのテーブル public.kintai_invoice_snapshot を作る（承認 1 回につき 1 行）
--          ・差し戻しでは消さずに voided_at（無効にした日時）を入れる。再承認で新しい行を足す
--          ・有効な控え（voided_at が NULL）は 1 つの締めに 1 つまで
--          ・本人と管理者が読める。書くのは承認・差し戻しの関数だけ（authenticated は SELECT だけ）
--     3. 計算の関数 private.kintai_invoice_build（請求書の中身と金額を jsonb で返す。書き込みはしない）
--     4. 承認の関数 private.kintai_closing_approve を置き換え、承認のときに控えを入れる
--          ・今までの処理（集計の計算し直し・単価・金額・状態・履歴）は変えない
--          ・源泉の対象額がマイナス・100 万円を超えるときは、承認を止める
--     5. 差し戻しの関数 private.kintai_closing_return を置き換え、有効な控えを無効にする
--     6. 管理者が承認の前に見る関数 public.preview_kintai_invoice（保存しない）
--
--   計算の決まり（calc_version 1）:
--     ・業務委託費 = floor(合計分 × 単価 ÷ 60)（kintai_closing.amount と同じ）
--     ・明細の金額 = floor(数量 × 単価)（−∞ の方へ切り捨て。画面の mulFloor と同じ）
--     ・税率が未設定なら 10、業務委託費の課税区分が未設定なら課税（画面と同じ）
--     ・源泉ありで業務委託費が課税の人の交通費：
--         税抜 = floor(金額 × 100 ÷ (100 ＋ 税率)) を「課税」として請求書に載せ、源泉の対象額にも税抜を入れる
--     ・源泉ありで業務委託費が非課税の人の交通費：実費のまま「非課税」で載せ、源泉の対象額にも実費を入れる
--     ・源泉なしの人の交通費：実費のまま「非課税」（今の請求書と同じ）
--     ・その他の行：金額そのまま（課税・非課税は本人が選んだとおり）
--     ・課税小計・非課税小計 = 業務委託費と明細を課税区分で分けた合計
--     ・消費税 = floor(課税小計 × 税率 ÷ 100)
--     ・合計 = 課税小計 ＋ 非課税小計 ＋ 消費税
--     ・源泉の対象額（源泉ありの人だけ）= 業務委託費 ＋ 交通費（上の金額）＋ 対象外の印がない「その他」の行
--         0 は通す（源泉 0）。マイナスは承認を止める。1,000,000 円を超えたら承認を止める（ちょうどは通す）
--     ・源泉徴収税額 = floor(対象額 × 1021 ÷ 10000)（10.21%）
--     ・差引ご請求金額 = 合計 − 源泉徴収税額
--
--   請求書番号・請求日・支払期限（承認の関数が決める）:
--     ・番号 = 締めの月の YYYYMM ＋ '-' ＋ その締めで何回目の承認か（3 桁。ふつうは 001。再承認で 002）
--       本人ごとに重ならない（UNIQUE (user_id, invoice_no)）
--     ・請求日 = 承認した日（日本時間）
--     ・支払期限 = 締めの月の翌月末（例：2026年12月分 → 2027-01-31）
--
--   承認を止めないもの（控えを作り、管理者の画面に注意を出す）:
--     ・請求先・発行者・振込先の文字の項目が空（控えの checks.missing に項目名が入る）
--     ・備考が空 → 画面の既定の文を控えに入れる
--
--   変えないもの:
--     ・kintai_closing・kintai_closing_log の列・制約、提出の関数、public の承認・差し戻しの関数
--       （public.approve_kintai_closing などは同じ名前・引数で private を呼ぶので、そのまま控えができる）
--     ・承認済の 2026年11月分には控えを作らない（このファイルでは何も入れない）
--
--   エラーの名前（メッセージの括弧内。画面はこの名前で見分ける）:
--     invoice_withholding_negative    源泉の対象額がマイナスのため承認できない（55000）
--     invoice_withholding_over_limit  源泉の対象額が 100 万円を超えるため承認できない（55000）
--     （preview_kintai_invoice は締めの名前 kintai_closing_admin_only・kintai_closing_month_invalid・
--       kintai_closing_no_rate を使う）
--
-- 実行方法:
--   Supabase Dashboard > SQL Editor にこのファイル全体を貼り、まとめて 1 回実行する。
--   BEGIN〜COMMIT で囲んであるので、途中でエラーになったら全部取り消される。
--   画面（index.html）より先に実行する。前の画面のままでも動く（承認すると DB 側で控えができる）
--   20261207_kintai_invoice_item.sql（段階4-3）を先に実行しておくこと
--
-- 実行後の確認: supabase/checks/kintai_invoice_snapshot_verify.sql
-- 戻す場合    : supabase/rollbacks/20261209_kintai_invoice_snapshot_rollback.sql
--               （先に画面を前の版に戻してから）
-- ============================================================

BEGIN;

-- 他の処理がテーブルを使っていたら、待ち続けずにエラーで止める
SET LOCAL lock_timeout = '5s';

-- 前提の確認（違えば全部取り消し）
DO $$
BEGIN
  IF to_regclass('public.kintai_invoice_item') IS NULL
     OR to_regprocedure('public.save_kintai_invoice_items(date, jsonb)') IS NULL THEN
    RAISE EXCEPTION '追加明細のテーブル・関数がありません（20261207_kintai_invoice_item.sql を先に実行してください）';
  END IF;
  IF to_regprocedure('private.kintai_closing_approve(uuid, date, uuid)') IS NULL
     OR to_regprocedure('private.kintai_closing_return(uuid, date, uuid)') IS NULL THEN
    RAISE EXCEPTION '締めの関数がありません（20261119_kintai_closing.sql を先に実行してください）';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_attribute
              WHERE attrelid = 'public.kintai_invoice_item'::regclass AND attname = 'withholding_exempt' AND NOT attisdropped) THEN
    RAISE EXCEPTION 'kintai_invoice_item.withholding_exempt がすでにあります。このファイルは実行済みの可能性があります';
  END IF;
  IF to_regclass('public.kintai_invoice_snapshot') IS NOT NULL THEN
    RAISE EXCEPTION 'kintai_invoice_snapshot がすでにあります。このファイルは実行済みの可能性があります';
  END IF;
  IF to_regprocedure('private.kintai_invoice_build(uuid, date, integer, integer, integer)') IS NOT NULL
     OR to_regprocedure('public.preview_kintai_invoice(uuid, date)') IS NOT NULL THEN
    RAISE EXCEPTION '控えの関数がすでにあります。このファイルは実行済みの可能性があります';
  END IF;
END;
$$;


-- ------------------------------------------------------------
-- 1. 追加明細に「源泉の対象外」の印を足す
--    ALTER TABLE ではトリガーは動かないので、締めた月の行にも false が入る（中身は変わらない）
-- ------------------------------------------------------------
ALTER TABLE public.kintai_invoice_item
  ADD COLUMN withholding_exempt boolean NOT NULL DEFAULT false;
ALTER TABLE public.kintai_invoice_item
  ADD CONSTRAINT kintai_invoice_item_exempt_chk CHECK (withholding_exempt = false OR kind = 'other');

COMMENT ON COLUMN public.kintai_invoice_item.withholding_exempt IS
  '源泉の対象外（true＝対象外）。その他の行だけ付けられる。源泉徴収ありの人の承認で使う';

GRANT INSERT (withholding_exempt) ON public.kintai_invoice_item TO authenticated;
GRANT UPDATE (withholding_exempt) ON public.kintai_invoice_item TO authenticated;

-- 保存の関数：withholding_exempt を読む（ない・null なら false）。ほかは 4-3 と同じ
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
  INSERT INTO public.kintai_invoice_item
    (user_id, month, kind, name, qty, unit_price, taxable, withholding_exempt, sort_order)
  SELECT v_uid, p_month, r.kind, coalesce(r.name, ''), r.qty, r.unit_price, r.taxable,
         coalesce(r.withholding_exempt, false), (t.ord - 1)::integer
  FROM jsonb_array_elements(p_items) WITH ORDINALITY AS t(v, ord)
  CROSS JOIN LATERAL jsonb_to_record(t.v) AS r(
    kind               text,
    name               text,
    qty                numeric,
    unit_price         numeric,
    taxable            boolean,
    withholding_exempt boolean
  )
  ORDER BY t.ord;

  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;


-- ------------------------------------------------------------
-- 2. 控えのテーブル
-- ------------------------------------------------------------
CREATE TABLE public.kintai_invoice_snapshot (
  id                  bigint GENERATED ALWAYS AS IDENTITY NOT NULL,
  closing_id          bigint NOT NULL,
  user_id             uuid NOT NULL,
  month               date NOT NULL,
  seq                 integer NOT NULL,
  invoice_no          text NOT NULL,
  issue_date          date NOT NULL,
  due_date            date NOT NULL,
  withholding         boolean NOT NULL,
  work_amount         bigint NOT NULL,
  taxable_subtotal    bigint NOT NULL,
  nontaxable_subtotal bigint NOT NULL,
  tax                 bigint NOT NULL,
  total               bigint NOT NULL,
  withholding_base    bigint NOT NULL,
  withholding_tax     bigint NOT NULL,
  billed              bigint NOT NULL,
  data                jsonb NOT NULL,
  calc_version        smallint NOT NULL,
  created_at          timestamptz NOT NULL DEFAULT now(),
  created_by          uuid,
  voided_at           timestamptz,
  voided_by           uuid,
  CONSTRAINT kintai_invoice_snapshot_pkey            PRIMARY KEY (id),
  CONSTRAINT kintai_invoice_snapshot_closing_id_fkey FOREIGN KEY (closing_id) REFERENCES public.kintai_closing(id),
  CONSTRAINT kintai_invoice_snapshot_user_id_fkey    FOREIGN KEY (user_id) REFERENCES auth.users(id),
  CONSTRAINT kintai_invoice_snapshot_closing_seq_key UNIQUE (closing_id, seq),
  CONSTRAINT kintai_invoice_snapshot_user_no_key     UNIQUE (user_id, invoice_no),
  CONSTRAINT kintai_invoice_snapshot_month_chk       CHECK (extract(day FROM month) = 1),
  CONSTRAINT kintai_invoice_snapshot_seq_chk         CHECK (seq >= 1 AND calc_version >= 1),
  CONSTRAINT kintai_invoice_snapshot_amounts_chk     CHECK (
    total = taxable_subtotal + nontaxable_subtotal + tax
    AND billed = total - withholding_tax
    AND withholding_base BETWEEN 0 AND 1000000
    AND withholding_tax >= 0
    AND (withholding OR (withholding_base = 0 AND withholding_tax = 0))),
  CONSTRAINT kintai_invoice_snapshot_voided_chk      CHECK (voided_by IS NULL OR voided_at IS NOT NULL),
  CONSTRAINT kintai_invoice_snapshot_data_chk        CHECK (jsonb_typeof(data) = 'object')
);

-- 有効な控えは 1 つの締めに 1 つまで
CREATE UNIQUE INDEX kintai_invoice_snapshot_active_key
  ON public.kintai_invoice_snapshot (closing_id) WHERE voided_at IS NULL;
CREATE INDEX kintai_invoice_snapshot_user_month_idx
  ON public.kintai_invoice_snapshot (user_id, month);

COMMENT ON TABLE public.kintai_invoice_snapshot IS
  '請求書の控え（承認 1 回につき 1 行）。承認の関数が入れ、差し戻しの関数が voided_at を入れる。画面からは読むだけ';
COMMENT ON COLUMN public.kintai_invoice_snapshot.seq IS
  'その締めで何回目の承認か（1 から）。請求書番号の末尾の 3 桁';
COMMENT ON COLUMN public.kintai_invoice_snapshot.invoice_no IS
  '請求書番号（締めの月の YYYYMM-seq 3 桁）。本人ごとに重ならない';
COMMENT ON COLUMN public.kintai_invoice_snapshot.issue_date IS
  '請求日（承認した日。日本時間）';
COMMENT ON COLUMN public.kintai_invoice_snapshot.due_date IS
  '支払期限（締めの月の翌月末）';
COMMENT ON COLUMN public.kintai_invoice_snapshot.withholding_base IS
  '源泉徴収の対象額（源泉なしの人は 0）';
COMMENT ON COLUMN public.kintai_invoice_snapshot.billed IS
  '差引ご請求金額（total − withholding_tax）';
COMMENT ON COLUMN public.kintai_invoice_snapshot.data IS
  '控えの全部の中身（請求先・発行者・振込先・備考・税の設定・業務委託費・明細・計算結果・注意）。private.kintai_invoice_build の結果に番号・請求日・期限を足したもの';
COMMENT ON COLUMN public.kintai_invoice_snapshot.voided_at IS
  '差し戻しで無効にした日時（有効な控えは NULL）';

ALTER TABLE public.kintai_invoice_snapshot ENABLE ROW LEVEL SECURITY;

-- 本人の行と、管理者は全員の行を見られる。INSERT・UPDATE・DELETE のポリシーは作らない（関数だけが書く）
CREATE POLICY kintai_invoice_snapshot_select ON public.kintai_invoice_snapshot
  FOR SELECT TO authenticated
  USING (
    (SELECT auth.uid()) = user_id
    OR ((SELECT auth.jwt()) -> 'app_metadata' ->> 'role') = 'admin'
  );

REVOKE ALL ON TABLE public.kintai_invoice_snapshot FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.kintai_invoice_snapshot TO authenticated;
REVOKE ALL ON SEQUENCE public.kintai_invoice_snapshot_id_seq FROM PUBLIC, anon, authenticated;


-- ------------------------------------------------------------
-- 3. 計算の関数（書き込みはしない。承認と見込みの両方が使う）
--    p_work_days・p_work_min・p_rate は、呼ぶ側が kintai から数えた値と profiles.inv_rate（0 より大きい）
--    返す jsonb（番号・請求日・期限は入れない）:
--      calc_version・period_from・period_to・client・issuer{…}・bank{…}・note・tax_rate・main_taxable・
--      withholding・withholding_rate_bp・work{work_days, total_work_min, rate, amount}・
--      items[{kind, name, qty, unit_price, taxable, withholding_exempt, amount, invoice_amount, invoice_taxable,
--             withholding_target, withholding_amount}]・
--      totals{taxable_subtotal, nontaxable_subtotal, tax, total, withholding_base, withholding_tax, billed}・
--      checks{missing[], tax_rate_default, main_taxable_default, note_default,
--             withholding_negative, withholding_over_limit}
-- ------------------------------------------------------------
CREATE FUNCTION private.kintai_invoice_build(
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

REVOKE ALL ON FUNCTION private.kintai_invoice_build(uuid, date, integer, integer, integer) FROM PUBLIC, anon, authenticated;


-- ------------------------------------------------------------
-- 4. 承認（提出済のときだけ）。集計を計算し直し、単価と金額を保存し、請求書の控えを入れる
--    控えを作れない（源泉の対象額がマイナス・100 万円超）ときは、承認ごと取り消す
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


-- ------------------------------------------------------------
-- 5. 差し戻し（提出済・承認済のとき）。承認の値は消し（経緯は履歴に残る）、有効な控えを無効にする（消さない）
-- ------------------------------------------------------------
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

  -- 請求書の控え：有効なものを無効にする（提出済からの差し戻しでは、有効な控えがないので何もしない）
  UPDATE public.kintai_invoice_snapshot s
     SET voided_at = now(), voided_by = p_actor
   WHERE s.closing_id = v_row.id AND s.voided_at IS NULL;

  RETURN v_row;
END;
$$;

-- CREATE OR REPLACE では権限は変わらないが、念のため同じ形にそろえる
REVOKE ALL ON FUNCTION private.kintai_closing_approve(uuid, date, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.kintai_closing_return(uuid, date, uuid)  FROM PUBLIC, anon, authenticated;


-- ------------------------------------------------------------
-- 6. 承認の前の見込み（管理者だけ。保存しない）
--    その月の kintai の今の合計と、今の単価（profiles.inv_rate）で計算する。締めの状態は見ない
--    （承認の帯は提出済のときだけ呼ぶ）。番号・請求日・期限は入らない
-- ------------------------------------------------------------
CREATE FUNCTION public.preview_kintai_invoice(p_user_id uuid, p_month date)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid  uuid := auth.uid();
  v_days integer;
  v_min  integer;
  v_rate integer;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'ログインしていません。再ログインしてください' USING ERRCODE = '42501';
  END IF;
  IF (auth.jwt() -> 'app_metadata' ->> 'role') IS DISTINCT FROM 'admin' THEN
    RAISE EXCEPTION '管理者だけが見られます（kintai_closing_admin_only）' USING ERRCODE = '42501';
  END IF;
  IF p_user_id IS NULL OR p_month IS NULL OR extract(day FROM p_month) <> 1 THEN
    RAISE EXCEPTION 'ユーザーと月（その月の1日）を指定してください（kintai_closing_month_invalid）'
      USING ERRCODE = '22023';
  END IF;

  SELECT count(DISTINCT k.date)::integer, coalesce(sum(k.work_min), 0)::integer
    INTO v_days, v_min
  FROM public.kintai k
  WHERE k.user_id = p_user_id
    AND left(k.date, 7) = to_char(p_month, 'YYYY-MM');

  SELECT p.inv_rate INTO v_rate FROM public.profiles p WHERE p.id = p_user_id;
  IF v_rate IS NULL OR v_rate <= 0 THEN
    RAISE EXCEPTION '単価（時給）が登録されていません（kintai_closing_no_rate）'
      USING ERRCODE = '55000';
  END IF;

  RETURN private.kintai_invoice_build(p_user_id, p_month, v_days, v_min, v_rate);
END;
$$;

REVOKE ALL ON FUNCTION public.preview_kintai_invoice(uuid, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.preview_kintai_invoice(uuid, date) TO authenticated;


-- 後の確認（違えば全部取り消し）
DO $$
BEGIN
  -- 追加明細の列と権限
  IF NOT has_column_privilege('authenticated', 'public.kintai_invoice_item', 'withholding_exempt', 'INSERT')
     OR NOT has_column_privilege('authenticated', 'public.kintai_invoice_item', 'withholding_exempt', 'UPDATE')
     OR has_column_privilege('anon', 'public.kintai_invoice_item', 'withholding_exempt', 'INSERT')
     OR has_column_privilege('anon', 'public.kintai_invoice_item', 'withholding_exempt', 'UPDATE') THEN
    RAISE EXCEPTION 'kintai_invoice_item.withholding_exempt の権限が想定と違います';
  END IF;

  -- 控えのテーブル：RLS・ポリシー 1 つ・authenticated は SELECT だけ・anon は何もできない
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.kintai_invoice_snapshot'::regclass) THEN
    RAISE EXCEPTION 'kintai_invoice_snapshot の RLS が有効になっていません';
  END IF;
  IF (SELECT count(*) FROM pg_policy WHERE polrelid = 'public.kintai_invoice_snapshot'::regclass) <> 1 THEN
    RAISE EXCEPTION 'kintai_invoice_snapshot のポリシーが 1 つではありません';
  END IF;
  IF NOT has_table_privilege('authenticated', 'public.kintai_invoice_snapshot', 'SELECT')
     OR has_table_privilege('authenticated', 'public.kintai_invoice_snapshot', 'INSERT')
     OR has_table_privilege('authenticated', 'public.kintai_invoice_snapshot', 'UPDATE')
     OR has_table_privilege('authenticated', 'public.kintai_invoice_snapshot', 'DELETE')
     OR has_table_privilege('authenticated', 'public.kintai_invoice_snapshot', 'TRUNCATE')
     OR has_table_privilege('anon', 'public.kintai_invoice_snapshot', 'SELECT') THEN
    RAISE EXCEPTION 'kintai_invoice_snapshot の権限が想定と違います';
  END IF;

  -- 関数の権限
  IF has_function_privilege('authenticated', 'private.kintai_invoice_build(uuid, date, integer, integer, integer)', 'EXECUTE')
     OR has_function_privilege('anon', 'private.kintai_invoice_build(uuid, date, integer, integer, integer)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.preview_kintai_invoice(uuid, date)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.preview_kintai_invoice(uuid, date)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'private.kintai_closing_approve(uuid, date, uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'private.kintai_closing_return(uuid, date, uuid)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.save_kintai_invoice_items(date, jsonb)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.save_kintai_invoice_items(date, jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION '控え・追加明細の関数の実行権限が想定と違います';
  END IF;

  -- 承認・差し戻しの関数が置き換わっている
  IF (SELECT prosrc FROM pg_proc WHERE oid = 'private.kintai_closing_approve(uuid, date, uuid)'::regprocedure)
       NOT LIKE '%kintai_invoice_build%'
     OR (SELECT prosrc FROM pg_proc WHERE oid = 'private.kintai_closing_return(uuid, date, uuid)'::regprocedure)
       NOT LIKE '%kintai_invoice_snapshot%' THEN
    RAISE EXCEPTION '承認・差し戻しの関数が置き換わっていません';
  END IF;

  -- 承認済の 2026年11月分などに、控えは入れていない
  IF EXISTS (SELECT 1 FROM public.kintai_invoice_snapshot) THEN
    RAISE EXCEPTION '控えの行がすでにあります（このファイルでは入れないはず）';
  END IF;
END;
$$;

COMMIT;
