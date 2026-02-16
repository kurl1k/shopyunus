--
-- PostgreSQL database dump
--

-- Dumped from database version 15.0
-- Dumped by pg_dump version 15.0

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: uuid-ossp; Type: EXTENSION; Schema: -; Owner: -
--

CREATE EXTENSION IF NOT EXISTS "uuid-ossp" WITH SCHEMA public;


--
-- Name: EXTENSION "uuid-ossp"; Type: COMMENT; Schema: -; Owner: 
--

COMMENT ON EXTENSION "uuid-ossp" IS 'generate universally unique identifiers (UUIDs)';


--
-- Name: audit_trigger_function(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.audit_trigger_function() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
DECLARE
    current_user_id INTEGER;
    old_json JSONB;
    new_json JSONB;
    query_text TEXT;
BEGIN
    -- Получаем ID текущего пользователя из настроек сессии
    current_user_id := get_current_user_id();
    
    -- Получаем текущий SQL запрос (если доступно)
    BEGIN
        query_text := current_query();
    EXCEPTION
        WHEN OTHERS THEN
            query_text := NULL;
    END;
    
    -- Для UPDATE - логируем и старые и новые данные
    IF TG_OP = 'UPDATE' THEN
        -- Логируем только если реально что-то изменилось
        IF OLD IS DISTINCT FROM NEW THEN
            -- Конвертируем записи в JSONB
            old_json := to_jsonb(OLD);
            new_json := to_jsonb(NEW);
            
            INSERT INTO audit_log (
                table_name, operation, record_id, 
                old_data, new_data, changed_by, 
                db_user, query_text            -- имена исправлены
            ) VALUES (
                TG_TABLE_NAME, 'UPDATE', OLD.id,
                old_json, new_json, current_user_id,
                session_user, query_text
            );
        END IF;
        RETURN NEW;
    
    -- Для INSERT - логируем только новые данные
    ELSIF TG_OP = 'INSERT' THEN
        new_json := to_jsonb(NEW);
        
        INSERT INTO audit_log (
            table_name, operation, record_id, 
            new_data, changed_by, db_user, query_text  -- имена исправлены
        ) VALUES (
            TG_TABLE_NAME, 'INSERT', NEW.id,
            new_json, current_user_id,
            session_user, query_text
        );
        RETURN NEW;
    
    -- Для DELETE - логируем старые данные
    ELSIF TG_OP = 'DELETE' THEN
        old_json := to_jsonb(OLD);
        
        INSERT INTO audit_log (
            table_name, operation, record_id, 
            old_data, changed_by, db_user, query_text  -- имена исправлены
        ) VALUES (
            TG_TABLE_NAME, 'DELETE', OLD.id,
            old_json, current_user_id,
            session_user, query_text
        );
        RETURN OLD;
    END IF;
    
    RETURN NULL;
END;
$$;


ALTER FUNCTION public.audit_trigger_function() OWNER TO postgres;

--
-- Name: buy_product_safe(integer, integer, integer); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.buy_product_safe(p_user_id integer, p_product_id integer, p_quantity integer) RETURNS text
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_available INTEGER;
    v_order_id INTEGER;
    v_price DECIMAL;
BEGIN
    -- Блокируем строку товара на время транзакции!
    SELECT price, quantity - reserved_quantity INTO v_price, v_available
    FROM products
    WHERE id = p_product_id
    FOR UPDATE;  -- КЛЮЧЕВОЙ МОМЕНТ!
    
    IF v_available < p_quantity THEN
        RETURN 'Товара нет в наличии';
    END IF;
    
    -- Создаем заказ (укоротил order_number)
    INSERT INTO orders (order_number, user_id, status, total_amount)
    VALUES (
        'SAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,
        p_user_id,
        'new',
        p_quantity * v_price
    ) RETURNING id INTO v_order_id;
    
    -- Добавляем в заказ
    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)
    VALUES (v_order_id, p_product_id, p_quantity, v_price);
    
    -- Обновляем reserved
    UPDATE products 
    SET reserved_quantity = reserved_quantity + p_quantity
    WHERE id = p_product_id;
    
    -- Имитация обработки
    PERFORM pg_sleep(2);
    
    -- Подтверждаем заказ и списываем товар
    UPDATE orders SET status = 'paid' WHERE id = v_order_id;
    
    UPDATE products 
    SET quantity = quantity - p_quantity,
        reserved_quantity = reserved_quantity - p_quantity
    WHERE id = p_product_id;
    
    RETURN 'Заказ безопасно оформлен: ' || v_order_id;
END;
$$;


ALTER FUNCTION public.buy_product_safe(p_user_id integer, p_product_id integer, p_quantity integer) OWNER TO postgres;

--
-- Name: buy_product_unsafe(integer, integer, integer); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.buy_product_unsafe(p_user_id integer, p_product_id integer, p_quantity integer) RETURNS text
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_available INTEGER;
    v_order_id INTEGER;
    v_price DECIMAL;
BEGIN
    -- Получаем цену и проверяем наличие
    SELECT price, quantity - reserved_quantity INTO v_price, v_available
    FROM products
    WHERE id = p_product_id;
    
    IF v_available < p_quantity THEN
        RETURN 'Товара нет в наличии';
    END IF;
    
    -- Создаем заказ (укоротил order_number)
    INSERT INTO orders (order_number, user_id, status, total_amount)
    VALUES (
        'UNSAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,
        p_user_id,
        'new',
        p_quantity * v_price
    ) RETURNING id INTO v_order_id;
    
    -- Добавляем в заказ
    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)
    VALUES (v_order_id, p_product_id, p_quantity, v_price);
    
    -- Обновляем reserved
    UPDATE products 
    SET reserved_quantity = reserved_quantity + p_quantity
    WHERE id = p_product_id;
    
    -- Имитация медленной операции (обработка платежа и т.д.)
    PERFORM pg_sleep(2);
    
    -- Подтверждаем заказ
    UPDATE orders SET status = 'paid' WHERE id = v_order_id;
    
    -- Списываем товар
    UPDATE products 
    SET quantity = quantity - p_quantity,
        reserved_quantity = reserved_quantity - p_quantity
    WHERE id = p_product_id;
    
    RETURN 'Заказ оформлен: ' || v_order_id;
END;
$$;


ALTER FUNCTION public.buy_product_unsafe(p_user_id integer, p_product_id integer, p_quantity integer) OWNER TO postgres;

--
-- Name: check_product_availability(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.check_product_availability() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    available INTEGER;
BEGIN
    SELECT quantity - reserved_quantity INTO available
    FROM products
    WHERE id = NEW.product_id;
    
    IF available < NEW.quantity THEN
        RAISE EXCEPTION 'Not enough quantity. Available: %, requested: %', 
            available, NEW.quantity;
    END IF;
    
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.check_product_availability() OWNER TO postgres;

--
-- Name: clear_current_user(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.clear_current_user() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    PERFORM set_config('myapp.current_user_id', '', FALSE);
    PERFORM set_config('myapp.current_user_role', '', FALSE);
END;
$$;


ALTER FUNCTION public.clear_current_user() OWNER TO postgres;

--
-- Name: create_audit_trigger(text); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.create_audit_trigger(table_name text) RETURNS void
    LANGUAGE plpgsql
    AS $$
BEGIN
    EXECUTE format('
        DROP TRIGGER IF EXISTS audit_trigger ON %I;
        CREATE TRIGGER audit_trigger
        AFTER INSERT OR UPDATE OR DELETE ON %I
        FOR EACH ROW EXECUTE FUNCTION audit_trigger_function();
    ', table_name, table_name);
END;
$$;


ALTER FUNCTION public.create_audit_trigger(table_name text) OWNER TO postgres;

--
-- Name: get_current_user_id(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_current_user_id() RETURNS integer
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
    user_id TEXT;
BEGIN
    user_id := current_setting('myapp.current_user_id', TRUE);
    RETURN NULLIF(user_id, '')::INTEGER;
EXCEPTION
    WHEN OTHERS THEN
        RETURN NULL;
END;
$$;


ALTER FUNCTION public.get_current_user_id() OWNER TO postgres;

--
-- Name: get_current_user_role(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_current_user_role() RETURNS character varying
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
    user_role TEXT;
BEGIN
    user_role := current_setting('myapp.current_user_role', TRUE);
    RETURN NULLIF(user_role, '');
EXCEPTION
    WHEN OTHERS THEN
        RETURN NULL;
END;
$$;


ALTER FUNCTION public.get_current_user_role() OWNER TO postgres;

--
-- Name: get_record_history(character varying, integer); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_record_history(p_table_name character varying, p_record_id integer) RETURNS TABLE(operation character varying, changed_at timestamp without time zone, changed_by_username character varying, old_data jsonb, new_data jsonb)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    AS $$
BEGIN
    RETURN QUERY
    SELECT 
        a.operation,
        a.changed_at,
        u.username,
        a.old_data,
        a.new_data
    FROM audit_log a
    LEFT JOIN users u ON a.changed_by = u.id
    WHERE a.table_name = p_table_name
    AND a.record_id = p_record_id
    ORDER BY a.changed_at DESC;
END;
$$;


ALTER FUNCTION public.get_record_history(p_table_name character varying, p_record_id integer) OWNER TO postgres;

--
-- Name: get_user_activity(integer, integer); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.get_user_activity(p_user_id integer, p_days integer DEFAULT 7) RETURNS TABLE(date date, operation_count bigint, tables_modified text)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    AS $$
BEGIN
    RETURN QUERY
    SELECT 
        DATE(a.changed_at) as date,
        COUNT(*) as operation_count,
        STRING_AGG(DISTINCT a.table_name, ', ') as tables_modified
    FROM audit_log a
    WHERE a.changed_by = p_user_id
    AND a.changed_at >= CURRENT_DATE - p_days
    GROUP BY DATE(a.changed_at)
    ORDER BY date DESC;
END;
$$;


ALTER FUNCTION public.get_user_activity(p_user_id integer, p_days integer) OWNER TO postgres;

--
-- Name: prevent_paid_order_deletion(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.prevent_paid_order_deletion() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF OLD.status IN ('paid', 'shipped', 'delivered') THEN
        RAISE EXCEPTION 'Cannot delete order with status %', OLD.status
            USING HINT = 'Cancel the order first';
    END IF;
    RETURN OLD;
END;
$$;


ALTER FUNCTION public.prevent_paid_order_deletion() OWNER TO postgres;

--
-- Name: set_current_user(integer); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.set_current_user(user_id integer) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
    PERFORM set_config('myapp.current_user_id', user_id::TEXT, FALSE);
    PERFORM set_config('myapp.current_user_role', 
        (SELECT role FROM users WHERE id = user_id), FALSE);
END;
$$;


ALTER FUNCTION public.set_current_user(user_id integer) OWNER TO postgres;

--
-- Name: update_updated_at_column(); Type: FUNCTION; Schema: public; Owner: postgres
--

CREATE FUNCTION public.update_updated_at_column() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    NEW.updated_at = CURRENT_TIMESTAMP;
    RETURN NEW;
END;
$$;


ALTER FUNCTION public.update_updated_at_column() OWNER TO postgres;

SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: audit_log; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.audit_log (
    id bigint NOT NULL,
    table_name character varying(50) NOT NULL,
    operation character varying(10) NOT NULL,
    record_id integer NOT NULL,
    old_data jsonb,
    new_data jsonb,
    changed_by integer,
    changed_at timestamp without time zone DEFAULT CURRENT_TIMESTAMP,
    db_user character varying(50),
    app_user character varying(50),
    query_text text,
    ip_address inet
);


ALTER TABLE public.audit_log OWNER TO postgres;

--
-- Name: audit_log_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public.audit_log_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER TABLE public.audit_log_id_seq OWNER TO postgres;

--
-- Name: audit_log_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.audit_log_id_seq OWNED BY public.audit_log.id;


--
-- Name: cart_items; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.cart_items (
    id integer NOT NULL,
    cart_id integer NOT NULL,
    product_id integer NOT NULL,
    quantity integer NOT NULL,
    added_at timestamp without time zone DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT positive_quantity CHECK ((quantity > 0))
);


ALTER TABLE public.cart_items OWNER TO postgres;

--
-- Name: cart_items_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public.cart_items_id_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER TABLE public.cart_items_id_seq OWNER TO postgres;

--
-- Name: cart_items_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.cart_items_id_seq OWNED BY public.cart_items.id;


--
-- Name: carts; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.carts (
    id integer NOT NULL,
    user_id integer,
    session_id character varying(100),
    created_at timestamp without time zone DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamp without time zone DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT either_user_or_session CHECK ((((user_id IS NOT NULL) AND (session_id IS NULL)) OR ((user_id IS NULL) AND (session_id IS NOT NULL))))
);


ALTER TABLE public.carts OWNER TO postgres;

--
-- Name: carts_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public.carts_id_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER TABLE public.carts_id_seq OWNER TO postgres;

--
-- Name: carts_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.carts_id_seq OWNED BY public.carts.id;


--
-- Name: categories; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.categories (
    id integer NOT NULL,
    name character varying(100) NOT NULL,
    description text,
    parent_id integer,
    created_at timestamp without time zone DEFAULT CURRENT_TIMESTAMP
);


ALTER TABLE public.categories OWNER TO postgres;

--
-- Name: categories_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public.categories_id_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER TABLE public.categories_id_seq OWNER TO postgres;

--
-- Name: categories_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.categories_id_seq OWNED BY public.categories.id;


--
-- Name: order_items; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.order_items (
    id integer NOT NULL,
    order_id integer NOT NULL,
    product_id integer NOT NULL,
    quantity integer NOT NULL,
    price_at_order numeric(10,2) NOT NULL,
    total numeric(10,2) GENERATED ALWAYS AS (((quantity)::numeric * price_at_order)) STORED,
    CONSTRAINT positive_price CHECK ((price_at_order >= (0)::numeric)),
    CONSTRAINT positive_quantity CHECK ((quantity > 0))
);


ALTER TABLE public.order_items OWNER TO postgres;

--
-- Name: order_items_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public.order_items_id_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER TABLE public.order_items_id_seq OWNER TO postgres;

--
-- Name: order_items_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.order_items_id_seq OWNED BY public.order_items.id;


--
-- Name: order_statuses; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.order_statuses (
    code character varying(20) NOT NULL,
    name character varying(50) NOT NULL,
    description text
);


ALTER TABLE public.order_statuses OWNER TO postgres;

--
-- Name: orders; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.orders (
    id integer NOT NULL,
    user_id integer,
    product_id integer,
    quantity integer NOT NULL,
    total_price numeric(10,2) NOT NULL,
    status character varying(20) DEFAULT 'new'::character varying,
    created_at timestamp without time zone DEFAULT CURRENT_TIMESTAMP
);


ALTER TABLE public.orders OWNER TO postgres;

--
-- Name: orders_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public.orders_id_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER TABLE public.orders_id_seq OWNER TO postgres;

--
-- Name: orders_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.orders_id_seq OWNED BY public.orders.id;


--
-- Name: products; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.products (
    id integer NOT NULL,
    name character varying(200) NOT NULL,
    description text,
    price numeric(10,2) NOT NULL,
    quantity integer DEFAULT 0 NOT NULL,
    image_url text,
    created_at timestamp without time zone DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamp without time zone DEFAULT CURRENT_TIMESTAMP
);


ALTER TABLE public.products OWNER TO postgres;

--
-- Name: products_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public.products_id_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER TABLE public.products_id_seq OWNER TO postgres;

--
-- Name: products_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.products_id_seq OWNED BY public.products.id;


--
-- Name: users; Type: TABLE; Schema: public; Owner: postgres
--

CREATE TABLE public.users (
    id integer NOT NULL,
    username character varying(50) NOT NULL,
    password_hash character varying(255) NOT NULL,
    email character varying(255),
    phone character varying(20),
    full_name character varying(255),
    role character varying(20) DEFAULT 'customer'::character varying NOT NULL,
    created_at timestamp without time zone DEFAULT CURRENT_TIMESTAMP,
    last_login timestamp without time zone,
    is_active boolean DEFAULT true,
    login_attempts integer DEFAULT 0,
    locked_until timestamp without time zone,
    CONSTRAINT valid_email CHECK (((email IS NULL) OR ((email)::text ~* '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$'::text))),
    CONSTRAINT valid_role CHECK (((role)::text = ANY ((ARRAY['admin'::character varying, 'manager'::character varying, 'auditor'::character varying, 'customer'::character varying])::text[]))),
    CONSTRAINT valid_username CHECK ((length((username)::text) >= 3))
);


ALTER TABLE public.users OWNER TO postgres;

--
-- Name: users_id_seq; Type: SEQUENCE; Schema: public; Owner: postgres
--

CREATE SEQUENCE public.users_id_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER TABLE public.users_id_seq OWNER TO postgres;

--
-- Name: users_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: postgres
--

ALTER SEQUENCE public.users_id_seq OWNED BY public.users.id;


--
-- Name: audit_log id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.audit_log ALTER COLUMN id SET DEFAULT nextval('public.audit_log_id_seq'::regclass);


--
-- Name: cart_items id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.cart_items ALTER COLUMN id SET DEFAULT nextval('public.cart_items_id_seq'::regclass);


--
-- Name: carts id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.carts ALTER COLUMN id SET DEFAULT nextval('public.carts_id_seq'::regclass);


--
-- Name: categories id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.categories ALTER COLUMN id SET DEFAULT nextval('public.categories_id_seq'::regclass);


--
-- Name: order_items id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.order_items ALTER COLUMN id SET DEFAULT nextval('public.order_items_id_seq'::regclass);


--
-- Name: orders id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.orders ALTER COLUMN id SET DEFAULT nextval('public.orders_id_seq'::regclass);


--
-- Name: products id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.products ALTER COLUMN id SET DEFAULT nextval('public.products_id_seq'::regclass);


--
-- Name: users id; Type: DEFAULT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.users ALTER COLUMN id SET DEFAULT nextval('public.users_id_seq'::regclass);


--
-- Data for Name: audit_log; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.audit_log (id, table_name, operation, record_id, old_data, new_data, changed_by, changed_at, db_user, app_user, query_text, ip_address) FROM stdin;
1	products	INSERT	11	\N	{"id": 11, "sku": "TEST-001", "name": "Тестовый товар", "price": 999.99, "quantity": 10, "created_at": "2026-02-16T10:10:36.149133", "updated_at": "2026-02-16T10:10:36.149133", "category_id": null, "description": null, "reserved_quantity": 0}	6	2026-02-16 10:10:36.149133	postgres	\N	-- =====================================================\n-- ШАГ 4: АУДИТ - ЛОГИРОВАНИЕ ВСЕХ ИЗМЕНЕНИЙ (ИСПРАВЛЕНО)\n-- =====================================================\n\n-- =====================================================\n-- 1. ТАБЛИЦА ДЛЯ АУДИТА\n-- =====================================================\n\n-- Создаем таблицу аудита (ИСПРАВЛЕНО: session_user -> db_user)\nCREATE TABLE IF NOT EXISTS audit_log (\n    id BIGSERIAL PRIMARY KEY,\n    table_name VARCHAR(50) NOT NULL,\n    operation VARCHAR(10) NOT NULL,\n    record_id INTEGER NOT NULL,\n    old_data JSONB,\n    new_data JSONB,\n    changed_by INTEGER REFERENCES users(id),\n    changed_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,\n    db_user VARCHAR(50),        -- было session_user, переименовал\n    app_user VARCHAR(50),\n    query_text TEXT,             -- было query, переименовал\n    ip_address INET\n);\n\n-- Индексы для быстрого поиска по аудиту\nCREATE INDEX IF NOT EXISTS idx_audit_table_name ON audit_log(table_name);\nCREATE INDEX IF NOT EXISTS idx_audit_record_id ON audit_log(record_id);\nCREATE INDEX IF NOT EXISTS idx_audit_changed_by ON audit_log(changed_by);\nCREATE INDEX IF NOT EXISTS idx_audit_changed_at ON audit_log(changed_at);\n\n-- =====================================================\n-- 2. ФУНКЦИЯ ДЛЯ ТРИГГЕРА АУДИТА (ИСПРАВЛЕНО)\n-- =====================================================\n\nCREATE OR REPLACE FUNCTION audit_trigger_function()\nRETURNS TRIGGER AS $$\nDECLARE\n    current_user_id INTEGER;\n    old_json JSONB;\n    new_json JSONB;\n    query_text TEXT;\nBEGIN\n    -- Получаем ID текущего пользователя из настроек сессии\n    current_user_id := get_current_user_id();\n    \n    -- Получаем текущий SQL запрос (если доступно)\n    BEGIN\n        query_text := current_query();\n    EXCEPTION\n        WHEN OTHERS THEN\n            query_text := NULL;\n    END;\n    \n    -- Для UPDATE - логируем и старые и новые данные\n    IF TG_OP = 'UPDATE' THEN\n        -- Логируем только если реально что-то изменилось\n        IF OLD IS DISTINCT FROM NEW THEN\n            -- Конвертируем записи в JSONB\n            old_json := to_jsonb(OLD);\n            new_json := to_jsonb(NEW);\n            \n            INSERT INTO audit_log (\n                table_name, operation, record_id, \n                old_data, new_data, changed_by, \n                db_user, query_text            -- имена исправлены\n            ) VALUES (\n                TG_TABLE_NAME, 'UPDATE', OLD.id,\n                old_json, new_json, current_user_id,\n                session_user, query_text\n            );\n        END IF;\n        RETURN NEW;\n    \n    -- Для INSERT - логируем только новые данные\n    ELSIF TG_OP = 'INSERT' THEN\n        new_json := to_jsonb(NEW);\n        \n        INSERT INTO audit_log (\n            table_name, operation, record_id, \n            new_data, changed_by, db_user, query_text  -- имена исправлены\n        ) VALUES (\n            TG_TABLE_NAME, 'INSERT', NEW.id,\n            new_json, current_user_id,\n            session_user, query_text\n        );\n        RETURN NEW;\n    \n    -- Для DELETE - логируем старые данные\n    ELSIF TG_OP = 'DELETE' THEN\n        old_json := to_jsonb(OLD);\n        \n        INSERT INTO audit_log (\n            table_name, operation, record_id, \n            old_data, changed_by, db_user, query_text  -- имена исправлены\n        ) VALUES (\n            TG_TABLE_NAME, 'DELETE', OLD.id,\n            old_json, current_user_id,\n            session_user, query_text\n        );\n        RETURN OLD;\n    END IF;\n    \n    RETURN NULL;\nEND;\n$$ LANGUAGE plpgsql SECURITY DEFINER;\n\n-- =====================================================\n-- 3. НАЗНАЧАЕМ ТРИГГЕРЫ НА ВАЖНЫЕ ТАБЛИЦЫ\n-- =====================================================\n\n-- Функция для безопасного создания триггеров\nCREATE OR REPLACE FUNCTION create_audit_trigger(table_name TEXT)\nRETURNS VOID AS $$\nBEGIN\n    EXECUTE format('\n        DROP TRIGGER IF EXISTS audit_trigger ON %I;\n        CREATE TRIGGER audit_trigger\n        AFTER INSERT OR UPDATE OR DELETE ON %I\n        FOR EACH ROW EXECUTE FUNCTION audit_trigger_function();\n    ', table_name, table_name);\nEND;\n$$ LANGUAGE plpgsql;\n\n-- Создаем триггеры для всех важных таблиц\nSELECT create_audit_trigger('users');\nSELECT create_audit_trigger('products');\nSELECT create_audit_trigger('orders');\nSELECT create_audit_trigger('order_items');\nSELECT create_audit_trigger('carts');\nSELECT create_audit_trigger('cart_items');\n\n-- =====================================================\n-- 4. ТЕСТИРОВАНИЕ АУДИТА\n-- =====================================================\n\nDO $$\nDECLARE\n    v_user_id INTEGER;\n    v_product_id INTEGER;\n    v_order_id INTEGER;\n    v_audit_count INTEGER;\nBEGIN\n    -- Устанавливаем пользователя (админ)\n    SELECT id INTO v_user_id FROM users WHERE username = 'admin_user';\n    PERFORM set_current_user(v_user_id);\n    \n    RAISE NOTICE '=== ТЕСТ 1: Логирование INSERT ===';\n    \n    -- Добавляем новый товар\n    INSERT INTO products (sku, name, price, quantity)\n    VALUES ('TEST-001', 'Тестовый товар', 999.99, 10)\n    RETURNING id INTO v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'INSERT'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для INSERT: % (должно быть 1)', v_audit_count;\n    \n    RAISE NOTICE '=== ТЕСТ 2: Логирование UPDATE ===';\n    \n    -- Обновляем товар\n    UPDATE products \n    SET price = 899.99, quantity = 15\n    WHERE id = v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'UPDATE'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для UPDATE: % (должно быть 1)', v_audit_count;\n    \n    RAISE NOTICE '=== ТЕСТ 3: Логирование DELETE ===';\n    \n    -- Удаляем товар\n    DELETE FROM products WHERE id = v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'DELETE'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для DELETE: % (должно быть 1)', v_audit_count;\n    \n    -- Очищаем сессию\n    PERFORM clear_current_user();\nEND $$;\n\n-- =====================================================\n-- 5. ПРИМЕРЫ ЗАПРОСОВ К АУДИТУ\n-- =====================================================\n\n-- Показываем структуру аудита\nSELECT '=== СТРУКТУРА ТАБЛИЦЫ АУДИТА ===' as info;\n\n\n-- Последние 10 записей аудита\nSELECT '=== ПОСЛЕДНИЕ 10 ЗАПИСЕЙ АУДИТА ===' as info;\nSELECT \n    id,\n    table_name,\n    operation,\n    record_id,\n    changed_by,\n    changed_at,\n    db_user\nFROM audit_log\nORDER BY changed_at DESC\nLIMIT 10;\n\n-- Статистика по операциям\nSELECT '=== СТАТИСТИКА АУДИТА ===' as info;\nSELECT \n    table_name,\n    operation,\n    COUNT(*) as operations_count,\n    MIN(changed_at) as first_operation,\n    MAX(changed_at) as last_operation\nFROM audit_log\nGROUP BY table_name, operation\nORDER BY table_name, operation;\n\n-- =====================================================\n-- 6. ФУНКЦИИ ДЛЯ РАБОТЫ С АУДИТОМ\n-- =====================================================\n\n-- Функция для получения истории изменений записи\nCREATE OR REPLACE FUNCTION get_record_history(\n    p_table_name VARCHAR,\n    p_record_id INTEGER\n)\nRETURNS TABLE(\n    operation VARCHAR,\n    changed_at TIMESTAMP,\n    changed_by_username VARCHAR,\n    old_data JSONB,\n    new_data JSONB\n) AS $$\nBEGIN\n    RETURN QUERY\n    SELECT \n        a.operation,\n        a.changed_at,\n        u.username,\n        a.old_data,\n        a.new_data\n    FROM audit_log a\n    LEFT JOIN users u ON a.changed_by = u.id\n    WHERE a.table_name = p_table_name\n    AND a.record_id = p_record_id\n    ORDER BY a.changed_at DESC;\nEND;\n$$ LANGUAGE plpgsql STABLE SECURITY DEFINER;\n\n-- Функция для получения отчета по действиям пользователя\nCREATE OR REPLACE FUNCTION get_user_activity(\n    p_user_id INTEGER,\n    p_days INTEGER DEFAULT 7\n)\nRETURNS TABLE(\n    date DATE,\n    operation_count BIGINT,\n    tables_modified TEXT\n) AS $$\nBEGIN\n    RETURN QUERY\n    SELECT \n        DATE(a.changed_at) as date,\n        COUNT(*) as operation_count,\n        STRING_AGG(DISTINCT a.table_name, ', ') as tables_modified\n    FROM audit_log a\n    WHERE a.changed_by = p_user_id\n    AND a.changed_at >= CURRENT_DATE - p_days\n    GROUP BY DATE(a.changed_at)\n    ORDER BY date DESC;\nEND;\n$$ LANGUAGE plpgsql STABLE SECURITY DEFINER;\n\n-- =====================================================\n-- 7. ДЕМОНСТРАЦИЯ РАБОТЫ ФУНКЦИЙ АУДИТА\n-- =====================================================\n\nDO $$\nDECLARE\n    v_admin_id INTEGER;\n    v_test_record INTEGER;\n    rec RECORD;\nBEGIN\n    -- Получаем ID админа\n    SELECT id INTO v_admin_id FROM users WHERE username = 'admin_user';\n    \n    RAISE NOTICE '=== ДЕМО 1: История изменений ===';\n    \n    -- Создаем тестовую запись\n    INSERT INTO products (sku, name, price, quantity)\n    VALUES ('AUDIT-DEMO', 'Товар для аудита', 500.00, 20)\n    RETURNING id INTO v_test_record;\n    \n    -- Несколько изменений\n    UPDATE products SET price = 450.00 WHERE id = v_test_record;\n    UPDATE products SET quantity = 15 WHERE id = v_test_record;\n    UPDATE products SET name = 'Товар для аудита (обновлен)' WHERE id = v_test_record;\n    \n    -- Показываем историю\n    FOR rec IN \n        SELECT * FROM get_record_history('products', v_test_record)\n    LOOP\n        RAISE NOTICE '  %: % (старое: %, новое: %)', \n            rec.operation, rec.changed_at, rec.old_data, rec.new_data;\n    END LOOP;\n    \n    RAISE NOTICE '=== ДЕМО 2: Активность пользователя ===';\n    \n    -- Показываем активность админа\n    FOR rec IN \n        SELECT * FROM get_user_activity(v_admin_id, 1)\n    LOOP\n        RAISE NOTICE '  %: % операций (таблицы: %)', \n            rec.date, rec.operation_count, rec.tables_modified;\n    END LOOP;\n    \n    -- Очищаем\n    DELETE FROM products WHERE id = v_test_record;\nEND $$;\n\n-- =====================================================\n-- 8. ИТОГОВАЯ ПРОВЕРКА\n-- =====================================================\n\nSELECT '✅ АУДИТ УСПЕШНО НАСТРОЕН!' as message;\n\nSELECT \n    COUNT(*) as total_audit_records,\n    COUNT(DISTINCT table_name) as tables_tracked,\n    MIN(changed_at) as oldest_record,\n    MAX(changed_at) as newest_record\nFROM audit_log;	\N
2	products	UPDATE	11	{"id": 11, "sku": "TEST-001", "name": "Тестовый товар", "price": 999.99, "quantity": 10, "created_at": "2026-02-16T10:10:36.149133", "updated_at": "2026-02-16T10:10:36.149133", "category_id": null, "description": null, "reserved_quantity": 0}	{"id": 11, "sku": "TEST-001", "name": "Тестовый товар", "price": 899.99, "quantity": 15, "created_at": "2026-02-16T10:10:36.149133", "updated_at": "2026-02-16T10:10:36.149133", "category_id": null, "description": null, "reserved_quantity": 0}	6	2026-02-16 10:10:36.149133	postgres	\N	-- =====================================================\n-- ШАГ 4: АУДИТ - ЛОГИРОВАНИЕ ВСЕХ ИЗМЕНЕНИЙ (ИСПРАВЛЕНО)\n-- =====================================================\n\n-- =====================================================\n-- 1. ТАБЛИЦА ДЛЯ АУДИТА\n-- =====================================================\n\n-- Создаем таблицу аудита (ИСПРАВЛЕНО: session_user -> db_user)\nCREATE TABLE IF NOT EXISTS audit_log (\n    id BIGSERIAL PRIMARY KEY,\n    table_name VARCHAR(50) NOT NULL,\n    operation VARCHAR(10) NOT NULL,\n    record_id INTEGER NOT NULL,\n    old_data JSONB,\n    new_data JSONB,\n    changed_by INTEGER REFERENCES users(id),\n    changed_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,\n    db_user VARCHAR(50),        -- было session_user, переименовал\n    app_user VARCHAR(50),\n    query_text TEXT,             -- было query, переименовал\n    ip_address INET\n);\n\n-- Индексы для быстрого поиска по аудиту\nCREATE INDEX IF NOT EXISTS idx_audit_table_name ON audit_log(table_name);\nCREATE INDEX IF NOT EXISTS idx_audit_record_id ON audit_log(record_id);\nCREATE INDEX IF NOT EXISTS idx_audit_changed_by ON audit_log(changed_by);\nCREATE INDEX IF NOT EXISTS idx_audit_changed_at ON audit_log(changed_at);\n\n-- =====================================================\n-- 2. ФУНКЦИЯ ДЛЯ ТРИГГЕРА АУДИТА (ИСПРАВЛЕНО)\n-- =====================================================\n\nCREATE OR REPLACE FUNCTION audit_trigger_function()\nRETURNS TRIGGER AS $$\nDECLARE\n    current_user_id INTEGER;\n    old_json JSONB;\n    new_json JSONB;\n    query_text TEXT;\nBEGIN\n    -- Получаем ID текущего пользователя из настроек сессии\n    current_user_id := get_current_user_id();\n    \n    -- Получаем текущий SQL запрос (если доступно)\n    BEGIN\n        query_text := current_query();\n    EXCEPTION\n        WHEN OTHERS THEN\n            query_text := NULL;\n    END;\n    \n    -- Для UPDATE - логируем и старые и новые данные\n    IF TG_OP = 'UPDATE' THEN\n        -- Логируем только если реально что-то изменилось\n        IF OLD IS DISTINCT FROM NEW THEN\n            -- Конвертируем записи в JSONB\n            old_json := to_jsonb(OLD);\n            new_json := to_jsonb(NEW);\n            \n            INSERT INTO audit_log (\n                table_name, operation, record_id, \n                old_data, new_data, changed_by, \n                db_user, query_text            -- имена исправлены\n            ) VALUES (\n                TG_TABLE_NAME, 'UPDATE', OLD.id,\n                old_json, new_json, current_user_id,\n                session_user, query_text\n            );\n        END IF;\n        RETURN NEW;\n    \n    -- Для INSERT - логируем только новые данные\n    ELSIF TG_OP = 'INSERT' THEN\n        new_json := to_jsonb(NEW);\n        \n        INSERT INTO audit_log (\n            table_name, operation, record_id, \n            new_data, changed_by, db_user, query_text  -- имена исправлены\n        ) VALUES (\n            TG_TABLE_NAME, 'INSERT', NEW.id,\n            new_json, current_user_id,\n            session_user, query_text\n        );\n        RETURN NEW;\n    \n    -- Для DELETE - логируем старые данные\n    ELSIF TG_OP = 'DELETE' THEN\n        old_json := to_jsonb(OLD);\n        \n        INSERT INTO audit_log (\n            table_name, operation, record_id, \n            old_data, changed_by, db_user, query_text  -- имена исправлены\n        ) VALUES (\n            TG_TABLE_NAME, 'DELETE', OLD.id,\n            old_json, current_user_id,\n            session_user, query_text\n        );\n        RETURN OLD;\n    END IF;\n    \n    RETURN NULL;\nEND;\n$$ LANGUAGE plpgsql SECURITY DEFINER;\n\n-- =====================================================\n-- 3. НАЗНАЧАЕМ ТРИГГЕРЫ НА ВАЖНЫЕ ТАБЛИЦЫ\n-- =====================================================\n\n-- Функция для безопасного создания триггеров\nCREATE OR REPLACE FUNCTION create_audit_trigger(table_name TEXT)\nRETURNS VOID AS $$\nBEGIN\n    EXECUTE format('\n        DROP TRIGGER IF EXISTS audit_trigger ON %I;\n        CREATE TRIGGER audit_trigger\n        AFTER INSERT OR UPDATE OR DELETE ON %I\n        FOR EACH ROW EXECUTE FUNCTION audit_trigger_function();\n    ', table_name, table_name);\nEND;\n$$ LANGUAGE plpgsql;\n\n-- Создаем триггеры для всех важных таблиц\nSELECT create_audit_trigger('users');\nSELECT create_audit_trigger('products');\nSELECT create_audit_trigger('orders');\nSELECT create_audit_trigger('order_items');\nSELECT create_audit_trigger('carts');\nSELECT create_audit_trigger('cart_items');\n\n-- =====================================================\n-- 4. ТЕСТИРОВАНИЕ АУДИТА\n-- =====================================================\n\nDO $$\nDECLARE\n    v_user_id INTEGER;\n    v_product_id INTEGER;\n    v_order_id INTEGER;\n    v_audit_count INTEGER;\nBEGIN\n    -- Устанавливаем пользователя (админ)\n    SELECT id INTO v_user_id FROM users WHERE username = 'admin_user';\n    PERFORM set_current_user(v_user_id);\n    \n    RAISE NOTICE '=== ТЕСТ 1: Логирование INSERT ===';\n    \n    -- Добавляем новый товар\n    INSERT INTO products (sku, name, price, quantity)\n    VALUES ('TEST-001', 'Тестовый товар', 999.99, 10)\n    RETURNING id INTO v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'INSERT'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для INSERT: % (должно быть 1)', v_audit_count;\n    \n    RAISE NOTICE '=== ТЕСТ 2: Логирование UPDATE ===';\n    \n    -- Обновляем товар\n    UPDATE products \n    SET price = 899.99, quantity = 15\n    WHERE id = v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'UPDATE'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для UPDATE: % (должно быть 1)', v_audit_count;\n    \n    RAISE NOTICE '=== ТЕСТ 3: Логирование DELETE ===';\n    \n    -- Удаляем товар\n    DELETE FROM products WHERE id = v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'DELETE'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для DELETE: % (должно быть 1)', v_audit_count;\n    \n    -- Очищаем сессию\n    PERFORM clear_current_user();\nEND $$;\n\n-- =====================================================\n-- 5. ПРИМЕРЫ ЗАПРОСОВ К АУДИТУ\n-- =====================================================\n\n-- Показываем структуру аудита\nSELECT '=== СТРУКТУРА ТАБЛИЦЫ АУДИТА ===' as info;\n\n\n-- Последние 10 записей аудита\nSELECT '=== ПОСЛЕДНИЕ 10 ЗАПИСЕЙ АУДИТА ===' as info;\nSELECT \n    id,\n    table_name,\n    operation,\n    record_id,\n    changed_by,\n    changed_at,\n    db_user\nFROM audit_log\nORDER BY changed_at DESC\nLIMIT 10;\n\n-- Статистика по операциям\nSELECT '=== СТАТИСТИКА АУДИТА ===' as info;\nSELECT \n    table_name,\n    operation,\n    COUNT(*) as operations_count,\n    MIN(changed_at) as first_operation,\n    MAX(changed_at) as last_operation\nFROM audit_log\nGROUP BY table_name, operation\nORDER BY table_name, operation;\n\n-- =====================================================\n-- 6. ФУНКЦИИ ДЛЯ РАБОТЫ С АУДИТОМ\n-- =====================================================\n\n-- Функция для получения истории изменений записи\nCREATE OR REPLACE FUNCTION get_record_history(\n    p_table_name VARCHAR,\n    p_record_id INTEGER\n)\nRETURNS TABLE(\n    operation VARCHAR,\n    changed_at TIMESTAMP,\n    changed_by_username VARCHAR,\n    old_data JSONB,\n    new_data JSONB\n) AS $$\nBEGIN\n    RETURN QUERY\n    SELECT \n        a.operation,\n        a.changed_at,\n        u.username,\n        a.old_data,\n        a.new_data\n    FROM audit_log a\n    LEFT JOIN users u ON a.changed_by = u.id\n    WHERE a.table_name = p_table_name\n    AND a.record_id = p_record_id\n    ORDER BY a.changed_at DESC;\nEND;\n$$ LANGUAGE plpgsql STABLE SECURITY DEFINER;\n\n-- Функция для получения отчета по действиям пользователя\nCREATE OR REPLACE FUNCTION get_user_activity(\n    p_user_id INTEGER,\n    p_days INTEGER DEFAULT 7\n)\nRETURNS TABLE(\n    date DATE,\n    operation_count BIGINT,\n    tables_modified TEXT\n) AS $$\nBEGIN\n    RETURN QUERY\n    SELECT \n        DATE(a.changed_at) as date,\n        COUNT(*) as operation_count,\n        STRING_AGG(DISTINCT a.table_name, ', ') as tables_modified\n    FROM audit_log a\n    WHERE a.changed_by = p_user_id\n    AND a.changed_at >= CURRENT_DATE - p_days\n    GROUP BY DATE(a.changed_at)\n    ORDER BY date DESC;\nEND;\n$$ LANGUAGE plpgsql STABLE SECURITY DEFINER;\n\n-- =====================================================\n-- 7. ДЕМОНСТРАЦИЯ РАБОТЫ ФУНКЦИЙ АУДИТА\n-- =====================================================\n\nDO $$\nDECLARE\n    v_admin_id INTEGER;\n    v_test_record INTEGER;\n    rec RECORD;\nBEGIN\n    -- Получаем ID админа\n    SELECT id INTO v_admin_id FROM users WHERE username = 'admin_user';\n    \n    RAISE NOTICE '=== ДЕМО 1: История изменений ===';\n    \n    -- Создаем тестовую запись\n    INSERT INTO products (sku, name, price, quantity)\n    VALUES ('AUDIT-DEMO', 'Товар для аудита', 500.00, 20)\n    RETURNING id INTO v_test_record;\n    \n    -- Несколько изменений\n    UPDATE products SET price = 450.00 WHERE id = v_test_record;\n    UPDATE products SET quantity = 15 WHERE id = v_test_record;\n    UPDATE products SET name = 'Товар для аудита (обновлен)' WHERE id = v_test_record;\n    \n    -- Показываем историю\n    FOR rec IN \n        SELECT * FROM get_record_history('products', v_test_record)\n    LOOP\n        RAISE NOTICE '  %: % (старое: %, новое: %)', \n            rec.operation, rec.changed_at, rec.old_data, rec.new_data;\n    END LOOP;\n    \n    RAISE NOTICE '=== ДЕМО 2: Активность пользователя ===';\n    \n    -- Показываем активность админа\n    FOR rec IN \n        SELECT * FROM get_user_activity(v_admin_id, 1)\n    LOOP\n        RAISE NOTICE '  %: % операций (таблицы: %)', \n            rec.date, rec.operation_count, rec.tables_modified;\n    END LOOP;\n    \n    -- Очищаем\n    DELETE FROM products WHERE id = v_test_record;\nEND $$;\n\n-- =====================================================\n-- 8. ИТОГОВАЯ ПРОВЕРКА\n-- =====================================================\n\nSELECT '✅ АУДИТ УСПЕШНО НАСТРОЕН!' as message;\n\nSELECT \n    COUNT(*) as total_audit_records,\n    COUNT(DISTINCT table_name) as tables_tracked,\n    MIN(changed_at) as oldest_record,\n    MAX(changed_at) as newest_record\nFROM audit_log;	\N
3	products	DELETE	11	{"id": 11, "sku": "TEST-001", "name": "Тестовый товар", "price": 899.99, "quantity": 15, "created_at": "2026-02-16T10:10:36.149133", "updated_at": "2026-02-16T10:10:36.149133", "category_id": null, "description": null, "reserved_quantity": 0}	\N	6	2026-02-16 10:10:36.149133	postgres	\N	-- =====================================================\n-- ШАГ 4: АУДИТ - ЛОГИРОВАНИЕ ВСЕХ ИЗМЕНЕНИЙ (ИСПРАВЛЕНО)\n-- =====================================================\n\n-- =====================================================\n-- 1. ТАБЛИЦА ДЛЯ АУДИТА\n-- =====================================================\n\n-- Создаем таблицу аудита (ИСПРАВЛЕНО: session_user -> db_user)\nCREATE TABLE IF NOT EXISTS audit_log (\n    id BIGSERIAL PRIMARY KEY,\n    table_name VARCHAR(50) NOT NULL,\n    operation VARCHAR(10) NOT NULL,\n    record_id INTEGER NOT NULL,\n    old_data JSONB,\n    new_data JSONB,\n    changed_by INTEGER REFERENCES users(id),\n    changed_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,\n    db_user VARCHAR(50),        -- было session_user, переименовал\n    app_user VARCHAR(50),\n    query_text TEXT,             -- было query, переименовал\n    ip_address INET\n);\n\n-- Индексы для быстрого поиска по аудиту\nCREATE INDEX IF NOT EXISTS idx_audit_table_name ON audit_log(table_name);\nCREATE INDEX IF NOT EXISTS idx_audit_record_id ON audit_log(record_id);\nCREATE INDEX IF NOT EXISTS idx_audit_changed_by ON audit_log(changed_by);\nCREATE INDEX IF NOT EXISTS idx_audit_changed_at ON audit_log(changed_at);\n\n-- =====================================================\n-- 2. ФУНКЦИЯ ДЛЯ ТРИГГЕРА АУДИТА (ИСПРАВЛЕНО)\n-- =====================================================\n\nCREATE OR REPLACE FUNCTION audit_trigger_function()\nRETURNS TRIGGER AS $$\nDECLARE\n    current_user_id INTEGER;\n    old_json JSONB;\n    new_json JSONB;\n    query_text TEXT;\nBEGIN\n    -- Получаем ID текущего пользователя из настроек сессии\n    current_user_id := get_current_user_id();\n    \n    -- Получаем текущий SQL запрос (если доступно)\n    BEGIN\n        query_text := current_query();\n    EXCEPTION\n        WHEN OTHERS THEN\n            query_text := NULL;\n    END;\n    \n    -- Для UPDATE - логируем и старые и новые данные\n    IF TG_OP = 'UPDATE' THEN\n        -- Логируем только если реально что-то изменилось\n        IF OLD IS DISTINCT FROM NEW THEN\n            -- Конвертируем записи в JSONB\n            old_json := to_jsonb(OLD);\n            new_json := to_jsonb(NEW);\n            \n            INSERT INTO audit_log (\n                table_name, operation, record_id, \n                old_data, new_data, changed_by, \n                db_user, query_text            -- имена исправлены\n            ) VALUES (\n                TG_TABLE_NAME, 'UPDATE', OLD.id,\n                old_json, new_json, current_user_id,\n                session_user, query_text\n            );\n        END IF;\n        RETURN NEW;\n    \n    -- Для INSERT - логируем только новые данные\n    ELSIF TG_OP = 'INSERT' THEN\n        new_json := to_jsonb(NEW);\n        \n        INSERT INTO audit_log (\n            table_name, operation, record_id, \n            new_data, changed_by, db_user, query_text  -- имена исправлены\n        ) VALUES (\n            TG_TABLE_NAME, 'INSERT', NEW.id,\n            new_json, current_user_id,\n            session_user, query_text\n        );\n        RETURN NEW;\n    \n    -- Для DELETE - логируем старые данные\n    ELSIF TG_OP = 'DELETE' THEN\n        old_json := to_jsonb(OLD);\n        \n        INSERT INTO audit_log (\n            table_name, operation, record_id, \n            old_data, changed_by, db_user, query_text  -- имена исправлены\n        ) VALUES (\n            TG_TABLE_NAME, 'DELETE', OLD.id,\n            old_json, current_user_id,\n            session_user, query_text\n        );\n        RETURN OLD;\n    END IF;\n    \n    RETURN NULL;\nEND;\n$$ LANGUAGE plpgsql SECURITY DEFINER;\n\n-- =====================================================\n-- 3. НАЗНАЧАЕМ ТРИГГЕРЫ НА ВАЖНЫЕ ТАБЛИЦЫ\n-- =====================================================\n\n-- Функция для безопасного создания триггеров\nCREATE OR REPLACE FUNCTION create_audit_trigger(table_name TEXT)\nRETURNS VOID AS $$\nBEGIN\n    EXECUTE format('\n        DROP TRIGGER IF EXISTS audit_trigger ON %I;\n        CREATE TRIGGER audit_trigger\n        AFTER INSERT OR UPDATE OR DELETE ON %I\n        FOR EACH ROW EXECUTE FUNCTION audit_trigger_function();\n    ', table_name, table_name);\nEND;\n$$ LANGUAGE plpgsql;\n\n-- Создаем триггеры для всех важных таблиц\nSELECT create_audit_trigger('users');\nSELECT create_audit_trigger('products');\nSELECT create_audit_trigger('orders');\nSELECT create_audit_trigger('order_items');\nSELECT create_audit_trigger('carts');\nSELECT create_audit_trigger('cart_items');\n\n-- =====================================================\n-- 4. ТЕСТИРОВАНИЕ АУДИТА\n-- =====================================================\n\nDO $$\nDECLARE\n    v_user_id INTEGER;\n    v_product_id INTEGER;\n    v_order_id INTEGER;\n    v_audit_count INTEGER;\nBEGIN\n    -- Устанавливаем пользователя (админ)\n    SELECT id INTO v_user_id FROM users WHERE username = 'admin_user';\n    PERFORM set_current_user(v_user_id);\n    \n    RAISE NOTICE '=== ТЕСТ 1: Логирование INSERT ===';\n    \n    -- Добавляем новый товар\n    INSERT INTO products (sku, name, price, quantity)\n    VALUES ('TEST-001', 'Тестовый товар', 999.99, 10)\n    RETURNING id INTO v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'INSERT'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для INSERT: % (должно быть 1)', v_audit_count;\n    \n    RAISE NOTICE '=== ТЕСТ 2: Логирование UPDATE ===';\n    \n    -- Обновляем товар\n    UPDATE products \n    SET price = 899.99, quantity = 15\n    WHERE id = v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'UPDATE'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для UPDATE: % (должно быть 1)', v_audit_count;\n    \n    RAISE NOTICE '=== ТЕСТ 3: Логирование DELETE ===';\n    \n    -- Удаляем товар\n    DELETE FROM products WHERE id = v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'DELETE'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для DELETE: % (должно быть 1)', v_audit_count;\n    \n    -- Очищаем сессию\n    PERFORM clear_current_user();\nEND $$;\n\n-- =====================================================\n-- 5. ПРИМЕРЫ ЗАПРОСОВ К АУДИТУ\n-- =====================================================\n\n-- Показываем структуру аудита\nSELECT '=== СТРУКТУРА ТАБЛИЦЫ АУДИТА ===' as info;\n\n\n-- Последние 10 записей аудита\nSELECT '=== ПОСЛЕДНИЕ 10 ЗАПИСЕЙ АУДИТА ===' as info;\nSELECT \n    id,\n    table_name,\n    operation,\n    record_id,\n    changed_by,\n    changed_at,\n    db_user\nFROM audit_log\nORDER BY changed_at DESC\nLIMIT 10;\n\n-- Статистика по операциям\nSELECT '=== СТАТИСТИКА АУДИТА ===' as info;\nSELECT \n    table_name,\n    operation,\n    COUNT(*) as operations_count,\n    MIN(changed_at) as first_operation,\n    MAX(changed_at) as last_operation\nFROM audit_log\nGROUP BY table_name, operation\nORDER BY table_name, operation;\n\n-- =====================================================\n-- 6. ФУНКЦИИ ДЛЯ РАБОТЫ С АУДИТОМ\n-- =====================================================\n\n-- Функция для получения истории изменений записи\nCREATE OR REPLACE FUNCTION get_record_history(\n    p_table_name VARCHAR,\n    p_record_id INTEGER\n)\nRETURNS TABLE(\n    operation VARCHAR,\n    changed_at TIMESTAMP,\n    changed_by_username VARCHAR,\n    old_data JSONB,\n    new_data JSONB\n) AS $$\nBEGIN\n    RETURN QUERY\n    SELECT \n        a.operation,\n        a.changed_at,\n        u.username,\n        a.old_data,\n        a.new_data\n    FROM audit_log a\n    LEFT JOIN users u ON a.changed_by = u.id\n    WHERE a.table_name = p_table_name\n    AND a.record_id = p_record_id\n    ORDER BY a.changed_at DESC;\nEND;\n$$ LANGUAGE plpgsql STABLE SECURITY DEFINER;\n\n-- Функция для получения отчета по действиям пользователя\nCREATE OR REPLACE FUNCTION get_user_activity(\n    p_user_id INTEGER,\n    p_days INTEGER DEFAULT 7\n)\nRETURNS TABLE(\n    date DATE,\n    operation_count BIGINT,\n    tables_modified TEXT\n) AS $$\nBEGIN\n    RETURN QUERY\n    SELECT \n        DATE(a.changed_at) as date,\n        COUNT(*) as operation_count,\n        STRING_AGG(DISTINCT a.table_name, ', ') as tables_modified\n    FROM audit_log a\n    WHERE a.changed_by = p_user_id\n    AND a.changed_at >= CURRENT_DATE - p_days\n    GROUP BY DATE(a.changed_at)\n    ORDER BY date DESC;\nEND;\n$$ LANGUAGE plpgsql STABLE SECURITY DEFINER;\n\n-- =====================================================\n-- 7. ДЕМОНСТРАЦИЯ РАБОТЫ ФУНКЦИЙ АУДИТА\n-- =====================================================\n\nDO $$\nDECLARE\n    v_admin_id INTEGER;\n    v_test_record INTEGER;\n    rec RECORD;\nBEGIN\n    -- Получаем ID админа\n    SELECT id INTO v_admin_id FROM users WHERE username = 'admin_user';\n    \n    RAISE NOTICE '=== ДЕМО 1: История изменений ===';\n    \n    -- Создаем тестовую запись\n    INSERT INTO products (sku, name, price, quantity)\n    VALUES ('AUDIT-DEMO', 'Товар для аудита', 500.00, 20)\n    RETURNING id INTO v_test_record;\n    \n    -- Несколько изменений\n    UPDATE products SET price = 450.00 WHERE id = v_test_record;\n    UPDATE products SET quantity = 15 WHERE id = v_test_record;\n    UPDATE products SET name = 'Товар для аудита (обновлен)' WHERE id = v_test_record;\n    \n    -- Показываем историю\n    FOR rec IN \n        SELECT * FROM get_record_history('products', v_test_record)\n    LOOP\n        RAISE NOTICE '  %: % (старое: %, новое: %)', \n            rec.operation, rec.changed_at, rec.old_data, rec.new_data;\n    END LOOP;\n    \n    RAISE NOTICE '=== ДЕМО 2: Активность пользователя ===';\n    \n    -- Показываем активность админа\n    FOR rec IN \n        SELECT * FROM get_user_activity(v_admin_id, 1)\n    LOOP\n        RAISE NOTICE '  %: % операций (таблицы: %)', \n            rec.date, rec.operation_count, rec.tables_modified;\n    END LOOP;\n    \n    -- Очищаем\n    DELETE FROM products WHERE id = v_test_record;\nEND $$;\n\n-- =====================================================\n-- 8. ИТОГОВАЯ ПРОВЕРКА\n-- =====================================================\n\nSELECT '✅ АУДИТ УСПЕШНО НАСТРОЕН!' as message;\n\nSELECT \n    COUNT(*) as total_audit_records,\n    COUNT(DISTINCT table_name) as tables_tracked,\n    MIN(changed_at) as oldest_record,\n    MAX(changed_at) as newest_record\nFROM audit_log;	\N
4	products	INSERT	12	\N	{"id": 12, "sku": "AUDIT-DEMO", "name": "Товар для аудита", "price": 500.00, "quantity": 20, "created_at": "2026-02-16T10:10:36.149133", "updated_at": "2026-02-16T10:10:36.149133", "category_id": null, "description": null, "reserved_quantity": 0}	\N	2026-02-16 10:10:36.149133	postgres	\N	-- =====================================================\n-- ШАГ 4: АУДИТ - ЛОГИРОВАНИЕ ВСЕХ ИЗМЕНЕНИЙ (ИСПРАВЛЕНО)\n-- =====================================================\n\n-- =====================================================\n-- 1. ТАБЛИЦА ДЛЯ АУДИТА\n-- =====================================================\n\n-- Создаем таблицу аудита (ИСПРАВЛЕНО: session_user -> db_user)\nCREATE TABLE IF NOT EXISTS audit_log (\n    id BIGSERIAL PRIMARY KEY,\n    table_name VARCHAR(50) NOT NULL,\n    operation VARCHAR(10) NOT NULL,\n    record_id INTEGER NOT NULL,\n    old_data JSONB,\n    new_data JSONB,\n    changed_by INTEGER REFERENCES users(id),\n    changed_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,\n    db_user VARCHAR(50),        -- было session_user, переименовал\n    app_user VARCHAR(50),\n    query_text TEXT,             -- было query, переименовал\n    ip_address INET\n);\n\n-- Индексы для быстрого поиска по аудиту\nCREATE INDEX IF NOT EXISTS idx_audit_table_name ON audit_log(table_name);\nCREATE INDEX IF NOT EXISTS idx_audit_record_id ON audit_log(record_id);\nCREATE INDEX IF NOT EXISTS idx_audit_changed_by ON audit_log(changed_by);\nCREATE INDEX IF NOT EXISTS idx_audit_changed_at ON audit_log(changed_at);\n\n-- =====================================================\n-- 2. ФУНКЦИЯ ДЛЯ ТРИГГЕРА АУДИТА (ИСПРАВЛЕНО)\n-- =====================================================\n\nCREATE OR REPLACE FUNCTION audit_trigger_function()\nRETURNS TRIGGER AS $$\nDECLARE\n    current_user_id INTEGER;\n    old_json JSONB;\n    new_json JSONB;\n    query_text TEXT;\nBEGIN\n    -- Получаем ID текущего пользователя из настроек сессии\n    current_user_id := get_current_user_id();\n    \n    -- Получаем текущий SQL запрос (если доступно)\n    BEGIN\n        query_text := current_query();\n    EXCEPTION\n        WHEN OTHERS THEN\n            query_text := NULL;\n    END;\n    \n    -- Для UPDATE - логируем и старые и новые данные\n    IF TG_OP = 'UPDATE' THEN\n        -- Логируем только если реально что-то изменилось\n        IF OLD IS DISTINCT FROM NEW THEN\n            -- Конвертируем записи в JSONB\n            old_json := to_jsonb(OLD);\n            new_json := to_jsonb(NEW);\n            \n            INSERT INTO audit_log (\n                table_name, operation, record_id, \n                old_data, new_data, changed_by, \n                db_user, query_text            -- имена исправлены\n            ) VALUES (\n                TG_TABLE_NAME, 'UPDATE', OLD.id,\n                old_json, new_json, current_user_id,\n                session_user, query_text\n            );\n        END IF;\n        RETURN NEW;\n    \n    -- Для INSERT - логируем только новые данные\n    ELSIF TG_OP = 'INSERT' THEN\n        new_json := to_jsonb(NEW);\n        \n        INSERT INTO audit_log (\n            table_name, operation, record_id, \n            new_data, changed_by, db_user, query_text  -- имена исправлены\n        ) VALUES (\n            TG_TABLE_NAME, 'INSERT', NEW.id,\n            new_json, current_user_id,\n            session_user, query_text\n        );\n        RETURN NEW;\n    \n    -- Для DELETE - логируем старые данные\n    ELSIF TG_OP = 'DELETE' THEN\n        old_json := to_jsonb(OLD);\n        \n        INSERT INTO audit_log (\n            table_name, operation, record_id, \n            old_data, changed_by, db_user, query_text  -- имена исправлены\n        ) VALUES (\n            TG_TABLE_NAME, 'DELETE', OLD.id,\n            old_json, current_user_id,\n            session_user, query_text\n        );\n        RETURN OLD;\n    END IF;\n    \n    RETURN NULL;\nEND;\n$$ LANGUAGE plpgsql SECURITY DEFINER;\n\n-- =====================================================\n-- 3. НАЗНАЧАЕМ ТРИГГЕРЫ НА ВАЖНЫЕ ТАБЛИЦЫ\n-- =====================================================\n\n-- Функция для безопасного создания триггеров\nCREATE OR REPLACE FUNCTION create_audit_trigger(table_name TEXT)\nRETURNS VOID AS $$\nBEGIN\n    EXECUTE format('\n        DROP TRIGGER IF EXISTS audit_trigger ON %I;\n        CREATE TRIGGER audit_trigger\n        AFTER INSERT OR UPDATE OR DELETE ON %I\n        FOR EACH ROW EXECUTE FUNCTION audit_trigger_function();\n    ', table_name, table_name);\nEND;\n$$ LANGUAGE plpgsql;\n\n-- Создаем триггеры для всех важных таблиц\nSELECT create_audit_trigger('users');\nSELECT create_audit_trigger('products');\nSELECT create_audit_trigger('orders');\nSELECT create_audit_trigger('order_items');\nSELECT create_audit_trigger('carts');\nSELECT create_audit_trigger('cart_items');\n\n-- =====================================================\n-- 4. ТЕСТИРОВАНИЕ АУДИТА\n-- =====================================================\n\nDO $$\nDECLARE\n    v_user_id INTEGER;\n    v_product_id INTEGER;\n    v_order_id INTEGER;\n    v_audit_count INTEGER;\nBEGIN\n    -- Устанавливаем пользователя (админ)\n    SELECT id INTO v_user_id FROM users WHERE username = 'admin_user';\n    PERFORM set_current_user(v_user_id);\n    \n    RAISE NOTICE '=== ТЕСТ 1: Логирование INSERT ===';\n    \n    -- Добавляем новый товар\n    INSERT INTO products (sku, name, price, quantity)\n    VALUES ('TEST-001', 'Тестовый товар', 999.99, 10)\n    RETURNING id INTO v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'INSERT'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для INSERT: % (должно быть 1)', v_audit_count;\n    \n    RAISE NOTICE '=== ТЕСТ 2: Логирование UPDATE ===';\n    \n    -- Обновляем товар\n    UPDATE products \n    SET price = 899.99, quantity = 15\n    WHERE id = v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'UPDATE'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для UPDATE: % (должно быть 1)', v_audit_count;\n    \n    RAISE NOTICE '=== ТЕСТ 3: Логирование DELETE ===';\n    \n    -- Удаляем товар\n    DELETE FROM products WHERE id = v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'DELETE'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для DELETE: % (должно быть 1)', v_audit_count;\n    \n    -- Очищаем сессию\n    PERFORM clear_current_user();\nEND $$;\n\n-- =====================================================\n-- 5. ПРИМЕРЫ ЗАПРОСОВ К АУДИТУ\n-- =====================================================\n\n-- Показываем структуру аудита\nSELECT '=== СТРУКТУРА ТАБЛИЦЫ АУДИТА ===' as info;\n\n\n-- Последние 10 записей аудита\nSELECT '=== ПОСЛЕДНИЕ 10 ЗАПИСЕЙ АУДИТА ===' as info;\nSELECT \n    id,\n    table_name,\n    operation,\n    record_id,\n    changed_by,\n    changed_at,\n    db_user\nFROM audit_log\nORDER BY changed_at DESC\nLIMIT 10;\n\n-- Статистика по операциям\nSELECT '=== СТАТИСТИКА АУДИТА ===' as info;\nSELECT \n    table_name,\n    operation,\n    COUNT(*) as operations_count,\n    MIN(changed_at) as first_operation,\n    MAX(changed_at) as last_operation\nFROM audit_log\nGROUP BY table_name, operation\nORDER BY table_name, operation;\n\n-- =====================================================\n-- 6. ФУНКЦИИ ДЛЯ РАБОТЫ С АУДИТОМ\n-- =====================================================\n\n-- Функция для получения истории изменений записи\nCREATE OR REPLACE FUNCTION get_record_history(\n    p_table_name VARCHAR,\n    p_record_id INTEGER\n)\nRETURNS TABLE(\n    operation VARCHAR,\n    changed_at TIMESTAMP,\n    changed_by_username VARCHAR,\n    old_data JSONB,\n    new_data JSONB\n) AS $$\nBEGIN\n    RETURN QUERY\n    SELECT \n        a.operation,\n        a.changed_at,\n        u.username,\n        a.old_data,\n        a.new_data\n    FROM audit_log a\n    LEFT JOIN users u ON a.changed_by = u.id\n    WHERE a.table_name = p_table_name\n    AND a.record_id = p_record_id\n    ORDER BY a.changed_at DESC;\nEND;\n$$ LANGUAGE plpgsql STABLE SECURITY DEFINER;\n\n-- Функция для получения отчета по действиям пользователя\nCREATE OR REPLACE FUNCTION get_user_activity(\n    p_user_id INTEGER,\n    p_days INTEGER DEFAULT 7\n)\nRETURNS TABLE(\n    date DATE,\n    operation_count BIGINT,\n    tables_modified TEXT\n) AS $$\nBEGIN\n    RETURN QUERY\n    SELECT \n        DATE(a.changed_at) as date,\n        COUNT(*) as operation_count,\n        STRING_AGG(DISTINCT a.table_name, ', ') as tables_modified\n    FROM audit_log a\n    WHERE a.changed_by = p_user_id\n    AND a.changed_at >= CURRENT_DATE - p_days\n    GROUP BY DATE(a.changed_at)\n    ORDER BY date DESC;\nEND;\n$$ LANGUAGE plpgsql STABLE SECURITY DEFINER;\n\n-- =====================================================\n-- 7. ДЕМОНСТРАЦИЯ РАБОТЫ ФУНКЦИЙ АУДИТА\n-- =====================================================\n\nDO $$\nDECLARE\n    v_admin_id INTEGER;\n    v_test_record INTEGER;\n    rec RECORD;\nBEGIN\n    -- Получаем ID админа\n    SELECT id INTO v_admin_id FROM users WHERE username = 'admin_user';\n    \n    RAISE NOTICE '=== ДЕМО 1: История изменений ===';\n    \n    -- Создаем тестовую запись\n    INSERT INTO products (sku, name, price, quantity)\n    VALUES ('AUDIT-DEMO', 'Товар для аудита', 500.00, 20)\n    RETURNING id INTO v_test_record;\n    \n    -- Несколько изменений\n    UPDATE products SET price = 450.00 WHERE id = v_test_record;\n    UPDATE products SET quantity = 15 WHERE id = v_test_record;\n    UPDATE products SET name = 'Товар для аудита (обновлен)' WHERE id = v_test_record;\n    \n    -- Показываем историю\n    FOR rec IN \n        SELECT * FROM get_record_history('products', v_test_record)\n    LOOP\n        RAISE NOTICE '  %: % (старое: %, новое: %)', \n            rec.operation, rec.changed_at, rec.old_data, rec.new_data;\n    END LOOP;\n    \n    RAISE NOTICE '=== ДЕМО 2: Активность пользователя ===';\n    \n    -- Показываем активность админа\n    FOR rec IN \n        SELECT * FROM get_user_activity(v_admin_id, 1)\n    LOOP\n        RAISE NOTICE '  %: % операций (таблицы: %)', \n            rec.date, rec.operation_count, rec.tables_modified;\n    END LOOP;\n    \n    -- Очищаем\n    DELETE FROM products WHERE id = v_test_record;\nEND $$;\n\n-- =====================================================\n-- 8. ИТОГОВАЯ ПРОВЕРКА\n-- =====================================================\n\nSELECT '✅ АУДИТ УСПЕШНО НАСТРОЕН!' as message;\n\nSELECT \n    COUNT(*) as total_audit_records,\n    COUNT(DISTINCT table_name) as tables_tracked,\n    MIN(changed_at) as oldest_record,\n    MAX(changed_at) as newest_record\nFROM audit_log;	\N
5	products	UPDATE	12	{"id": 12, "sku": "AUDIT-DEMO", "name": "Товар для аудита", "price": 500.00, "quantity": 20, "created_at": "2026-02-16T10:10:36.149133", "updated_at": "2026-02-16T10:10:36.149133", "category_id": null, "description": null, "reserved_quantity": 0}	{"id": 12, "sku": "AUDIT-DEMO", "name": "Товар для аудита", "price": 450.00, "quantity": 20, "created_at": "2026-02-16T10:10:36.149133", "updated_at": "2026-02-16T10:10:36.149133", "category_id": null, "description": null, "reserved_quantity": 0}	\N	2026-02-16 10:10:36.149133	postgres	\N	-- =====================================================\n-- ШАГ 4: АУДИТ - ЛОГИРОВАНИЕ ВСЕХ ИЗМЕНЕНИЙ (ИСПРАВЛЕНО)\n-- =====================================================\n\n-- =====================================================\n-- 1. ТАБЛИЦА ДЛЯ АУДИТА\n-- =====================================================\n\n-- Создаем таблицу аудита (ИСПРАВЛЕНО: session_user -> db_user)\nCREATE TABLE IF NOT EXISTS audit_log (\n    id BIGSERIAL PRIMARY KEY,\n    table_name VARCHAR(50) NOT NULL,\n    operation VARCHAR(10) NOT NULL,\n    record_id INTEGER NOT NULL,\n    old_data JSONB,\n    new_data JSONB,\n    changed_by INTEGER REFERENCES users(id),\n    changed_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,\n    db_user VARCHAR(50),        -- было session_user, переименовал\n    app_user VARCHAR(50),\n    query_text TEXT,             -- было query, переименовал\n    ip_address INET\n);\n\n-- Индексы для быстрого поиска по аудиту\nCREATE INDEX IF NOT EXISTS idx_audit_table_name ON audit_log(table_name);\nCREATE INDEX IF NOT EXISTS idx_audit_record_id ON audit_log(record_id);\nCREATE INDEX IF NOT EXISTS idx_audit_changed_by ON audit_log(changed_by);\nCREATE INDEX IF NOT EXISTS idx_audit_changed_at ON audit_log(changed_at);\n\n-- =====================================================\n-- 2. ФУНКЦИЯ ДЛЯ ТРИГГЕРА АУДИТА (ИСПРАВЛЕНО)\n-- =====================================================\n\nCREATE OR REPLACE FUNCTION audit_trigger_function()\nRETURNS TRIGGER AS $$\nDECLARE\n    current_user_id INTEGER;\n    old_json JSONB;\n    new_json JSONB;\n    query_text TEXT;\nBEGIN\n    -- Получаем ID текущего пользователя из настроек сессии\n    current_user_id := get_current_user_id();\n    \n    -- Получаем текущий SQL запрос (если доступно)\n    BEGIN\n        query_text := current_query();\n    EXCEPTION\n        WHEN OTHERS THEN\n            query_text := NULL;\n    END;\n    \n    -- Для UPDATE - логируем и старые и новые данные\n    IF TG_OP = 'UPDATE' THEN\n        -- Логируем только если реально что-то изменилось\n        IF OLD IS DISTINCT FROM NEW THEN\n            -- Конвертируем записи в JSONB\n            old_json := to_jsonb(OLD);\n            new_json := to_jsonb(NEW);\n            \n            INSERT INTO audit_log (\n                table_name, operation, record_id, \n                old_data, new_data, changed_by, \n                db_user, query_text            -- имена исправлены\n            ) VALUES (\n                TG_TABLE_NAME, 'UPDATE', OLD.id,\n                old_json, new_json, current_user_id,\n                session_user, query_text\n            );\n        END IF;\n        RETURN NEW;\n    \n    -- Для INSERT - логируем только новые данные\n    ELSIF TG_OP = 'INSERT' THEN\n        new_json := to_jsonb(NEW);\n        \n        INSERT INTO audit_log (\n            table_name, operation, record_id, \n            new_data, changed_by, db_user, query_text  -- имена исправлены\n        ) VALUES (\n            TG_TABLE_NAME, 'INSERT', NEW.id,\n            new_json, current_user_id,\n            session_user, query_text\n        );\n        RETURN NEW;\n    \n    -- Для DELETE - логируем старые данные\n    ELSIF TG_OP = 'DELETE' THEN\n        old_json := to_jsonb(OLD);\n        \n        INSERT INTO audit_log (\n            table_name, operation, record_id, \n            old_data, changed_by, db_user, query_text  -- имена исправлены\n        ) VALUES (\n            TG_TABLE_NAME, 'DELETE', OLD.id,\n            old_json, current_user_id,\n            session_user, query_text\n        );\n        RETURN OLD;\n    END IF;\n    \n    RETURN NULL;\nEND;\n$$ LANGUAGE plpgsql SECURITY DEFINER;\n\n-- =====================================================\n-- 3. НАЗНАЧАЕМ ТРИГГЕРЫ НА ВАЖНЫЕ ТАБЛИЦЫ\n-- =====================================================\n\n-- Функция для безопасного создания триггеров\nCREATE OR REPLACE FUNCTION create_audit_trigger(table_name TEXT)\nRETURNS VOID AS $$\nBEGIN\n    EXECUTE format('\n        DROP TRIGGER IF EXISTS audit_trigger ON %I;\n        CREATE TRIGGER audit_trigger\n        AFTER INSERT OR UPDATE OR DELETE ON %I\n        FOR EACH ROW EXECUTE FUNCTION audit_trigger_function();\n    ', table_name, table_name);\nEND;\n$$ LANGUAGE plpgsql;\n\n-- Создаем триггеры для всех важных таблиц\nSELECT create_audit_trigger('users');\nSELECT create_audit_trigger('products');\nSELECT create_audit_trigger('orders');\nSELECT create_audit_trigger('order_items');\nSELECT create_audit_trigger('carts');\nSELECT create_audit_trigger('cart_items');\n\n-- =====================================================\n-- 4. ТЕСТИРОВАНИЕ АУДИТА\n-- =====================================================\n\nDO $$\nDECLARE\n    v_user_id INTEGER;\n    v_product_id INTEGER;\n    v_order_id INTEGER;\n    v_audit_count INTEGER;\nBEGIN\n    -- Устанавливаем пользователя (админ)\n    SELECT id INTO v_user_id FROM users WHERE username = 'admin_user';\n    PERFORM set_current_user(v_user_id);\n    \n    RAISE NOTICE '=== ТЕСТ 1: Логирование INSERT ===';\n    \n    -- Добавляем новый товар\n    INSERT INTO products (sku, name, price, quantity)\n    VALUES ('TEST-001', 'Тестовый товар', 999.99, 10)\n    RETURNING id INTO v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'INSERT'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для INSERT: % (должно быть 1)', v_audit_count;\n    \n    RAISE NOTICE '=== ТЕСТ 2: Логирование UPDATE ===';\n    \n    -- Обновляем товар\n    UPDATE products \n    SET price = 899.99, quantity = 15\n    WHERE id = v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'UPDATE'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для UPDATE: % (должно быть 1)', v_audit_count;\n    \n    RAISE NOTICE '=== ТЕСТ 3: Логирование DELETE ===';\n    \n    -- Удаляем товар\n    DELETE FROM products WHERE id = v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'DELETE'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для DELETE: % (должно быть 1)', v_audit_count;\n    \n    -- Очищаем сессию\n    PERFORM clear_current_user();\nEND $$;\n\n-- =====================================================\n-- 5. ПРИМЕРЫ ЗАПРОСОВ К АУДИТУ\n-- =====================================================\n\n-- Показываем структуру аудита\nSELECT '=== СТРУКТУРА ТАБЛИЦЫ АУДИТА ===' as info;\n\n\n-- Последние 10 записей аудита\nSELECT '=== ПОСЛЕДНИЕ 10 ЗАПИСЕЙ АУДИТА ===' as info;\nSELECT \n    id,\n    table_name,\n    operation,\n    record_id,\n    changed_by,\n    changed_at,\n    db_user\nFROM audit_log\nORDER BY changed_at DESC\nLIMIT 10;\n\n-- Статистика по операциям\nSELECT '=== СТАТИСТИКА АУДИТА ===' as info;\nSELECT \n    table_name,\n    operation,\n    COUNT(*) as operations_count,\n    MIN(changed_at) as first_operation,\n    MAX(changed_at) as last_operation\nFROM audit_log\nGROUP BY table_name, operation\nORDER BY table_name, operation;\n\n-- =====================================================\n-- 6. ФУНКЦИИ ДЛЯ РАБОТЫ С АУДИТОМ\n-- =====================================================\n\n-- Функция для получения истории изменений записи\nCREATE OR REPLACE FUNCTION get_record_history(\n    p_table_name VARCHAR,\n    p_record_id INTEGER\n)\nRETURNS TABLE(\n    operation VARCHAR,\n    changed_at TIMESTAMP,\n    changed_by_username VARCHAR,\n    old_data JSONB,\n    new_data JSONB\n) AS $$\nBEGIN\n    RETURN QUERY\n    SELECT \n        a.operation,\n        a.changed_at,\n        u.username,\n        a.old_data,\n        a.new_data\n    FROM audit_log a\n    LEFT JOIN users u ON a.changed_by = u.id\n    WHERE a.table_name = p_table_name\n    AND a.record_id = p_record_id\n    ORDER BY a.changed_at DESC;\nEND;\n$$ LANGUAGE plpgsql STABLE SECURITY DEFINER;\n\n-- Функция для получения отчета по действиям пользователя\nCREATE OR REPLACE FUNCTION get_user_activity(\n    p_user_id INTEGER,\n    p_days INTEGER DEFAULT 7\n)\nRETURNS TABLE(\n    date DATE,\n    operation_count BIGINT,\n    tables_modified TEXT\n) AS $$\nBEGIN\n    RETURN QUERY\n    SELECT \n        DATE(a.changed_at) as date,\n        COUNT(*) as operation_count,\n        STRING_AGG(DISTINCT a.table_name, ', ') as tables_modified\n    FROM audit_log a\n    WHERE a.changed_by = p_user_id\n    AND a.changed_at >= CURRENT_DATE - p_days\n    GROUP BY DATE(a.changed_at)\n    ORDER BY date DESC;\nEND;\n$$ LANGUAGE plpgsql STABLE SECURITY DEFINER;\n\n-- =====================================================\n-- 7. ДЕМОНСТРАЦИЯ РАБОТЫ ФУНКЦИЙ АУДИТА\n-- =====================================================\n\nDO $$\nDECLARE\n    v_admin_id INTEGER;\n    v_test_record INTEGER;\n    rec RECORD;\nBEGIN\n    -- Получаем ID админа\n    SELECT id INTO v_admin_id FROM users WHERE username = 'admin_user';\n    \n    RAISE NOTICE '=== ДЕМО 1: История изменений ===';\n    \n    -- Создаем тестовую запись\n    INSERT INTO products (sku, name, price, quantity)\n    VALUES ('AUDIT-DEMO', 'Товар для аудита', 500.00, 20)\n    RETURNING id INTO v_test_record;\n    \n    -- Несколько изменений\n    UPDATE products SET price = 450.00 WHERE id = v_test_record;\n    UPDATE products SET quantity = 15 WHERE id = v_test_record;\n    UPDATE products SET name = 'Товар для аудита (обновлен)' WHERE id = v_test_record;\n    \n    -- Показываем историю\n    FOR rec IN \n        SELECT * FROM get_record_history('products', v_test_record)\n    LOOP\n        RAISE NOTICE '  %: % (старое: %, новое: %)', \n            rec.operation, rec.changed_at, rec.old_data, rec.new_data;\n    END LOOP;\n    \n    RAISE NOTICE '=== ДЕМО 2: Активность пользователя ===';\n    \n    -- Показываем активность админа\n    FOR rec IN \n        SELECT * FROM get_user_activity(v_admin_id, 1)\n    LOOP\n        RAISE NOTICE '  %: % операций (таблицы: %)', \n            rec.date, rec.operation_count, rec.tables_modified;\n    END LOOP;\n    \n    -- Очищаем\n    DELETE FROM products WHERE id = v_test_record;\nEND $$;\n\n-- =====================================================\n-- 8. ИТОГОВАЯ ПРОВЕРКА\n-- =====================================================\n\nSELECT '✅ АУДИТ УСПЕШНО НАСТРОЕН!' as message;\n\nSELECT \n    COUNT(*) as total_audit_records,\n    COUNT(DISTINCT table_name) as tables_tracked,\n    MIN(changed_at) as oldest_record,\n    MAX(changed_at) as newest_record\nFROM audit_log;	\N
6	products	UPDATE	12	{"id": 12, "sku": "AUDIT-DEMO", "name": "Товар для аудита", "price": 450.00, "quantity": 20, "created_at": "2026-02-16T10:10:36.149133", "updated_at": "2026-02-16T10:10:36.149133", "category_id": null, "description": null, "reserved_quantity": 0}	{"id": 12, "sku": "AUDIT-DEMO", "name": "Товар для аудита", "price": 450.00, "quantity": 15, "created_at": "2026-02-16T10:10:36.149133", "updated_at": "2026-02-16T10:10:36.149133", "category_id": null, "description": null, "reserved_quantity": 0}	\N	2026-02-16 10:10:36.149133	postgres	\N	-- =====================================================\n-- ШАГ 4: АУДИТ - ЛОГИРОВАНИЕ ВСЕХ ИЗМЕНЕНИЙ (ИСПРАВЛЕНО)\n-- =====================================================\n\n-- =====================================================\n-- 1. ТАБЛИЦА ДЛЯ АУДИТА\n-- =====================================================\n\n-- Создаем таблицу аудита (ИСПРАВЛЕНО: session_user -> db_user)\nCREATE TABLE IF NOT EXISTS audit_log (\n    id BIGSERIAL PRIMARY KEY,\n    table_name VARCHAR(50) NOT NULL,\n    operation VARCHAR(10) NOT NULL,\n    record_id INTEGER NOT NULL,\n    old_data JSONB,\n    new_data JSONB,\n    changed_by INTEGER REFERENCES users(id),\n    changed_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,\n    db_user VARCHAR(50),        -- было session_user, переименовал\n    app_user VARCHAR(50),\n    query_text TEXT,             -- было query, переименовал\n    ip_address INET\n);\n\n-- Индексы для быстрого поиска по аудиту\nCREATE INDEX IF NOT EXISTS idx_audit_table_name ON audit_log(table_name);\nCREATE INDEX IF NOT EXISTS idx_audit_record_id ON audit_log(record_id);\nCREATE INDEX IF NOT EXISTS idx_audit_changed_by ON audit_log(changed_by);\nCREATE INDEX IF NOT EXISTS idx_audit_changed_at ON audit_log(changed_at);\n\n-- =====================================================\n-- 2. ФУНКЦИЯ ДЛЯ ТРИГГЕРА АУДИТА (ИСПРАВЛЕНО)\n-- =====================================================\n\nCREATE OR REPLACE FUNCTION audit_trigger_function()\nRETURNS TRIGGER AS $$\nDECLARE\n    current_user_id INTEGER;\n    old_json JSONB;\n    new_json JSONB;\n    query_text TEXT;\nBEGIN\n    -- Получаем ID текущего пользователя из настроек сессии\n    current_user_id := get_current_user_id();\n    \n    -- Получаем текущий SQL запрос (если доступно)\n    BEGIN\n        query_text := current_query();\n    EXCEPTION\n        WHEN OTHERS THEN\n            query_text := NULL;\n    END;\n    \n    -- Для UPDATE - логируем и старые и новые данные\n    IF TG_OP = 'UPDATE' THEN\n        -- Логируем только если реально что-то изменилось\n        IF OLD IS DISTINCT FROM NEW THEN\n            -- Конвертируем записи в JSONB\n            old_json := to_jsonb(OLD);\n            new_json := to_jsonb(NEW);\n            \n            INSERT INTO audit_log (\n                table_name, operation, record_id, \n                old_data, new_data, changed_by, \n                db_user, query_text            -- имена исправлены\n            ) VALUES (\n                TG_TABLE_NAME, 'UPDATE', OLD.id,\n                old_json, new_json, current_user_id,\n                session_user, query_text\n            );\n        END IF;\n        RETURN NEW;\n    \n    -- Для INSERT - логируем только новые данные\n    ELSIF TG_OP = 'INSERT' THEN\n        new_json := to_jsonb(NEW);\n        \n        INSERT INTO audit_log (\n            table_name, operation, record_id, \n            new_data, changed_by, db_user, query_text  -- имена исправлены\n        ) VALUES (\n            TG_TABLE_NAME, 'INSERT', NEW.id,\n            new_json, current_user_id,\n            session_user, query_text\n        );\n        RETURN NEW;\n    \n    -- Для DELETE - логируем старые данные\n    ELSIF TG_OP = 'DELETE' THEN\n        old_json := to_jsonb(OLD);\n        \n        INSERT INTO audit_log (\n            table_name, operation, record_id, \n            old_data, changed_by, db_user, query_text  -- имена исправлены\n        ) VALUES (\n            TG_TABLE_NAME, 'DELETE', OLD.id,\n            old_json, current_user_id,\n            session_user, query_text\n        );\n        RETURN OLD;\n    END IF;\n    \n    RETURN NULL;\nEND;\n$$ LANGUAGE plpgsql SECURITY DEFINER;\n\n-- =====================================================\n-- 3. НАЗНАЧАЕМ ТРИГГЕРЫ НА ВАЖНЫЕ ТАБЛИЦЫ\n-- =====================================================\n\n-- Функция для безопасного создания триггеров\nCREATE OR REPLACE FUNCTION create_audit_trigger(table_name TEXT)\nRETURNS VOID AS $$\nBEGIN\n    EXECUTE format('\n        DROP TRIGGER IF EXISTS audit_trigger ON %I;\n        CREATE TRIGGER audit_trigger\n        AFTER INSERT OR UPDATE OR DELETE ON %I\n        FOR EACH ROW EXECUTE FUNCTION audit_trigger_function();\n    ', table_name, table_name);\nEND;\n$$ LANGUAGE plpgsql;\n\n-- Создаем триггеры для всех важных таблиц\nSELECT create_audit_trigger('users');\nSELECT create_audit_trigger('products');\nSELECT create_audit_trigger('orders');\nSELECT create_audit_trigger('order_items');\nSELECT create_audit_trigger('carts');\nSELECT create_audit_trigger('cart_items');\n\n-- =====================================================\n-- 4. ТЕСТИРОВАНИЕ АУДИТА\n-- =====================================================\n\nDO $$\nDECLARE\n    v_user_id INTEGER;\n    v_product_id INTEGER;\n    v_order_id INTEGER;\n    v_audit_count INTEGER;\nBEGIN\n    -- Устанавливаем пользователя (админ)\n    SELECT id INTO v_user_id FROM users WHERE username = 'admin_user';\n    PERFORM set_current_user(v_user_id);\n    \n    RAISE NOTICE '=== ТЕСТ 1: Логирование INSERT ===';\n    \n    -- Добавляем новый товар\n    INSERT INTO products (sku, name, price, quantity)\n    VALUES ('TEST-001', 'Тестовый товар', 999.99, 10)\n    RETURNING id INTO v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'INSERT'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для INSERT: % (должно быть 1)', v_audit_count;\n    \n    RAISE NOTICE '=== ТЕСТ 2: Логирование UPDATE ===';\n    \n    -- Обновляем товар\n    UPDATE products \n    SET price = 899.99, quantity = 15\n    WHERE id = v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'UPDATE'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для UPDATE: % (должно быть 1)', v_audit_count;\n    \n    RAISE NOTICE '=== ТЕСТ 3: Логирование DELETE ===';\n    \n    -- Удаляем товар\n    DELETE FROM products WHERE id = v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'DELETE'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для DELETE: % (должно быть 1)', v_audit_count;\n    \n    -- Очищаем сессию\n    PERFORM clear_current_user();\nEND $$;\n\n-- =====================================================\n-- 5. ПРИМЕРЫ ЗАПРОСОВ К АУДИТУ\n-- =====================================================\n\n-- Показываем структуру аудита\nSELECT '=== СТРУКТУРА ТАБЛИЦЫ АУДИТА ===' as info;\n\n\n-- Последние 10 записей аудита\nSELECT '=== ПОСЛЕДНИЕ 10 ЗАПИСЕЙ АУДИТА ===' as info;\nSELECT \n    id,\n    table_name,\n    operation,\n    record_id,\n    changed_by,\n    changed_at,\n    db_user\nFROM audit_log\nORDER BY changed_at DESC\nLIMIT 10;\n\n-- Статистика по операциям\nSELECT '=== СТАТИСТИКА АУДИТА ===' as info;\nSELECT \n    table_name,\n    operation,\n    COUNT(*) as operations_count,\n    MIN(changed_at) as first_operation,\n    MAX(changed_at) as last_operation\nFROM audit_log\nGROUP BY table_name, operation\nORDER BY table_name, operation;\n\n-- =====================================================\n-- 6. ФУНКЦИИ ДЛЯ РАБОТЫ С АУДИТОМ\n-- =====================================================\n\n-- Функция для получения истории изменений записи\nCREATE OR REPLACE FUNCTION get_record_history(\n    p_table_name VARCHAR,\n    p_record_id INTEGER\n)\nRETURNS TABLE(\n    operation VARCHAR,\n    changed_at TIMESTAMP,\n    changed_by_username VARCHAR,\n    old_data JSONB,\n    new_data JSONB\n) AS $$\nBEGIN\n    RETURN QUERY\n    SELECT \n        a.operation,\n        a.changed_at,\n        u.username,\n        a.old_data,\n        a.new_data\n    FROM audit_log a\n    LEFT JOIN users u ON a.changed_by = u.id\n    WHERE a.table_name = p_table_name\n    AND a.record_id = p_record_id\n    ORDER BY a.changed_at DESC;\nEND;\n$$ LANGUAGE plpgsql STABLE SECURITY DEFINER;\n\n-- Функция для получения отчета по действиям пользователя\nCREATE OR REPLACE FUNCTION get_user_activity(\n    p_user_id INTEGER,\n    p_days INTEGER DEFAULT 7\n)\nRETURNS TABLE(\n    date DATE,\n    operation_count BIGINT,\n    tables_modified TEXT\n) AS $$\nBEGIN\n    RETURN QUERY\n    SELECT \n        DATE(a.changed_at) as date,\n        COUNT(*) as operation_count,\n        STRING_AGG(DISTINCT a.table_name, ', ') as tables_modified\n    FROM audit_log a\n    WHERE a.changed_by = p_user_id\n    AND a.changed_at >= CURRENT_DATE - p_days\n    GROUP BY DATE(a.changed_at)\n    ORDER BY date DESC;\nEND;\n$$ LANGUAGE plpgsql STABLE SECURITY DEFINER;\n\n-- =====================================================\n-- 7. ДЕМОНСТРАЦИЯ РАБОТЫ ФУНКЦИЙ АУДИТА\n-- =====================================================\n\nDO $$\nDECLARE\n    v_admin_id INTEGER;\n    v_test_record INTEGER;\n    rec RECORD;\nBEGIN\n    -- Получаем ID админа\n    SELECT id INTO v_admin_id FROM users WHERE username = 'admin_user';\n    \n    RAISE NOTICE '=== ДЕМО 1: История изменений ===';\n    \n    -- Создаем тестовую запись\n    INSERT INTO products (sku, name, price, quantity)\n    VALUES ('AUDIT-DEMO', 'Товар для аудита', 500.00, 20)\n    RETURNING id INTO v_test_record;\n    \n    -- Несколько изменений\n    UPDATE products SET price = 450.00 WHERE id = v_test_record;\n    UPDATE products SET quantity = 15 WHERE id = v_test_record;\n    UPDATE products SET name = 'Товар для аудита (обновлен)' WHERE id = v_test_record;\n    \n    -- Показываем историю\n    FOR rec IN \n        SELECT * FROM get_record_history('products', v_test_record)\n    LOOP\n        RAISE NOTICE '  %: % (старое: %, новое: %)', \n            rec.operation, rec.changed_at, rec.old_data, rec.new_data;\n    END LOOP;\n    \n    RAISE NOTICE '=== ДЕМО 2: Активность пользователя ===';\n    \n    -- Показываем активность админа\n    FOR rec IN \n        SELECT * FROM get_user_activity(v_admin_id, 1)\n    LOOP\n        RAISE NOTICE '  %: % операций (таблицы: %)', \n            rec.date, rec.operation_count, rec.tables_modified;\n    END LOOP;\n    \n    -- Очищаем\n    DELETE FROM products WHERE id = v_test_record;\nEND $$;\n\n-- =====================================================\n-- 8. ИТОГОВАЯ ПРОВЕРКА\n-- =====================================================\n\nSELECT '✅ АУДИТ УСПЕШНО НАСТРОЕН!' as message;\n\nSELECT \n    COUNT(*) as total_audit_records,\n    COUNT(DISTINCT table_name) as tables_tracked,\n    MIN(changed_at) as oldest_record,\n    MAX(changed_at) as newest_record\nFROM audit_log;	\N
7	products	UPDATE	12	{"id": 12, "sku": "AUDIT-DEMO", "name": "Товар для аудита", "price": 450.00, "quantity": 15, "created_at": "2026-02-16T10:10:36.149133", "updated_at": "2026-02-16T10:10:36.149133", "category_id": null, "description": null, "reserved_quantity": 0}	{"id": 12, "sku": "AUDIT-DEMO", "name": "Товар для аудита (обновлен)", "price": 450.00, "quantity": 15, "created_at": "2026-02-16T10:10:36.149133", "updated_at": "2026-02-16T10:10:36.149133", "category_id": null, "description": null, "reserved_quantity": 0}	\N	2026-02-16 10:10:36.149133	postgres	\N	-- =====================================================\n-- ШАГ 4: АУДИТ - ЛОГИРОВАНИЕ ВСЕХ ИЗМЕНЕНИЙ (ИСПРАВЛЕНО)\n-- =====================================================\n\n-- =====================================================\n-- 1. ТАБЛИЦА ДЛЯ АУДИТА\n-- =====================================================\n\n-- Создаем таблицу аудита (ИСПРАВЛЕНО: session_user -> db_user)\nCREATE TABLE IF NOT EXISTS audit_log (\n    id BIGSERIAL PRIMARY KEY,\n    table_name VARCHAR(50) NOT NULL,\n    operation VARCHAR(10) NOT NULL,\n    record_id INTEGER NOT NULL,\n    old_data JSONB,\n    new_data JSONB,\n    changed_by INTEGER REFERENCES users(id),\n    changed_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,\n    db_user VARCHAR(50),        -- было session_user, переименовал\n    app_user VARCHAR(50),\n    query_text TEXT,             -- было query, переименовал\n    ip_address INET\n);\n\n-- Индексы для быстрого поиска по аудиту\nCREATE INDEX IF NOT EXISTS idx_audit_table_name ON audit_log(table_name);\nCREATE INDEX IF NOT EXISTS idx_audit_record_id ON audit_log(record_id);\nCREATE INDEX IF NOT EXISTS idx_audit_changed_by ON audit_log(changed_by);\nCREATE INDEX IF NOT EXISTS idx_audit_changed_at ON audit_log(changed_at);\n\n-- =====================================================\n-- 2. ФУНКЦИЯ ДЛЯ ТРИГГЕРА АУДИТА (ИСПРАВЛЕНО)\n-- =====================================================\n\nCREATE OR REPLACE FUNCTION audit_trigger_function()\nRETURNS TRIGGER AS $$\nDECLARE\n    current_user_id INTEGER;\n    old_json JSONB;\n    new_json JSONB;\n    query_text TEXT;\nBEGIN\n    -- Получаем ID текущего пользователя из настроек сессии\n    current_user_id := get_current_user_id();\n    \n    -- Получаем текущий SQL запрос (если доступно)\n    BEGIN\n        query_text := current_query();\n    EXCEPTION\n        WHEN OTHERS THEN\n            query_text := NULL;\n    END;\n    \n    -- Для UPDATE - логируем и старые и новые данные\n    IF TG_OP = 'UPDATE' THEN\n        -- Логируем только если реально что-то изменилось\n        IF OLD IS DISTINCT FROM NEW THEN\n            -- Конвертируем записи в JSONB\n            old_json := to_jsonb(OLD);\n            new_json := to_jsonb(NEW);\n            \n            INSERT INTO audit_log (\n                table_name, operation, record_id, \n                old_data, new_data, changed_by, \n                db_user, query_text            -- имена исправлены\n            ) VALUES (\n                TG_TABLE_NAME, 'UPDATE', OLD.id,\n                old_json, new_json, current_user_id,\n                session_user, query_text\n            );\n        END IF;\n        RETURN NEW;\n    \n    -- Для INSERT - логируем только новые данные\n    ELSIF TG_OP = 'INSERT' THEN\n        new_json := to_jsonb(NEW);\n        \n        INSERT INTO audit_log (\n            table_name, operation, record_id, \n            new_data, changed_by, db_user, query_text  -- имена исправлены\n        ) VALUES (\n            TG_TABLE_NAME, 'INSERT', NEW.id,\n            new_json, current_user_id,\n            session_user, query_text\n        );\n        RETURN NEW;\n    \n    -- Для DELETE - логируем старые данные\n    ELSIF TG_OP = 'DELETE' THEN\n        old_json := to_jsonb(OLD);\n        \n        INSERT INTO audit_log (\n            table_name, operation, record_id, \n            old_data, changed_by, db_user, query_text  -- имена исправлены\n        ) VALUES (\n            TG_TABLE_NAME, 'DELETE', OLD.id,\n            old_json, current_user_id,\n            session_user, query_text\n        );\n        RETURN OLD;\n    END IF;\n    \n    RETURN NULL;\nEND;\n$$ LANGUAGE plpgsql SECURITY DEFINER;\n\n-- =====================================================\n-- 3. НАЗНАЧАЕМ ТРИГГЕРЫ НА ВАЖНЫЕ ТАБЛИЦЫ\n-- =====================================================\n\n-- Функция для безопасного создания триггеров\nCREATE OR REPLACE FUNCTION create_audit_trigger(table_name TEXT)\nRETURNS VOID AS $$\nBEGIN\n    EXECUTE format('\n        DROP TRIGGER IF EXISTS audit_trigger ON %I;\n        CREATE TRIGGER audit_trigger\n        AFTER INSERT OR UPDATE OR DELETE ON %I\n        FOR EACH ROW EXECUTE FUNCTION audit_trigger_function();\n    ', table_name, table_name);\nEND;\n$$ LANGUAGE plpgsql;\n\n-- Создаем триггеры для всех важных таблиц\nSELECT create_audit_trigger('users');\nSELECT create_audit_trigger('products');\nSELECT create_audit_trigger('orders');\nSELECT create_audit_trigger('order_items');\nSELECT create_audit_trigger('carts');\nSELECT create_audit_trigger('cart_items');\n\n-- =====================================================\n-- 4. ТЕСТИРОВАНИЕ АУДИТА\n-- =====================================================\n\nDO $$\nDECLARE\n    v_user_id INTEGER;\n    v_product_id INTEGER;\n    v_order_id INTEGER;\n    v_audit_count INTEGER;\nBEGIN\n    -- Устанавливаем пользователя (админ)\n    SELECT id INTO v_user_id FROM users WHERE username = 'admin_user';\n    PERFORM set_current_user(v_user_id);\n    \n    RAISE NOTICE '=== ТЕСТ 1: Логирование INSERT ===';\n    \n    -- Добавляем новый товар\n    INSERT INTO products (sku, name, price, quantity)\n    VALUES ('TEST-001', 'Тестовый товар', 999.99, 10)\n    RETURNING id INTO v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'INSERT'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для INSERT: % (должно быть 1)', v_audit_count;\n    \n    RAISE NOTICE '=== ТЕСТ 2: Логирование UPDATE ===';\n    \n    -- Обновляем товар\n    UPDATE products \n    SET price = 899.99, quantity = 15\n    WHERE id = v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'UPDATE'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для UPDATE: % (должно быть 1)', v_audit_count;\n    \n    RAISE NOTICE '=== ТЕСТ 3: Логирование DELETE ===';\n    \n    -- Удаляем товар\n    DELETE FROM products WHERE id = v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'DELETE'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для DELETE: % (должно быть 1)', v_audit_count;\n    \n    -- Очищаем сессию\n    PERFORM clear_current_user();\nEND $$;\n\n-- =====================================================\n-- 5. ПРИМЕРЫ ЗАПРОСОВ К АУДИТУ\n-- =====================================================\n\n-- Показываем структуру аудита\nSELECT '=== СТРУКТУРА ТАБЛИЦЫ АУДИТА ===' as info;\n\n\n-- Последние 10 записей аудита\nSELECT '=== ПОСЛЕДНИЕ 10 ЗАПИСЕЙ АУДИТА ===' as info;\nSELECT \n    id,\n    table_name,\n    operation,\n    record_id,\n    changed_by,\n    changed_at,\n    db_user\nFROM audit_log\nORDER BY changed_at DESC\nLIMIT 10;\n\n-- Статистика по операциям\nSELECT '=== СТАТИСТИКА АУДИТА ===' as info;\nSELECT \n    table_name,\n    operation,\n    COUNT(*) as operations_count,\n    MIN(changed_at) as first_operation,\n    MAX(changed_at) as last_operation\nFROM audit_log\nGROUP BY table_name, operation\nORDER BY table_name, operation;\n\n-- =====================================================\n-- 6. ФУНКЦИИ ДЛЯ РАБОТЫ С АУДИТОМ\n-- =====================================================\n\n-- Функция для получения истории изменений записи\nCREATE OR REPLACE FUNCTION get_record_history(\n    p_table_name VARCHAR,\n    p_record_id INTEGER\n)\nRETURNS TABLE(\n    operation VARCHAR,\n    changed_at TIMESTAMP,\n    changed_by_username VARCHAR,\n    old_data JSONB,\n    new_data JSONB\n) AS $$\nBEGIN\n    RETURN QUERY\n    SELECT \n        a.operation,\n        a.changed_at,\n        u.username,\n        a.old_data,\n        a.new_data\n    FROM audit_log a\n    LEFT JOIN users u ON a.changed_by = u.id\n    WHERE a.table_name = p_table_name\n    AND a.record_id = p_record_id\n    ORDER BY a.changed_at DESC;\nEND;\n$$ LANGUAGE plpgsql STABLE SECURITY DEFINER;\n\n-- Функция для получения отчета по действиям пользователя\nCREATE OR REPLACE FUNCTION get_user_activity(\n    p_user_id INTEGER,\n    p_days INTEGER DEFAULT 7\n)\nRETURNS TABLE(\n    date DATE,\n    operation_count BIGINT,\n    tables_modified TEXT\n) AS $$\nBEGIN\n    RETURN QUERY\n    SELECT \n        DATE(a.changed_at) as date,\n        COUNT(*) as operation_count,\n        STRING_AGG(DISTINCT a.table_name, ', ') as tables_modified\n    FROM audit_log a\n    WHERE a.changed_by = p_user_id\n    AND a.changed_at >= CURRENT_DATE - p_days\n    GROUP BY DATE(a.changed_at)\n    ORDER BY date DESC;\nEND;\n$$ LANGUAGE plpgsql STABLE SECURITY DEFINER;\n\n-- =====================================================\n-- 7. ДЕМОНСТРАЦИЯ РАБОТЫ ФУНКЦИЙ АУДИТА\n-- =====================================================\n\nDO $$\nDECLARE\n    v_admin_id INTEGER;\n    v_test_record INTEGER;\n    rec RECORD;\nBEGIN\n    -- Получаем ID админа\n    SELECT id INTO v_admin_id FROM users WHERE username = 'admin_user';\n    \n    RAISE NOTICE '=== ДЕМО 1: История изменений ===';\n    \n    -- Создаем тестовую запись\n    INSERT INTO products (sku, name, price, quantity)\n    VALUES ('AUDIT-DEMO', 'Товар для аудита', 500.00, 20)\n    RETURNING id INTO v_test_record;\n    \n    -- Несколько изменений\n    UPDATE products SET price = 450.00 WHERE id = v_test_record;\n    UPDATE products SET quantity = 15 WHERE id = v_test_record;\n    UPDATE products SET name = 'Товар для аудита (обновлен)' WHERE id = v_test_record;\n    \n    -- Показываем историю\n    FOR rec IN \n        SELECT * FROM get_record_history('products', v_test_record)\n    LOOP\n        RAISE NOTICE '  %: % (старое: %, новое: %)', \n            rec.operation, rec.changed_at, rec.old_data, rec.new_data;\n    END LOOP;\n    \n    RAISE NOTICE '=== ДЕМО 2: Активность пользователя ===';\n    \n    -- Показываем активность админа\n    FOR rec IN \n        SELECT * FROM get_user_activity(v_admin_id, 1)\n    LOOP\n        RAISE NOTICE '  %: % операций (таблицы: %)', \n            rec.date, rec.operation_count, rec.tables_modified;\n    END LOOP;\n    \n    -- Очищаем\n    DELETE FROM products WHERE id = v_test_record;\nEND $$;\n\n-- =====================================================\n-- 8. ИТОГОВАЯ ПРОВЕРКА\n-- =====================================================\n\nSELECT '✅ АУДИТ УСПЕШНО НАСТРОЕН!' as message;\n\nSELECT \n    COUNT(*) as total_audit_records,\n    COUNT(DISTINCT table_name) as tables_tracked,\n    MIN(changed_at) as oldest_record,\n    MAX(changed_at) as newest_record\nFROM audit_log;	\N
8	products	DELETE	12	{"id": 12, "sku": "AUDIT-DEMO", "name": "Товар для аудита (обновлен)", "price": 450.00, "quantity": 15, "created_at": "2026-02-16T10:10:36.149133", "updated_at": "2026-02-16T10:10:36.149133", "category_id": null, "description": null, "reserved_quantity": 0}	\N	\N	2026-02-16 10:10:36.149133	postgres	\N	-- =====================================================\n-- ШАГ 4: АУДИТ - ЛОГИРОВАНИЕ ВСЕХ ИЗМЕНЕНИЙ (ИСПРАВЛЕНО)\n-- =====================================================\n\n-- =====================================================\n-- 1. ТАБЛИЦА ДЛЯ АУДИТА\n-- =====================================================\n\n-- Создаем таблицу аудита (ИСПРАВЛЕНО: session_user -> db_user)\nCREATE TABLE IF NOT EXISTS audit_log (\n    id BIGSERIAL PRIMARY KEY,\n    table_name VARCHAR(50) NOT NULL,\n    operation VARCHAR(10) NOT NULL,\n    record_id INTEGER NOT NULL,\n    old_data JSONB,\n    new_data JSONB,\n    changed_by INTEGER REFERENCES users(id),\n    changed_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,\n    db_user VARCHAR(50),        -- было session_user, переименовал\n    app_user VARCHAR(50),\n    query_text TEXT,             -- было query, переименовал\n    ip_address INET\n);\n\n-- Индексы для быстрого поиска по аудиту\nCREATE INDEX IF NOT EXISTS idx_audit_table_name ON audit_log(table_name);\nCREATE INDEX IF NOT EXISTS idx_audit_record_id ON audit_log(record_id);\nCREATE INDEX IF NOT EXISTS idx_audit_changed_by ON audit_log(changed_by);\nCREATE INDEX IF NOT EXISTS idx_audit_changed_at ON audit_log(changed_at);\n\n-- =====================================================\n-- 2. ФУНКЦИЯ ДЛЯ ТРИГГЕРА АУДИТА (ИСПРАВЛЕНО)\n-- =====================================================\n\nCREATE OR REPLACE FUNCTION audit_trigger_function()\nRETURNS TRIGGER AS $$\nDECLARE\n    current_user_id INTEGER;\n    old_json JSONB;\n    new_json JSONB;\n    query_text TEXT;\nBEGIN\n    -- Получаем ID текущего пользователя из настроек сессии\n    current_user_id := get_current_user_id();\n    \n    -- Получаем текущий SQL запрос (если доступно)\n    BEGIN\n        query_text := current_query();\n    EXCEPTION\n        WHEN OTHERS THEN\n            query_text := NULL;\n    END;\n    \n    -- Для UPDATE - логируем и старые и новые данные\n    IF TG_OP = 'UPDATE' THEN\n        -- Логируем только если реально что-то изменилось\n        IF OLD IS DISTINCT FROM NEW THEN\n            -- Конвертируем записи в JSONB\n            old_json := to_jsonb(OLD);\n            new_json := to_jsonb(NEW);\n            \n            INSERT INTO audit_log (\n                table_name, operation, record_id, \n                old_data, new_data, changed_by, \n                db_user, query_text            -- имена исправлены\n            ) VALUES (\n                TG_TABLE_NAME, 'UPDATE', OLD.id,\n                old_json, new_json, current_user_id,\n                session_user, query_text\n            );\n        END IF;\n        RETURN NEW;\n    \n    -- Для INSERT - логируем только новые данные\n    ELSIF TG_OP = 'INSERT' THEN\n        new_json := to_jsonb(NEW);\n        \n        INSERT INTO audit_log (\n            table_name, operation, record_id, \n            new_data, changed_by, db_user, query_text  -- имена исправлены\n        ) VALUES (\n            TG_TABLE_NAME, 'INSERT', NEW.id,\n            new_json, current_user_id,\n            session_user, query_text\n        );\n        RETURN NEW;\n    \n    -- Для DELETE - логируем старые данные\n    ELSIF TG_OP = 'DELETE' THEN\n        old_json := to_jsonb(OLD);\n        \n        INSERT INTO audit_log (\n            table_name, operation, record_id, \n            old_data, changed_by, db_user, query_text  -- имена исправлены\n        ) VALUES (\n            TG_TABLE_NAME, 'DELETE', OLD.id,\n            old_json, current_user_id,\n            session_user, query_text\n        );\n        RETURN OLD;\n    END IF;\n    \n    RETURN NULL;\nEND;\n$$ LANGUAGE plpgsql SECURITY DEFINER;\n\n-- =====================================================\n-- 3. НАЗНАЧАЕМ ТРИГГЕРЫ НА ВАЖНЫЕ ТАБЛИЦЫ\n-- =====================================================\n\n-- Функция для безопасного создания триггеров\nCREATE OR REPLACE FUNCTION create_audit_trigger(table_name TEXT)\nRETURNS VOID AS $$\nBEGIN\n    EXECUTE format('\n        DROP TRIGGER IF EXISTS audit_trigger ON %I;\n        CREATE TRIGGER audit_trigger\n        AFTER INSERT OR UPDATE OR DELETE ON %I\n        FOR EACH ROW EXECUTE FUNCTION audit_trigger_function();\n    ', table_name, table_name);\nEND;\n$$ LANGUAGE plpgsql;\n\n-- Создаем триггеры для всех важных таблиц\nSELECT create_audit_trigger('users');\nSELECT create_audit_trigger('products');\nSELECT create_audit_trigger('orders');\nSELECT create_audit_trigger('order_items');\nSELECT create_audit_trigger('carts');\nSELECT create_audit_trigger('cart_items');\n\n-- =====================================================\n-- 4. ТЕСТИРОВАНИЕ АУДИТА\n-- =====================================================\n\nDO $$\nDECLARE\n    v_user_id INTEGER;\n    v_product_id INTEGER;\n    v_order_id INTEGER;\n    v_audit_count INTEGER;\nBEGIN\n    -- Устанавливаем пользователя (админ)\n    SELECT id INTO v_user_id FROM users WHERE username = 'admin_user';\n    PERFORM set_current_user(v_user_id);\n    \n    RAISE NOTICE '=== ТЕСТ 1: Логирование INSERT ===';\n    \n    -- Добавляем новый товар\n    INSERT INTO products (sku, name, price, quantity)\n    VALUES ('TEST-001', 'Тестовый товар', 999.99, 10)\n    RETURNING id INTO v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'INSERT'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для INSERT: % (должно быть 1)', v_audit_count;\n    \n    RAISE NOTICE '=== ТЕСТ 2: Логирование UPDATE ===';\n    \n    -- Обновляем товар\n    UPDATE products \n    SET price = 899.99, quantity = 15\n    WHERE id = v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'UPDATE'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для UPDATE: % (должно быть 1)', v_audit_count;\n    \n    RAISE NOTICE '=== ТЕСТ 3: Логирование DELETE ===';\n    \n    -- Удаляем товар\n    DELETE FROM products WHERE id = v_product_id;\n    \n    -- Проверяем аудит\n    SELECT COUNT(*) INTO v_audit_count \n    FROM audit_log \n    WHERE table_name = 'products' \n    AND operation = 'DELETE'\n    AND record_id = v_product_id;\n    \n    RAISE NOTICE 'Записей аудита для DELETE: % (должно быть 1)', v_audit_count;\n    \n    -- Очищаем сессию\n    PERFORM clear_current_user();\nEND $$;\n\n-- =====================================================\n-- 5. ПРИМЕРЫ ЗАПРОСОВ К АУДИТУ\n-- =====================================================\n\n-- Показываем структуру аудита\nSELECT '=== СТРУКТУРА ТАБЛИЦЫ АУДИТА ===' as info;\n\n\n-- Последние 10 записей аудита\nSELECT '=== ПОСЛЕДНИЕ 10 ЗАПИСЕЙ АУДИТА ===' as info;\nSELECT \n    id,\n    table_name,\n    operation,\n    record_id,\n    changed_by,\n    changed_at,\n    db_user\nFROM audit_log\nORDER BY changed_at DESC\nLIMIT 10;\n\n-- Статистика по операциям\nSELECT '=== СТАТИСТИКА АУДИТА ===' as info;\nSELECT \n    table_name,\n    operation,\n    COUNT(*) as operations_count,\n    MIN(changed_at) as first_operation,\n    MAX(changed_at) as last_operation\nFROM audit_log\nGROUP BY table_name, operation\nORDER BY table_name, operation;\n\n-- =====================================================\n-- 6. ФУНКЦИИ ДЛЯ РАБОТЫ С АУДИТОМ\n-- =====================================================\n\n-- Функция для получения истории изменений записи\nCREATE OR REPLACE FUNCTION get_record_history(\n    p_table_name VARCHAR,\n    p_record_id INTEGER\n)\nRETURNS TABLE(\n    operation VARCHAR,\n    changed_at TIMESTAMP,\n    changed_by_username VARCHAR,\n    old_data JSONB,\n    new_data JSONB\n) AS $$\nBEGIN\n    RETURN QUERY\n    SELECT \n        a.operation,\n        a.changed_at,\n        u.username,\n        a.old_data,\n        a.new_data\n    FROM audit_log a\n    LEFT JOIN users u ON a.changed_by = u.id\n    WHERE a.table_name = p_table_name\n    AND a.record_id = p_record_id\n    ORDER BY a.changed_at DESC;\nEND;\n$$ LANGUAGE plpgsql STABLE SECURITY DEFINER;\n\n-- Функция для получения отчета по действиям пользователя\nCREATE OR REPLACE FUNCTION get_user_activity(\n    p_user_id INTEGER,\n    p_days INTEGER DEFAULT 7\n)\nRETURNS TABLE(\n    date DATE,\n    operation_count BIGINT,\n    tables_modified TEXT\n) AS $$\nBEGIN\n    RETURN QUERY\n    SELECT \n        DATE(a.changed_at) as date,\n        COUNT(*) as operation_count,\n        STRING_AGG(DISTINCT a.table_name, ', ') as tables_modified\n    FROM audit_log a\n    WHERE a.changed_by = p_user_id\n    AND a.changed_at >= CURRENT_DATE - p_days\n    GROUP BY DATE(a.changed_at)\n    ORDER BY date DESC;\nEND;\n$$ LANGUAGE plpgsql STABLE SECURITY DEFINER;\n\n-- =====================================================\n-- 7. ДЕМОНСТРАЦИЯ РАБОТЫ ФУНКЦИЙ АУДИТА\n-- =====================================================\n\nDO $$\nDECLARE\n    v_admin_id INTEGER;\n    v_test_record INTEGER;\n    rec RECORD;\nBEGIN\n    -- Получаем ID админа\n    SELECT id INTO v_admin_id FROM users WHERE username = 'admin_user';\n    \n    RAISE NOTICE '=== ДЕМО 1: История изменений ===';\n    \n    -- Создаем тестовую запись\n    INSERT INTO products (sku, name, price, quantity)\n    VALUES ('AUDIT-DEMO', 'Товар для аудита', 500.00, 20)\n    RETURNING id INTO v_test_record;\n    \n    -- Несколько изменений\n    UPDATE products SET price = 450.00 WHERE id = v_test_record;\n    UPDATE products SET quantity = 15 WHERE id = v_test_record;\n    UPDATE products SET name = 'Товар для аудита (обновлен)' WHERE id = v_test_record;\n    \n    -- Показываем историю\n    FOR rec IN \n        SELECT * FROM get_record_history('products', v_test_record)\n    LOOP\n        RAISE NOTICE '  %: % (старое: %, новое: %)', \n            rec.operation, rec.changed_at, rec.old_data, rec.new_data;\n    END LOOP;\n    \n    RAISE NOTICE '=== ДЕМО 2: Активность пользователя ===';\n    \n    -- Показываем активность админа\n    FOR rec IN \n        SELECT * FROM get_user_activity(v_admin_id, 1)\n    LOOP\n        RAISE NOTICE '  %: % операций (таблицы: %)', \n            rec.date, rec.operation_count, rec.tables_modified;\n    END LOOP;\n    \n    -- Очищаем\n    DELETE FROM products WHERE id = v_test_record;\nEND $$;\n\n-- =====================================================\n-- 8. ИТОГОВАЯ ПРОВЕРКА\n-- =====================================================\n\nSELECT '✅ АУДИТ УСПЕШНО НАСТРОЕН!' as message;\n\nSELECT \n    COUNT(*) as total_audit_records,\n    COUNT(DISTINCT table_name) as tables_tracked,\n    MIN(changed_at) as oldest_record,\n    MAX(changed_at) as newest_record\nFROM audit_log;	\N
150921	products	INSERT	100014	\N	{"id": 100014, "sku": "LAST-ITEM", "name": "Последний товар в наличии", "price": 999.99, "quantity": 1, "created_at": "2026-02-16T10:27:46.315619", "updated_at": "2026-02-16T10:27:46.315619", "category_id": null, "description": null, "reserved_quantity": 0}	\N	2026-02-16 10:27:46.315619	postgres	\N	-- =====================================================\n-- ШАГ 7: ТРАНЗАКЦИИ И КОНКУРЕНТНОСТЬ (ИСПРАВЛЕНО)\n-- =====================================================\n\n-- =====================================================\n-- 1. ПОДГОТОВКА: создаем товар с ограниченным количеством\n-- =====================================================\n\n-- Добавляем товар, который будем тестировать\nINSERT INTO products (sku, name, price, quantity, reserved_quantity)\nVALUES ('LAST-ITEM', 'Последний товар в наличии', 999.99, 1, 0)\nON CONFLICT (sku) DO UPDATE \nSET quantity = 1, reserved_quantity = 0;\n\nSELECT '=== ТЕСТОВЫЙ ТОВАР ===' as info;\nSELECT id, sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 2. "ПЛОХАЯ" РЕАЛИЗАЦИЯ (БЕЗ ЗАЩИТЫ ОТ ГОНОК)\n-- =====================================================\n\n-- Функция покупки без защиты от гонок\nCREATE OR REPLACE FUNCTION buy_product_unsafe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Получаем цену и проверяем наличие\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id;\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'UNSAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация медленной операции (обработка платежа и т.д.)\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    -- Списываем товар\n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 3. ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ \n-- (ЗАПУСКАТЬ ПОСЛЕДОВАТЕЛЬНО, НО БЫСТРО)\n-- =====================================================\n\nSELECT '=== ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть -1)\nSELECT '=== РЕЗУЛЬТАТ ГОНОК ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 4. "ХОРОШАЯ" РЕАЛИЗАЦИЯ (С ЗАЩИТОЙ FOR UPDATE)\n-- =====================================================\n\n-- Сбрасываем товар в исходное состояние\nUPDATE products \nSET quantity = 1, reserved_quantity = 0 \nWHERE sku = 'LAST-ITEM';\n\n-- Функция покупки с защитой от гонок (FOR UPDATE)\nCREATE OR REPLACE FUNCTION buy_product_safe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Блокируем строку товара на время транзакции!\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id\n    FOR UPDATE;  -- КЛЮЧЕВОЙ МОМЕНТ!\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'SAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация обработки\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ и списываем товар\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ безопасно оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 5. ДЕМОНСТРАЦИЯ ЗАЩИТЫ\n-- =====================================================\n\nSELECT '=== ТЕПЕРЬ БЕЗОПАСНАЯ ВЕРСИЯ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть 0, второй получил отказ)\nSELECT '=== РЕЗУЛЬТАТ С ЗАЩИТОЙ ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 6. ПРОВЕРКА АУДИТА\n-- =====================================================\n\nSELECT '=== АУДИТ ОПЕРАЦИЙ ===' as info;\nSELECT \n    table_name,\n    operation,\n    COUNT(*) as operations,\n    MIN(changed_at) as first,\n    MAX(changed_at) as last\nFROM audit_log\nWHERE table_name IN ('products', 'orders')\nAND changed_at > NOW() - INTERVAL '5 minutes'\nGROUP BY table_name, operation;\n\n-- =====================================================\n-- 7. ВЫВОДЫ\n-- =====================================================\n\nSELECT '==================================================' as line;\nSELECT 'ВЫВОДЫ ПО ТРАНЗАКЦИЯМ:' as conclusions;\nSELECT '==================================================' as line;\nSELECT '1. Без FOR UPDATE - данные портятся (quantity < 0)' as point;\nSELECT '2. С FOR UPDATE - второй покупатель ждет и получает отказ' as point;\nSELECT '3. Аудит фиксирует все попытки' as point;	\N
150922	orders	INSERT	20005	\N	{"id": 20005, "status": "new", "paid_at": null, "user_id": 9, "created_at": "2026-02-16T10:27:46.315619", "shipped_at": null, "updated_at": "2026-02-16T10:27:46.315619", "order_number": "UNSAFE-9-6866", "total_amount": 999.99}	\N	2026-02-16 10:27:46.315619	postgres	\N	-- =====================================================\n-- ШАГ 7: ТРАНЗАКЦИИ И КОНКУРЕНТНОСТЬ (ИСПРАВЛЕНО)\n-- =====================================================\n\n-- =====================================================\n-- 1. ПОДГОТОВКА: создаем товар с ограниченным количеством\n-- =====================================================\n\n-- Добавляем товар, который будем тестировать\nINSERT INTO products (sku, name, price, quantity, reserved_quantity)\nVALUES ('LAST-ITEM', 'Последний товар в наличии', 999.99, 1, 0)\nON CONFLICT (sku) DO UPDATE \nSET quantity = 1, reserved_quantity = 0;\n\nSELECT '=== ТЕСТОВЫЙ ТОВАР ===' as info;\nSELECT id, sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 2. "ПЛОХАЯ" РЕАЛИЗАЦИЯ (БЕЗ ЗАЩИТЫ ОТ ГОНОК)\n-- =====================================================\n\n-- Функция покупки без защиты от гонок\nCREATE OR REPLACE FUNCTION buy_product_unsafe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Получаем цену и проверяем наличие\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id;\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'UNSAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация медленной операции (обработка платежа и т.д.)\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    -- Списываем товар\n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 3. ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ \n-- (ЗАПУСКАТЬ ПОСЛЕДОВАТЕЛЬНО, НО БЫСТРО)\n-- =====================================================\n\nSELECT '=== ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть -1)\nSELECT '=== РЕЗУЛЬТАТ ГОНОК ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 4. "ХОРОШАЯ" РЕАЛИЗАЦИЯ (С ЗАЩИТОЙ FOR UPDATE)\n-- =====================================================\n\n-- Сбрасываем товар в исходное состояние\nUPDATE products \nSET quantity = 1, reserved_quantity = 0 \nWHERE sku = 'LAST-ITEM';\n\n-- Функция покупки с защитой от гонок (FOR UPDATE)\nCREATE OR REPLACE FUNCTION buy_product_safe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Блокируем строку товара на время транзакции!\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id\n    FOR UPDATE;  -- КЛЮЧЕВОЙ МОМЕНТ!\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'SAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация обработки\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ и списываем товар\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ безопасно оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 5. ДЕМОНСТРАЦИЯ ЗАЩИТЫ\n-- =====================================================\n\nSELECT '=== ТЕПЕРЬ БЕЗОПАСНАЯ ВЕРСИЯ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть 0, второй получил отказ)\nSELECT '=== РЕЗУЛЬТАТ С ЗАЩИТОЙ ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 6. ПРОВЕРКА АУДИТА\n-- =====================================================\n\nSELECT '=== АУДИТ ОПЕРАЦИЙ ===' as info;\nSELECT \n    table_name,\n    operation,\n    COUNT(*) as operations,\n    MIN(changed_at) as first,\n    MAX(changed_at) as last\nFROM audit_log\nWHERE table_name IN ('products', 'orders')\nAND changed_at > NOW() - INTERVAL '5 minutes'\nGROUP BY table_name, operation;\n\n-- =====================================================\n-- 7. ВЫВОДЫ\n-- =====================================================\n\nSELECT '==================================================' as line;\nSELECT 'ВЫВОДЫ ПО ТРАНЗАКЦИЯМ:' as conclusions;\nSELECT '==================================================' as line;\nSELECT '1. Без FOR UPDATE - данные портятся (quantity < 0)' as point;\nSELECT '2. С FOR UPDATE - второй покупатель ждет и получает отказ' as point;\nSELECT '3. Аудит фиксирует все попытки' as point;	\N
150923	order_items	INSERT	59903	\N	{"id": 59903, "total": 999.99, "order_id": 20005, "quantity": 1, "product_id": 100014, "price_at_order": 999.99}	\N	2026-02-16 10:27:46.315619	postgres	\N	-- =====================================================\n-- ШАГ 7: ТРАНЗАКЦИИ И КОНКУРЕНТНОСТЬ (ИСПРАВЛЕНО)\n-- =====================================================\n\n-- =====================================================\n-- 1. ПОДГОТОВКА: создаем товар с ограниченным количеством\n-- =====================================================\n\n-- Добавляем товар, который будем тестировать\nINSERT INTO products (sku, name, price, quantity, reserved_quantity)\nVALUES ('LAST-ITEM', 'Последний товар в наличии', 999.99, 1, 0)\nON CONFLICT (sku) DO UPDATE \nSET quantity = 1, reserved_quantity = 0;\n\nSELECT '=== ТЕСТОВЫЙ ТОВАР ===' as info;\nSELECT id, sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 2. "ПЛОХАЯ" РЕАЛИЗАЦИЯ (БЕЗ ЗАЩИТЫ ОТ ГОНОК)\n-- =====================================================\n\n-- Функция покупки без защиты от гонок\nCREATE OR REPLACE FUNCTION buy_product_unsafe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Получаем цену и проверяем наличие\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id;\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'UNSAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация медленной операции (обработка платежа и т.д.)\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    -- Списываем товар\n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 3. ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ \n-- (ЗАПУСКАТЬ ПОСЛЕДОВАТЕЛЬНО, НО БЫСТРО)\n-- =====================================================\n\nSELECT '=== ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть -1)\nSELECT '=== РЕЗУЛЬТАТ ГОНОК ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 4. "ХОРОШАЯ" РЕАЛИЗАЦИЯ (С ЗАЩИТОЙ FOR UPDATE)\n-- =====================================================\n\n-- Сбрасываем товар в исходное состояние\nUPDATE products \nSET quantity = 1, reserved_quantity = 0 \nWHERE sku = 'LAST-ITEM';\n\n-- Функция покупки с защитой от гонок (FOR UPDATE)\nCREATE OR REPLACE FUNCTION buy_product_safe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Блокируем строку товара на время транзакции!\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id\n    FOR UPDATE;  -- КЛЮЧЕВОЙ МОМЕНТ!\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'SAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация обработки\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ и списываем товар\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ безопасно оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 5. ДЕМОНСТРАЦИЯ ЗАЩИТЫ\n-- =====================================================\n\nSELECT '=== ТЕПЕРЬ БЕЗОПАСНАЯ ВЕРСИЯ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть 0, второй получил отказ)\nSELECT '=== РЕЗУЛЬТАТ С ЗАЩИТОЙ ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 6. ПРОВЕРКА АУДИТА\n-- =====================================================\n\nSELECT '=== АУДИТ ОПЕРАЦИЙ ===' as info;\nSELECT \n    table_name,\n    operation,\n    COUNT(*) as operations,\n    MIN(changed_at) as first,\n    MAX(changed_at) as last\nFROM audit_log\nWHERE table_name IN ('products', 'orders')\nAND changed_at > NOW() - INTERVAL '5 minutes'\nGROUP BY table_name, operation;\n\n-- =====================================================\n-- 7. ВЫВОДЫ\n-- =====================================================\n\nSELECT '==================================================' as line;\nSELECT 'ВЫВОДЫ ПО ТРАНЗАКЦИЯМ:' as conclusions;\nSELECT '==================================================' as line;\nSELECT '1. Без FOR UPDATE - данные портятся (quantity < 0)' as point;\nSELECT '2. С FOR UPDATE - второй покупатель ждет и получает отказ' as point;\nSELECT '3. Аудит фиксирует все попытки' as point;	\N
150924	products	UPDATE	100014	{"id": 100014, "sku": "LAST-ITEM", "name": "Последний товар в наличии", "price": 999.99, "quantity": 1, "created_at": "2026-02-16T10:27:46.315619", "updated_at": "2026-02-16T10:27:46.315619", "category_id": null, "description": null, "reserved_quantity": 0}	{"id": 100014, "sku": "LAST-ITEM", "name": "Последний товар в наличии", "price": 999.99, "quantity": 1, "created_at": "2026-02-16T10:27:46.315619", "updated_at": "2026-02-16T10:27:46.315619", "category_id": null, "description": null, "reserved_quantity": 1}	\N	2026-02-16 10:27:46.315619	postgres	\N	-- =====================================================\n-- ШАГ 7: ТРАНЗАКЦИИ И КОНКУРЕНТНОСТЬ (ИСПРАВЛЕНО)\n-- =====================================================\n\n-- =====================================================\n-- 1. ПОДГОТОВКА: создаем товар с ограниченным количеством\n-- =====================================================\n\n-- Добавляем товар, который будем тестировать\nINSERT INTO products (sku, name, price, quantity, reserved_quantity)\nVALUES ('LAST-ITEM', 'Последний товар в наличии', 999.99, 1, 0)\nON CONFLICT (sku) DO UPDATE \nSET quantity = 1, reserved_quantity = 0;\n\nSELECT '=== ТЕСТОВЫЙ ТОВАР ===' as info;\nSELECT id, sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 2. "ПЛОХАЯ" РЕАЛИЗАЦИЯ (БЕЗ ЗАЩИТЫ ОТ ГОНОК)\n-- =====================================================\n\n-- Функция покупки без защиты от гонок\nCREATE OR REPLACE FUNCTION buy_product_unsafe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Получаем цену и проверяем наличие\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id;\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'UNSAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация медленной операции (обработка платежа и т.д.)\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    -- Списываем товар\n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 3. ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ \n-- (ЗАПУСКАТЬ ПОСЛЕДОВАТЕЛЬНО, НО БЫСТРО)\n-- =====================================================\n\nSELECT '=== ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть -1)\nSELECT '=== РЕЗУЛЬТАТ ГОНОК ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 4. "ХОРОШАЯ" РЕАЛИЗАЦИЯ (С ЗАЩИТОЙ FOR UPDATE)\n-- =====================================================\n\n-- Сбрасываем товар в исходное состояние\nUPDATE products \nSET quantity = 1, reserved_quantity = 0 \nWHERE sku = 'LAST-ITEM';\n\n-- Функция покупки с защитой от гонок (FOR UPDATE)\nCREATE OR REPLACE FUNCTION buy_product_safe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Блокируем строку товара на время транзакции!\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id\n    FOR UPDATE;  -- КЛЮЧЕВОЙ МОМЕНТ!\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'SAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация обработки\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ и списываем товар\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ безопасно оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 5. ДЕМОНСТРАЦИЯ ЗАЩИТЫ\n-- =====================================================\n\nSELECT '=== ТЕПЕРЬ БЕЗОПАСНАЯ ВЕРСИЯ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть 0, второй получил отказ)\nSELECT '=== РЕЗУЛЬТАТ С ЗАЩИТОЙ ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 6. ПРОВЕРКА АУДИТА\n-- =====================================================\n\nSELECT '=== АУДИТ ОПЕРАЦИЙ ===' as info;\nSELECT \n    table_name,\n    operation,\n    COUNT(*) as operations,\n    MIN(changed_at) as first,\n    MAX(changed_at) as last\nFROM audit_log\nWHERE table_name IN ('products', 'orders')\nAND changed_at > NOW() - INTERVAL '5 minutes'\nGROUP BY table_name, operation;\n\n-- =====================================================\n-- 7. ВЫВОДЫ\n-- =====================================================\n\nSELECT '==================================================' as line;\nSELECT 'ВЫВОДЫ ПО ТРАНЗАКЦИЯМ:' as conclusions;\nSELECT '==================================================' as line;\nSELECT '1. Без FOR UPDATE - данные портятся (quantity < 0)' as point;\nSELECT '2. С FOR UPDATE - второй покупатель ждет и получает отказ' as point;\nSELECT '3. Аудит фиксирует все попытки' as point;	\N
150925	orders	UPDATE	20005	{"id": 20005, "status": "new", "paid_at": null, "user_id": 9, "created_at": "2026-02-16T10:27:46.315619", "shipped_at": null, "updated_at": "2026-02-16T10:27:46.315619", "order_number": "UNSAFE-9-6866", "total_amount": 999.99}	{"id": 20005, "status": "paid", "paid_at": null, "user_id": 9, "created_at": "2026-02-16T10:27:46.315619", "shipped_at": null, "updated_at": "2026-02-16T10:27:46.315619", "order_number": "UNSAFE-9-6866", "total_amount": 999.99}	\N	2026-02-16 10:27:46.315619	postgres	\N	-- =====================================================\n-- ШАГ 7: ТРАНЗАКЦИИ И КОНКУРЕНТНОСТЬ (ИСПРАВЛЕНО)\n-- =====================================================\n\n-- =====================================================\n-- 1. ПОДГОТОВКА: создаем товар с ограниченным количеством\n-- =====================================================\n\n-- Добавляем товар, который будем тестировать\nINSERT INTO products (sku, name, price, quantity, reserved_quantity)\nVALUES ('LAST-ITEM', 'Последний товар в наличии', 999.99, 1, 0)\nON CONFLICT (sku) DO UPDATE \nSET quantity = 1, reserved_quantity = 0;\n\nSELECT '=== ТЕСТОВЫЙ ТОВАР ===' as info;\nSELECT id, sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 2. "ПЛОХАЯ" РЕАЛИЗАЦИЯ (БЕЗ ЗАЩИТЫ ОТ ГОНОК)\n-- =====================================================\n\n-- Функция покупки без защиты от гонок\nCREATE OR REPLACE FUNCTION buy_product_unsafe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Получаем цену и проверяем наличие\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id;\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'UNSAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация медленной операции (обработка платежа и т.д.)\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    -- Списываем товар\n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 3. ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ \n-- (ЗАПУСКАТЬ ПОСЛЕДОВАТЕЛЬНО, НО БЫСТРО)\n-- =====================================================\n\nSELECT '=== ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть -1)\nSELECT '=== РЕЗУЛЬТАТ ГОНОК ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 4. "ХОРОШАЯ" РЕАЛИЗАЦИЯ (С ЗАЩИТОЙ FOR UPDATE)\n-- =====================================================\n\n-- Сбрасываем товар в исходное состояние\nUPDATE products \nSET quantity = 1, reserved_quantity = 0 \nWHERE sku = 'LAST-ITEM';\n\n-- Функция покупки с защитой от гонок (FOR UPDATE)\nCREATE OR REPLACE FUNCTION buy_product_safe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Блокируем строку товара на время транзакции!\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id\n    FOR UPDATE;  -- КЛЮЧЕВОЙ МОМЕНТ!\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'SAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация обработки\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ и списываем товар\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ безопасно оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 5. ДЕМОНСТРАЦИЯ ЗАЩИТЫ\n-- =====================================================\n\nSELECT '=== ТЕПЕРЬ БЕЗОПАСНАЯ ВЕРСИЯ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть 0, второй получил отказ)\nSELECT '=== РЕЗУЛЬТАТ С ЗАЩИТОЙ ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 6. ПРОВЕРКА АУДИТА\n-- =====================================================\n\nSELECT '=== АУДИТ ОПЕРАЦИЙ ===' as info;\nSELECT \n    table_name,\n    operation,\n    COUNT(*) as operations,\n    MIN(changed_at) as first,\n    MAX(changed_at) as last\nFROM audit_log\nWHERE table_name IN ('products', 'orders')\nAND changed_at > NOW() - INTERVAL '5 minutes'\nGROUP BY table_name, operation;\n\n-- =====================================================\n-- 7. ВЫВОДЫ\n-- =====================================================\n\nSELECT '==================================================' as line;\nSELECT 'ВЫВОДЫ ПО ТРАНЗАКЦИЯМ:' as conclusions;\nSELECT '==================================================' as line;\nSELECT '1. Без FOR UPDATE - данные портятся (quantity < 0)' as point;\nSELECT '2. С FOR UPDATE - второй покупатель ждет и получает отказ' as point;\nSELECT '3. Аудит фиксирует все попытки' as point;	\N
150926	products	UPDATE	100014	{"id": 100014, "sku": "LAST-ITEM", "name": "Последний товар в наличии", "price": 999.99, "quantity": 1, "created_at": "2026-02-16T10:27:46.315619", "updated_at": "2026-02-16T10:27:46.315619", "category_id": null, "description": null, "reserved_quantity": 1}	{"id": 100014, "sku": "LAST-ITEM", "name": "Последний товар в наличии", "price": 999.99, "quantity": 0, "created_at": "2026-02-16T10:27:46.315619", "updated_at": "2026-02-16T10:27:46.315619", "category_id": null, "description": null, "reserved_quantity": 0}	\N	2026-02-16 10:27:46.315619	postgres	\N	-- =====================================================\n-- ШАГ 7: ТРАНЗАКЦИИ И КОНКУРЕНТНОСТЬ (ИСПРАВЛЕНО)\n-- =====================================================\n\n-- =====================================================\n-- 1. ПОДГОТОВКА: создаем товар с ограниченным количеством\n-- =====================================================\n\n-- Добавляем товар, который будем тестировать\nINSERT INTO products (sku, name, price, quantity, reserved_quantity)\nVALUES ('LAST-ITEM', 'Последний товар в наличии', 999.99, 1, 0)\nON CONFLICT (sku) DO UPDATE \nSET quantity = 1, reserved_quantity = 0;\n\nSELECT '=== ТЕСТОВЫЙ ТОВАР ===' as info;\nSELECT id, sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 2. "ПЛОХАЯ" РЕАЛИЗАЦИЯ (БЕЗ ЗАЩИТЫ ОТ ГОНОК)\n-- =====================================================\n\n-- Функция покупки без защиты от гонок\nCREATE OR REPLACE FUNCTION buy_product_unsafe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Получаем цену и проверяем наличие\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id;\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'UNSAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация медленной операции (обработка платежа и т.д.)\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    -- Списываем товар\n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 3. ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ \n-- (ЗАПУСКАТЬ ПОСЛЕДОВАТЕЛЬНО, НО БЫСТРО)\n-- =====================================================\n\nSELECT '=== ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть -1)\nSELECT '=== РЕЗУЛЬТАТ ГОНОК ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 4. "ХОРОШАЯ" РЕАЛИЗАЦИЯ (С ЗАЩИТОЙ FOR UPDATE)\n-- =====================================================\n\n-- Сбрасываем товар в исходное состояние\nUPDATE products \nSET quantity = 1, reserved_quantity = 0 \nWHERE sku = 'LAST-ITEM';\n\n-- Функция покупки с защитой от гонок (FOR UPDATE)\nCREATE OR REPLACE FUNCTION buy_product_safe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Блокируем строку товара на время транзакции!\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id\n    FOR UPDATE;  -- КЛЮЧЕВОЙ МОМЕНТ!\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'SAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация обработки\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ и списываем товар\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ безопасно оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 5. ДЕМОНСТРАЦИЯ ЗАЩИТЫ\n-- =====================================================\n\nSELECT '=== ТЕПЕРЬ БЕЗОПАСНАЯ ВЕРСИЯ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть 0, второй получил отказ)\nSELECT '=== РЕЗУЛЬТАТ С ЗАЩИТОЙ ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 6. ПРОВЕРКА АУДИТА\n-- =====================================================\n\nSELECT '=== АУДИТ ОПЕРАЦИЙ ===' as info;\nSELECT \n    table_name,\n    operation,\n    COUNT(*) as operations,\n    MIN(changed_at) as first,\n    MAX(changed_at) as last\nFROM audit_log\nWHERE table_name IN ('products', 'orders')\nAND changed_at > NOW() - INTERVAL '5 minutes'\nGROUP BY table_name, operation;\n\n-- =====================================================\n-- 7. ВЫВОДЫ\n-- =====================================================\n\nSELECT '==================================================' as line;\nSELECT 'ВЫВОДЫ ПО ТРАНЗАКЦИЯМ:' as conclusions;\nSELECT '==================================================' as line;\nSELECT '1. Без FOR UPDATE - данные портятся (quantity < 0)' as point;\nSELECT '2. С FOR UPDATE - второй покупатель ждет и получает отказ' as point;\nSELECT '3. Аудит фиксирует все попытки' as point;	\N
150927	products	UPDATE	100014	{"id": 100014, "sku": "LAST-ITEM", "name": "Последний товар в наличии", "price": 999.99, "quantity": 0, "created_at": "2026-02-16T10:27:46.315619", "updated_at": "2026-02-16T10:27:46.315619", "category_id": null, "description": null, "reserved_quantity": 0}	{"id": 100014, "sku": "LAST-ITEM", "name": "Последний товар в наличии", "price": 999.99, "quantity": 1, "created_at": "2026-02-16T10:27:46.315619", "updated_at": "2026-02-16T10:27:46.315619", "category_id": null, "description": null, "reserved_quantity": 0}	\N	2026-02-16 10:27:46.315619	postgres	\N	-- =====================================================\n-- ШАГ 7: ТРАНЗАКЦИИ И КОНКУРЕНТНОСТЬ (ИСПРАВЛЕНО)\n-- =====================================================\n\n-- =====================================================\n-- 1. ПОДГОТОВКА: создаем товар с ограниченным количеством\n-- =====================================================\n\n-- Добавляем товар, который будем тестировать\nINSERT INTO products (sku, name, price, quantity, reserved_quantity)\nVALUES ('LAST-ITEM', 'Последний товар в наличии', 999.99, 1, 0)\nON CONFLICT (sku) DO UPDATE \nSET quantity = 1, reserved_quantity = 0;\n\nSELECT '=== ТЕСТОВЫЙ ТОВАР ===' as info;\nSELECT id, sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 2. "ПЛОХАЯ" РЕАЛИЗАЦИЯ (БЕЗ ЗАЩИТЫ ОТ ГОНОК)\n-- =====================================================\n\n-- Функция покупки без защиты от гонок\nCREATE OR REPLACE FUNCTION buy_product_unsafe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Получаем цену и проверяем наличие\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id;\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'UNSAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация медленной операции (обработка платежа и т.д.)\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    -- Списываем товар\n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 3. ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ \n-- (ЗАПУСКАТЬ ПОСЛЕДОВАТЕЛЬНО, НО БЫСТРО)\n-- =====================================================\n\nSELECT '=== ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть -1)\nSELECT '=== РЕЗУЛЬТАТ ГОНОК ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 4. "ХОРОШАЯ" РЕАЛИЗАЦИЯ (С ЗАЩИТОЙ FOR UPDATE)\n-- =====================================================\n\n-- Сбрасываем товар в исходное состояние\nUPDATE products \nSET quantity = 1, reserved_quantity = 0 \nWHERE sku = 'LAST-ITEM';\n\n-- Функция покупки с защитой от гонок (FOR UPDATE)\nCREATE OR REPLACE FUNCTION buy_product_safe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Блокируем строку товара на время транзакции!\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id\n    FOR UPDATE;  -- КЛЮЧЕВОЙ МОМЕНТ!\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'SAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация обработки\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ и списываем товар\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ безопасно оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 5. ДЕМОНСТРАЦИЯ ЗАЩИТЫ\n-- =====================================================\n\nSELECT '=== ТЕПЕРЬ БЕЗОПАСНАЯ ВЕРСИЯ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть 0, второй получил отказ)\nSELECT '=== РЕЗУЛЬТАТ С ЗАЩИТОЙ ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 6. ПРОВЕРКА АУДИТА\n-- =====================================================\n\nSELECT '=== АУДИТ ОПЕРАЦИЙ ===' as info;\nSELECT \n    table_name,\n    operation,\n    COUNT(*) as operations,\n    MIN(changed_at) as first,\n    MAX(changed_at) as last\nFROM audit_log\nWHERE table_name IN ('products', 'orders')\nAND changed_at > NOW() - INTERVAL '5 minutes'\nGROUP BY table_name, operation;\n\n-- =====================================================\n-- 7. ВЫВОДЫ\n-- =====================================================\n\nSELECT '==================================================' as line;\nSELECT 'ВЫВОДЫ ПО ТРАНЗАКЦИЯМ:' as conclusions;\nSELECT '==================================================' as line;\nSELECT '1. Без FOR UPDATE - данные портятся (quantity < 0)' as point;\nSELECT '2. С FOR UPDATE - второй покупатель ждет и получает отказ' as point;\nSELECT '3. Аудит фиксирует все попытки' as point;	\N
150928	orders	INSERT	20006	\N	{"id": 20006, "status": "new", "paid_at": null, "user_id": 9, "created_at": "2026-02-16T10:27:46.315619", "shipped_at": null, "updated_at": "2026-02-16T10:27:46.315619", "order_number": "SAFE-9-6866", "total_amount": 999.99}	\N	2026-02-16 10:27:46.315619	postgres	\N	-- =====================================================\n-- ШАГ 7: ТРАНЗАКЦИИ И КОНКУРЕНТНОСТЬ (ИСПРАВЛЕНО)\n-- =====================================================\n\n-- =====================================================\n-- 1. ПОДГОТОВКА: создаем товар с ограниченным количеством\n-- =====================================================\n\n-- Добавляем товар, который будем тестировать\nINSERT INTO products (sku, name, price, quantity, reserved_quantity)\nVALUES ('LAST-ITEM', 'Последний товар в наличии', 999.99, 1, 0)\nON CONFLICT (sku) DO UPDATE \nSET quantity = 1, reserved_quantity = 0;\n\nSELECT '=== ТЕСТОВЫЙ ТОВАР ===' as info;\nSELECT id, sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 2. "ПЛОХАЯ" РЕАЛИЗАЦИЯ (БЕЗ ЗАЩИТЫ ОТ ГОНОК)\n-- =====================================================\n\n-- Функция покупки без защиты от гонок\nCREATE OR REPLACE FUNCTION buy_product_unsafe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Получаем цену и проверяем наличие\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id;\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'UNSAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация медленной операции (обработка платежа и т.д.)\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    -- Списываем товар\n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 3. ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ \n-- (ЗАПУСКАТЬ ПОСЛЕДОВАТЕЛЬНО, НО БЫСТРО)\n-- =====================================================\n\nSELECT '=== ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть -1)\nSELECT '=== РЕЗУЛЬТАТ ГОНОК ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 4. "ХОРОШАЯ" РЕАЛИЗАЦИЯ (С ЗАЩИТОЙ FOR UPDATE)\n-- =====================================================\n\n-- Сбрасываем товар в исходное состояние\nUPDATE products \nSET quantity = 1, reserved_quantity = 0 \nWHERE sku = 'LAST-ITEM';\n\n-- Функция покупки с защитой от гонок (FOR UPDATE)\nCREATE OR REPLACE FUNCTION buy_product_safe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Блокируем строку товара на время транзакции!\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id\n    FOR UPDATE;  -- КЛЮЧЕВОЙ МОМЕНТ!\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'SAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация обработки\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ и списываем товар\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ безопасно оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 5. ДЕМОНСТРАЦИЯ ЗАЩИТЫ\n-- =====================================================\n\nSELECT '=== ТЕПЕРЬ БЕЗОПАСНАЯ ВЕРСИЯ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть 0, второй получил отказ)\nSELECT '=== РЕЗУЛЬТАТ С ЗАЩИТОЙ ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 6. ПРОВЕРКА АУДИТА\n-- =====================================================\n\nSELECT '=== АУДИТ ОПЕРАЦИЙ ===' as info;\nSELECT \n    table_name,\n    operation,\n    COUNT(*) as operations,\n    MIN(changed_at) as first,\n    MAX(changed_at) as last\nFROM audit_log\nWHERE table_name IN ('products', 'orders')\nAND changed_at > NOW() - INTERVAL '5 minutes'\nGROUP BY table_name, operation;\n\n-- =====================================================\n-- 7. ВЫВОДЫ\n-- =====================================================\n\nSELECT '==================================================' as line;\nSELECT 'ВЫВОДЫ ПО ТРАНЗАКЦИЯМ:' as conclusions;\nSELECT '==================================================' as line;\nSELECT '1. Без FOR UPDATE - данные портятся (quantity < 0)' as point;\nSELECT '2. С FOR UPDATE - второй покупатель ждет и получает отказ' as point;\nSELECT '3. Аудит фиксирует все попытки' as point;	\N
150929	order_items	INSERT	59904	\N	{"id": 59904, "total": 999.99, "order_id": 20006, "quantity": 1, "product_id": 100014, "price_at_order": 999.99}	\N	2026-02-16 10:27:46.315619	postgres	\N	-- =====================================================\n-- ШАГ 7: ТРАНЗАКЦИИ И КОНКУРЕНТНОСТЬ (ИСПРАВЛЕНО)\n-- =====================================================\n\n-- =====================================================\n-- 1. ПОДГОТОВКА: создаем товар с ограниченным количеством\n-- =====================================================\n\n-- Добавляем товар, который будем тестировать\nINSERT INTO products (sku, name, price, quantity, reserved_quantity)\nVALUES ('LAST-ITEM', 'Последний товар в наличии', 999.99, 1, 0)\nON CONFLICT (sku) DO UPDATE \nSET quantity = 1, reserved_quantity = 0;\n\nSELECT '=== ТЕСТОВЫЙ ТОВАР ===' as info;\nSELECT id, sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 2. "ПЛОХАЯ" РЕАЛИЗАЦИЯ (БЕЗ ЗАЩИТЫ ОТ ГОНОК)\n-- =====================================================\n\n-- Функция покупки без защиты от гонок\nCREATE OR REPLACE FUNCTION buy_product_unsafe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Получаем цену и проверяем наличие\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id;\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'UNSAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация медленной операции (обработка платежа и т.д.)\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    -- Списываем товар\n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 3. ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ \n-- (ЗАПУСКАТЬ ПОСЛЕДОВАТЕЛЬНО, НО БЫСТРО)\n-- =====================================================\n\nSELECT '=== ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть -1)\nSELECT '=== РЕЗУЛЬТАТ ГОНОК ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 4. "ХОРОШАЯ" РЕАЛИЗАЦИЯ (С ЗАЩИТОЙ FOR UPDATE)\n-- =====================================================\n\n-- Сбрасываем товар в исходное состояние\nUPDATE products \nSET quantity = 1, reserved_quantity = 0 \nWHERE sku = 'LAST-ITEM';\n\n-- Функция покупки с защитой от гонок (FOR UPDATE)\nCREATE OR REPLACE FUNCTION buy_product_safe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Блокируем строку товара на время транзакции!\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id\n    FOR UPDATE;  -- КЛЮЧЕВОЙ МОМЕНТ!\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'SAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация обработки\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ и списываем товар\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ безопасно оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 5. ДЕМОНСТРАЦИЯ ЗАЩИТЫ\n-- =====================================================\n\nSELECT '=== ТЕПЕРЬ БЕЗОПАСНАЯ ВЕРСИЯ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть 0, второй получил отказ)\nSELECT '=== РЕЗУЛЬТАТ С ЗАЩИТОЙ ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 6. ПРОВЕРКА АУДИТА\n-- =====================================================\n\nSELECT '=== АУДИТ ОПЕРАЦИЙ ===' as info;\nSELECT \n    table_name,\n    operation,\n    COUNT(*) as operations,\n    MIN(changed_at) as first,\n    MAX(changed_at) as last\nFROM audit_log\nWHERE table_name IN ('products', 'orders')\nAND changed_at > NOW() - INTERVAL '5 minutes'\nGROUP BY table_name, operation;\n\n-- =====================================================\n-- 7. ВЫВОДЫ\n-- =====================================================\n\nSELECT '==================================================' as line;\nSELECT 'ВЫВОДЫ ПО ТРАНЗАКЦИЯМ:' as conclusions;\nSELECT '==================================================' as line;\nSELECT '1. Без FOR UPDATE - данные портятся (quantity < 0)' as point;\nSELECT '2. С FOR UPDATE - второй покупатель ждет и получает отказ' as point;\nSELECT '3. Аудит фиксирует все попытки' as point;	\N
150930	products	UPDATE	100014	{"id": 100014, "sku": "LAST-ITEM", "name": "Последний товар в наличии", "price": 999.99, "quantity": 1, "created_at": "2026-02-16T10:27:46.315619", "updated_at": "2026-02-16T10:27:46.315619", "category_id": null, "description": null, "reserved_quantity": 0}	{"id": 100014, "sku": "LAST-ITEM", "name": "Последний товар в наличии", "price": 999.99, "quantity": 1, "created_at": "2026-02-16T10:27:46.315619", "updated_at": "2026-02-16T10:27:46.315619", "category_id": null, "description": null, "reserved_quantity": 1}	\N	2026-02-16 10:27:46.315619	postgres	\N	-- =====================================================\n-- ШАГ 7: ТРАНЗАКЦИИ И КОНКУРЕНТНОСТЬ (ИСПРАВЛЕНО)\n-- =====================================================\n\n-- =====================================================\n-- 1. ПОДГОТОВКА: создаем товар с ограниченным количеством\n-- =====================================================\n\n-- Добавляем товар, который будем тестировать\nINSERT INTO products (sku, name, price, quantity, reserved_quantity)\nVALUES ('LAST-ITEM', 'Последний товар в наличии', 999.99, 1, 0)\nON CONFLICT (sku) DO UPDATE \nSET quantity = 1, reserved_quantity = 0;\n\nSELECT '=== ТЕСТОВЫЙ ТОВАР ===' as info;\nSELECT id, sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 2. "ПЛОХАЯ" РЕАЛИЗАЦИЯ (БЕЗ ЗАЩИТЫ ОТ ГОНОК)\n-- =====================================================\n\n-- Функция покупки без защиты от гонок\nCREATE OR REPLACE FUNCTION buy_product_unsafe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Получаем цену и проверяем наличие\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id;\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'UNSAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация медленной операции (обработка платежа и т.д.)\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    -- Списываем товар\n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 3. ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ \n-- (ЗАПУСКАТЬ ПОСЛЕДОВАТЕЛЬНО, НО БЫСТРО)\n-- =====================================================\n\nSELECT '=== ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть -1)\nSELECT '=== РЕЗУЛЬТАТ ГОНОК ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 4. "ХОРОШАЯ" РЕАЛИЗАЦИЯ (С ЗАЩИТОЙ FOR UPDATE)\n-- =====================================================\n\n-- Сбрасываем товар в исходное состояние\nUPDATE products \nSET quantity = 1, reserved_quantity = 0 \nWHERE sku = 'LAST-ITEM';\n\n-- Функция покупки с защитой от гонок (FOR UPDATE)\nCREATE OR REPLACE FUNCTION buy_product_safe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Блокируем строку товара на время транзакции!\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id\n    FOR UPDATE;  -- КЛЮЧЕВОЙ МОМЕНТ!\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'SAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация обработки\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ и списываем товар\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ безопасно оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 5. ДЕМОНСТРАЦИЯ ЗАЩИТЫ\n-- =====================================================\n\nSELECT '=== ТЕПЕРЬ БЕЗОПАСНАЯ ВЕРСИЯ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть 0, второй получил отказ)\nSELECT '=== РЕЗУЛЬТАТ С ЗАЩИТОЙ ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 6. ПРОВЕРКА АУДИТА\n-- =====================================================\n\nSELECT '=== АУДИТ ОПЕРАЦИЙ ===' as info;\nSELECT \n    table_name,\n    operation,\n    COUNT(*) as operations,\n    MIN(changed_at) as first,\n    MAX(changed_at) as last\nFROM audit_log\nWHERE table_name IN ('products', 'orders')\nAND changed_at > NOW() - INTERVAL '5 minutes'\nGROUP BY table_name, operation;\n\n-- =====================================================\n-- 7. ВЫВОДЫ\n-- =====================================================\n\nSELECT '==================================================' as line;\nSELECT 'ВЫВОДЫ ПО ТРАНЗАКЦИЯМ:' as conclusions;\nSELECT '==================================================' as line;\nSELECT '1. Без FOR UPDATE - данные портятся (quantity < 0)' as point;\nSELECT '2. С FOR UPDATE - второй покупатель ждет и получает отказ' as point;\nSELECT '3. Аудит фиксирует все попытки' as point;	\N
150931	orders	UPDATE	20006	{"id": 20006, "status": "new", "paid_at": null, "user_id": 9, "created_at": "2026-02-16T10:27:46.315619", "shipped_at": null, "updated_at": "2026-02-16T10:27:46.315619", "order_number": "SAFE-9-6866", "total_amount": 999.99}	{"id": 20006, "status": "paid", "paid_at": null, "user_id": 9, "created_at": "2026-02-16T10:27:46.315619", "shipped_at": null, "updated_at": "2026-02-16T10:27:46.315619", "order_number": "SAFE-9-6866", "total_amount": 999.99}	\N	2026-02-16 10:27:46.315619	postgres	\N	-- =====================================================\n-- ШАГ 7: ТРАНЗАКЦИИ И КОНКУРЕНТНОСТЬ (ИСПРАВЛЕНО)\n-- =====================================================\n\n-- =====================================================\n-- 1. ПОДГОТОВКА: создаем товар с ограниченным количеством\n-- =====================================================\n\n-- Добавляем товар, который будем тестировать\nINSERT INTO products (sku, name, price, quantity, reserved_quantity)\nVALUES ('LAST-ITEM', 'Последний товар в наличии', 999.99, 1, 0)\nON CONFLICT (sku) DO UPDATE \nSET quantity = 1, reserved_quantity = 0;\n\nSELECT '=== ТЕСТОВЫЙ ТОВАР ===' as info;\nSELECT id, sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 2. "ПЛОХАЯ" РЕАЛИЗАЦИЯ (БЕЗ ЗАЩИТЫ ОТ ГОНОК)\n-- =====================================================\n\n-- Функция покупки без защиты от гонок\nCREATE OR REPLACE FUNCTION buy_product_unsafe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Получаем цену и проверяем наличие\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id;\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'UNSAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация медленной операции (обработка платежа и т.д.)\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    -- Списываем товар\n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 3. ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ \n-- (ЗАПУСКАТЬ ПОСЛЕДОВАТЕЛЬНО, НО БЫСТРО)\n-- =====================================================\n\nSELECT '=== ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть -1)\nSELECT '=== РЕЗУЛЬТАТ ГОНОК ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 4. "ХОРОШАЯ" РЕАЛИЗАЦИЯ (С ЗАЩИТОЙ FOR UPDATE)\n-- =====================================================\n\n-- Сбрасываем товар в исходное состояние\nUPDATE products \nSET quantity = 1, reserved_quantity = 0 \nWHERE sku = 'LAST-ITEM';\n\n-- Функция покупки с защитой от гонок (FOR UPDATE)\nCREATE OR REPLACE FUNCTION buy_product_safe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Блокируем строку товара на время транзакции!\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id\n    FOR UPDATE;  -- КЛЮЧЕВОЙ МОМЕНТ!\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'SAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация обработки\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ и списываем товар\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ безопасно оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 5. ДЕМОНСТРАЦИЯ ЗАЩИТЫ\n-- =====================================================\n\nSELECT '=== ТЕПЕРЬ БЕЗОПАСНАЯ ВЕРСИЯ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть 0, второй получил отказ)\nSELECT '=== РЕЗУЛЬТАТ С ЗАЩИТОЙ ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 6. ПРОВЕРКА АУДИТА\n-- =====================================================\n\nSELECT '=== АУДИТ ОПЕРАЦИЙ ===' as info;\nSELECT \n    table_name,\n    operation,\n    COUNT(*) as operations,\n    MIN(changed_at) as first,\n    MAX(changed_at) as last\nFROM audit_log\nWHERE table_name IN ('products', 'orders')\nAND changed_at > NOW() - INTERVAL '5 minutes'\nGROUP BY table_name, operation;\n\n-- =====================================================\n-- 7. ВЫВОДЫ\n-- =====================================================\n\nSELECT '==================================================' as line;\nSELECT 'ВЫВОДЫ ПО ТРАНЗАКЦИЯМ:' as conclusions;\nSELECT '==================================================' as line;\nSELECT '1. Без FOR UPDATE - данные портятся (quantity < 0)' as point;\nSELECT '2. С FOR UPDATE - второй покупатель ждет и получает отказ' as point;\nSELECT '3. Аудит фиксирует все попытки' as point;	\N
150932	products	UPDATE	100014	{"id": 100014, "sku": "LAST-ITEM", "name": "Последний товар в наличии", "price": 999.99, "quantity": 1, "created_at": "2026-02-16T10:27:46.315619", "updated_at": "2026-02-16T10:27:46.315619", "category_id": null, "description": null, "reserved_quantity": 1}	{"id": 100014, "sku": "LAST-ITEM", "name": "Последний товар в наличии", "price": 999.99, "quantity": 0, "created_at": "2026-02-16T10:27:46.315619", "updated_at": "2026-02-16T10:27:46.315619", "category_id": null, "description": null, "reserved_quantity": 0}	\N	2026-02-16 10:27:46.315619	postgres	\N	-- =====================================================\n-- ШАГ 7: ТРАНЗАКЦИИ И КОНКУРЕНТНОСТЬ (ИСПРАВЛЕНО)\n-- =====================================================\n\n-- =====================================================\n-- 1. ПОДГОТОВКА: создаем товар с ограниченным количеством\n-- =====================================================\n\n-- Добавляем товар, который будем тестировать\nINSERT INTO products (sku, name, price, quantity, reserved_quantity)\nVALUES ('LAST-ITEM', 'Последний товар в наличии', 999.99, 1, 0)\nON CONFLICT (sku) DO UPDATE \nSET quantity = 1, reserved_quantity = 0;\n\nSELECT '=== ТЕСТОВЫЙ ТОВАР ===' as info;\nSELECT id, sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 2. "ПЛОХАЯ" РЕАЛИЗАЦИЯ (БЕЗ ЗАЩИТЫ ОТ ГОНОК)\n-- =====================================================\n\n-- Функция покупки без защиты от гонок\nCREATE OR REPLACE FUNCTION buy_product_unsafe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Получаем цену и проверяем наличие\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id;\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'UNSAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация медленной операции (обработка платежа и т.д.)\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    -- Списываем товар\n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 3. ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ \n-- (ЗАПУСКАТЬ ПОСЛЕДОВАТЕЛЬНО, НО БЫСТРО)\n-- =====================================================\n\nSELECT '=== ДЕМОНСТРАЦИЯ ПРОБЛЕМЫ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает...' as step;\nSELECT buy_product_unsafe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть -1)\nSELECT '=== РЕЗУЛЬТАТ ГОНОК ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 4. "ХОРОШАЯ" РЕАЛИЗАЦИЯ (С ЗАЩИТОЙ FOR UPDATE)\n-- =====================================================\n\n-- Сбрасываем товар в исходное состояние\nUPDATE products \nSET quantity = 1, reserved_quantity = 0 \nWHERE sku = 'LAST-ITEM';\n\n-- Функция покупки с защитой от гонок (FOR UPDATE)\nCREATE OR REPLACE FUNCTION buy_product_safe(\n    p_user_id INTEGER,\n    p_product_id INTEGER,\n    p_quantity INTEGER\n) RETURNS TEXT AS $$\nDECLARE\n    v_available INTEGER;\n    v_order_id INTEGER;\n    v_price DECIMAL;\nBEGIN\n    -- Блокируем строку товара на время транзакции!\n    SELECT price, quantity - reserved_quantity INTO v_price, v_available\n    FROM products\n    WHERE id = p_product_id\n    FOR UPDATE;  -- КЛЮЧЕВОЙ МОМЕНТ!\n    \n    IF v_available < p_quantity THEN\n        RETURN 'Товара нет в наличии';\n    END IF;\n    \n    -- Создаем заказ (укоротил order_number)\n    INSERT INTO orders (order_number, user_id, status, total_amount)\n    VALUES (\n        'SAFE-' || p_user_id || '-' || EXTRACT(EPOCH FROM NOW())::BIGINT % 10000,\n        p_user_id,\n        'new',\n        p_quantity * v_price\n    ) RETURNING id INTO v_order_id;\n    \n    -- Добавляем в заказ\n    INSERT INTO order_items (order_id, product_id, quantity, price_at_order)\n    VALUES (v_order_id, p_product_id, p_quantity, v_price);\n    \n    -- Обновляем reserved\n    UPDATE products \n    SET reserved_quantity = reserved_quantity + p_quantity\n    WHERE id = p_product_id;\n    \n    -- Имитация обработки\n    PERFORM pg_sleep(2);\n    \n    -- Подтверждаем заказ и списываем товар\n    UPDATE orders SET status = 'paid' WHERE id = v_order_id;\n    \n    UPDATE products \n    SET quantity = quantity - p_quantity,\n        reserved_quantity = reserved_quantity - p_quantity\n    WHERE id = p_product_id;\n    \n    RETURN 'Заказ безопасно оформлен: ' || v_order_id;\nEND;\n$$ LANGUAGE plpgsql;\n\n-- =====================================================\n-- 5. ДЕМОНСТРАЦИЯ ЗАЩИТЫ\n-- =====================================================\n\nSELECT '=== ТЕПЕРЬ БЕЗОПАСНАЯ ВЕРСИЯ ===' as warning;\n\n-- Сбрасываем товар\nUPDATE products SET quantity = 1, reserved_quantity = 0 WHERE sku = 'LAST-ITEM';\n\n-- Окно 1 (выполни и сразу переключись на окно 2)\nSELECT 'ОКНО 1: Покупатель 1 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer1' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Окно 2 (выполни быстро, пока окно 1 еще выполняется)\nSELECT 'ОКНО 2: Покупатель 2 покупает (безопасно)...' as step;\nSELECT buy_product_safe(\n    (SELECT id FROM users WHERE username = 'customer2' LIMIT 1),\n    (SELECT id FROM products WHERE sku = 'LAST-ITEM'),\n    1\n);\n\n-- Проверяем результат (quantity должен быть 0, второй получил отказ)\nSELECT '=== РЕЗУЛЬТАТ С ЗАЩИТОЙ ===' as info;\nSELECT sku, name, quantity, reserved_quantity \nFROM products \nWHERE sku = 'LAST-ITEM';\n\n-- =====================================================\n-- 6. ПРОВЕРКА АУДИТА\n-- =====================================================\n\nSELECT '=== АУДИТ ОПЕРАЦИЙ ===' as info;\nSELECT \n    table_name,\n    operation,\n    COUNT(*) as operations,\n    MIN(changed_at) as first,\n    MAX(changed_at) as last\nFROM audit_log\nWHERE table_name IN ('products', 'orders')\nAND changed_at > NOW() - INTERVAL '5 minutes'\nGROUP BY table_name, operation;\n\n-- =====================================================\n-- 7. ВЫВОДЫ\n-- =====================================================\n\nSELECT '==================================================' as line;\nSELECT 'ВЫВОДЫ ПО ТРАНЗАКЦИЯМ:' as conclusions;\nSELECT '==================================================' as line;\nSELECT '1. Без FOR UPDATE - данные портятся (quantity < 0)' as point;\nSELECT '2. С FOR UPDATE - второй покупатель ждет и получает отказ' as point;\nSELECT '3. Аудит фиксирует все попытки' as point;	\N
150933	users	INSERT	1020	\N	{"id": 1020, "role": "customer", "email": "iuiuiuiu@gmail.com", "phone": null, "username": "iulik", "full_name": "iulik", "is_active": true, "created_at": "2026-02-16T10:56:29.994384", "last_login": null, "locked_until": null, "password_hash": "ac3704c5e852cec884a7695a2da26aaed697dae6bdb1d6ae830698e4e3666309", "login_attempts": 0}	\N	2026-02-16 10:56:29.994384	postgres	\N	\n                INSERT INTO users (username, password_hash, email, full_name, role)\n                VALUES ('iulik', 'ac3704c5e852cec884a7695a2da26aaed697dae6bdb1d6ae830698e4e3666309', 'iuiuiuiu@gmail.com', 'iulik', 'customer')\n            	\N
150934	users	UPDATE	1020	{"id": 1020, "role": "customer", "email": "iuiuiuiu@gmail.com", "phone": null, "username": "iulik", "full_name": "iulik", "is_active": true, "created_at": "2026-02-16T10:56:29.994384", "last_login": null, "locked_until": null, "password_hash": "ac3704c5e852cec884a7695a2da26aaed697dae6bdb1d6ae830698e4e3666309", "login_attempts": 0}	{"id": 1020, "role": "customer", "email": "iuiuiuiu@gmail.com", "phone": null, "username": "iulik", "full_name": "iulik", "is_active": true, "created_at": "2026-02-16T10:56:29.994384", "last_login": "2026-02-16T10:56:44.936287", "locked_until": null, "password_hash": "ac3704c5e852cec884a7695a2da26aaed697dae6bdb1d6ae830698e4e3666309", "login_attempts": 0}	\N	2026-02-16 10:56:44.936287	postgres	\N	UPDATE users SET last_login = NOW() WHERE id = 1020	\N
150935	users	INSERT	1021	\N	{"id": 1021, "role": "customer", "email": "111@gmial.ckdk", "phone": null, "username": "2222", "full_name": "1111", "is_active": true, "created_at": "2026-02-16T11:04:35.399724", "last_login": null, "locked_until": null, "password_hash": "edc99cbab18e09b3f4b00a8a5e8366af9dbc6b8d7dfe88eb9a6663d2249c6afa", "login_attempts": 0}	\N	2026-02-16 11:04:35.399724	postgres	\N	\n                INSERT INTO users (username, password_hash, email, full_name, role)\n                VALUES ('2222', 'edc99cbab18e09b3f4b00a8a5e8366af9dbc6b8d7dfe88eb9a6663d2249c6afa', '111@gmial.ckdk', '1111', 'customer')\n            	\N
150936	users	UPDATE	1021	{"id": 1021, "role": "customer", "email": "111@gmial.ckdk", "phone": null, "username": "2222", "full_name": "1111", "is_active": true, "created_at": "2026-02-16T11:04:35.399724", "last_login": null, "locked_until": null, "password_hash": "edc99cbab18e09b3f4b00a8a5e8366af9dbc6b8d7dfe88eb9a6663d2249c6afa", "login_attempts": 0}	{"id": 1021, "role": "customer", "email": "111@gmial.ckdk", "phone": null, "username": "2222", "full_name": "1111", "is_active": true, "created_at": "2026-02-16T11:04:35.399724", "last_login": "2026-02-16T11:04:52.183849", "locked_until": null, "password_hash": "edc99cbab18e09b3f4b00a8a5e8366af9dbc6b8d7dfe88eb9a6663d2249c6afa", "login_attempts": 0}	\N	2026-02-16 11:04:52.183849	postgres	\N	UPDATE users SET last_login = NOW() WHERE id = 1021	\N
\.


--
-- Data for Name: cart_items; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.cart_items (id, cart_id, product_id, quantity, added_at) FROM stdin;
1	1	1	2	2026-02-16 10:03:12.671883
\.


--
-- Data for Name: carts; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.carts (id, user_id, session_id, created_at, updated_at) FROM stdin;
1	4	\N	2026-02-16 10:03:12.671883	2026-02-16 10:03:12.671883
2	5	\N	2026-02-16 10:03:12.671883	2026-02-16 10:03:12.671883
3	9	\N	2026-02-16 10:04:04.425001	2026-02-16 10:04:04.425001
4	10	\N	2026-02-16 10:04:04.425001	2026-02-16 10:04:04.425001
\.


--
-- Data for Name: categories; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.categories (id, name, description, parent_id, created_at) FROM stdin;
1	Электроника	Телефоны, ноутбуки, гаджеты	\N	2026-02-16 10:03:12.671883
2	Одежда	Мужская и женская одежда	\N	2026-02-16 10:03:12.671883
3	Книги	Художественная и учебная литература	\N	2026-02-16 10:03:12.671883
\.


--
-- Data for Name: order_items; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.order_items (id, order_id, product_id, quantity, price_at_order) FROM stdin;
1	1	1	1	799.99
2	1	4	2	129.99
3	2	2	1	999.99
4	2	3	1	1999.99
59903	20005	100014	1	999.99
59904	20006	100014	1	999.99
\.


--
-- Data for Name: order_statuses; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.order_statuses (code, name, description) FROM stdin;
new	Новый	Заказ создан, ожидает оплаты
paid	Оплачен	Заказ оплачен, готовится к отправке
shipped	Отправлен	Заказ передан в доставку
delivered	Доставлен	Заказ получен клиентом
cancelled	Отменен	Заказ отменен
\.


--
-- Data for Name: orders; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.orders (id, user_id, product_id, quantity, total_price, status, created_at) FROM stdin;
\.


--
-- Data for Name: products; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.products (id, name, description, price, quantity, image_url, created_at, updated_at) FROM stdin;
1	iPhone 15 Pro	Смартфон Apple, 256GB	1199.99	10	\N	2026-02-16 10:53:22.833456	2026-02-16 10:53:22.833456
2	MacBook Pro 14"	Ноутбук Apple M3, 16GB RAM	1999.99	5	\N	2026-02-16 10:53:22.833456	2026-02-16 10:53:22.833456
3	Наушники Sony	Беспроводные наушники с шумоподавлением	349.99	15	\N	2026-02-16 10:53:22.833456	2026-02-16 10:53:22.833456
4	Клавиатура Logitech	Механическая клавиатура	129.99	20	\N	2026-02-16 10:53:22.833456	2026-02-16 10:53:22.833456
5	Монитор Samsung 27"	4K IPS монитор	449.99	8	\N	2026-02-16 10:53:22.833456	2026-02-16 10:53:22.833456
6	Мышь Razer	Игровая мышь	79.99	30	\N	2026-02-16 10:53:22.833456	2026-02-16 10:53:22.833456
\.


--
-- Data for Name: users; Type: TABLE DATA; Schema: public; Owner: postgres
--

COPY public.users (id, username, password_hash, email, phone, full_name, role, created_at, last_login, is_active, login_attempts, locked_until) FROM stdin;
1	admin	hash123	admin@shop.com	\N	Admin User	admin	2026-02-16 10:03:12.671883	\N	t	0	\N
2	manager	hash123	manager@shop.com	\N	Manager User	manager	2026-02-16 10:03:12.671883	\N	t	0	\N
3	auditor	hash123	auditor@shop.com	\N	Auditor User	auditor	2026-02-16 10:03:12.671883	\N	t	0	\N
4	john	hash123	john@email.com	\N	John Doe	customer	2026-02-16 10:03:12.671883	\N	t	0	\N
5	jane	hash123	jane@email.com	\N	Jane Smith	customer	2026-02-16 10:03:12.671883	\N	t	0	\N
6	admin_user	hash123	admin@shop.com	\N	Admin User	admin	2026-02-16 10:04:04.425001	\N	t	0	\N
7	manager_user	hash123	manager@shop.com	\N	Manager User	manager	2026-02-16 10:04:04.425001	\N	t	0	\N
8	auditor_user	hash123	auditor@shop.com	\N	Auditor User	auditor	2026-02-16 10:04:04.425001	\N	t	0	\N
9	customer1	hash123	cust1@email.com	\N	Ivan Petrov	customer	2026-02-16 10:04:04.425001	\N	t	0	\N
10	customer2	hash123	cust2@email.com	\N	Maria Sidorova	customer	2026-02-16 10:04:04.425001	\N	t	0	\N
1020	iulik	ac3704c5e852cec884a7695a2da26aaed697dae6bdb1d6ae830698e4e3666309	iuiuiuiu@gmail.com	\N	iulik	customer	2026-02-16 10:56:29.994384	2026-02-16 10:56:44.936287	t	0	\N
1021	2222	edc99cbab18e09b3f4b00a8a5e8366af9dbc6b8d7dfe88eb9a6663d2249c6afa	111@gmial.ckdk	\N	1111	customer	2026-02-16 11:04:35.399724	2026-02-16 11:04:52.183849	t	0	\N
\.


--
-- Name: audit_log_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.audit_log_id_seq', 150936, true);


--
-- Name: cart_items_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.cart_items_id_seq', 1, true);


--
-- Name: carts_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.carts_id_seq', 4, true);


--
-- Name: categories_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.categories_id_seq', 8, true);


--
-- Name: order_items_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.order_items_id_seq', 59904, true);


--
-- Name: orders_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.orders_id_seq', 1, false);


--
-- Name: products_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.products_id_seq', 6, true);


--
-- Name: users_id_seq; Type: SEQUENCE SET; Schema: public; Owner: postgres
--

SELECT pg_catalog.setval('public.users_id_seq', 1021, true);


--
-- Name: audit_log audit_log_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.audit_log
    ADD CONSTRAINT audit_log_pkey PRIMARY KEY (id);


--
-- Name: cart_items cart_items_cart_id_product_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.cart_items
    ADD CONSTRAINT cart_items_cart_id_product_id_key UNIQUE (cart_id, product_id);


--
-- Name: cart_items cart_items_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.cart_items
    ADD CONSTRAINT cart_items_pkey PRIMARY KEY (id);


--
-- Name: carts carts_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.carts
    ADD CONSTRAINT carts_pkey PRIMARY KEY (id);


--
-- Name: carts carts_session_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.carts
    ADD CONSTRAINT carts_session_id_key UNIQUE (session_id);


--
-- Name: carts carts_user_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.carts
    ADD CONSTRAINT carts_user_id_key UNIQUE (user_id);


--
-- Name: categories categories_name_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.categories
    ADD CONSTRAINT categories_name_key UNIQUE (name);


--
-- Name: categories categories_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.categories
    ADD CONSTRAINT categories_pkey PRIMARY KEY (id);


--
-- Name: order_items order_items_order_id_product_id_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.order_items
    ADD CONSTRAINT order_items_order_id_product_id_key UNIQUE (order_id, product_id);


--
-- Name: order_items order_items_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.order_items
    ADD CONSTRAINT order_items_pkey PRIMARY KEY (id);


--
-- Name: order_statuses order_statuses_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.order_statuses
    ADD CONSTRAINT order_statuses_pkey PRIMARY KEY (code);


--
-- Name: orders orders_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.orders
    ADD CONSTRAINT orders_pkey PRIMARY KEY (id);


--
-- Name: products products_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.products
    ADD CONSTRAINT products_pkey PRIMARY KEY (id);


--
-- Name: users users_pkey; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.users
    ADD CONSTRAINT users_pkey PRIMARY KEY (id);


--
-- Name: users users_username_key; Type: CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.users
    ADD CONSTRAINT users_username_key UNIQUE (username);


--
-- Name: idx_audit_changed_at; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_audit_changed_at ON public.audit_log USING btree (changed_at);


--
-- Name: idx_audit_changed_by; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_audit_changed_by ON public.audit_log USING btree (changed_by);


--
-- Name: idx_audit_record_id; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_audit_record_id ON public.audit_log USING btree (record_id);


--
-- Name: idx_audit_table_name; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_audit_table_name ON public.audit_log USING btree (table_name);


--
-- Name: idx_users_email; Type: INDEX; Schema: public; Owner: postgres
--

CREATE INDEX idx_users_email ON public.users USING btree (email);


--
-- Name: cart_items audit_trigger; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER audit_trigger AFTER INSERT OR DELETE OR UPDATE ON public.cart_items FOR EACH ROW EXECUTE FUNCTION public.audit_trigger_function();


--
-- Name: carts audit_trigger; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER audit_trigger AFTER INSERT OR DELETE OR UPDATE ON public.carts FOR EACH ROW EXECUTE FUNCTION public.audit_trigger_function();


--
-- Name: order_items audit_trigger; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER audit_trigger AFTER INSERT OR DELETE OR UPDATE ON public.order_items FOR EACH ROW EXECUTE FUNCTION public.audit_trigger_function();


--
-- Name: users audit_trigger; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER audit_trigger AFTER INSERT OR DELETE OR UPDATE ON public.users FOR EACH ROW EXECUTE FUNCTION public.audit_trigger_function();


--
-- Name: cart_items check_cart_item_availability; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER check_cart_item_availability BEFORE INSERT OR UPDATE ON public.cart_items FOR EACH ROW EXECUTE FUNCTION public.check_product_availability();


--
-- Name: carts update_carts_updated_at; Type: TRIGGER; Schema: public; Owner: postgres
--

CREATE TRIGGER update_carts_updated_at BEFORE UPDATE ON public.carts FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();


--
-- Name: audit_log audit_log_changed_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.audit_log
    ADD CONSTRAINT audit_log_changed_by_fkey FOREIGN KEY (changed_by) REFERENCES public.users(id);


--
-- Name: cart_items cart_items_cart_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.cart_items
    ADD CONSTRAINT cart_items_cart_id_fkey FOREIGN KEY (cart_id) REFERENCES public.carts(id) ON DELETE CASCADE;


--
-- Name: carts carts_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.carts
    ADD CONSTRAINT carts_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: categories categories_parent_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.categories
    ADD CONSTRAINT categories_parent_id_fkey FOREIGN KEY (parent_id) REFERENCES public.categories(id) ON DELETE SET NULL;


--
-- Name: orders orders_product_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.orders
    ADD CONSTRAINT orders_product_id_fkey FOREIGN KEY (product_id) REFERENCES public.products(id);


--
-- Name: orders orders_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: postgres
--

ALTER TABLE ONLY public.orders
    ADD CONSTRAINT orders_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id);


--
-- Name: cart_items; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.cart_items ENABLE ROW LEVEL SECURITY;

--
-- Name: cart_items cart_items_self; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY cart_items_self ON public.cart_items USING ((EXISTS ( SELECT 1
   FROM public.carts
  WHERE ((carts.id = cart_items.cart_id) AND (carts.user_id = public.get_current_user_id())))));


--
-- Name: cart_items cart_items_staff; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY cart_items_staff ON public.cart_items USING ((EXISTS ( SELECT 1
   FROM public.carts
  WHERE ((carts.id = cart_items.cart_id) AND ((public.get_current_user_role())::text = ANY ((ARRAY['admin'::character varying, 'manager'::character varying])::text[]))))));


--
-- Name: carts; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.carts ENABLE ROW LEVEL SECURITY;

--
-- Name: carts carts_self; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY carts_self ON public.carts USING ((user_id = public.get_current_user_id()));


--
-- Name: carts carts_staff; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY carts_staff ON public.carts USING (((public.get_current_user_role())::text = ANY ((ARRAY['admin'::character varying, 'manager'::character varying])::text[])));


--
-- Name: order_items; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.order_items ENABLE ROW LEVEL SECURITY;

--
-- Name: users; Type: ROW SECURITY; Schema: public; Owner: postgres
--

ALTER TABLE public.users ENABLE ROW LEVEL SECURITY;

--
-- Name: users users_admin_all; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY users_admin_all ON public.users USING (((public.get_current_user_role())::text = 'admin'::text)) WITH CHECK (((public.get_current_user_role())::text = 'admin'::text));


--
-- Name: users users_self; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY users_self ON public.users FOR SELECT USING ((id = public.get_current_user_id()));


--
-- Name: users users_update_self; Type: POLICY; Schema: public; Owner: postgres
--

CREATE POLICY users_update_self ON public.users FOR UPDATE USING ((id = public.get_current_user_id())) WITH CHECK ((id = public.get_current_user_id()));


--
-- Name: SCHEMA public; Type: ACL; Schema: -; Owner: pg_database_owner
--

GRANT USAGE ON SCHEMA public TO admin_role;
GRANT USAGE ON SCHEMA public TO manager_role;
GRANT USAGE ON SCHEMA public TO auditor_role;
GRANT USAGE ON SCHEMA public TO customer_role;
GRANT USAGE ON SCHEMA public TO app_role;


--
-- Name: FUNCTION check_product_availability(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.check_product_availability() TO admin_role;


--
-- Name: FUNCTION prevent_paid_order_deletion(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.prevent_paid_order_deletion() TO admin_role;


--
-- Name: FUNCTION update_updated_at_column(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.update_updated_at_column() TO admin_role;


--
-- Name: FUNCTION uuid_generate_v1(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.uuid_generate_v1() TO admin_role;


--
-- Name: FUNCTION uuid_generate_v1mc(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.uuid_generate_v1mc() TO admin_role;


--
-- Name: FUNCTION uuid_generate_v3(namespace uuid, name text); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.uuid_generate_v3(namespace uuid, name text) TO admin_role;


--
-- Name: FUNCTION uuid_generate_v4(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.uuid_generate_v4() TO admin_role;


--
-- Name: FUNCTION uuid_generate_v5(namespace uuid, name text); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.uuid_generate_v5(namespace uuid, name text) TO admin_role;


--
-- Name: FUNCTION uuid_nil(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.uuid_nil() TO admin_role;


--
-- Name: FUNCTION uuid_ns_dns(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.uuid_ns_dns() TO admin_role;


--
-- Name: FUNCTION uuid_ns_oid(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.uuid_ns_oid() TO admin_role;


--
-- Name: FUNCTION uuid_ns_url(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.uuid_ns_url() TO admin_role;


--
-- Name: FUNCTION uuid_ns_x500(); Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON FUNCTION public.uuid_ns_x500() TO admin_role;


--
-- Name: TABLE cart_items; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.cart_items TO admin_role;
GRANT SELECT ON TABLE public.cart_items TO manager_role;
GRANT SELECT ON TABLE public.cart_items TO auditor_role;
GRANT SELECT,INSERT,UPDATE ON TABLE public.cart_items TO customer_role;


--
-- Name: SEQUENCE cart_items_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.cart_items_id_seq TO admin_role;
GRANT SELECT ON SEQUENCE public.cart_items_id_seq TO auditor_role;


--
-- Name: TABLE carts; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.carts TO admin_role;
GRANT SELECT ON TABLE public.carts TO manager_role;
GRANT SELECT ON TABLE public.carts TO auditor_role;
GRANT SELECT,INSERT,UPDATE ON TABLE public.carts TO customer_role;


--
-- Name: SEQUENCE carts_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.carts_id_seq TO admin_role;
GRANT SELECT ON SEQUENCE public.carts_id_seq TO auditor_role;


--
-- Name: TABLE categories; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.categories TO admin_role;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.categories TO manager_role;
GRANT SELECT ON TABLE public.categories TO auditor_role;
GRANT SELECT ON TABLE public.categories TO customer_role;


--
-- Name: SEQUENCE categories_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.categories_id_seq TO admin_role;
GRANT USAGE ON SEQUENCE public.categories_id_seq TO manager_role;
GRANT SELECT ON SEQUENCE public.categories_id_seq TO auditor_role;


--
-- Name: TABLE order_items; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.order_items TO admin_role;
GRANT SELECT,INSERT,UPDATE ON TABLE public.order_items TO manager_role;
GRANT SELECT ON TABLE public.order_items TO auditor_role;
GRANT SELECT ON TABLE public.order_items TO customer_role;


--
-- Name: SEQUENCE order_items_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.order_items_id_seq TO admin_role;
GRANT USAGE ON SEQUENCE public.order_items_id_seq TO manager_role;
GRANT SELECT ON SEQUENCE public.order_items_id_seq TO auditor_role;


--
-- Name: TABLE order_statuses; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.order_statuses TO admin_role;
GRANT SELECT ON TABLE public.order_statuses TO auditor_role;


--
-- Name: TABLE users; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON TABLE public.users TO admin_role;
GRANT SELECT ON TABLE public.users TO manager_role;
GRANT SELECT ON TABLE public.users TO auditor_role;
GRANT SELECT ON TABLE public.users TO customer_role;


--
-- Name: SEQUENCE users_id_seq; Type: ACL; Schema: public; Owner: postgres
--

GRANT ALL ON SEQUENCE public.users_id_seq TO admin_role;
GRANT SELECT ON SEQUENCE public.users_id_seq TO auditor_role;


--
-- PostgreSQL database dump complete
--

