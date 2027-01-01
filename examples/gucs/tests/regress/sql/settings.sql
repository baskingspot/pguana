SET work_mem = '4MB';
SET search_path = public;
SELECT guc_int('work_mem');
SELECT guc_text('search_path');
SELECT guc_scoped_work_mem(8192);
SELECT guc_int('no_such_setting');
