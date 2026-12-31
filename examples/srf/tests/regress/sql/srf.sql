SELECT * FROM public.generate_series(1, 5);
SELECT array_agg(x) FROM public.generate_series(1, 5) AS x;
SELECT * FROM public.generate_series(5, 1, -2);
SELECT * FROM generate_series_table(2, 8, 2);
SELECT * FROM squares(3, 2);
SELECT * FROM result_table();
SELECT * FROM one_col();
SELECT * FROM public.generate_series(1, 5, 0);
