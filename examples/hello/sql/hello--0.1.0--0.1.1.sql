CREATE FUNCTION hello_upgraded() RETURNS text
LANGUAGE sql
AS $$ SELECT 'upgraded'::text $$;
