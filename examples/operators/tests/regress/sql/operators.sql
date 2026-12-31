SELECT (5::bigint)::counter = (5::bigint)::counter;
SELECT (5::bigint)::counter = (6::bigint)::counter;
SELECT (3::bigint)::counter < (5::bigint)::counter;
SELECT counter_value(42::bigint::counter);
SELECT counter_value((42::bigint)::counter);
SELECT my_sum(x) FROM (VALUES (1::bigint), (2), (3)) AS t(x);
