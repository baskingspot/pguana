const std = @import("std");
const Build = std.Build;
const print = std.debug.print;

const zon = @import("build.zig.zon");
const Translator = @import("translate_c").Translator;

const pgversion = @import("src/cli/pgversion.zig");

const extension_entry_source = @embedFile("src/build/entry.zig");
const test_entry_source = @embedFile("src/build/test_entry.zig");
const schema_entry_source = @embedFile("src/build/schema_entry.zig");

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    print("pguana: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

const ControlWriter = struct {
    allocator: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,

    fn append(self: *ControlWriter, text: []const u8) void {
        self.buf.appendSlice(self.allocator, text) catch @panic("OOM");
    }

    fn appendValue(self: *ControlWriter, value: []const u8) void {
        for (value) |c| {
            if (c == '\'') {
                self.append("''");
            } else {
                self.buf.append(self.allocator, c) catch @panic("OOM");
            }
        }
    }

    fn field(self: *ControlWriter, key: []const u8, value: []const u8) void {
        self.append(key);
        self.append(" = '");
        self.appendValue(value);
        self.append("'\n");
    }

    fn flag(self: *ControlWriter, key: []const u8, value: bool) void {
        self.append(key);
        self.append(if (value) " = true\n" else " = false\n");
    }
};

fn dependOnAll(
    step: *Build.Step,
    deps: []const *Build.Step,
    extra: ?*Build.Step,
) void {
    for (deps) |dep| step.dependOn(dep);
    if (extra) |dep| step.dependOn(dep);
}

pub const PgConfig = struct {
    program: []const u8,
    version: []const u8,
    major: u32,
    bindir: []const u8,
    includedir: []const u8,
    includedir_server: []const u8,
    pkglibdir: []const u8,
    sharedir: []const u8,

    pub fn discover(b: *Build, explicit: ?[]const u8) PgConfig {
        const program = explicit orelse
            b.graph.environ_map.get("PG_CONFIG") orelse "pg_config";
        const version = runProgram(b, &.{ program, "--version" }, program);
        const major = pgversion.parseMajor(version) orelse
            fail(
                "cannot read a PostgreSQL version from `{s} --version`: {s}",
                .{ program, version },
            );
        if (major < pgversion.min_major or major > pgversion.max_major) {
            fail(pgversion.unsupported_format, .{ program, version });
        }
        return .{
            .program = program,
            .version = version,
            .major = major,
            .bindir = query(b, program, "--bindir"),
            .includedir = query(b, program, "--includedir"),
            .includedir_server = query(b, program, "--includedir-server"),
            .pkglibdir = query(b, program, "--pkglibdir"),
            .sharedir = query(b, program, "--sharedir"),
        };
    }
};

fn query(b: *Build, program: []const u8, flag: []const u8) []const u8 {
    return runProgram(b, &.{ program, flag }, program);
}

fn runProgram(b: *Build, argv: []const []const u8, program: []const u8) []const u8 {
    switch (b.runFallible(argv, .{})) {
        .success => |stdout| return std.mem.trim(u8, stdout, " \t\r\n"),
        .spawn_failed => |err| switch (err) {
            error.FileNotFound => fail(
                "pg_config not found: '{s}' is not on PATH; " ++
                    "put pg_config on PATH, set PG_CONFIG, or pass -Dpg-config=PATH",
                .{program},
            ),
            else => fail("cannot run '{s}': {s}", .{ program, @errorName(err) }),
        },
        .bad_exit_code => |code| fail("`{s}` exited with code {d}", .{ program, code }),
        .crashed => fail("`{s}` crashed", .{program}),
    }
}

pub const ExtensionOptions = struct {
    name: []const u8,
    version: []const u8 = "0.1.0",
    comment: []const u8 = "",
    root_source_file: Build.LazyPath,
    target: Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    pg_config: ?[]const u8 = null,
    extra_headers: []const []const u8 = &.{},
    relocatable: bool = true,
    superuser: bool = true,
    trusted: bool = false,
    schema: ?[]const u8 = null,
    requires: ?[]const u8 = null,
};

/// The module name the runtime uses to find the translated PostgreSQL headers.
const c_import_name = "pguana_c";

fn createCModule(
    b: *Build,
    pguana_b: *Build,
    pg: PgConfig,
    options: ExtensionOptions,
) *Build.Module {
    const tc_dep = pguana_b.dependency("translate_c", .{});
    const header = blk: {
        if (options.extra_headers.len == 0) break :blk pguana_b.path("include/pguana.h");
        var list: std.ArrayList(u8) = .empty;
        list.appendSlice(b.allocator, "#include \"pguana.h\"\n") catch @panic("OOM");
        for (options.extra_headers) |h| {
            list.appendSlice(b.allocator, "#include \"") catch @panic("OOM");
            list.appendSlice(b.allocator, h) catch @panic("OOM");
            list.appendSlice(b.allocator, "\"\n") catch @panic("OOM");
        }
        break :blk b.addWriteFiles().add("pguana_extra.h", list.items);
    };
    const translator: Translator = .init(tc_dep, .{
        .name = "pguana_c",
        .c_source_file = header,
        .target = options.target,
        .optimize = options.optimize,
        .link_libc = true,
        .strict_flex_arrays = .@"3",
    });
    translator.defineCMacro("_GNU_SOURCE", "1");
    if (options.extra_headers.len > 0) {
        translator.addIncludePath(pguana_b.path("include"));
    }
    translator.addSystemIncludePath(b.graph.cwdRelativePath(pg.includedir_server));
    translator.addSystemIncludePath(b.graph.cwdRelativePath(pg.includedir));
    return translator.mod;
}

fn createSchemaModule(
    b: *Build,
    user_mod: *Build.Module,
    pguana_mod: *Build.Module,
    emit_tests: bool,
    options: ExtensionOptions,
) *Build.Module {
    const files = b.addWriteFiles();
    const entry = files.add("pguana_schema_entry.zig", schema_entry_source);
    const mod = b.createModule(.{
        .root_source_file = entry,
        .target = options.target,
        .optimize = options.optimize,
    });
    mod.addImport("user", user_mod);
    mod.addImport("pguana", pguana_mod);
    const opts = b.addOptions();
    opts.addOption(bool, "emit_tests", emit_tests);
    mod.addOptions("build_options", opts);
    return mod;
}

fn createLibraryModule(
    b: *Build,
    pguana_b: *Build,
    pg: PgConfig,
    user_mod: *Build.Module,
    pguana_mod: *Build.Module,
    test_mode: bool,
    options: ExtensionOptions,
) *Build.Module {
    const files = b.addWriteFiles();
    const entry = files.add(
        "pguana_entry.zig",
        if (test_mode) test_entry_source else extension_entry_source,
    );
    const mod = b.createModule(.{
        .root_source_file = entry,
        .target = options.target,
        .optimize = options.optimize,
        .link_libc = true,
        .strip = options.optimize != .debug,
    });
    mod.addImport("user", user_mod);
    mod.addImport("pguana", pguana_mod);
    mod.addCMacro("_GNU_SOURCE", "1");
    mod.addIncludePath(b.graph.cwdRelativePath(pg.includedir_server));
    mod.addIncludePath(b.graph.cwdRelativePath(pg.includedir));
    mod.addIncludePath(pguana_b.path("include"));
    const shim_flags: []const []const u8 = switch (options.optimize) {
        .debug, .safe => &.{ "-fvisibility=hidden", "-DPGUANA_DEBUG=1" },
        else => &.{"-fvisibility=hidden"},
    };
    mod.addCSourceFile(.{
        .file = pguana_b.path("src/shim.c"),
        .flags = shim_flags,
    });
    return mod;
}

fn createCliModule(
    b: *Build,
    pguana_b: *Build,
    target: Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *Build.Module {
    const cli_dep = pguana_b.dependency("cli", .{ .target = target, .optimize = optimize });
    const pg_dep = pguana_b.dependency("pg", .{ .target = target, .optimize = optimize });
    const stdx_dep = pguana_b.dependency("stdx", .{ .target = target, .optimize = optimize });
    const mod = b.createModule(.{
        .root_source_file = pguana_b.path("src/cli/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = optimize != .debug,
    });
    mod.addImport("cli", cli_dep.module("cli"));
    mod.addImport("pg", pg_dep.module("pg"));
    mod.addImport("stdx", stdx_dep.module("stdx"));
    const opts = b.addOptions();
    opts.addOption([]const u8, "version", zon.version);
    mod.addOptions("build_options", opts);
    return mod;
}

pub fn build(b: *Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    b.graph.poisonCache();

    const stdx_dep = b.dependency("stdx", .{ .target = target, .optimize = optimize });
    const pg_dep = b.dependency("pg", .{ .target = target, .optimize = optimize });

    // The runtime module extension code imports.
    const pguana_mod = b.addModule("pguana", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    pguana_mod.addImport("stdx", stdx_dep.module("stdx"));
    pguana_mod.addImport("pg", pg_dep.module("pg"));
    {
        const ext_opts = b.addOptions();
        ext_opts.addOption([]const u8, "name", "");
        pguana_mod.addImport("pguana_extension", ext_opts.createModule());
    }

    // The root package has no dependency to set up its raw bindings, so do it
    // here from the development shell's pg_config.
    if (b.dep_prefix.len == 0) {
        const pg_config = b.option(
            []const u8,
            "pg-config",
            "pg_config to use (default: $PG_CONFIG, else pg_config on PATH)",
        );
        const pg: PgConfig = .discover(b, pg_config);
        const c_mod = createCModule(b, b, pg, .{
            .name = "pguana",
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
        });
        pguana_mod.addImport(c_import_name, c_mod);
    }

    const cli_mod = createCliModule(b, b, target, optimize);
    const cli_exe = b.addExecutable(.{ .name = "pguana", .root_module = cli_mod });
    b.installArtifact(cli_exe);

    const cli_step = b.step("cli", "Run the pguana command");
    const run_cli = b.addRunArtifact(cli_exe);
    run_cli.addPassthruArgs();
    cli_step.dependOn(&run_cli.step);

    const test_step = b.step("test", "Run unit tests");

    const mod_tests = b.addTest(.{ .root_module = pguana_mod });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    test_step.dependOn(&run_mod_tests.step);

    const cli_tests = b.addTest(.{ .root_module = cli_mod });
    const run_cli_tests = b.addRunArtifact(cli_tests);
    test_step.dependOn(&run_cli_tests.step);
}

pub fn extension(b: *Build, options: ExtensionOptions) !void {
    if (options.name.len == 0) @panic("pguana: extension name is required");
    // pg_config and the server headers can change between invocations through
    // PG_CONFIG or PATH; the configure cache must not hide that.
    b.graph.poisonCache();
    const pg_config_option = options.pg_config orelse
        b.option(
            []const u8,
            "pg-config",
            "pg_config to use (default: $PG_CONFIG, else pg_config on PATH)",
        );
    const keep_extension = b.option(
        bool,
        "keep",
        "keep the dev extension instead of dropping and recreating it on zig build run",
    ) orelse false;
    const pg: PgConfig = .discover(b, pg_config_option);
    const project_root = b.root.root_dir.path orelse ".";

    const dep = b.dependency("pguana", .{
        .target = options.target,
        .optimize = options.optimize,
    });
    const pguana_b = dep.builder;
    const pguana_mod = dep.module("pguana");
    const c_mod = createCModule(b, pguana_b, pg, options);
    if (pguana_mod.import_table.get(c_import_name) == null) {
        pguana_mod.addImport(c_import_name, c_mod);
    }
    {
        const ext_opts = b.addOptions();
        ext_opts.addOption([]const u8, "name", options.name);
        pguana_mod.addImport("pguana_extension", ext_opts.createModule());
    }

    const user_mod = b.createModule(.{
        .root_source_file = options.root_source_file,
        .target = options.target,
        .optimize = options.optimize,
    });
    user_mod.addImport("pguana", pguana_mod);

    const dlsuffix = if (options.target.result.os.tag == .macos) ".dylib" else ".so";
    const lib_file = b.fmt("{s}{s}", .{ options.name, dlsuffix });
    const sql_file = b.fmt("{s}--{s}.sql", .{ options.name, options.version });
    const control_file_name = b.fmt("{s}.control", .{options.name});
    const extension_dir: Build.InstallDir = .{ .custom = "share/extension" };

    // Generated SQL: production and test variants.
    const schema_exe = b.addExecutable(.{
        .name = b.fmt("{s}-schema", .{options.name}),
        .root_module = createSchemaModule(b, user_mod, pguana_mod, false, options),
    });
    const schema_run = b.addRunArtifact(schema_exe);
    const sql_path = schema_run.addOutputFileArg2(sql_file, .{});

    const test_schema_exe = b.addExecutable(.{
        .name = b.fmt("{s}-test-schema", .{options.name}),
        .root_module = createSchemaModule(b, user_mod, pguana_mod, true, options),
    });
    const test_schema_run = b.addRunArtifact(test_schema_exe);
    const test_sql_path = test_schema_run.addOutputFileArg2(sql_file, .{});
    const test_conf_path = test_schema_run.addOutputFileArg2("pguana_test.conf", .{});

    const control_text = blk: {
        var writer: ControlWriter = .{ .allocator = b.allocator };
        writer.field("comment", options.comment);
        writer.field("default_version", options.version);
        writer.field("module_pathname", options.name);
        writer.flag("relocatable", options.relocatable);
        writer.flag("superuser", options.superuser);
        writer.flag("trusted", options.trusted);
        if (options.schema) |schema| writer.field("schema", schema);
        if (options.requires) |requires| writer.field("requires", requires);
        break :blk writer.buf.items;
    };
    const control_file = b.addWriteFiles().add(control_file_name, control_text);

    // Production library.
    const lib_mod = createLibraryModule(b, pguana_b, pg, user_mod, pguana_mod, false, options);
    const lib = b.addLibrary(.{
        .name = options.name,
        .linkage = .dynamic,
        .root_module = lib_mod,
    });
    lib.linker_allow_shlib_undefined = true;
    const lib_install = b.addInstallFileWithDir(lib.getEmittedBin(), .lib, lib_file);
    const control_install = b.addInstallFileWithDir(control_file, extension_dir, control_file_name);
    const sql_install = b.addInstallFileWithDir(sql_path, extension_dir, sql_file);
    const install_steps = [_]*Build.Step{
        &lib_install.step,
        &control_install.step,
        &sql_install.step,
    };
    dependOnAll(b.getInstallStep(), &install_steps, null);

    // Upgrade scripts: every file in sql/ is installed beside the control
    // file, where PostgreSQL looks for <name>--<old>--<new>.sql. The access
    // check resolves against the project root, not the caller's cwd.
    const sql_dir = std.Io.Dir.cwd().access(
        b.graph.io,
        b.fmt("{s}/sql", .{project_root}),
        .{},
    );
    var upgrade_step: ?*Build.Step = null;
    if (sql_dir) |_| {
        const upgrade_install = b.addInstallDirectory(.{
            .source_dir = b.path("sql"),
            .install_dir = extension_dir,
            .install_subdir = "",
        });
        b.getInstallStep().dependOn(&upgrade_install.step);
        upgrade_step = &upgrade_install.step;
    } else |_| {}

    // Test build: separate library and SQL under zig-out/test.
    const test_mod = createLibraryModule(b, pguana_b, pg, user_mod, pguana_mod, true, options);
    const test_lib = b.addLibrary(.{
        .name = options.name,
        .linkage = .dynamic,
        .root_module = test_mod,
    });
    test_lib.linker_allow_shlib_undefined = true;
    const test_lib_install = b.addInstallFileWithDir(
        test_lib.getEmittedBin(),
        .{ .custom = "test/lib" },
        lib_file,
    );
    const test_sql_install = b.addInstallFileWithDir(
        test_sql_path,
        .{ .custom = "test/share/extension" },
        sql_file,
    );
    const test_control_install = b.addInstallFileWithDir(
        control_file,
        .{ .custom = "test/share/extension" },
        control_file_name,
    );
    const test_conf_install = b.addInstallFileWithDir(
        test_conf_path,
        .{ .custom = "test/share" },
        "pguana_test.conf",
    );
    const test_install_steps = [_]*Build.Step{
        &test_lib_install.step,
        &test_sql_install.step,
        &test_control_install.step,
        &test_conf_install.step,
    };

    // The runner is the pguana command built from the pinned dependency.
    const runner = b.addExecutable(.{
        .name = b.fmt("{s}-pguana", .{options.name}),
        .root_module = createCliModule(b, pguana_b, options.target, options.optimize),
    });
    const share_path = b.fmt("{s}/zig-out/share", .{project_root});
    const lib_path = b.fmt("{s}/zig-out/lib", .{project_root});
    const test_share_path = b.fmt("{s}/zig-out/test/share", .{project_root});
    const test_lib_path = b.fmt("{s}/zig-out/test/lib", .{project_root});

    const schema_step = b.step("schema", "Print the generated extension SQL");
    const print_schema = b.addRunArtifact(schema_exe);
    schema_step.dependOn(&print_schema.step);

    const test_step = b.step("test", "Run host tests and in-backend tests");
    const host_tests = b.addTest(.{ .root_module = user_mod });
    // Install and run steps request binaries. Separate compile steps keep
    // typecheck on -fno-emit-bin even when the caller also requests a build.
    const check = b.step("typecheck", "Check extension and test code without running it");
    for ([_]*Build.Module{ lib_mod, test_mod }) |mod| {
        const library = b.addLibrary(.{
            .name = options.name,
            .linkage = .dynamic,
            .root_module = mod,
        });
        check.dependOn(&library.step);
    }
    const check_host = b.addTest(.{ .root_module = user_mod });
    check.dependOn(&check_host.step);

    const run_host_tests = b.addRunArtifact(host_tests);
    run_host_tests.stdio = .inherit;
    test_step.dependOn(&run_host_tests.step);

    const backend_tests = b.addRunArtifact(runner);
    backend_tests.addArgs(&.{
        "test",
        "--root",
        project_root,
        "--name",
        options.name,
        "--pg-config",
        pg.program,
        "--test-share",
        test_share_path,
        "--test-lib",
        test_lib_path,
    });
    backend_tests.addPassthruArgs();
    dependOnAll(&backend_tests.step, &test_install_steps, null);
    test_step.dependOn(&backend_tests.step);

    const bench_step = b.step("bench", "Run in-backend benchmarks on an ephemeral cluster");
    const bench_cmd = b.addRunArtifact(runner);
    bench_cmd.addArgs(&.{
        "bench",
        "--root",
        project_root,
        "--name",
        options.name,
        "--pg-config",
        pg.program,
        "--test-share",
        test_share_path,
        "--test-lib",
        test_lib_path,
    });
    bench_cmd.addPassthruArgs();
    dependOnAll(&bench_cmd.step, &test_install_steps, null);
    bench_step.dependOn(&bench_cmd.step);

    const run_step = b.step("run", "Start the dev cluster, refresh the extension, open psql");
    const run_cmd = b.addRunArtifact(runner);
    run_cmd.addArgs(&.{
        "run",
        "--root",
        project_root,
        "--name",
        options.name,
        "--pg-config",
        pg.program,
        "--share",
        share_path,
        "--lib",
        lib_path,
    });
    if (keep_extension) run_cmd.addArg("--keep");
    run_cmd.addArg("--");
    run_cmd.addPassthruArgs();
    dependOnAll(&run_cmd.step, &install_steps, upgrade_step);
    run_step.dependOn(&run_cmd.step);

    {
        const start_step = b.step("start", "Start the dev cluster");
        const cmd = b.addRunArtifact(runner);
        cmd.addArgs(&.{
            "start",
            "--root",
            project_root,
            "--name",
            options.name,
            "--pg-config",
            pg.program,
            "--share",
            share_path,
            "--lib",
            lib_path,
        });
        start_step.dependOn(&cmd.step);

        inline for (.{ "stop", "status" }) |verb| {
            const step = b.step(verb, b.fmt("{s} the dev cluster", .{verb}));
            const c = b.addRunArtifact(runner);
            c.addArgs(&.{
                verb,
                "--root",
                project_root,
                "--pg-config",
                pg.program,
            });
            step.dependOn(&c.step);
        }

        const clean_step = b.step(
            "clean",
            "Remove abandoned ephemeral test clusters and socket directories",
        );
        const clean_cmd = b.addRunArtifact(runner);
        clean_cmd.addArgs(&.{ "clean", "--root", project_root });
        clean_step.dependOn(&clean_cmd.step);
    }

    const regress_step = b.step("regress", "Run SQL regression tests");
    const regress_cmd = b.addRunArtifact(runner);
    regress_cmd.addArgs(&.{
        "regress",
        "--root",
        project_root,
        "--name",
        options.name,
        "--pg-config",
        pg.program,
        "--share",
        share_path,
        "--lib",
        lib_path,
    });
    regress_cmd.addPassthruArgs();
    dependOnAll(&regress_cmd.step, &install_steps, upgrade_step);
    regress_step.dependOn(&regress_cmd.step);

    const package_step = b.step("package", "Stage dist/<name>-<version> and a tarball of it");
    const package_cmd = b.addRunArtifact(runner);
    package_cmd.addArgs(&.{
        "package",
        "--root",
        project_root,
        "--name",
        options.name,
        "--version",
        options.version,
    });
    dependOnAll(&package_cmd.step, &install_steps, upgrade_step);
    package_step.dependOn(&package_cmd.step);

    const install_pg_step = b.step("install-pg", "Copy the extension into the pg_config install");
    const install_cmd = b.addRunArtifact(runner);
    install_cmd.addArgs(&.{
        "install",
        "--root",
        project_root,
        "--name",
        options.name,
        "--pg-config",
        pg.program,
    });
    install_cmd.addPassthruArgs();
    dependOnAll(&install_cmd.step, &install_steps, upgrade_step);
    install_pg_step.dependOn(&install_cmd.step);
}
