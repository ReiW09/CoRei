-- ============================================================================
-- Migrasi Keamanan & Konsistensi CoRei (Tahap 2)
-- Jalankan SELURUH script ini di Supabase SQL Editor.
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- 1. Pastikan create_customer_order menolak menu yang nonaktif (is_active = FALSE)
--    serta memvalidasi qty dengan aman.
CREATE OR REPLACE FUNCTION public.create_customer_order(
    p_customer_name TEXT,
    p_payment_method TEXT,
    p_items JSONB,
    p_table_label TEXT DEFAULT ''
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    cafe UUID;
    menu_item JSONB;
    variant_record public.menu_variants%ROWTYPE;
    qty_text TEXT;
    item_qty INTEGER;
    calculated_total INTEGER := 0;
    normalized_items JSONB := '[]'::JSONB;
    temp_value TEXT;
    ice_value TEXT;
    sweet_value TEXT;
    local_month TEXT;
    next_queue_number INTEGER;
    generated_public_id TEXT := REPLACE(gen_random_uuid()::TEXT, '-', '');
    created_order_id UUID;
BEGIN
    IF p_customer_name IS NULL OR length(trim(p_customer_name)) NOT BETWEEN 1 AND 40 THEN
        RAISE EXCEPTION 'Nama wajib diisi dulu ya.' USING ERRCODE = '22023';
    END IF;
    IF p_payment_method IS NULL OR p_payment_method NOT IN ('QRIS', 'Cash') THEN
        RAISE EXCEPTION 'Pilih cara bayar dulu ya (QRIS atau Cash).' USING ERRCODE = '22023';
    END IF;
    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array'
       OR jsonb_array_length(p_items) NOT BETWEEN 1 AND 50 THEN
        RAISE EXCEPTION 'Isi pesanan tidak valid.' USING ERRCODE = '22023';
    END IF;

    SELECT id INTO STRICT cafe
    FROM public.cafes
    WHERE slug = 'corei';

    FOR menu_item IN SELECT value FROM jsonb_array_elements(p_items)
    LOOP
        SELECT * INTO variant_record
        FROM public.menu_variants
        WHERE id = menu_item->>'variant_id'
          AND is_active = TRUE;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Menu sudah tidak tersedia.' USING ERRCODE = '22023';
        END IF;

        qty_text := menu_item->>'qty';
        IF qty_text IS NULL OR qty_text !~ '^\d+$' THEN
            RAISE EXCEPTION 'Jumlah menu harus antara 1 sampai 20.' USING ERRCODE = '22023';
        END IF;
        item_qty := qty_text::INTEGER;
        IF item_qty NOT BETWEEN 1 AND 20 THEN
            RAISE EXCEPTION 'Jumlah menu harus antara 1 sampai 20.' USING ERRCODE = '22023';
        END IF;

        temp_value := NULLIF(menu_item->>'temp', '');
        ice_value := NULLIF(menu_item->>'ice', '');
        sweet_value := NULLIF(menu_item->>'sweet', '');

        IF variant_record.has_temperature THEN
            IF temp_value IS NULL OR temp_value NOT IN ('Ice', 'Hot') THEN
                RAISE EXCEPTION 'Pilihan suhu tidak valid.' USING ERRCODE = '22023';
            END IF;
        ELSIF temp_value IS NOT NULL THEN
            RAISE EXCEPTION 'Menu ini tidak menyediakan pilihan suhu.' USING ERRCODE = '22023';
        END IF;

        IF variant_record.has_ice AND (NOT variant_record.has_temperature OR temp_value = 'Ice') THEN
            IF ice_value IS NULL OR ice_value NOT IN ('Less ice', 'Normal ice', 'More ice') THEN
                RAISE EXCEPTION 'Pilihan es tidak valid.' USING ERRCODE = '22023';
            END IF;
        ELSIF ice_value IS NOT NULL THEN
            RAISE EXCEPTION 'Menu ini tidak menyediakan pilihan es tersebut.' USING ERRCODE = '22023';
        END IF;

        IF variant_record.has_sweetness THEN
            IF sweet_value IS NULL OR sweet_value NOT IN ('Less sweet', 'Normal sweet', 'Sweet') THEN
                RAISE EXCEPTION 'Pilihan manis tidak valid.' USING ERRCODE = '22023';
            END IF;
        ELSIF sweet_value IS NOT NULL THEN
            RAISE EXCEPTION 'Menu ini tidak menyediakan pilihan manis.' USING ERRCODE = '22023';
        END IF;

        calculated_total := calculated_total + variant_record.price * item_qty;
        normalized_items := normalized_items || jsonb_build_array(
            jsonb_build_object(
                'productName', variant_record.product_name,
                'variantLabel', variant_record.variant_label,
                'variantId', variant_record.id,
                'qty', item_qty,
                'price', variant_record.price,
                'temp', temp_value,
                'ice', CASE
                    WHEN variant_record.has_ice AND (NOT variant_record.has_temperature OR temp_value = 'Ice') THEN ice_value
                    ELSE NULL
                END,
                'sweet', sweet_value,
                'note', LEFT(COALESCE(menu_item->>'note', ''), 80)
            )
        );
    END LOOP;

    local_month := TO_CHAR(NOW() AT TIME ZONE 'Asia/Jakarta', 'YYYY-MM');
    PERFORM pg_advisory_xact_lock(
        hashtextextended(cafe::TEXT || ':' || local_month, 0)
    );

    SELECT COALESCE(MAX(queue_number), 0) + 1 INTO next_queue_number
    FROM public.orders
    WHERE cafe_id = cafe
      AND TO_CHAR(created_at AT TIME ZONE 'Asia/Jakarta', 'YYYY-MM') = local_month;

    INSERT INTO public.orders (
        public_id, cafe_id, queue_number, customer_name, table_label,
        payment_method, items, subtotal, discount, total
    )
    VALUES (
        generated_public_id, cafe, next_queue_number, trim(p_customer_name),
        LEFT(COALESCE(p_table_label, ''), 20), p_payment_method,
        normalized_items, calculated_total, 0, calculated_total
    )
    RETURNING id INTO created_order_id;

    RETURN jsonb_build_object(
        'public_id', generated_public_id,
        'queue_number', next_queue_number,
        'total', calculated_total,
        'items', normalized_items,
        'status', 'baru',
        'payment_status', 'belum_bayar'
    );
END;
$$;

REVOKE ALL ON FUNCTION public.create_customer_order(TEXT, TEXT, JSONB, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_customer_order(TEXT, TEXT, JSONB, TEXT) TO anon, authenticated;

-- 2. Keunikan nama member case-insensitive + guard poin <= 0 + antrean bulanan reward
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM public.customer_memberships
        GROUP BY cafe_id, lower(btrim(name))
        HAVING count(*) > 1
    ) THEN
        EXECUTE 'CREATE UNIQUE INDEX IF NOT EXISTS customer_memberships_cafe_lower_name_uidx ON public.customer_memberships (cafe_id, lower(btrim(name)))';
    ELSE
        RAISE NOTICE 'Ditemukan duplikat nama member beda huruf besar/kecil; index unik case-insensitive belum dibuat sampai duplikat dirapikan.';
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.register_customer_member(p_name TEXT, p_pin TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
AS $$
DECLARE
    v_cafe UUID;
    v_name TEXT;
BEGIN
    v_name := btrim(regexp_replace(COALESCE(p_name, ''), '\s+', ' ', 'g'));
    IF length(v_name) NOT BETWEEN 2 AND 40 THEN
        RAISE EXCEPTION 'Nama harus 2 sampai 40 karakter.' USING ERRCODE = '22023';
    END IF;
    IF COALESCE(p_pin, '') !~ '^\d{4,6}$' THEN
        RAISE EXCEPTION 'PIN harus 4 sampai 6 angka.' USING ERRCODE = '22023';
    END IF;

    SELECT id INTO STRICT v_cafe FROM public.cafes WHERE slug = 'corei';

    IF EXISTS (
        SELECT 1
        FROM public.customer_memberships
        WHERE cafe_id = v_cafe
          AND lower(btrim(name)) = lower(v_name)
    ) THEN
        RAISE EXCEPTION 'Nama membership sudah terdaftar. Gunakan menu Masuk.' USING ERRCODE = '23505';
    END IF;

    INSERT INTO public.customer_memberships (cafe_id, name, pin_hash)
    VALUES (v_cafe, v_name, extensions.crypt(p_pin, extensions.gen_salt('bf')));

    RETURN jsonb_build_object('name', v_name, 'points', 0);
EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'Nama membership sudah terdaftar. Gunakan menu Masuk.' USING ERRCODE = '23505';
END;
$$;

CREATE OR REPLACE FUNCTION public.login_customer_member(p_name TEXT, p_pin TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
AS $$
DECLARE
    v_cafe UUID;
    v_member public.customer_memberships%ROWTYPE;
BEGIN
    SELECT id INTO STRICT v_cafe FROM public.cafes WHERE slug = 'corei';
    SELECT * INTO v_member
    FROM public.customer_memberships
    WHERE cafe_id = v_cafe
      AND lower(btrim(name)) = lower(btrim(COALESCE(p_name, '')))
    ORDER BY created_at ASC
    LIMIT 1;

    IF NOT FOUND OR NOT extensions.crypt(COALESCE(p_pin, ''), v_member.pin_hash) = v_member.pin_hash THEN
        RETURN NULL;
    END IF;
    RETURN jsonb_build_object('name', v_member.name, 'points', v_member.points);
END;
$$;

CREATE OR REPLACE FUNCTION public.award_completed_order_membership_points(p_order_id UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_order public.orders%ROWTYPE;
    v_member public.customer_memberships%ROWTYPE;
    v_points INTEGER;
BEGIN
    SELECT * INTO v_order FROM public.orders WHERE id = p_order_id;
    IF NOT FOUND OR v_order.status <> 'selesai' OR COALESCE(v_order.total, 0) <= 0 THEN
        RETURN;
    END IF;

    SELECT * INTO v_member
    FROM public.customer_memberships
    WHERE cafe_id = v_order.cafe_id
      AND lower(btrim(name)) = lower(btrim(v_order.customer_name))
    ORDER BY created_at ASC
    LIMIT 1;
    IF NOT FOUND THEN
        RETURN;
    END IF;

    IF EXISTS (
        SELECT 1 FROM public.membership_point_transactions
        WHERE member_id = v_member.id AND order_id = v_order.id
    ) THEN
        RETURN;
    END IF;

    v_points := floor(v_order.total / 10.0)::INTEGER;
    IF v_points <= 0 THEN
        RETURN;
    END IF;

    UPDATE public.customer_memberships
    SET points = points + v_points
    WHERE id = v_member.id;

    INSERT INTO public.membership_point_transactions(member_id, order_id, points, description)
    VALUES (v_member.id, v_order.id, v_points, 'Poin pesanan ' || v_order.public_id);
END;
$$;

CREATE OR REPLACE FUNCTION public.claim_customer_order_points(p_name TEXT, p_pin TEXT, p_public_id TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
AS $$
DECLARE
    v_cafe UUID;
    v_member public.customer_memberships%ROWTYPE;
    v_order public.orders%ROWTYPE;
    v_points INTEGER;
    v_new_points INTEGER;
BEGIN
    SELECT id INTO STRICT v_cafe FROM public.cafes WHERE slug = 'corei';
    SELECT * INTO v_member
    FROM public.customer_memberships
    WHERE cafe_id = v_cafe
      AND lower(btrim(name)) = lower(btrim(COALESCE(p_name, '')))
    ORDER BY created_at ASC
    LIMIT 1;

    IF NOT FOUND OR NOT extensions.crypt(COALESCE(p_pin, ''), v_member.pin_hash) = v_member.pin_hash THEN
        RETURN jsonb_build_object('success', false, 'message', 'PIN salah.');
    END IF;

    SELECT * INTO v_order FROM public.orders WHERE public_id = p_public_id AND cafe_id = v_cafe;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'message', 'Pesanan tidak ditemukan.');
    END IF;
    IF lower(trim(v_order.customer_name)) <> lower(trim(v_member.name)) THEN
        RETURN jsonb_build_object('success', false, 'message', 'Pesanan ini tidak terdaftar atas nama member yang sama.');
    END IF;
    IF v_order.status <> 'selesai' THEN
        RETURN jsonb_build_object('success', false, 'message', 'Poin baru bisa ditambahkan setelah pesanan selesai.');
    END IF;
    IF COALESCE(v_order.total, 0) <= 0 THEN
        RETURN jsonb_build_object('success', true, 'points', v_member.points, 'earned', 0, 'message', 'Pesanan reward tidak menghasilkan poin.');
    END IF;
    IF EXISTS (SELECT 1 FROM public.membership_point_transactions WHERE member_id = v_member.id AND order_id = v_order.id) THEN
        SELECT points INTO v_new_points FROM public.customer_memberships WHERE id = v_member.id;
        RETURN jsonb_build_object('success', true, 'points', v_new_points, 'earned', 0, 'message', 'Poin untuk pesanan ini sudah ditambahkan.');
    END IF;

    v_points := floor(v_order.total / 10.0)::INTEGER;
    IF v_points <= 0 THEN
        RETURN jsonb_build_object('success', true, 'points', v_member.points, 'earned', 0, 'message', 'Nilai pesanan belum cukup untuk mendapatkan poin.');
    END IF;

    UPDATE public.customer_memberships
    SET points = points + v_points
    WHERE id = v_member.id
    RETURNING points INTO v_new_points;

    INSERT INTO public.membership_point_transactions(member_id, order_id, points, description)
    VALUES (v_member.id, v_order.id, v_points, 'Poin pesanan ' || p_public_id);

    RETURN jsonb_build_object('success', true, 'points', v_new_points, 'earned', v_points, 'message', 'Poin berhasil ditambahkan.');
END;
$$;

CREATE OR REPLACE FUNCTION public.redeem_customer_member_points(
    p_name TEXT,
    p_pin TEXT,
    p_reward TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
AS $$
DECLARE
    v_cafe UUID;
    v_member public.customer_memberships%ROWTYPE;
    v_reward_cost INTEGER;
    v_new_points INTEGER;
    v_code TEXT;
    v_variant_id TEXT;
    v_variant public.menu_variants%ROWTYPE;
    v_public_id TEXT;
    v_queue_number INTEGER;
    v_order_id UUID;
    v_local_month TEXT;
    v_reward_items JSONB;
BEGIN
    SELECT id INTO STRICT v_cafe FROM public.cafes WHERE slug = 'corei';
    SELECT * INTO v_member
    FROM public.customer_memberships
    WHERE cafe_id = v_cafe
      AND lower(btrim(name)) = lower(btrim(COALESCE(p_name, '')))
    ORDER BY created_at ASC
    LIMIT 1;

    IF NOT FOUND OR NOT extensions.crypt(COALESCE(p_pin, ''), v_member.pin_hash) = v_member.pin_hash THEN
        RETURN jsonb_build_object('success', false, 'message', 'PIN salah.');
    END IF;

    v_variant_id := CASE upper(trim(COALESCE(p_reward, '')))
        WHEN 'AMERICANO' THEN 'americano-cup'
        WHEN 'WHITE LATTE' THEN 'latte-cup'
        WHEN 'AREN' THEN 'aren-cup'
        ELSE NULL
    END;
    v_reward_cost := CASE upper(trim(COALESCE(p_reward, '')))
        WHEN 'AMERICANO' THEN 16900
        WHEN 'WHITE LATTE' THEN 19500
        WHEN 'AREN' THEN 26000
        ELSE NULL
    END;

    IF v_variant_id IS NULL THEN
        RETURN jsonb_build_object('success', false, 'message', 'Pilihan penukaran tidak valid.');
    END IF;

    SELECT * INTO v_variant
    FROM public.menu_variants
    WHERE id = v_variant_id
      AND is_active = TRUE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'message', 'Menu reward tidak tersedia.');
    END IF;
    IF v_member.points < v_reward_cost THEN
        RETURN jsonb_build_object('success', false, 'message', 'Poin belum cukup untuk penukaran ini.');
    END IF;

    v_local_month := TO_CHAR(NOW() AT TIME ZONE 'Asia/Jakarta', 'YYYY-MM');
    PERFORM pg_advisory_xact_lock(hashtextextended(v_cafe::TEXT || ':' || v_local_month, 0));

    UPDATE public.customer_memberships
    SET points = points - v_reward_cost
    WHERE id = v_member.id AND points >= v_reward_cost
    RETURNING points INTO v_new_points;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'message', 'Poin berubah. Silakan coba lagi.');
    END IF;

    v_code := upper(substr(replace(gen_random_uuid()::TEXT, '-', ''), 1, 8));
    v_public_id := replace(gen_random_uuid()::TEXT, '-', '');

    SELECT COALESCE(MAX(queue_number), 0) + 1 INTO v_queue_number
    FROM public.orders
    WHERE cafe_id = v_cafe
      AND TO_CHAR(created_at AT TIME ZONE 'Asia/Jakarta', 'YYYY-MM') = v_local_month;

    v_reward_items := jsonb_build_array(jsonb_build_object(
        'productName', v_variant.product_name,
        'variantLabel', v_variant.variant_label,
        'variantId', v_variant.id,
        'qty', 1,
        'price', 0,
        'category', 'MEMBERSHIP REWARD',
        'rewardCode', v_code
    ));

    INSERT INTO public.orders (
        public_id, cafe_id, queue_number, customer_name, table_label,
        payment_method, payment_status, status, items, subtotal, discount, total
    ) VALUES (
        v_public_id, v_cafe, v_queue_number, v_member.name, 'MEMBERSHIP REWARD',
        'Cash', 'lunas', 'baru', v_reward_items, 0, 0, 0
    ) RETURNING id INTO v_order_id;

    INSERT INTO public.membership_point_transactions(member_id, order_id, points, description)
    VALUES (
        v_member.id,
        v_order_id,
        -v_reward_cost,
        'Penukaran ' || upper(trim(p_reward)) || ' - kode ' || v_code || ' - pesanan ' || v_public_id
    );

    RETURN jsonb_build_object(
        'success', true,
        'points', v_new_points,
        'cost', v_reward_cost,
        'reward', upper(trim(p_reward)),
        'code', v_code,
        'public_id', v_public_id,
        'queue_number', v_queue_number
    );
END;
$$;

REVOKE ALL ON FUNCTION public.register_customer_member(TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.register_customer_member(TEXT, TEXT) TO anon, authenticated;
REVOKE ALL ON FUNCTION public.login_customer_member(TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.login_customer_member(TEXT, TEXT) TO anon, authenticated;
REVOKE ALL ON FUNCTION public.claim_customer_order_points(TEXT, TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.claim_customer_order_points(TEXT, TEXT, TEXT) TO anon, authenticated;
REVOKE ALL ON FUNCTION public.redeem_customer_member_points(TEXT, TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.redeem_customer_member_points(TEXT, TEXT, TEXT) TO anon, authenticated;
REVOKE ALL ON FUNCTION public.award_completed_order_membership_points(UUID) FROM PUBLIC, anon, authenticated;

-- 3. Batasi akses Storage menu-images dan RPC get_all_menu_variants khusus staf CoRei
DROP POLICY IF EXISTS "CoRei staff can upload menu images" ON storage.objects;
CREATE POLICY "CoRei staff can upload menu images" ON storage.objects FOR INSERT TO authenticated
WITH CHECK (
    bucket_id = 'menu-images'
    AND EXISTS (
        SELECT 1 FROM public.cafes c
        WHERE c.slug = 'corei' AND public.is_cafe_member(c.id)
    )
);

DROP POLICY IF EXISTS "CoRei staff can update menu images" ON storage.objects;
CREATE POLICY "CoRei staff can update menu images" ON storage.objects FOR UPDATE TO authenticated
USING (
    bucket_id = 'menu-images'
    AND EXISTS (
        SELECT 1 FROM public.cafes c
        WHERE c.slug = 'corei' AND public.is_cafe_member(c.id)
    )
)
WITH CHECK (
    bucket_id = 'menu-images'
    AND EXISTS (
        SELECT 1 FROM public.cafes c
        WHERE c.slug = 'corei' AND public.is_cafe_member(c.id)
    )
);

DROP POLICY IF EXISTS "CoRei staff can delete menu images" ON storage.objects;
CREATE POLICY "CoRei staff can delete menu images" ON storage.objects FOR DELETE TO authenticated
USING (
    bucket_id = 'menu-images'
    AND EXISTS (
        SELECT 1 FROM public.cafes c
        WHERE c.slug = 'corei' AND public.is_cafe_member(c.id)
    )
);

CREATE OR REPLACE FUNCTION public.get_all_menu_variants()
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_cafe_id UUID;
BEGIN
    SELECT id INTO v_cafe_id FROM public.cafes WHERE slug = 'corei';
    IF NOT public.is_cafe_member(v_cafe_id) THEN
        RAISE EXCEPTION 'Akses ditolak: hanya staf CoRei yang dapat melihat seluruh data menu.' USING ERRCODE = '42501';
    END IF;

    RETURN (
        SELECT COALESCE(jsonb_agg(jsonb_build_object(
            'id', id, 'product_name', product_name, 'category', category,
            'variant_label', variant_label, 'price', price, 'compare_price', compare_price,
            'has_temperature', has_temperature, 'has_ice', has_ice, 'has_sweetness', has_sweetness,
            'is_active', is_active, 'tag', tag, 'image_url', image_url
        ) ORDER BY product_name, variant_label), '[]'::jsonb)
        FROM public.menu_variants
    );
END;
$$;

REVOKE ALL ON FUNCTION public.get_all_menu_variants() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_all_menu_variants() TO authenticated;

-- 4. Simpan hash PIN hapus pesanan di tabel privat cafe_security (bukan literal teks di fungsi SQL).
--    Setelah migrasi dijalankan, ganti PIN default melalui SQL Editor:
--    UPDATE public.cafe_security SET delete_passcode_hash = extensions.crypt('PIN_BARU', extensions.gen_salt('bf')), updated_at = NOW()
--    WHERE cafe_id = (SELECT id FROM public.cafes WHERE slug = 'corei');
CREATE TABLE IF NOT EXISTS public.cafe_security (
    cafe_id UUID PRIMARY KEY REFERENCES public.cafes(id) ON DELETE CASCADE,
    delete_passcode_hash TEXT NOT NULL,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

ALTER TABLE public.cafe_security ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.cafe_security FROM PUBLIC, anon, authenticated;

INSERT INTO public.cafe_security (cafe_id, delete_passcode_hash)
SELECT id, extensions.crypt('8899', extensions.gen_salt('bf'))
FROM public.cafes
WHERE slug = 'corei'
ON CONFLICT (cafe_id) DO NOTHING;

CREATE OR REPLACE FUNCTION public.delete_customer_order(
    p_public_id TEXT,
    p_passcode TEXT
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions, pg_temp
AS $$
DECLARE
    order_cafe_id UUID;
    v_hash TEXT;
BEGIN
    SELECT cafe_id INTO order_cafe_id
    FROM public.orders
    WHERE public_id = p_public_id;

    IF NOT FOUND OR NOT public.is_cafe_member(order_cafe_id) THEN
        RAISE EXCEPTION 'Pesanan tidak ditemukan atau akses ditolak.' USING ERRCODE = '42501';
    END IF;

    SELECT delete_passcode_hash INTO v_hash
    FROM public.cafe_security
    WHERE cafe_id = order_cafe_id;

    IF v_hash IS NULL OR p_passcode IS NULL OR extensions.crypt(trim(p_passcode), v_hash) <> v_hash THEN
        RAISE EXCEPTION 'Kode khusus salah! Akses hapus data ditolak.' USING ERRCODE = '42501';
    END IF;

    DELETE FROM public.orders
    WHERE public_id = p_public_id;
END;
$$;

REVOKE ALL ON FUNCTION public.delete_customer_order(TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_customer_order(TEXT, TEXT) TO authenticated;

-- 5. Tabel & RLS public.scores untuk leaderboard mini-game di pesanan.html
CREATE TABLE IF NOT EXISTS public.scores (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    nama TEXT NOT NULL CHECK (length(trim(nama)) BETWEEN 1 AND 30),
    skor INTEGER NOT NULL CHECK (skor BETWEEN 1 AND 100000),
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS scores_skor_desc_idx
    ON public.scores (skor DESC, created_at ASC);

ALTER TABLE public.scores ENABLE ROW LEVEL SECURITY;
GRANT SELECT, INSERT ON public.scores TO anon, authenticated;

DROP POLICY IF EXISTS "Public can read scores" ON public.scores;
CREATE POLICY "Public can read scores"
    ON public.scores FOR SELECT TO anon, authenticated
    USING (TRUE);

DROP POLICY IF EXISTS "Public can insert valid scores" ON public.scores;
CREATE POLICY "Public can insert valid scores"
    ON public.scores FOR INSERT TO anon, authenticated
    WITH CHECK (length(trim(nama)) BETWEEN 1 AND 30 AND skor BETWEEN 1 AND 100000);
