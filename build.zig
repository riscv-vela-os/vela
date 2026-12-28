const std = @import("std");

const cflags = [_][]const u8{
    "-Wall",
    "-Werror",
    "-O",
    "-fno-omit-frame-pointer",
    "-ggdb",
    "-gdwarf-2",
    "-MD",
    "-mcmodel=medany",
    "-fno-common",
    "-nostdlib",
    "-fno-builtin-strncpy",
    "-fno-builtin-strncmp",
    "-fno-builtin-strlen",
    "-fno-builtin-memset",
    "-fno-builtin-memmove",
    "-fno-builtin-memcmp",
    "-fno-builtin-log",
    "-fno-builtin-bzero",
    "-fno-builtin-strchr",
    "-fno-builtin-exit",
    "-fno-builtin-malloc",
    "-fno-builtin-putc",
    "-fno-builtin-free",
    "-fno-builtin-memcpy",
    "-Wno-main",
    "-fno-builtin-prtinf",
    "-fno-builtin-fprintf",
    "-fno-builtin-vprintf",
};

const user_progs = [_][]const u8{
    "cat",
    "echo",
    "forktest",
    "grep",
    "init",
    "kill",
    "ln",
    "ls",
    "mkdir",
    "rm",
    "sh",
    "stressfs",
    "usertests",
    "grind",
    "wc",
    "zombie",
    "ps",
    "top",
    "free",
    "df",
    "uname",
    "uptime",
    "sleep",
    "clear",
    "whoami",
    "hostname",
    "touch",
    "cp",
    "scp",
};

pub fn build(b: *std.Build) void {
    const keep_fsimg = b.option(bool, "keep-fsimg", "Keep the existing fs.img instead of recreating it") orelse false;
    const chosen_log_level = b.option([]const u8, "log-level", "Set kernel log level (error|warn|info|debug)") orelse "info";

    const optimize = b.standardOptimizeOption(.{});
    const native = b.standardTargetOptions(.{});
    const rv64 = b.resolveTargetQuery(.{
        .cpu_arch = .riscv64,
        .os_tag = .freestanding,
        .abi = .none,
    });
    // Native Zig tools use software floating point: Vela's kernel does not
    // enable/save the user FPU (sstatus.FS), so generated code must not use F/D.
    const vela_soft = b.resolveTargetQuery(.{
        .cpu_arch = .riscv64,
        .os_tag = .freestanding,
        .abi = .none,
        .cpu_features_sub = std.Target.riscv.featureSet(&.{ .f, .d }),
    });

    // board selection: qemu (M-mode, default), qemu-sbi / qemu-ramdisk
    // (S-mode + OpenSBI), duo64 (Milk-V Duo 64M / CV1800B), or duo256
    // (Milk-V Duo 256M / SG2002).  Both Duo builds use S-mode, an embedded
    // ramdisk and the CV1800B/SG2002 DWC2 USB gadget.
    const platform = b.option(
        []const u8,
        "platform",
        "Target platform: qemu (default), qemu-sbi, qemu-ramdisk, duo64, or duo256",
    ) orelse "qemu";
    const valid_platform = [_][]const u8{ "qemu", "qemu-sbi", "qemu-ramdisk", "duo64", "duo256" };
    var platform_ok = false;
    for (valid_platform) |p| {
        if (std.mem.eql(u8, p, platform)) platform_ok = true;
    }
    if (!platform_ok) {
        std.debug.panic("unknown platform '{s}' (expected qemu, qemu-sbi, qemu-ramdisk, duo64 or duo256)", .{platform});
    }
    const s_mode = !std.mem.eql(u8, platform, "qemu");
    const duo64 = std.mem.eql(u8, platform, "duo64");
    const duo256 = std.mem.eql(u8, platform, "duo256");
    const duo = duo64 or duo256;
    const embed_ramdisk = duo or std.mem.eql(u8, platform, "qemu-ramdisk");
    const kernel_base: u64 = if (s_mode) 0x80200000 else 0x80000000;
    const ssh_port = b.option(u16, "ssh-port", "Host TCP port forwarded to guest port 22 (default 2222)") orelse 2222;
    const opensbi = b.option(
        []const u8,
        "opensbi",
        "Path to OpenSBI fw_dynamic.bin for S-mode QEMU platforms",
    ) orelse "/usr/lib/riscv64-linux-gnu/opensbi/generic/fw_dynamic.bin";
    const qemu_exe = b.option([]const u8, "qemu", "QEMU executable for riscv64") orelse "qemu-system-riscv64";
    const duo_usb_net = b.option(
        []const u8,
        "duo-usb-net",
        "Duo USB gadget network function: ncm (default, official V1.1.2+) or rndis",
    ) orelse "ncm";
    if (!std.mem.eql(u8, duo_usb_net, "ncm") and !std.mem.eql(u8, duo_usb_net, "rndis")) {
        std.debug.panic("unknown duo-usb-net '{s}' (expected ncm or rndis)", .{duo_usb_net});
    }

    // Generate the kernel linker script for the selected load address.
    const kernel_ld = b.fmt(
        \\OUTPUT_ARCH( "riscv" )
        \\ENTRY( _entry )
        \\
        \\SECTIONS
        \\{{
        \\  . = 0x{x};
        \\
        \\  .text : {{
        \\    KEEP(*(.image_header))
        \\    *(.text.entry)
        \\    *(.text .text.*)
        \\    . = ALIGN(0x1000);
        \\    _trampoline = .;
        \\    *(trampsec)
        \\    . = ALIGN(0x1000);
        \\    ASSERT(. - _trampoline == 0x1000, "error: trampoline larger than one page");
        \\    PROVIDE(etext = .);
        \\  }}
        \\
        \\  .rodata : {{
        \\    . = ALIGN(16);
        \\    *(.srodata .srodata.*)
        \\    . = ALIGN(16);
        \\    *(.rodata .rodata.*)
        \\  }}
        \\
        \\  .data : {{
        \\    . = ALIGN(16);
        \\    *(.sdata .sdata.*)
        \\    . = ALIGN(16);
        \\    *(.data .data.*)
        \\  }}
        \\
        \\  .bss : {{
        \\    . = ALIGN(16);
        \\    *(.sbss .sbss.*)
        \\    . = ALIGN(16);
        \\    *(.bss .bss.*)
        \\  }}
        \\
        \\  PROVIDE(end = .);
        \\}}
        \\
    , .{kernel_base});
    const kernel_ld_file = b.addWriteFiles().add("kernel.ld", kernel_ld);

    // step --------------------------------------------------------------------
    const build_mkfs_step = b.step(
        "mkfs",
        "Build mkfs binary",
    );

    const build_user_step = b.step(
        "user",
        "Build user programs",
    );

    const rm_image_step = b.step(
        "rm-image",
        "Remove existing fs.img",
    );
    const create_image_step = b.step(
        "image",
        "Create fs image",
    );

    const gen_initcode_step = b.step("initcode", "Generate initcode binary");

    const build_kernel_step = b.step(
        "kernel",
        "Build kernel",
    );
    const run_kernel_step = b.step(
        "qemu",
        "Start the kernel in qemu",
    );
    const debug_kernel_step = b.step(
        "qemu-gdb",
        "Start the kernel in qemu with gdb",
    );
    const trace_kernel_step = b.step(
        "qemu-trace",
        "Start the kernel in qemu with gdb and trace log enabled",
    );

    const check = b.step(
        "check",
        "Check if foo compiles",
    );

    // mkfs ------------------------------------------------------------------
    const mkfs_module = b.createModule(.{
        .root_source_file = null,
        .target = native,
        .optimize = .ReleaseFast,
        .link_libc = true,
    });
    mkfs_module.addIncludePath(b.path("."));
    mkfs_module.addCSourceFile(.{
        .file = b.path("mkfs/mkfs.c"),
        .flags = &[_][]const u8{
            "-Wall",
            "-Werror",
        },
    });

    var mkfs_exe: *std.Build.Step.Compile = undefined;
    {
        const mkfs = b.addExecutable(.{
            .name = "mkfs",
            .root_module = mkfs_module,
        });
        mkfs_exe = mkfs;

        const build_cmd = b.addInstallArtifact(
            mkfs,
            .{
                .dest_dir = .{
                    .override = .{ .custom = "mkfs" },
                },
            },
        );
        build_mkfs_step.dependOn(&build_cmd.step);
    }

    // user programs -----------------------------------------------------------
    const ulib_module = b.createModule(.{
        .root_source_file = null,
        .target = rv64,
        .optimize = .ReleaseSmall,
        .code_model = .medium,
    });
    ulib_module.addIncludePath(b.path("."));
    ulib_module.addCSourceFile(.{
        .file = b.path("user/ulib.c"),
        .flags = &cflags,
    });
    ulib_module.addCSourceFile(.{
        .file = b.path("user/printf.c"),
        .flags = &cflags,
    });
    ulib_module.addCSourceFile(.{
        .file = b.path("user/umalloc.c"),
        .flags = &cflags,
    });

    const gen_usys_s_cmd = b.addSystemCommand(&[_][]const u8{"perl"});
    gen_usys_s_cmd.setCwd(b.path("."));
    gen_usys_s_cmd.addFileArg(b.path("user/usys.pl"));
    ulib_module.addCSourceFile(.{
        .file = gen_usys_s_cmd.captureStdOut(.{}),
        .language = .assembly_with_preprocessor,
    });

    var user_bin_paths: [user_progs.len]std.Build.LazyPath = undefined;
    {
        const ulib = b.addLibrary(.{
            .linkage = .static,
            .name = "ulib",
            .root_module = ulib_module,
        });

        inline for (user_progs, 0..) |prog_name, prog_idx| {
            const prog_module = b.createModule(.{
                .root_source_file = null,
                .target = rv64,
                .optimize = .ReleaseSmall,
                .code_model = .medium,
            });
            prog_module.linkLibrary(ulib);
            prog_module.addIncludePath(b.path("."));
            prog_module.addCSourceFile(.{
                .file = b.path("user/" ++ prog_name ++ ".c"),
                .flags = &cflags,
            });

            const prog = b.addExecutable(.{
                .name = "_" ++ prog_name,
                .root_module = prog_module,
            });
            user_bin_paths[prog_idx] = prog.getEmittedBin();
            prog.setLinkerScript(b.path("user/user.ld"));
            prog.link_z_max_page_size = 4096;
            prog.entry = .{ .symbol_name = "main" };
            prog.link_function_sections = true;
            prog.link_data_sections = true;
            prog.link_gc_sections = true;

            build_user_step.dependOn(&b.addInstallArtifact(
                prog,
                .{
                    .dest_dir = .{
                        .override = .{ .custom = "user" },
                    },
                },
            ).step);
        }
    }

    // sshd (Zig user program) -------------------------------------------------
    var sshd_bin_path: std.Build.LazyPath = undefined;
    {
        const sshd_module = b.createModule(.{
            .root_source_file = b.path("user/sshd.zig"),
            .target = rv64,
            .optimize = .ReleaseSafe,
            .strip = true,
            .code_model = .medium,
            .omit_frame_pointer = true,
            .red_zone = false,
            .stack_check = false,
            // Network-facing parser: keep Zig runtime safety checks
            // (ReleaseSafe).  Stack canaries need libc and are not available
            // in this freestanding user program.
            .stack_protector = false,
        });
        const sshd = b.addExecutable(.{
            .name = "_sshd",
            .root_module = sshd_module,
        });
        sshd_bin_path = sshd.getEmittedBin();
        sshd.setLinkerScript(b.path("user/user.ld"));
        sshd.link_z_max_page_size = 4096;
        sshd.link_function_sections = true;
        sshd.link_data_sections = true;
        sshd.link_gc_sections = true;
        sshd.entry = .{ .symbol_name = "main" };

        build_user_step.dependOn(&b.addInstallArtifact(sshd, .{
            .dest_dir = .{
                .override = .{ .custom = "user" },
            },
        }).step);
    }

    // velac (VelaLang compiler, vendored from riscv-vela-os/vela-lang) --------
    var velac_bin_path: std.Build.LazyPath = undefined;
    {
        const velac_module = b.createModule(.{
            .root_source_file = b.path("lang/velac/main_vela.zig"),
            .target = vela_soft,
            .optimize = .ReleaseSafe,
            .strip = true,
            .code_model = .medium,
            .omit_frame_pointer = true,
            .red_zone = false,
            .stack_check = false,
            .stack_protector = false,
        });
        velac_module.addAssemblyFile(b.path("lang/velac/start_vela.S"));
        const exe = b.addExecutable(.{
            .name = "_velac",
            .root_module = velac_module,
        });
        velac_bin_path = exe.getEmittedBin();
        exe.setLinkerScript(b.path("user/user.ld"));
        exe.link_z_max_page_size = 4096;
        exe.link_function_sections = true;
        exe.link_data_sections = true;
        exe.link_gc_sections = true;
        exe.entry = .{ .symbol_name = "main" };
        build_user_step.dependOn(&b.addInstallArtifact(exe, .{
            .dest_dir = .{
                .override = .{ .custom = "user" },
            },
        }).step);
    }

    // vela-top (native Vela system monitor) ------------------------------------
    var vela_top_bin_path: std.Build.LazyPath = undefined;
    {
        const vela_top_module = b.createModule(.{
            .root_source_file = b.path("user/vela-top/main.zig"),
            .target = vela_soft,
            .optimize = .ReleaseSafe,
            .strip = true,
            .code_model = .medium,
            .omit_frame_pointer = true,
            .red_zone = false,
            .stack_check = false,
            .stack_protector = false,
        });
        const exe = b.addExecutable(.{
            .name = "vela-top",
            .root_module = vela_top_module,
        });
        vela_top_bin_path = exe.getEmittedBin();
        exe.setLinkerScript(b.path("user/user.ld"));
        exe.link_z_max_page_size = 4096;
        exe.link_function_sections = true;
        exe.link_data_sections = true;
        exe.link_gc_sections = true;
        exe.entry = .{ .symbol_name = "main" };
        build_user_step.dependOn(&b.addInstallArtifact(exe, .{
            .dest_dir = .{
                .override = .{ .custom = "user" },
            },
        }).step);
    }

    // vela-ed (native Vela text editor) ----------------------------------------
    var vela_ed_bin_path: std.Build.LazyPath = undefined;
    {
        const vela_ed_module = b.createModule(.{
            .root_source_file = b.path("user/vela-ed/main.zig"),
            .target = vela_soft,
            .optimize = .ReleaseSafe,
            .strip = true,
            .code_model = .medium,
            .omit_frame_pointer = true,
            .red_zone = false,
            .stack_check = false,
            .stack_protector = false,
        });
        const exe = b.addExecutable(.{
            .name = "vela-ed",
            .root_module = vela_ed_module,
        });
        vela_ed_bin_path = exe.getEmittedBin();
        exe.setLinkerScript(b.path("user/user.ld"));
        exe.link_z_max_page_size = 4096;
        exe.link_function_sections = true;
        exe.link_data_sections = true;
        exe.link_gc_sections = true;
        exe.entry = .{ .symbol_name = "main" };
        build_user_step.dependOn(&b.addInstallArtifact(exe, .{
            .dest_dir = .{
                .override = .{ .custom = "user" },
            },
        }).step);
    }

    // vela-httpd (native Vela HTTP server; installed for scp deployment, not
    // packed into the default fs.img) ------------------------------------------
    {
        const vela_httpd_module = b.createModule(.{
            .root_source_file = b.path("user/vela-httpd.zig"),
            .target = vela_soft,
            .optimize = .ReleaseSafe,
            .strip = true,
            .code_model = .medium,
            .omit_frame_pointer = true,
            .red_zone = false,
            .stack_check = false,
            .stack_protector = false,
        });
        const exe = b.addExecutable(.{
            .name = "vela-httpd",
            .root_module = vela_httpd_module,
        });
        exe.setLinkerScript(b.path("user/user.ld"));
        exe.link_z_max_page_size = 4096;
        exe.link_function_sections = true;
        exe.link_data_sections = true;
        exe.link_gc_sections = true;
        exe.entry = .{ .symbol_name = "main" };
        const install_httpd = b.addInstallArtifact(exe, .{
            .dest_dir = .{
                .override = .{ .custom = "user" },
            },
        });
        build_user_step.dependOn(&install_httpd.step);
        const httpd_step = b.step("httpd", "Build the native Vela HTTP server");
        httpd_step.dependOn(&install_httpd.step);
    }

    // fs.img ------------------------------------------------------------------
    {
        const rm_image_cmd = b.addSystemCommand(&.{ "rm", "-f", "fs.img" });
        rm_image_cmd.setCwd(b.path("."));
        rm_image_step.dependOn(&rm_image_cmd.step);
    }
    var image_output: std.Build.LazyPath = undefined;
    {
        const create_image_cmd = b.addRunArtifact(mkfs_exe);
        create_image_cmd.setCwd(b.path("."));
        // Write the generated image into the build cache and expose it as a
        // proper generated LazyPath so the kernel can embed it (Duo builds).
        const generated_image = create_image_cmd.addOutputFileArg("fs.img");
        image_output = generated_image;
        create_image_cmd.addFileArg(b.path("misc/README"));
        for (user_bin_paths) |bin_path| {
            create_image_cmd.addFileArg(bin_path);
        }
        create_image_cmd.addFileArg(sshd_bin_path);
        create_image_cmd.addFileArg(vela_top_bin_path);
        create_image_cmd.addFileArg(vela_ed_bin_path);
        create_image_cmd.addFileArg(velac_bin_path);
        create_image_cmd.addFileArg(b.path("lang/examples/hello.vl"));
        create_image_cmd.addFileArg(b.path("lang/examples/fib.vl"));
        create_image_cmd.addFileArg(b.path("lang/examples/copy.vl"));
        create_image_cmd.addFileArg(b.path("lang/examples/langtest.vl"));
        create_image_cmd.step.dependOn(build_mkfs_step);

        // Also place fs.img in the project root for QEMU and manual tools.
        const copy_image_cmd = b.addSystemCommand(&[_][]const u8{"cp"});
        copy_image_cmd.setCwd(b.path("."));
        copy_image_cmd.addFileArg(generated_image);
        copy_image_cmd.addArg("fs.img");
        copy_image_cmd.step.dependOn(rm_image_step);
        copy_image_cmd.step.dependOn(&create_image_cmd.step);
        create_image_step.dependOn(&copy_image_cmd.step);
    }

    // initcode ----------------------------------------------------------------
    const initcode_module = b.createModule(.{
        .root_source_file = null,
        .target = rv64,
        .optimize = optimize,
    });
    const initcode_object = b.addObject(.{
        .name = "initcode",
        .root_module = initcode_module,
    });
    initcode_module.addAssemblyFile(b.path("user/initcode.S"));
    initcode_module.addIncludePath(b.path("."));
    initcode_object.link_z_max_page_size = 4096;
    initcode_object.entry = .{ .symbol_name = "start" };
    const initcode_bin = b.addObjCopy(
        initcode_object.getEmittedBin(),
        .{ .format = .binary },
    );
    gen_initcode_step.dependOn(&b.addInstallBinFile(
        initcode_bin.getOutput(),
        "user/initcode",
    ).step);

    // kernel ------------------------------------------------------------------
    const kernel_module = b.addModule("kernel", .{
        .root_source_file = b.path("kernel/start.zig"),
        .target = rv64,
        .optimize = optimize,
        .code_model = .medium,
        .omit_frame_pointer = false,
        .red_zone = false,
        .stack_check = false,
        .stack_protector = false,
    });
    if (duo) {
        // 64-byte RISC-V Linux Image header placeholder at the kernel base.
        kernel_module.addAssemblyFile(b.path("kernel/asm/image_header.S"));
    }
    if (s_mode) {
        kernel_module.addAssemblyFile(b.path("kernel/asm/entry_s.S"));
    } else {
        kernel_module.addAssemblyFile(b.path("kernel/asm/entry.S"));
    }
    kernel_module.addAssemblyFile(b.path("kernel/asm/trampoline.S"));
    kernel_module.addAssemblyFile(b.path("kernel/asm/kernelvec.S"));
    kernel_module.addAssemblyFile(b.path("kernel/asm/swtch.S"));
    kernel_module.addAnonymousImport("initcode", .{
        .root_source_file = initcode_bin.getOutput(),
    });

    // The Duo boards have no virtio disk: embed the freshly built fs.img.
    if (embed_ramdisk) {
        kernel_module.addAnonymousImport("ramdisk", .{
            .root_source_file = image_output,
        });
    }

    const kernel_build_options = b.addOptions();
    kernel_build_options.addOption([]const u8, "log_level", chosen_log_level);
    kernel_build_options.addOption([]const u8, "platform", platform);
    kernel_build_options.addOption([]const u8, "duo_usb_net", duo_usb_net);
    kernel_module.addOptions("build_options", kernel_build_options);

    var kernel_bin_path: std.Build.LazyPath = undefined;
    {
        const kernel = b.addExecutable(.{
            .name = "kernel",
            .root_module = kernel_module,
            .linkage = .static,
        });
        kernel_bin_path = kernel.getEmittedBin();
        kernel.setLinkerScript(kernel_ld_file);
        kernel.link_z_max_page_size = 4096;
        kernel.link_function_sections = true;
        kernel.link_data_sections = true;
        kernel.link_gc_sections = true;
        kernel.entry = .{ .symbol_name = "_entry" };

        const build_cmd = b.addInstallArtifact(
            kernel,
            .{
                .dest_dir = .{
                    .override = .{ .custom = "kernel" },
                },
            },
        );
        build_cmd.step.dependOn(gen_initcode_step);
        if (embed_ramdisk) {
            // fs.img must exist before the kernel embeds it.
            build_cmd.step.dependOn(create_image_step);
            build_kernel_step.dependOn(create_image_step);
        }
        build_kernel_step.dependOn(&build_cmd.step);

        if (!duo) {
            var qargs: std.ArrayList([]const u8) = .empty;
            defer qargs.deinit(b.allocator);
            const smp = if (s_mode) "1" else "3";
            const bios = if (s_mode) opensbi else "none";
            qargs.appendSlice(b.allocator, &.{
                qemu_exe,  "-machine",  "virt",    "-bios",                          bios,   "-kernel", "zig-out/kernel/kernel",
                "-m",      "128M",      "-cpu",    "rv64",                           "-smp", smp,       "-nographic",
                "-serial", "mon:stdio", "-global", "virtio-mmio.force-legacy=false",
            }) catch @panic("OOM");
            if (!embed_ramdisk) {
                qargs.appendSlice(b.allocator, &.{
                    "-drive",  "file=fs.img,if=none,format=raw,id=x0",
                    "-device", "virtio-blk-device,drive=x0,bus=virtio-mmio-bus.0",
                }) catch @panic("OOM");
            }
            const netdev = b.fmt("user,id=n0,hostfwd=tcp:127.0.0.1:{d}-:22", .{ssh_port});
            qargs.appendSlice(b.allocator, &.{
                "-netdev", netdev,
                "-device", "virtio-net-device,netdev=n0,bus=virtio-mmio-bus.1",
            }) catch @panic("OOM");

            const run_cmd = b.addSystemCommand(qargs.items);
            if (!keep_fsimg) run_cmd.step.dependOn(create_image_step);
            run_cmd.step.dependOn(build_kernel_step);
            run_kernel_step.dependOn(&run_cmd.step);

            var dargs: std.ArrayList([]const u8) = .empty;
            defer dargs.deinit(b.allocator);
            dargs.appendSlice(b.allocator, qargs.items) catch @panic("OOM");
            dargs.appendSlice(b.allocator, &.{ "-gdb", "tcp::3333", "-S" }) catch @panic("OOM");
            const debug_cmd = b.addSystemCommand(dargs.items);
            if (!keep_fsimg) debug_cmd.step.dependOn(create_image_step);
            debug_cmd.step.dependOn(build_kernel_step);
            debug_kernel_step.dependOn(&debug_cmd.step);

            dargs.appendSlice(b.allocator, &.{ "-D", "qemu_debug.log", "-d", "guest_errors,int,in_asm" }) catch @panic("OOM");
            const trace_cmd = b.addSystemCommand(dargs.items);
            if (!keep_fsimg) trace_cmd.step.dependOn(create_image_step);
            trace_cmd.step.dependOn(build_kernel_step);
            trace_kernel_step.dependOn(&trace_cmd.step);
        }
    }

    // Duo boot artifacts ------------------------------------------------------
    {
        if (duo) {
            const mkimg = b.addSystemCommand(&.{"python3"});
            mkimg.addFileArg(b.path("tools/mkimage_riscv.py"));
            mkimg.addArg("image");
            mkimg.addFileArg(kernel_bin_path);
            const image_file = mkimg.addOutputFileArg("Image");

            // Official Duo U-Boot flow: FIT image `boot.sd` loaded from the
            // FAT boot partition by `sdboot`/`bootm`.  The Duo 64M image carries
            // both the V1 SDK and V2 SDK configuration names/FDTs so one
            // boot.sd works with either stock firmware generation.
            const mkfit = b.addSystemCommand(&.{"python3"});
            mkfit.addFileArg(b.path("tools/mkimage_riscv.py"));
            mkfit.addArg("fit");
            mkfit.addFileArg(image_file);
            const fit_file = mkfit.addOutputFileArg("boot.sd");
            if (duo64) {
                mkfit.addArg("vela Milk-V Duo 64M FIT image");
                mkfit.addArg("--config");
                mkfit.addArg("config-cv1800b_milkv_duo_sd");
                mkfit.addFileArg(b.path("tools/duo64-v1.dtb"));
                mkfit.addArg("--config");
                mkfit.addArg("config-cv1800b_milkv_duo_musl_riscv64_sd");
                mkfit.addFileArg(b.path("tools/duo64-v2.dtb"));
            } else {
                mkfit.addArg("vela Milk-V Duo 256M FIT image");
                mkfit.addArg("--config");
                mkfit.addArg("config-sg2002_milkv_duo256m_musl_riscv64_sd");
                mkfit.addFileArg(b.path("tools/duo256m.dtb"));
            }
            // Stock Duo 64M V1 U-Boot has CONFIG_LZMA=y but GZIP disabled;
            // LZMA also matches the official images and works on V2.
            mkfit.addArg("--compression");
            mkfit.addArg("lzma");

            const mkimg_scr = b.addSystemCommand(&.{"python3"});
            mkimg_scr.addFileArg(b.path("tools/mkimage_riscv.py"));
            mkimg_scr.addArg("bootscr");
            mkimg_scr.addFileArg(b.path("tools/boot.cmd"));
            const scr_file = mkimg_scr.addOutputFileArg("boot.scr");

            const out_dir = if (duo64) "duo64" else "duo256";
            const install_image = b.addInstallFileWithDir(image_file, .{ .custom = out_dir }, "Image");
            const install_elf = b.addInstallFileWithDir(kernel_bin_path, .{ .custom = out_dir }, "kernel.elf");
            const install_fit = b.addInstallFileWithDir(fit_file, .{ .custom = out_dir }, "boot.sd");
            const mode_name = if (std.mem.eql(u8, duo_usb_net, "rndis")) "rndis" else "ncm";
            const install_fit_named = b.addInstallFileWithDir(fit_file, .{ .custom = out_dir }, b.fmt("boot-{s}.sd", .{mode_name}));
            const install_scr = b.addInstallFileWithDir(scr_file, .{ .custom = out_dir }, "boot.scr");

            const duo_step = b.step("duo-image", "Build Milk-V Duo (64M/256M) boot artifacts (boot.sd, Image, boot.scr, kernel.elf)");
            duo_step.dependOn(&install_image.step);
            duo_step.dependOn(&install_elf.step);
            duo_step.dependOn(&install_fit.step);
            duo_step.dependOn(&install_fit_named.step);
            duo_step.dependOn(&install_scr.step);
            duo_step.dependOn(build_kernel_step);
        } else {
            const warn_cmd = b.addSystemCommand(&.{
                "sh",                                                                          "-c",
                "echo 'duo-image requires -Dplatform=duo64 or -Dplatform=duo256' >&2; exit 1",
            });
            const banner_step = b.step("duo-image", "Build Milk-V Duo boot artifacts (requires -Dplatform=duo64 or -Dplatform=duo256)");
            banner_step.dependOn(&warn_cmd.step);
        }
    }

    // native SSH protocol test server (host side, uses libc) ----------------
    {
        const sshlib_host = b.createModule(.{
            .root_source_file = b.path("user/sshlib.zig"),
            .target = native,
            .optimize = .Debug,
        });
        const host_test_mod = b.createModule(.{
            .root_source_file = b.path("tools/ssh_host_test.zig"),
            .target = native,
            .optimize = .Debug,
            .link_libc = true,
        });
        host_test_mod.addImport("sshlib", sshlib_host);
        host_test_mod.addCSourceFile(.{
            .file = b.path("tools/host_sys.c"),
            .flags = &[_][]const u8{"-Wall"},
        });
        const ssh_host_test = b.addExecutable(.{
            .name = "ssh-host-test",
            .root_module = host_test_mod,
        });
        const host_test_step = b.step("ssh-host-test", "Build the native SSH protocol test server");
        const install_host_test = b.addInstallArtifact(ssh_host_test, .{});
        host_test_step.dependOn(&install_host_test.step);
    }

    // zls build-on-save
    {
        const exe_check = b.addExecutable(.{
            .name = "kernel",
            .root_module = kernel_module,
            .linkage = .static,
        });
        exe_check.setLinkerScript(kernel_ld_file);
        exe_check.link_z_max_page_size = 4096;
        exe_check.link_function_sections = true;
        exe_check.link_data_sections = true;
        exe_check.link_gc_sections = true;
        exe_check.entry = .{ .symbol_name = "_entry" };

        if (embed_ramdisk) exe_check.step.dependOn(create_image_step);
        // some error are lazy, has to run install step so zls can give us feedback
        b.installArtifact(exe_check);

        check.dependOn(&exe_check.step);
    }
}
