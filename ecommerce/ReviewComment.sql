-- ============================================================
-- ST0525 DBS CA1 - Review & Comment feature
-- Run AFTER CreateDbTable.sql and SeedData.sql.
-- The 5 original tables are NOT modified.
-- ============================================================

DROP TABLE IF EXISTS public.comment CASCADE;
DROP TABLE IF EXISTS public.review CASCADE;

-- ------------------------------------------------------------
-- TABLE: review
-- A member reviews a product they bought in a COMPLETED order.
-- Design decision: one review per member per product. A member
-- may buy the same product in several orders, but they update
-- their single review instead of posting duplicates.
-- ------------------------------------------------------------
CREATE TABLE public.review (
    id           SERIAL PRIMARY KEY,
    member_id    INTEGER  NOT NULL,
    product_id   INTEGER  NOT NULL,
    rating       SMALLINT NOT NULL,
    review_text  TEXT     NOT NULL,
    created_at   TIMESTAMP WITHOUT TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at   TIMESTAMP WITHOUT TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT fk_review_member  FOREIGN KEY (member_id)  REFERENCES public.member(id)  ON DELETE CASCADE,
    CONSTRAINT fk_review_product FOREIGN KEY (product_id) REFERENCES public.product(id) ON DELETE CASCADE,
    CONSTRAINT chk_review_rating CHECK (rating BETWEEN 1 AND 5),
    CONSTRAINT chk_review_text   CHECK (length(trim(review_text)) > 0),
    CONSTRAINT uq_review_member_product UNIQUE (member_id, product_id)
);

-- ------------------------------------------------------------
-- TABLE: comment
-- Each comment belongs to one review. parent_comment_id is a
-- self-reference: NULL = top-level comment, otherwise a reply.
-- Deleting a review or a parent comment cascades to its replies.
-- ------------------------------------------------------------
CREATE TABLE public.comment (
    id                 SERIAL PRIMARY KEY,
    review_id          INTEGER NOT NULL,
    member_id          INTEGER NOT NULL,
    parent_comment_id  INTEGER NULL,
    comment_text       TEXT    NOT NULL,
    created_at         TIMESTAMP WITHOUT TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT fk_comment_review  FOREIGN KEY (review_id)         REFERENCES public.review(id)  ON DELETE CASCADE,
    CONSTRAINT fk_comment_member  FOREIGN KEY (member_id)         REFERENCES public.member(id)  ON DELETE CASCADE,
    CONSTRAINT fk_comment_parent  FOREIGN KEY (parent_comment_id) REFERENCES public.comment(id) ON DELETE CASCADE,
    CONSTRAINT chk_comment_text   CHECK (length(trim(comment_text)) > 0),
    CONSTRAINT chk_comment_not_self_parent CHECK (parent_comment_id IS NULL OR parent_comment_id <> id)
);

-- Indexes for the common look-ups
CREATE INDEX idx_review_product   ON public.review(product_id);
CREATE INDEX idx_comment_review   ON public.comment(review_id);
CREATE INDEX idx_comment_parent   ON public.comment(parent_comment_id);


-- ============================================================
-- REVIEW STORED PROCEDURES / FUNCTIONS
-- All validation is done here; errors are raised with
-- RAISE EXCEPTION so the message reaches the application.
-- ============================================================

-- ------------------------------------------------------------
-- create_review
-- ------------------------------------------------------------
CREATE OR REPLACE PROCEDURE public.create_review(
    p_member_id   INTEGER,
    p_product_id  INTEGER,
    p_rating      INTEGER,
    p_review_text TEXT
)
LANGUAGE plpgsql
AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM public.member WHERE id = p_member_id) THEN
        RAISE EXCEPTION 'Member % does not exist', p_member_id;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM public.product WHERE id = p_product_id) THEN
        RAISE EXCEPTION 'Product % does not exist', p_product_id;
    END IF;

    IF p_rating IS NULL OR p_rating NOT BETWEEN 1 AND 5 THEN
        RAISE EXCEPTION 'Rating must be between 1 and 5';
    END IF;

    IF p_review_text IS NULL OR length(trim(p_review_text)) = 0 THEN
        RAISE EXCEPTION 'Review text cannot be empty';
    END IF;

    -- Business rule: must have ordered the product in a COMPLETED order
    IF NOT EXISTS (
        SELECT 1
        FROM public.sale_order so
        JOIN public.sale_order_item soi ON soi.sale_order_id = so.id
        WHERE so.member_id = p_member_id
          AND soi.product_id = p_product_id
          AND so.status = 'COMPLETED'
    ) THEN
        RAISE EXCEPTION 'You can only review products from your completed orders';
    END IF;

    IF EXISTS (SELECT 1 FROM public.review
               WHERE member_id = p_member_id AND product_id = p_product_id) THEN
        RAISE EXCEPTION 'You have already reviewed this product. Please update your existing review instead';
    END IF;

    INSERT INTO public.review (member_id, product_id, rating, review_text)
    VALUES (p_member_id, p_product_id, p_rating, trim(p_review_text));
END;
$$;

-- ------------------------------------------------------------
-- update_review
-- ------------------------------------------------------------
CREATE OR REPLACE PROCEDURE public.update_review(
    p_review_id   INTEGER,
    p_member_id   INTEGER,
    p_rating      INTEGER,
    p_review_text TEXT
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_owner_id INTEGER;
BEGIN
    SELECT member_id INTO v_owner_id FROM public.review WHERE id = p_review_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Review % does not exist', p_review_id;
    END IF;

    IF v_owner_id <> p_member_id THEN
        RAISE EXCEPTION 'You can only update your own reviews';
    END IF;

    IF p_rating IS NULL OR p_rating NOT BETWEEN 1 AND 5 THEN
        RAISE EXCEPTION 'Rating must be between 1 and 5';
    END IF;

    IF p_review_text IS NULL OR length(trim(p_review_text)) = 0 THEN
        RAISE EXCEPTION 'Review text cannot be empty';
    END IF;

    UPDATE public.review
    SET rating      = p_rating,
        review_text = trim(p_review_text),
        updated_at  = CURRENT_TIMESTAMP
    WHERE id = p_review_id;
END;
$$;

-- ------------------------------------------------------------
-- delete_review
-- Deletes the review and all of its comments (and replies).
-- ------------------------------------------------------------
CREATE OR REPLACE PROCEDURE public.delete_review(
    p_review_id INTEGER,
    p_member_id INTEGER
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_owner_id INTEGER;
BEGIN
    SELECT member_id INTO v_owner_id FROM public.review WHERE id = p_review_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Review % does not exist', p_review_id;
    END IF;

    IF v_owner_id <> p_member_id THEN
        RAISE EXCEPTION 'You can only delete your own reviews';
    END IF;

    -- Explicit delete of comments (FK also cascades, this makes intent clear)
    DELETE FROM public.comment WHERE review_id = p_review_id;
    DELETE FROM public.review  WHERE id = p_review_id;
END;
$$;

-- ------------------------------------------------------------
-- get_reviews
-- Returns all reviews written by one member, newest first.
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_reviews(p_member_id INTEGER)
RETURNS TABLE (
    review_id     INTEGER,
    product_id    INTEGER,
    product_name  VARCHAR,
    rating        SMALLINT,
    review_text   TEXT,
    created_at    TIMESTAMP,
    updated_at    TIMESTAMP
)
LANGUAGE plpgsql
AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM public.member WHERE id = p_member_id) THEN
        RAISE EXCEPTION 'Member % does not exist', p_member_id;
    END IF;

    RETURN QUERY
    SELECT r.id, r.product_id, p.name, r.rating, r.review_text,
           r.created_at, r.updated_at
    FROM public.review r
    JOIN public.product p ON p.id = r.product_id
    WHERE r.member_id = p_member_id
    ORDER BY r.updated_at DESC;
END;
$$;
