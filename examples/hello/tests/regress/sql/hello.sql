SELECT hello();
SELECT hello('Zig');
SELECT count_chars('banana', 'a');
SELECT add(2, 3);
SELECT spi_count('banana', 'a');
SELECT maybe_greet(NULL);
SELECT maybe_greet('Zig');
ALTER EXTENSION hello UPDATE TO '0.1.1';
SELECT hello_upgraded();
