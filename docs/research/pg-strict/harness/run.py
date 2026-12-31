#!/usr/bin/env python3
"""Interleaved benchmark harness for comparing C, pgrx, and pguana ports of pg_strict.

Expects built extension artifacts under --work-dir:
  <work-dir>/bench_driver/{lib,share}
  <work-dir>/c/{lib,share}
  <work-dir>/pgrx/{lib,share}
  <work-dir>/pguana/{lib,share}

Each cluster runs with listen_addresses = '' over a private (0700) Unix socket
directory created via tempfile.mkdtemp, and unique per-run data directories
that are cleaned up on exit or failure.

The LATERAL pg_strict_config() SRF query is intentionally excluded from this
harness: EXPLAIN (ANALYZE) showed Function Scan on pg_strict_config executes
with loops=1 (once per query) rather than once per generate_series row. See
results/lateral-explain-2026-12-31.txt.
"""
import argparse
import json
import os
import shutil
import statistics
import subprocess
import sys
import tempfile


def pg_bindir(pg_config):
    return subprocess.check_output([pg_config, "--bindir"], text=True).strip()


def run(cmd, **kw):
    return subprocess.run(cmd, text=True, capture_output=True, **kw)


def psql(psql_bin, sock_dir, port, sql):
    cmd = [
        psql_bin, "-X", "-q", "-h", sock_dir, "-p", str(port),
        "-U", "postgres", "-d", "postgres",
        "-At", "-v", "ON_ERROR_STOP=1", "-c", sql,
    ]
    r = run(cmd)
    if r.returncode != 0:
        raise RuntimeError(f"psql failed on {sock_dir} port {port}: {r.stderr.strip()}\nSQL: {sql}")
    return r.stdout.strip()


def stop_and_cleanup(pg_ctl, cluster):
    if cluster.get("started"):
        subprocess.run(
            [pg_ctl, "-D", cluster["data"], "-m", "fast", "-w", "-t", "30", "stop"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        cluster["started"] = False
    for path in (cluster.get("work"), cluster.get("sock")):
        if path and os.path.exists(path):
            shutil.rmtree(path, ignore_errors=True)


def start_cluster(bins, work_root, driver_dir, name, lib_dir, share_dir, port, disable_aslr):
    clusters_root = os.path.join(work_root, "clusters")
    os.makedirs(clusters_root, mode=0o700, exist_ok=True)
    work = tempfile.mkdtemp(prefix=f"pg-strict-{name}-", dir=clusters_root)
    os.chmod(work, 0o700)
    data = os.path.join(work, "data")
    # Keep Unix socket directory short (under the 107-byte sun_path limit) and private (0700).
    sock = tempfile.mkdtemp(prefix=f"pgs-{name}-")
    os.chmod(sock, 0o700)

    cluster = {"work": work, "data": data, "sock": sock, "port": port, "started": False}
    try:
        subprocess.run(
            [bins["initdb"], "-D", data, "-U", "postgres", "--auth=trust", "--locale=C", "--encoding=UTF8"],
            check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        preload = f"shared_preload_libraries = '{lib_dir}/pg_strict.so'\n" if lib_dir else ""
        drv_lib = os.path.join(driver_dir, "lib")
        drv_share = os.path.join(driver_dir, "share")
        dyn_lib = f"{lib_dir}:{drv_lib}:$libdir" if lib_dir else f"{drv_lib}:$libdir"
        ext_ctl = f"{share_dir}:{drv_share}:$system" if share_dir else f"{drv_share}:$system"
        with open(os.path.join(data, "postgresql.conf"), "a") as f:
            f.write(f"""
port = {port}
listen_addresses = ''
unix_socket_directories = '{sock}'
unix_socket_permissions = 0700
{preload}dynamic_library_path = '{dyn_lib}'
extension_control_path = '{ext_ctl}'
autovacuum = off
fsync = off
synchronous_commit = off
full_page_writes = off
shared_buffers = '128MB'
""")
        start_cmd = [
            bins["pg_ctl"], "-D", data, "-l", os.path.join(work, "server.log"), "-w", "-t", "30", "start"
        ]
        if disable_aslr and sys.platform == "linux" and shutil.which("setarch"):
            start_cmd = ["setarch", os.uname().machine, "-R"] + start_cmd
        subprocess.run(start_cmd, check=True, stdout=subprocess.DEVNULL)
        cluster["started"] = True

        psql(bins["psql"], sock, port, "CREATE EXTENSION bench_driver;")
        psql(bins["psql"], sock, port, "CREATE TABLE pg_strict_bench (id int primary key, a int);")
        sanity = {}
        if lib_dir:
            psql(bins["psql"], sock, port, "CREATE EXTENSION pg_strict;")
            ver = psql(bins["psql"], sock, port, "SELECT pg_strict_version();")
            where = psql(
                bins["psql"],
                sock,
                port,
                "SELECT pg_strict_check_where_clause('UPDATE t SET a = 1', 'update'), "
                "pg_strict_check_where_clause('UPDATE t SET a = 1 WHERE id = 1', 'update'), "
                "pg_strict_check_where_clause('not sql', 'update');",
            )
            if ver != "1.1.0" or where != "f|t|f":
                raise RuntimeError(f"smoke mismatch {name}: {ver!r} {where!r}")
            sanity = {"version": ver, "check_where": where}
        return cluster, sanity
    except Exception:
        stop_and_cleanup(bins["pg_ctl"], cluster)
        raise


def summarize(vals, n):
    s = sorted(vals)
    if len(s) >= 2:
        q = statistics.quantiles(s, n=4)
        p25, p75 = q[0], q[2]
    else:
        p25, p75 = s[0], s[0]
    return {
        "ns_per_call": vals,
        "min": s[0],
        "p25": p25,
        "median": statistics.median(s),
        "p75": p75,
        "max": s[-1],
        "iqr": p75 - p25,
        "n": n,
    }


def main():
    parser = argparse.ArgumentParser(description="Run interleaved pg_strict comparison benchmarks.")
    parser.add_argument("--work-dir", required=True, help="Isolated workspace holding built extension artifacts")
    parser.add_argument("--pg-config", default=os.environ.get("PG_CONFIG", "pg_config"))
    parser.add_argument("--rounds", type=int, default=10)
    parser.add_argument("--port-base", type=int, default=55460)
    parser.add_argument("--keep-aslr", action="store_true")
    parser.add_argument("--out", default=None)
    parser.add_argument("impls", nargs="*", default=["none", "c", "pgrx", "pguana"])
    args = parser.parse_args()

    bindir = pg_bindir(args.pg_config)
    bins = {
        "initdb": os.path.join(bindir, "initdb"),
        "pg_ctl": os.path.join(bindir, "pg_ctl"),
        "psql": os.path.join(bindir, "psql"),
    }
    driver_dir = os.path.join(args.work_dir, "bench_driver")
    impl_paths = {
        "none": (None, None),
        "c": (os.path.join(args.work_dir, "c", "lib"), os.path.join(args.work_dir, "c", "share")),
        "pgrx": (os.path.join(args.work_dir, "pgrx", "lib"), os.path.join(args.work_dir, "pgrx", "share")),
        "pguana": (os.path.join(args.work_dir, "pguana", "lib"), os.path.join(args.work_dir, "pguana", "share")),
    }

    selected = args.impls
    ports = {name: args.port_base + i for i, name in enumerate(selected)}
    clusters = {}
    allres = {name: {"sanity": {}, "bench": {}} for name in selected}
    raw_samples = {name: {} for name in selected}

    ext_benches = [
        ("version_0arg", "SELECT bench_call0('pg_strict_version()'::regprocedure, {n});", 10000, 5000000),
        ("validate_1text", "SELECT bench_call1_text('pg_strict_validate_update(text)'::regprocedure, 'UPDATE t SET a = 1 WHERE id = 1', {n});", 1000, 500000),
        ("check_2text", "SELECT bench_call2_text('pg_strict_check_where_clause(text,text)'::regprocedure, 'UPDATE t SET a = 1 WHERE id = 1', 'update', {n});", 1000, 500000),
    ]
    spi_benches = [
        ("spi_select1_hook_off", "SELECT bench_spi_query('SELECT 1', true, {n});", 1000, 100000, False),
        ("spi_update_hook_on", "SELECT bench_spi_query('UPDATE pg_strict_bench SET a = 1 WHERE id = 1', false, {n});", 500, 50000, True),
    ]

    try:
        for name in selected:
            lib, share = impl_paths[name]
            print(f"starting {name}", flush=True)
            cluster, sanity = start_cluster(
                bins, args.work_dir, driver_dir, name, lib, share, ports[name], not args.keep_aslr
            )
            clusters[name] = cluster
            allres[name]["sanity"] = sanity

        ext_names = [n for n in selected if n != "none"]

        for name in ext_names:
            c = clusters[name]
            for key, tmpl, warm_n, _ in ext_benches:
                psql(bins["psql"], c["sock"], c["port"], tmpl.format(n=warm_n))
                raw_samples[name][key] = []

        for name in selected:
            c = clusters[name]
            for key, tmpl, warm_n, _, enable_hook in spi_benches:
                prefix = "SET pg_strict.require_where_on_update = 'on'; " if (enable_hook and name != "none") else ""
                psql(bins["psql"], c["sock"], c["port"], prefix + tmpl.format(n=warm_n))
                raw_samples[name][key] = []

        for r in range(args.rounds):
            print(f"round {r + 1}/{args.rounds}", flush=True)
            ext_order = ext_names[r % len(ext_names):] + ext_names[:r % len(ext_names)] if ext_names else []
            all_order = selected[r % len(selected):] + selected[:r % len(selected)]

            for key, tmpl, _, n in ext_benches:
                for name in ext_order:
                    c = clusters[name]
                    out = psql(bins["psql"], c["sock"], c["port"], tmpl.format(n=n))
                    raw_samples[name][key].append(int(out.splitlines()[-1]) / n)

            for key, tmpl, _, n, enable_hook in spi_benches:
                for name in all_order:
                    c = clusters[name]
                    prefix = "SET pg_strict.require_where_on_update = 'on'; " if (enable_hook and name != "none") else ""
                    out = psql(bins["psql"], c["sock"], c["port"], prefix + tmpl.format(n=n))
                    raw_samples[name][key].append(int(out.splitlines()[-1]) / n)

        for name in ext_names:
            for key, _, _, n in ext_benches:
                allres[name]["bench"][key] = summarize(raw_samples[name][key], n)
        for name in selected:
            for key, _, _, n, _ in spi_benches:
                allres[name]["bench"][key] = summarize(raw_samples[name][key], n)
    finally:
        for cluster in clusters.values():
            stop_and_cleanup(bins["pg_ctl"], cluster)

    out_path = args.out or os.path.join(args.work_dir, "results.json")
    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    with open(out_path, "w") as f:
        json.dump(allres, f, indent=2)
    print(json.dumps(allres, indent=2))


if __name__ == "__main__":
    main()
