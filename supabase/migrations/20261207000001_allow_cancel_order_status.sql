-- Izinkan kasir/staf membatalkan pesanan (status 'batal') dari status baru, diproses, atau siap.
CREATE OR REPLACE FUNCTION public.update_customer_order_status(
    p_public_id TEXT,
    p_status TEXT
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    order_cafe_id UUID;
    current_status TEXT;
BEGIN
    SELECT cafe_id, status INTO order_cafe_id, current_status
    FROM public.orders
    WHERE public_id = p_public_id
    FOR UPDATE;

    IF NOT FOUND OR NOT public.is_cafe_member(order_cafe_id) THEN
        RAISE EXCEPTION 'Pesanan tidak ditemukan atau akses ditolak.' USING ERRCODE = '42501';
    END IF;

    IF NOT (
        (current_status = 'baru' AND p_status = 'diproses')
        OR (current_status = 'diproses' AND p_status = 'siap')
        OR (current_status = 'siap' AND p_status = 'selesai')
        OR (current_status IN ('baru', 'diproses', 'siap') AND p_status = 'batal')
    ) THEN
        RAISE EXCEPTION 'Perubahan status pesanan tidak valid.' USING ERRCODE = '22023';
    END IF;

    UPDATE public.orders
    SET status = p_status
    WHERE public_id = p_public_id;
END;
$$;

REVOKE ALL ON FUNCTION public.update_customer_order_status(TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_customer_order_status(TEXT, TEXT) TO authenticated;
