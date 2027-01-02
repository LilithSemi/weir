const std = @import("std");
const phantom = @import("phantom");
const release_date = @import("src/release_date.zig");
const tree_facts = @import("tools/tree_facts.zig");

const DEFAULT_RAM_BASE: u64 = 0x80000000;

/// Resolve a `-D<name>=0x...` address option, or a default.
fn optAddr(b: *std.Build, name: []const u8, desc: []const u8, default: u64) u64 {
    if (b.option([]const u8, name, desc)) |s| {
        return std.fmt.parseInt(u64, s, 0) catch std.debug.panic("invalid -D{s}: {s}", .{ name, s });
    }
    return default;
}

fn genLd(
    b: *std.Build,
    ld_gen: *std.Build.Step.Compile,
    dtb_path: ?std.Build.LazyPath,
    kind: []const u8,
    region: ?u64,
) std.Build.LazyPath {
    const run = b.addRunArtifact(ld_gen);
    if (dtb_path) |lp| run.addFileArg(lp) else run.addArg("");
    run.addArg(kind);
    const out = run.addOutputFileArg("weir.ld");
    if (region) |r| run.addArg(b.fmt("0x{x}", .{r}));
    return out;
}

/// The soc module for the tree `dtb`, and the options module that holds its `has_dtb`.
fn socModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    conduit_mod: *std.Build.Module,
    dtb: ?std.Build.LazyPath,
) struct { soc: *std.Build.Module, opts: *std.Build.Module } {
    const soc_mod = b.createModule(.{
        .root_source_file = b.path("src/soc.zig"),
        .target = target,
        .optimize = optimize,
        .code_model = .medium,
    });
    soc_mod.addImport("conduit", conduit_mod);

    // One options module carrying `has_dtb`, shared by the soc module (as
    // `build_options`) and the FSBL (as `fsbl_options`). It is the same flag, so
    // sharing the module avoids two identical-content option files colliding when
    // the FSBL graph pulls in soc.
    const soc_opts = b.addOptions();
    soc_opts.addOption(bool, "has_dtb", dtb != null);
    const soc_opts_mod = soc_opts.createModule();
    soc_mod.addImport("build_options", soc_opts_mod);
    if (dtb) |p| soc_mod.addAnonymousImport("soc_dtb", .{ .root_source_file = p });
    return .{ .soc = soc_mod, .opts = soc_opts_mod };
}

/// The values that the FSBL and main Weir share for the Albion enclave.
fn albionModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    conduit_mod: *std.Build.Module,
) *std.Build.Module {
    const albion_mod = b.createModule(.{
        .root_source_file = b.path("src/albion.zig"),
        .target = target,
        .optimize = optimize,
        .code_model = .medium,
    });
    albion_mod.addImport("conduit", conduit_mod);
    return albion_mod;
}

/// Builds the FSBL for the tree `dtb`, with the soc module of that tree.
fn fsblBin(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    ld_gen: *std.Build.Step.Compile,
    conduit_mod: *std.Build.Module,
    soc_mod: *std.Build.Module,
    dtb: ?std.Build.LazyPath,
) std.Build.LazyPath {
    const fmod = b.createModule(.{
        .root_source_file = b.path("src/fsbl/start.zig"),
        .target = target,
        .optimize = optimize,
        .code_model = .medium,
    });
    fmod.addImport("soc", soc_mod); // SoC addresses, comptime from the DT
    fmod.addImport("conduit", conduit_mod);
    fmod.addImport("albion", albionModule(b, target, optimize, conduit_mod));
    // Share the TPM2 command layer (which pulls in the TIS transport) and the
    // handoff record so the FSBL can measure main Weir into the TPM.
    const fsbl_tpm2_mod = b.createModule(.{
        .root_source_file = b.path("src/tpm/tpm2.zig"),
        .target = target,
        .optimize = optimize,
        .code_model = .medium,
    });
    fmod.addImport("tpm2", fsbl_tpm2_mod);
    const fsbl_handoff_mod = b.createModule(.{
        .root_source_file = b.path("src/boot_handoff.zig"),
        .target = target,
        .optimize = optimize,
        .code_model = .medium,
    });
    fmod.addImport("boot_handoff", fsbl_handoff_mod);
    fmod.addImport("rcp_device", b.createModule(.{
        .root_source_file = b.path("src/rcp/ctrl_proto.zig"),
        .target = target,
        .optimize = optimize,
        .code_model = .medium,
    }));

    const fexe = b.addExecutable(.{ .name = "weir-fsbl", .root_module = fmod });
    fexe.entry = .{ .symbol_name = "_start" };
    fexe.setLinkerScript(genLd(b, ld_gen, dtb, "fsbl", null));

    const fbin = fexe.addObjCopy(.{ .format = .binary });
    return fbin.getOutput();
}

/// Facts from the -Ddtb tree. The plain build has no tree: it keeps its FSBL
/// and conduit's default resource cap.
fn treeFacts(b: *std.Build, dtb: ?std.Build.LazyPath) tree_facts.Facts {
    const lp = dtb orelse return .{ .has_fsbl = true, .resource_cap = 8 };
    const path = switch (lp) {
        .cwd_relative => |p| p,
        else => std.process.fatal("-Ddtb must be a plain path", .{}),
    };
    const blob = std.Io.Dir.cwd().readFileAlloc(b.graph.io, path, b.allocator, .limited(16 << 20)) catch |err|
        std.process.fatal("cannot read {s}: {t}", .{ path, err });
    return tree_facts.scan(blob) catch std.process.fatal("bad device tree {s}", .{path});
}

const AppBuild = struct {
    elf2efi: *std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
    uefi: *std.Build.Module,
    start: *std.Build.Module,
    load_option: *std.Build.Module,

    /// Builds the app at `root` and gives its PE file.
    fn efi(app: AppBuild, b: *std.Build, name: []const u8, root: std.Build.LazyPath) std.Build.LazyPath {
        return app.efiWith(b, name, root, &.{});
    }

    /// As `efi`, with more imports for the app.
    fn efiWith(
        app: AppBuild,
        b: *std.Build,
        name: []const u8,
        root: std.Build.LazyPath,
        extra: []const std.Build.Module.Import,
    ) std.Build.LazyPath {
        const mod = b.createModule(.{
            .root_source_file = root,
            .target = app.target,
            .optimize = .ReleaseSmall,
            .imports = &.{
                .{ .name = "uefi", .module = app.uefi },
                .{ .name = "start", .module = app.start },
                .{ .name = "load_option", .module = app.load_option },
            },
        });
        for (extra) |import| mod.addImport(import.name, import.module);
        const exe = b.addExecutable(.{ .name = name, .root_module = mod });
        exe.pie = true;
        exe.entry = .{ .symbol_name = "EfiMain" };
        const convert = b.addRunArtifact(app.elf2efi);
        convert.addFileArg(exe.getEmittedBin());
        return convert.addOutputFileArg(b.fmt("{s}.efi", .{name}));
    }
};

const TestFlags = struct {
    /// The firmware also tests guarded MMIO at boot.
    guard_selftest: bool = false,
    /// Capsules go to a test region of the CFI variable bank.
    capsule_test_region: bool = false,
    /// The board file of the test firmware, in place of the one of the build.
    board_info: ?std.Build.LazyPath = null,
    /// The tree of the test firmware, in place of the one of the build.
    tree: ?struct {
        soc: *std.Build.Module,
        dtb: std.Build.LazyPath,
        options: *std.Build.Step.Options,
    } = null,
    /// The build options of the test firmware, in place of the ones of the build.
    options: ?*std.Build.Step.Options = null,
};

/// Builds the firmware of `mod` with `apps` as its apps volume.
fn testFirmware(
    b: *std.Build,
    mod: *std.Build.Module,
    ld: std.Build.LazyPath,
    name: []const u8,
    apps: std.Build.LazyPath,
    flags: TestFlags,
) *std.Build.Step.ObjCopy {
    const test_mod = b.createModule(.{
        .root_source_file = mod.root_source_file,
        .target = mod.resolved_target,
        .optimize = mod.optimize,
        .code_model = .medium,
    });
    var imports = mod.import_table.iterator();
    while (imports.next()) |entry| {
        const key = entry.key_ptr.*;
        const replaced = std.mem.eql(u8, key, "weir_apps") or
            (flags.guard_selftest and std.mem.eql(u8, key, "pci_options")) or
            (flags.capsule_test_region and std.mem.eql(u8, key, "capsule_options")) or
            (flags.board_info != null and std.mem.eql(u8, key, "board_info")) or
            (flags.options != null and std.mem.eql(u8, key, "build_options")) or
            (flags.tree != null and (std.mem.eql(u8, key, "soc") or
                std.mem.eql(u8, key, "weir_dtb") or std.mem.eql(u8, key, "build_options")));
        if (!replaced) test_mod.addImport(key, entry.value_ptr.*);
    }
    if (flags.tree) |tree| {
        test_mod.addImport("soc", tree.soc);
        test_mod.addAnonymousImport("weir_dtb", .{ .root_source_file = tree.dtb });
        test_mod.addOptions("build_options", tree.options);
    }
    if (flags.tree == null) if (flags.options) |o| test_mod.addOptions("build_options", o);
    test_mod.addAnonymousImport("weir_apps", .{ .root_source_file = apps });
    if (flags.board_info) |p| test_mod.addAnonymousImport("board_info", .{ .root_source_file = p });
    if (flags.guard_selftest) {
        const pci_options = b.addOptions();
        pci_options.addOption(bool, "guard_selftest", true);
        test_mod.addOptions("pci_options", pci_options);
    }
    if (flags.capsule_test_region) {
        const capsule_options = b.addOptions();
        capsule_options.addOption(bool, "test_region", true);
        test_mod.addOptions("capsule_options", capsule_options);
    }
    const exe = b.addExecutable(.{ .name = name, .root_module = test_mod });
    exe.entry = .{ .symbol_name = "_start" };
    exe.setLinkerScript(ld);
    return exe.addObjCopy(.{ .format = .binary });
}

/// A 32 MiB file of 0xff bytes for the second pflash unit of QEMU virt, where
/// the variable store is. It runs again on each test run, so each run starts
/// with an empty store.
fn blankFlash(b: *std.Build, name: []const u8) std.Build.LazyPath {
    const make = b.addSystemCommand(&.{ "sh", "-c", "head -c 33554432 /dev/zero | tr '\\000' '\\377' > \"$0\"" });
    make.has_side_effects = true;
    return make.addOutputFileArg(b.fmt("{s}.flash", .{name}));
}

/// An ESP image that holds only `\EFI\BOOT\Image`, built from the test kernel
/// at `root`. The kernel links at the base of the page pool of QEMU virt.
fn imageOnlyEsp(b: *std.Build, target: std.Build.ResolvedTarget, name: []const u8, root: []const u8) std.Build.LazyPath {
    const kernel = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(root),
            .target = target,
            .optimize = .ReleaseSmall,
            .code_model = .medium,
            .imports = &.{.{
                .name = "dtree",
                .module = b.dependency("dtree", .{ .target = target, .optimize = .ReleaseSmall }).module("dtree"),
            }},
        }),
    });
    kernel.entry = .{ .symbol_name = "_start" };
    kernel.setLinkerScript(b.path("test/qemu/image_kernel.ld"));
    const disk = b.addSystemCommand(&.{
        "sh",
        "-c",
        "rm -f \"$0\" && truncate -s 4M \"$0\" && printf 'label: gpt\\nstart=2048, type=uefi\\n' | sfdisk -q \"$0\" && " ++
            "mformat -i \"$0@@1M\" -T 6110 -h 1 -s 32 -v IMAGEESP :: && mmd -i \"$0@@1M\" ::/EFI ::/EFI/BOOT && " ++
            "mcopy -i \"$0@@1M\" \"$1\" ::/EFI/BOOT/Image",
    });
    const img = disk.addOutputFileArg(b.fmt("{s}_esp.img", .{name}));
    disk.addFileArg(kernel.addObjCopy(.{ .format = .binary }).getOutput());
    return img;
}

/// What the `mirage-test` step needs to build images and tests.
const MirageCtx = struct {
    b: *std.Build,
    /// The paths the harness reads, as `mirage_paths`.
    paths: *std.Build.Step.Options,
    step: *std.Build.Step,
    harness: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    ld_gen: *std.Build.Step.Compile,
    conduit_mod: *std.Build.Module,
    mod: *std.Build.Module,
    tree_options: *std.Build.Step.Options,
    packer: *std.Build.Step.Compile,
};

/// Builds the FSBL and the packed firmware of the tree `tree`, and gives the
/// harness `<name>_tree`, `<name>_fsbl` and `<name>_firmware`.
fn mirageImage(
    b: *std.Build,
    ctx: MirageCtx,
    name: []const u8,
    tree: std.Build.LazyPath,
    apps: std.Build.LazyPath,
    flags: TestFlags,
) void {
    const soc = socModule(b, ctx.target, ctx.optimize, ctx.conduit_mod, tree);
    var tree_flags = flags;
    tree_flags.tree = .{ .soc = soc.soc, .dtb = tree, .options = flags.options orelse ctx.tree_options };
    const ld = genLd(b, ctx.ld_gen, tree, "main", null);
    const firmware = testFirmware(b, ctx.mod, ld, b.fmt("weir-mirage-{s}", .{name}), apps, tree_flags);
    const pack = b.addRunArtifact(ctx.packer);
    pack.addFileArg(firmware.getOutput());
    const packed_bin = pack.addOutputFileArg(b.fmt("weir-mirage-{s}-packed.bin", .{name}));
    pack.addFileArg(tree);
    const fsbl = fsblBin(b, ctx.target, ctx.optimize, ctx.ld_gen, ctx.conduit_mod, soc.soc, tree);
    ctx.paths.addOptionPath(b.fmt("{s}_tree", .{name}), tree);
    ctx.paths.addOptionPath(b.fmt("{s}_fsbl", .{name}), fsbl);
    ctx.paths.addOptionPath(b.fmt("{s}_firmware", .{name}), packed_bin);
}

/// Gives the harness `<name>_disk`, a card image.
fn mirageDisk(ctx: MirageCtx, name: []const u8, image: std.Build.LazyPath) void {
    ctx.paths.addOptionPath(ctx.b.fmt("{s}_disk", .{name}), image);
}

/// Runs the tests of `test/mirage/<root>.zig` in the step.
fn mirageTests(b: *std.Build, ctx: MirageCtx, root: []const u8) void {
    const tests = b.addTest(.{
        .name = b.fmt("mirage-{s}", .{root}),
        .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("test/mirage/{s}.zig", .{root})),
            .target = b.graph.host,
            .optimize = ctx.optimize,
            .imports = &.{.{ .name = "harness", .module = ctx.harness }},
        }),
    });
    ctx.step.dependOn(&b.addRunArtifact(tests).step);
}

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});

    const version_text = b.option(
        []const u8,
        "version",
        "What this build calls itself, as a semantic version. Defaults to build.zig.zon.",
    ) orelse @import("build.zig.zon").version;

    const weir_version = std.SemanticVersion.parse(version_text) catch @panic("Version in build.zig.zon should parse");

    // RISC-V firmware: freestanding, M-mode capable, soft-float (no F/D so we
    // never have to manage the FPU before handing off). medany code model (set
    // per-module below) is required because we link at 0x80000000.
    //
    // We accept only `-Dcpu` (the nixpkgs zig build hook passes -Dcpu=baseline),
    // never `-Dtarget`: the triple is always riscv64 freestanding. The cpu string
    // is parsed by the same stdlib path standardTargetOptions uses, against our
    // fixed triple, then the firmware's required features are pinned on top.
    const mcpu = b.option([]const u8, "cpu", "Target CPU features to add or subtract");
    var target_query = std.Build.parseTargetQuery(.{
        .arch_os_abi = "riscv64-freestanding-none",
        .cpu_features = mcpu,
    }) catch |err| switch (err) {
        // parseTargetQuery already printed the available CPUs/features to stderr.
        error.ParseFailed => std.process.exit(1),
    };
    target_query.cpu_features_add.addFeatureSet(std.Target.riscv.featureSet(&.{ .m, .a, .c }));
    target_query.cpu_features_sub.addFeatureSet(std.Target.riscv.featureSet(&.{ .d, .f }));
    const target = b.resolveTargetQuery(target_query);

    // Let the platform's ACPI/DT description be supplied at build time so Weir
    // can use a provided AML/DTB instead of generating tables purely.
    const aml_path = b.option(std.Build.LazyPath, "aml", "Path to an ACPI DSDT AML blob to embed as the firmware-provided DSDT");
    const dtb_path = b.option(std.Build.LazyPath, "dtb", "Device tree to embed: SoC params (read at comptime) + runtime override");
    const facts = treeFacts(b, dtb_path);

    // Host-side device-tree reader, shared by every build-time tool that reads
    // the SoC tree (the linker-script generator and the flash-image assembler).
    const dtree_host = b.dependency("dtree", .{
        .target = b.graph.host,
        .optimize = .ReleaseFast,
    }).module("dtree");

    // The DT base parser both host tools share, so the FSBL link offsets and the
    // offsets the flash image places the FSBL/firmware at read from one source.
    const fdt_bases_mod = b.createModule(.{
        .root_source_file = b.path("tools/fdt_bases.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseFast,
        .imports = &.{
            .{ .name = "dtree", .module = dtree_host },
        },
    });

    const ld_gen = b.addExecutable(.{
        .name = "fdt2ld",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/fdt2ld.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseFast,
            .imports = &.{
                .{ .name = "dtree", .module = dtree_host },
                .{ .name = "fdt_bases", .module = fdt_bases_mod },
                // The firmware's own memory layout, for the image size check.
                .{ .name = "layout", .module = b.createModule(.{
                    .root_source_file = b.path("src/layout.zig"),
                    .target = b.graph.host,
                    .optimize = .ReleaseFast,
                }) },
            },
        }),
    });

    // An external S-mode payload (ELF) Weir loads and jumps to directly.
    const payload_path = b.option(std.Build.LazyPath, "payload", "Path to an S-mode ELF payload to embed and load");
    const has_payload = payload_path != null;

    // A real PE32+ EFI application (e.g. Limine's BOOTRISCV64.EFI) to embed and
    // load through the PE/COFF loader instead of the ELF path.
    const pe_app_path = b.option(std.Build.LazyPath, "pe-app", "Path to a real PE32+ EFI application to embed and load via the PE/COFF loader");

    // Read the EFI application off a disk at boot instead of from an
    // embedded blob.
    const disk_boot = b.option(bool, "disk-boot", "Load the boot PE as a bare image at sector 0 of any device-tree disk, instead of an embedded blob") orelse (payload_path == null);

    // Full boot manager: find an ESP, mount FAT, honour BootOrder/Boot#### (or
    // the \EFI\BOOT\BOOTRISCV64.EFI fallback), and boot the referenced EFI app.
    const boot_manager = b.option(bool, "boot-manager", "Boot via the ESP boot manager (GPT + FAT + BootOrder)") orelse disk_boot;

    const var_selftest = b.option(bool, "var-selftest", "Test the EFI variable store at each boot") orelse false;
    const rt_selftest = b.option(bool, "rt-selftest", "Run the runtime variable self-test: it writes and keeps two variables in the store and ends the boot when a store exists") orelse false;
    const serial_update = b.option(bool, "serial-update", "Offer a serial update mode before the boot manager, to write block devices over the UART") orelse false;
    const rcp = b.option(bool, "rcp", "Run the RCP server when the host sets the mode request on the river,ctrl-proto device") orelse false;
    const netboot_first = b.option(bool, "netboot-first", "Try the netboot before the block devices of the board. Used only when the device tree has an espressif,esp-at node") orelse false;

    // An initramfs to hand the Linux kernel via the LoadFile2 protocol, so it
    // reaches a real userspace instead of panicking for lack of a root fs.
    const initrd_path = b.option(std.Build.LazyPath, "initrd", "Path to an initramfs (cpio.gz) to embed and serve via LoadFile2");

    // Board identity for the SMBIOS tables. Harbor writes this file next to the
    // device tree. Without it Weir uses its defaults and the device tree model.
    const board_info_path = b.option(std.Build.LazyPath, "board-info", "Board identity (zon) for the SMBIOS tables");
    var date_buf: [10]u8 = undefined;
    const bios_date = b.option(
        []const u8,
        "bios-date",
        "SMBIOS BIOS release date, as MM/DD/YYYY. Defaults to the date in the version, else today.",
    ) orelse b.dupe(release_date.fromVersion(version_text, &date_buf) orelse today: {
        const seconds = std.Io.Clock.real.now(b.graph.io).toSeconds();
        break :today release_date.fromEpochDay(@intCast(@divTrunc(seconds, std.time.s_per_day)), &date_buf);
    });
    const boot_splash = b.option(std.Build.LazyPath, "boot-splash", "BMP image drawn at the center of each display at boot") orelse b.path("assets/boot-splash.bmp");

    const app_names = b.option([]const []const u8, "apps", "In-tree apps to embed") orelse &[_][]const u8{ "shell", "bootmgr" };
    // A firmware with hwtest in -Dapps has the hwtest protocol.
    const hwtest = for (app_names) |name| {
        if (std.mem.eql(u8, name, "hwtest")) break true;
    } else false;
    const app_files = b.option([]const std.Build.LazyPath, "app-files", "Prebuilt .efi files to embed as EFI\\apps\\<basename>") orelse &.{};
    const startup_nsh = b.option(std.Build.LazyPath, "startup-nsh", "File to embed as startup.nsh");

    // The packer for the WAPP volume that the firmware embeds.
    const appfs_pack = b.addExecutable(.{
        .name = "appfs_pack",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/appfs_pack.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseFast,
            .imports = &.{.{
                .name = "format",
                .module = b.createModule(.{
                    .root_source_file = b.path("src/apps/format.zig"),
                    .target = b.graph.host,
                }),
            }},
        }),
    });
    const pack_apps = b.addRunArtifact(appfs_pack);
    const apps_image = pack_apps.addOutputFileArg("weir-apps.img");
    var app_count: usize = 0;
    // Zig cannot link a riscv64 PE. The apps link as a static PIE in ELF form,
    // and elf2efi writes the PE.
    // The apps take the -Dcpu features as given. A cpu with no f and d gives
    // soft float apps.
    var app_query = std.Build.parseTargetQuery(.{
        .arch_os_abi = "riscv64-uefi",
        .cpu_features = mcpu,
    }) catch |err| switch (err) {
        error.ParseFailed => std.process.exit(1),
    };
    app_query.ofmt = .elf;
    const app_target = b.resolveTargetQuery(app_query);
    const uefi_dep = b.dependency("uefi", .{
        .target = app_target,
        .optimize = .ReleaseSmall,
    });
    const app_build: AppBuild = .{
        .elf2efi = uefi_dep.artifact("elf2efi"),
        .target = app_target,
        .uefi = uefi_dep.module("uefi"),
        .start = b.createModule(.{
            .root_source_file = b.path("apps/common/start.zig"),
            .target = app_target,
            .optimize = .ReleaseSmall,
        }),
        .load_option = b.createModule(.{
            .root_source_file = b.path("src/boot/load_option.zig"),
            .target = app_target,
            .optimize = .ReleaseSmall,
        }),
    };
    // Weir Setup draws with Phantom, which gives the app its own uefi import.
    const phantom_dep = b.dependency("phantom", .{ .target = app_target, .optimize = .ReleaseSmall });
    const fwsetup_efi = phantom.addUefiApp(b, phantom_dep, .{
        .id = "fwsetup",
        .name = .{ .default = "Weir Setup" },
        .summary = .{ .default = "Weir firmware setup" },
        .description = .{ .default = "System facts, boot options and timeout of the Weir firmware." },
        .categories = &.{.utility},
        .developer = "Lilith Semiconductor",
        .license = "Apache-2.0",
        .target = app_target,
        .optimize = .ReleaseSmall,
        .uefi_entry = .{ .own_main = b.path("apps/fwsetup/main.zig") },
        .imports = &.{
            .{ .name = "load_option", .module = app_build.load_option },
            .{ .name = "devpath", .module = b.createModule(.{
                .root_source_file = b.path("apps/common/devpath.zig"),
                .target = app_target,
                .optimize = .ReleaseSmall,
            }) },
        },
    }).efi;
    // hwtest always builds, so a card can carry it as its removable path.
    const hwtest_efi = app_build.efiWith(b, "hwtest", b.path("apps/hwtest/main.zig"), &.{
        .{ .name = "hwtest_abi", .module = b.createModule(.{
            .root_source_file = b.path("src/hwtest/abi.zig"),
            .target = app_target,
            .optimize = .ReleaseSmall,
        }) },
        .{ .name = "fdt", .module = b.createModule(.{
            .root_source_file = b.path("apps/fwsetup/fdt.zig"),
            .target = app_target,
            .optimize = .ReleaseSmall,
        }) },
    });
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(hwtest_efi, .{ .custom = "apps" }, "hwtest.efi").step);
    {
        for (app_names) |name| {
            if (name.len == 0) continue;
            const efi_name = b.fmt("{s}.efi", .{name});
            const efi = if (std.mem.eql(u8, name, "fwsetup"))
                fwsetup_efi
            else if (std.mem.eql(u8, name, "hwtest"))
                hwtest_efi
            else
                app_build.efi(b, name, b.path(b.fmt("apps/{s}/main.zig", .{name})));
            pack_apps.addArg(b.fmt("EFI\\apps\\{s}", .{efi_name}));
            pack_apps.addFileArg(efi);
            if (!std.mem.eql(u8, name, "hwtest")) {
                const install_app = b.addInstallFileWithDir(efi, .{ .custom = "apps" }, efi_name);
                b.getInstallStep().dependOn(&install_app.step);
            }
            app_count += 1;
        }
        for (app_files) |file| {
            pack_apps.addArg(b.fmt("EFI\\apps\\{s}", .{std.fs.path.basename(file.getDisplayName())}));
            pack_apps.addFileArg(file);
            app_count += 1;
        }
        if (startup_nsh) |file| {
            pack_apps.addArg("startup.nsh");
            pack_apps.addFileArg(file);
            app_count += 1;
        }
    }

    // The options of a firmware with its own tree differ only in `has_dtb`.
    // The hwtest test firmware adds the protocol, an apps volume and, with a
    // tree, RCP.
    const options = b.addOptions();
    const tree_options = b.addOptions();
    const hwtest_options = b.addOptions();
    const hwtest_tree_options = b.addOptions();
    const option_sets = [_]struct { opts: *std.Build.Step.Options, has_dtb: bool, hwtest: bool, rcp: bool }{
        .{ .opts = options, .has_dtb = dtb_path != null, .hwtest = hwtest, .rcp = rcp },
        .{ .opts = tree_options, .has_dtb = true, .hwtest = hwtest, .rcp = rcp },
        .{ .opts = hwtest_options, .has_dtb = dtb_path != null, .hwtest = true, .rcp = rcp },
        .{ .opts = hwtest_tree_options, .has_dtb = true, .hwtest = true, .rcp = true },
    };
    for (option_sets) |set| {
        const opts = set.opts;
        opts.addOption(bool, "has_aml", aml_path != null);
        opts.addOption(bool, "has_dtb", set.has_dtb);
        opts.addOption(bool, "has_payload", has_payload);
        opts.addOption(bool, "has_pe_app", pe_app_path != null);
        opts.addOption(bool, "disk_boot", disk_boot);
        opts.addOption(bool, "boot_manager", boot_manager);
        opts.addOption(bool, "has_initrd", initrd_path != null);
        opts.addOption(std.SemanticVersion, "version", weir_version);
        opts.addOption([]const u8, "bios_date", bios_date);
        opts.addOption(bool, "var_selftest", var_selftest);
        opts.addOption(bool, "rt_selftest", rt_selftest);
        opts.addOption(bool, "serial_update", serial_update);
        opts.addOption(bool, "netboot_first", netboot_first);
        opts.addOption(bool, "rcp", set.rcp);
        opts.addOption(bool, "has_apps", app_count > 0 or set.hwtest != hwtest);
        opts.addOption(bool, "hwtest", set.hwtest);
    }

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .code_model = .medium,
    });
    mod.addOptions("build_options", options);
    const pci_options = b.addOptions();
    pci_options.addOption(bool, "guard_selftest", false);
    mod.addOptions("pci_options", pci_options);
    const capsule_options = b.addOptions();
    capsule_options.addOption(bool, "test_region", false);
    mod.addOptions("capsule_options", capsule_options);

    const conduit_dep = b.dependency("conduit", .{
        .target = target,
        .optimize = optimize,
        .@"resource-cap" = facts.resource_cap,
    });
    const conduit_mod = conduit_dep.module("conduit");

    const soc = socModule(b, target, optimize, conduit_mod, dtb_path);
    const soc_mod = soc.soc;
    const soc_opts_mod = soc.opts;
    const albion_mod = albionModule(b, target, optimize, conduit_mod);

    mod.addImport("soc", soc_mod);
    mod.addImport("conduit", conduit_mod);
    mod.addImport("albion", albion_mod);
    const tenstorrent_dep = b.dependency("tenstorrent", .{
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("tenstorrent-mailbox", tenstorrent_dep.module("tenstorrent-mailbox"));
    if (dtb_path) |p| mod.addAnonymousImport("weir_dtb", .{ .root_source_file = p });
    if (aml_path) |p| mod.addAnonymousImport("weir_aml", .{ .root_source_file = p });
    // cwd_relative so an absolute path (e.g. a Nix store EFI binary) also works.
    if (pe_app_path) |p| mod.addAnonymousImport("weir_pe_app", .{ .root_source_file = p });
    if (initrd_path) |p| mod.addAnonymousImport("weir_initrd", .{ .root_source_file = p });
    mod.addAnonymousImport("board_info", .{ .root_source_file = board_info_path orelse b.path("src/board_default.zon") });
    mod.addAnonymousImport("boot_splash", .{ .root_source_file = boot_splash });
    if (app_count > 0) mod.addAnonymousImport("weir_apps", .{ .root_source_file = apps_image });

    if (payload_path) |lp| {
        mod.addAnonymousImport("weir_payload", .{ .root_source_file = lp });
    }

    const exe = b.addExecutable(.{
        .name = "weir-firmware",
        .root_module = mod,
    });
    exe.entry = .{ .symbol_name = "_start" };
    const main_ld = genLd(b, ld_gen, dtb_path, if (rt_selftest) "main-rt-selftest" else "main", null);
    exe.setLinkerScript(main_ld);

    // The linked ELF (for debugging and inspection).
    const install_elf = b.addInstallBinFile(exe.getEmittedBin(), "weir-firmware.elf");
    b.getInstallStep().dependOn(&install_elf.step);

    // The OS calls the EFI runtime region with only that region mapped. This
    // check fails the build when its code reaches outside the region.
    const rt_checker = b.addExecutable(.{
        .name = "rtcheck",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/rtcheck.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const rt_check = b.addRunArtifact(rt_checker);
    rt_check.addFileArg(exe.getEmittedBin());

    // Flat image for `-bios`.
    const bin = exe.addObjCopy(.{ .format = .binary });
    bin.step.dependOn(&rt_check.step);
    const install_bin = b.addInstallBinFile(bin.getOutput(), "weir-firmware.bin");
    b.getInstallStep().dependOn(&install_bin.step);

    // Packed image with the WEIR header the FSBL reads, ready to flash to the
    // `river-firmware` partition.
    const packer = b.addExecutable(.{
        .name = "pack-fw",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/pack-fw.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseFast,
            .imports = &.{
                .{ .name = "dtree", .module = dtree_host },
                .{ .name = "fdt_bases", .module = fdt_bases_mod },
            },
        }),
    });
    const pack = b.addRunArtifact(packer);
    pack.addFileArg(bin.getOutput());
    const packed_bin = pack.addOutputFileArg("weir-firmware-packed.bin");
    if (dtb_path) |lp| pack.addFileArg(lp) else pack.addArg("");
    const install_packed = b.addInstallBinFile(packed_bin, "weir-firmware-packed.bin");
    b.getInstallStep().dependOn(&install_packed.step);

    // The ESRT version packs major, minor and patch in one u32.
    if (weir_version.minor > 0xff or weir_version.patch > 0xff or weir_version.major > 0xffff)
        @panic("the version does not fit the ESRT version: minor and patch are at most 255");
    const esrt_version: u32 = @intCast(weir_version.major << 16 | weir_version.minor << 8 | weir_version.patch);

    // The UEFI capsule of the packed image.
    const capsule_format_mod = b.createModule(.{
        .root_source_file = b.path("src/capsule/format.zig"),
        .target = b.graph.host,
    });
    const mkcapsule = b.addExecutable(.{
        .name = "mkcapsule",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/mkcapsule.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "format", .module = capsule_format_mod }},
        }),
    });
    const make_capsule = b.addRunArtifact(mkcapsule);
    make_capsule.addFileArg(packed_bin);
    const capsule_file = make_capsule.addOutputFileArg("weir-firmware.cap");
    make_capsule.addArg(b.fmt("{d}", .{esrt_version}));
    const install_capsule = b.addInstallBinFile(capsule_file, "weir-firmware.cap");
    b.getInstallStep().dependOn(&install_capsule.step);
    b.step("capsule", "Build the UEFI capsule").dependOn(&install_capsule.step);

    // `zig build test` runs the unit tests of the platform-independent parts.
    // They build for the host, so only modules with no hardware or SoC imports
    // belong here. The files in `pure_tests` are such modules: they lay out
    // table bytes and nothing else, so their tests pin the tables an OS reads.
    const test_step = b.step("test", "Run the unit tests");
    test_step.dependOn(&appfs_pack.step);

    // Firmware with no Albion tree has none of the report code.
    if (dtb_path == null) {
        const lacks = b.addExecutable(.{
            .name = "lacks",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/lacks.zig"),
                .target = b.graph.host,
                .optimize = .ReleaseSafe,
            }),
        });
        const no_reports = b.addRunArtifact(lacks);
        no_reports.addFileArg(bin.getOutput());
        no_reports.addArg("reports not usable");
        no_reports.addArg(" events, locked");
        test_step.dependOn(&no_reports.step);
    }
    const mkcapsule_test_mod = b.createModule(.{
        .root_source_file = b.path("tools/mkcapsule.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .imports = &.{.{ .name = "format", .module = capsule_format_mod }},
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mkcapsule_test_mod })).step);
    const tree_facts_test_mod = b.createModule(.{
        .root_source_file = b.path("tools/tree_facts.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = tree_facts_test_mod })).step);
    // The firmware conduit is riscv64, so host tests that need conduit get a
    // host build of it.
    const conduit_host = b.dependency("conduit", .{
        .target = b.graph.host,
        .optimize = optimize,
        .@"resource-cap" = facts.resource_cap,
    }).module("conduit");
    const pure_tests = [_][]const u8{
        "apps/bootmgr/menu.zig",
        "apps/common/devpath.zig",
        "apps/fwsetup/disks.zig",
        "apps/fwsetup/fdt.zig",
        "apps/fwsetup/model.zig",
        "apps/fwsetup/smbios.zig",
        "apps/fwsetup/text.zig",
        "apps/hwtest/config.zig",
        "apps/hwtest/dma.zig",
        "apps/hwtest/memtest.zig",
        "apps/hwtest/report.zig",
        "apps/hwtest/sd.zig",
        "apps/shell/env.zig",
        "apps/shell/line.zig",
        "apps/shell/parse.zig",
        "apps/shell/path.zig",
        "apps/shell/text.zig",
        "src/acpi/aml.zig",
        "src/acpi/madt.zig",
        "src/acpi/tables.zig",
        "src/albion.zig",
        "src/apps/format.zig",
        "src/arch/riscv/page_walk.zig",
        "src/block/chunks.zig",
        "src/boot/extlinux.zig",
        "src/boot_handoff.zig",
        "src/boot/key_option.zig",
        "src/release_date.zig",
        "src/boot/linux_image.zig",
        "src/boot/load_option.zig",
        "src/boot/order.zig",
        "src/capsule/format.zig",
        "src/capsule/write.zig",
        "src/rcp/proto.zig",
        "src/sbi/cppc.zig",
        "src/uefi/keys.zig",
        "src/display/bmp.zig",
        "src/display/gop.zig",
        "src/display/harbor.zig",
        "src/display/splash.zig",
        "src/flash/cfi.zig",
        "src/flash/spi_nor.zig",
        "src/fsbl/ddr3_status.zig",
        "src/fsbl/ddr3_window.zig",
        "src/fsbl/spd_info.zig",
        "src/hwtest/hwtest.zig",
        "src/hwtest/record.zig",
        "src/layout.zig",
        "src/loader/reloc.zig",
        "src/measure/event.zig",
        "src/measure/gate.zig",
        "src/measure/log.zig",
        "src/measure/map.zig",
        "src/net/core.zig",
        "src/net/esp_at_test.zig",
        "src/net/line.zig",
        "src/pci/scan.zig",
        "src/smbios/jedec.zig",
        "src/smbios/structs.zig",
        "src/smbios/table.zig",
        "src/uefi/devpath.zig",
        "src/uefi/framebuffer_place.zig",
        "src/uefi/handledb.zig",
        "src/uefi/images.zig",
        "src/uefi/page_alloc.zig",
        "src/uefi/timer.zig",
        "src/uswid/blob.zig",
        "src/uswid/cbor.zig",
        "src/var/efi.zig",
        "src/var/log.zig",
        "src/var/rt_abi.zig",
    };
    for (pure_tests) |path| {
        const t = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(path),
                .target = b.graph.host,
                .optimize = optimize,
            }),
        });
        // The Albion values take the manifest size from conduit.
        if (std.mem.eql(u8, path, "src/albion.zig") or std.mem.eql(u8, path, "src/block/chunks.zig") or std.mem.eql(u8, path, "src/measure/gate.zig")) {
            t.root_module.addImport("conduit", conduit_host);
        }
        // The uSWID test compares its magic with the one in the capsule module.
        if (std.mem.eql(u8, path, "src/uswid/blob.zig")) {
            t.root_module.addAnonymousImport("capsule_format", .{ .root_source_file = b.path("src/capsule/format.zig") });
        }
        // The board file is outside src, so table.zig gets it as a named import.
        if (std.mem.eql(u8, path, "src/smbios/table.zig")) {
            t.root_module.addAnonymousImport("kc705_board", .{ .root_source_file = b.path("test/boards/kc705.board.zon") });
        }
        // The hwtest app gets the record and the protocol types from src.
        if (std.mem.startsWith(u8, path, "apps/hwtest/")) {
            t.root_module.addAnonymousImport("hwtest_abi", .{ .root_source_file = b.path("src/hwtest/abi.zig") });
        }
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // src/soc.zig resolves every SoC parameter at comptime from the embedded
    // device tree. Built for the host against the same tree and the same
    // conduit, its tests exercise the exact comptime path the firmware uses, so
    // a tree that stops declaring something fails `zig build test` and not a
    // board.

    const fat_test_mod = b.createModule(.{
        .root_source_file = b.path("src/fat_read_region_test.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    fat_test_mod.addImport("conduit", conduit_host);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = fat_test_mod })).step);
    const fat_delete_test_mod = b.createModule(.{
        .root_source_file = b.path("src/fat_delete_test.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    fat_delete_test_mod.addImport("conduit", conduit_host);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = fat_delete_test_mod })).step);
    const authenticode_test_mod = b.createModule(.{
        .root_source_file = b.path("test/pe/authenticode_test.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    authenticode_test_mod.addAnonymousImport("authenticode", .{ .root_source_file = b.path("src/measure/authenticode.zig") });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = authenticode_test_mod })).step);
    const update_test_mod = b.createModule(.{
        .root_source_file = b.path("src/update/serial.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    update_test_mod.addImport("conduit", conduit_host);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = update_test_mod })).step);
    const ramdisk_test_mod = b.createModule(.{
        .root_source_file = b.path("src/block/ramdisk.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    ramdisk_test_mod.addImport("conduit", conduit_host);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = ramdisk_test_mod })).step);
    const gpt_test_mod = b.createModule(.{
        .root_source_file = b.path("src/block/gpt.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    gpt_test_mod.addImport("conduit", conduit_host);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = gpt_test_mod })).step);
    const sd_trace_test_mod = b.createModule(.{
        .root_source_file = b.path("src/drivers/sd_trace.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = sd_trace_test_mod })).step);
    const appvol_test_mod = b.createModule(.{
        .root_source_file = b.path("src/appvol_test.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = appvol_test_mod })).step);
    const simplefs_test_mod = b.createModule(.{
        .root_source_file = b.path("src/simplefs_test.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    simplefs_test_mod.addImport("conduit", conduit_host);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = simplefs_test_mod })).step);
    const copy_mem_test_mod = b.createModule(.{
        .root_source_file = b.path("src/uefi/copy_mem.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = copy_mem_test_mod })).step);
    // src/soc.zig resolves every SoC parameter at comptime from the embedded
    // device tree. Built for the host against the same tree and the same
    // conduit, its tests exercise the exact comptime path the firmware uses, so
    // a tree that stops declaring something fails `zig build test` and not a
    // board.
    const soc_test_mod = b.createModule(.{
        .root_source_file = b.path("src/soc.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    soc_test_mod.addImport("conduit", conduit_host);
    soc_test_mod.addImport("build_options", soc_opts_mod);
    if (dtb_path) |p| soc_test_mod.addAnonymousImport("soc_dtb", .{ .root_source_file = p });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = soc_test_mod })).step);

    const dt_reg_test_mod = b.createModule(.{
        .root_source_file = b.path("src/dt_reg.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    dt_reg_test_mod.addImport("conduit", conduit_host);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = dt_reg_test_mod })).step);

    // tools/fdt_bases.zig, tested with trees from dtree.Builder.
    const fdt_bases_test_mod = b.createModule(.{
        .root_source_file = b.path("tools/fdt_bases.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .imports = &.{.{ .name = "dtree", .module = dtree_host }},
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = fdt_bases_test_mod })).step);

    // The mailbox rules, on a mailbox in plain memory.
    const mailbox_box_test_mod = b.createModule(.{
        .root_source_file = b.path("src/mailbox/box.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    mailbox_box_test_mod.addImport("tenstorrent-mailbox", b.dependency("tenstorrent", .{
        .target = b.graph.host,
        .optimize = optimize,
    }).module("tenstorrent-mailbox"));
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mailbox_box_test_mod })).step);

    // src/aia_dt.zig reads the AIA nodes from a tree and builds its test trees with dtree.Builder.
    const aia_dt_test_mod = b.createModule(.{
        .root_source_file = b.path("src/aia_dt.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    aia_dt_test_mod.addImport("conduit", conduit_host);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = aia_dt_test_mod })).step);

    // src/boot/fdt_edit.zig builds its test trees with dtree.Builder.
    const fdt_edit_test_mod = b.createModule(.{
        .root_source_file = b.path("src/boot/fdt_edit.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    fdt_edit_test_mod.addImport("conduit", conduit_host);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = fdt_edit_test_mod })).step);

    // src/flash_dt.zig reads the flash ports and partitions from a tree. Its
    // tests build their trees with dtree.Builder, so no fixture file exists.
    const flash_dt_test_mod = b.createModule(.{
        .root_source_file = b.path("src/flash_dt.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    flash_dt_test_mod.addImport("conduit", conduit_host);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = flash_dt_test_mod })).step);

    // src/fsbl/ddr.zig, tested on the host with no board tree.
    const ddr_test_mod = b.createModule(.{
        .root_source_file = b.path("src/fsbl/ddr.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    ddr_test_mod.addImport("soc", soc_test_mod);
    ddr_test_mod.addImport("conduit", conduit_host);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = ddr_test_mod })).step);

    // The RCP handlers, tested on the host with a fake transport.
    const rcp_test_mod = b.createModule(.{
        .root_source_file = b.path("src/rcp/server.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    rcp_test_mod.addImport("conduit", conduit_host);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = rcp_test_mod })).step);
    const qemu_console_test_mod = b.createModule(.{
        .root_source_file = b.path("tools/qemu_console.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = qemu_console_test_mod })).step);

    // `zig build qemu` boots the firmware under QEMU's virt machine.
    const run = b.addSystemCommand(&.{
        "qemu-system-riscv64",
        "-machine",
        "virt",
        "-smp",
        "1",
        "-m",
        "2G",
        "-nographic",
        // Weir's virtio driver speaks the modern (non-legacy) interface only.
        "-global",
        "virtio-mmio.force-legacy=false",
        "-bios",
    });
    run.addFileArg(bin.getOutput());
    run.addPassthruArgs();
    const qemu_step = b.step("qemu", "Boot Weir under qemu-system-riscv64 -machine virt");
    qemu_step.dependOn(&run.step);

    // `zig build qemu-test` runs every test/qemu/*.script against the default
    // build on QEMU's console. It is not part of `zig build test`.
    const qemu_console = b.addExecutable(.{
        .name = "qemu_console",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/qemu_console.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const qemu_test_step = b.step("qemu-test", "Run the console scripts in test/qemu under QEMU");

    // Some scripts run on a test firmware. It is the default build with its
    // own apps volume.
    const argtest_efi = app_build.efi(b, "argtest", b.path("apps/argtest/main.zig"));

    // return.script: a test shell that starts argtest.
    const return_pack = b.addRunArtifact(appfs_pack);
    const return_apps = return_pack.addOutputFileArg("weir-return-apps.img");
    return_pack.addArg("EFI\\apps\\shell.efi");
    return_pack.addFileArg(app_build.efi(b, "return_shell", b.path("test/qemu/return_shell.zig")));
    return_pack.addArg("EFI\\apps\\argtest.efi");
    return_pack.addFileArg(argtest_efi);
    const return_bin = testFirmware(b, mod, main_ld, "weir-return-test", return_apps, .{});

    // apps.script, services.script and zurl.script: the Weir Shell, argtest and
    // a startup.nsh.
    // ZURL_EFI names a zurl.efi to add. Without it zurl.script does not run.
    const test_shell_efi = app_build.efi(b, "shell", b.path("apps/shell/main.zig"));
    const apps_pack = b.addRunArtifact(appfs_pack);
    const apps_apps = apps_pack.addOutputFileArg("weir-apps-test.img");
    apps_pack.addArg("EFI\\apps\\shell.efi");
    apps_pack.addFileArg(test_shell_efi);
    apps_pack.addArg("EFI\\apps\\argtest.efi");
    apps_pack.addFileArg(argtest_efi);
    apps_pack.addArg("startup.nsh");
    apps_pack.addFileArg(b.path("test/qemu/startup.nsh"));
    const zurl_efi = b.graph.environ_map.get("ZURL_EFI");
    if (zurl_efi) |p| {
        apps_pack.addArg("EFI\\apps\\zurl.efi");
        apps_pack.addFileArg(.{ .cwd_relative = p });
    }
    const apps_bin = testFirmware(b, mod, main_ld, "weir-apps-test", apps_apps, .{});

    // gpu.script: the Weir Shell and goptest on a virtio-gpu.
    const gpu_pack = b.addRunArtifact(appfs_pack);
    const gpu_apps = gpu_pack.addOutputFileArg("weir-gpu-test.img");
    gpu_pack.addArg("EFI\\apps\\shell.efi");
    gpu_pack.addFileArg(test_shell_efi);
    gpu_pack.addArg("EFI\\apps\\goptest.efi");
    gpu_pack.addFileArg(app_build.efi(b, "goptest", b.path("apps/goptest/main.zig")));
    const gpu_bin = testFirmware(b, mod, main_ld, "weir-gpu-test", gpu_apps, .{});
    // pci_guard.script: the gpu test apps, and the guard selftest in M-mode and S-mode.
    const pci_bin = testFirmware(b, mod, main_ld, "weir-pci-test", gpu_apps, .{ .guard_selftest = true });
    // cppc.script: the KC705 test board file, which gives a CPU clock.
    const cppc_bin = testFirmware(b, mod, main_ld, "weir-cppc-test", gpu_apps, .{ .board_info = b.path("test/boards/kc705.board.zon") });

    // disk.script and gpt.script: a FAT disk with no partition table, and a
    // GPT disk with a FAT ESP that holds argtest. mtools and sfdisk make them.
    // Weir finds a virtio disk only through a device tree, such as the one
    // that `qemu-system-riscv64 -machine virt,dumpdtb=` writes.
    const disk_tools = for ([_][]const u8{ "mformat", "mcopy", "mmd", "sfdisk", "truncate" }) |tool| {
        if (b.findProgram(.{ .names = &.{tool} }) == null) break false;
    } else true;
    const fat_disk = b.addSystemCommand(&.{ "sh", "-c", "mformat -C -f 1440 -v WEIRDISK -i \"$0\" :: && mcopy -i \"$0\" \"$1\" ::/HELLO.TXT" });
    const fat_img = fat_disk.addOutputFileArg("fat.img");
    fat_disk.addFileArg(b.path("test/qemu/hello.txt"));
    const gpt_disk = b.addSystemCommand(&.{
        "sh",
        "-c",
        "rm -f \"$0\" && truncate -s 4M \"$0\" && printf 'label: gpt\\nstart=2048, type=uefi, uuid=11223344-5566-7788-99aa-bbccddeeff00\\n' | sfdisk -q \"$0\" && " ++
            "mformat -i \"$0@@1M\" -T 6110 -h 1 -s 32 -v GPTESP :: && mcopy -i \"$0@@1M\" \"$1\" ::/HELLO.TXT && " ++
            "mcopy -i \"$0@@1M\" \"$2\" ::/ARGTEST.EFI",
    });
    const gpt_img = gpt_disk.addOutputFileArg("gpt.img");
    gpt_disk.addFileArg(b.path("test/qemu/hello.txt"));
    gpt_disk.addFileArg(argtest_efi);
    // pcidisk.script: a GPT disk whose ESP boots argtest from the removable path.
    const pci_esp_disk = b.addSystemCommand(&.{
        "sh",
        "-c",
        "rm -f \"$0\" && truncate -s 4M \"$0\" && printf 'label: gpt\\nstart=2048, type=uefi\\n' | sfdisk -q \"$0\" && " ++
            "mformat -i \"$0@@1M\" -T 6110 -h 1 -s 32 -v PCIESP :: && mmd -i \"$0@@1M\" ::/EFI ::/EFI/BOOT && " ++
            "mcopy -i \"$0@@1M\" \"$1\" ::/EFI/BOOT/BOOTRISCV64.EFI",
    });
    const pci_esp_img = pci_esp_disk.addOutputFileArg("pci_esp.img");
    pci_esp_disk.addFileArg(argtest_efi);
    // image.script and image_efi.script: a test kernel in the Linux riscv
    // Image format on an ESP, alone and with BOOTRISCV64.EFI.
    const image_kernel = b.addExecutable(.{
        .name = "image_kernel",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/qemu/image_kernel.zig"),
            .target = target,
            .optimize = .ReleaseSmall,
            .code_model = .medium,
            .imports = &.{.{
                .name = "dtree",
                .module = b.dependency("dtree", .{ .target = target, .optimize = .ReleaseSmall }).module("dtree"),
            }},
        }),
    });
    image_kernel.entry = .{ .symbol_name = "_start" };
    image_kernel.setLinkerScript(b.path("test/qemu/image_kernel.ld"));
    const image_bin = image_kernel.addObjCopy(.{ .format = .binary }).getOutput();
    const image_esp_disk = b.addSystemCommand(&.{
        "sh",
        "-c",
        "rm -f \"$0\" && truncate -s 4M \"$0\" && printf 'label: gpt\\nstart=2048, type=uefi\\n' | sfdisk -q \"$0\" && " ++
            "mformat -i \"$0@@1M\" -T 6110 -h 1 -s 32 -v IMAGEESP :: && mmd -i \"$0@@1M\" ::/EFI ::/EFI/BOOT && " ++
            "mcopy -i \"$0@@1M\" \"$1\" ::/EFI/BOOT/Image && mcopy -i \"$0@@1M\" \"$2\" ::/EFI/BOOT/initrd && " ++
            "mcopy -i \"$0@@1M\" \"$3\" ::/EFI/BOOT/cmdline",
    });
    const image_esp_img = image_esp_disk.addOutputFileArg("image_esp.img");
    image_esp_disk.addFileArg(image_bin);
    image_esp_disk.addFileArg(b.path("test/qemu/image_initrd.txt"));
    image_esp_disk.addFileArg(b.path("test/qemu/image_cmdline.txt"));
    const image_efi_disk = b.addSystemCommand(&.{
        "sh",
        "-c",
        "rm -f \"$0\" && truncate -s 4M \"$0\" && printf 'label: gpt\\nstart=2048, type=uefi\\n' | sfdisk -q \"$0\" && " ++
            "mformat -i \"$0@@1M\" -T 6110 -h 1 -s 32 -v IMAGEEFI :: && mmd -i \"$0@@1M\" ::/EFI ::/EFI/BOOT && " ++
            "mcopy -i \"$0@@1M\" \"$1\" ::/EFI/BOOT/BOOTRISCV64.EFI && mcopy -i \"$0@@1M\" \"$2\" ::/EFI/BOOT/Image",
    });
    const image_efi_img = image_efi_disk.addOutputFileArg("image_efi.img");
    image_efi_disk.addFileArg(argtest_efi);
    image_efi_disk.addFileArg(image_bin);
    // smp.script, fault.script, aia.script and cppc.script: test kernels alone on an ESP.
    const smp_esp_img = imageOnlyEsp(b, target, "smp_kernel", "test/qemu/smp_kernel.zig");
    const fault_esp_img = imageOnlyEsp(b, target, "fault_kernel", "test/qemu/fault_kernel.zig");
    const aia_esp_img = imageOnlyEsp(b, target, "aia_kernel", "test/qemu/aia_kernel.zig");
    const cppc_esp_img = imageOnlyEsp(b, target, "cppc_kernel", "test/qemu/cppc_kernel.zig");
    // acpi_aia.script: the ACPI reader alone on an ESP, as the default boot file.
    const acpi_aia_disk = b.addSystemCommand(&.{
        "sh",
        "-c",
        "rm -f \"$0\" && truncate -s 4M \"$0\" && printf 'label: gpt\\nstart=2048, type=uefi\\n' | sfdisk -q \"$0\" && " ++
            "mformat -i \"$0@@1M\" -T 6110 -h 1 -s 32 -v ACPIAIA :: && mmd -i \"$0@@1M\" ::/EFI ::/EFI/BOOT && " ++
            "mcopy -i \"$0@@1M\" \"$1\" ::/EFI/BOOT/BOOTRISCV64.EFI",
    });
    const acpi_aia_img = acpi_aia_disk.addOutputFileArg("acpi_aia.img");
    acpi_aia_disk.addFileArg(app_build.efi(b, "acpi_aia", b.path("test/qemu/acpi_aia.zig")));
    // hwtest.script: hwtest.efi as the removable path of a GPT disk, with a
    // \hwtest.zon that has the hash of LBA 1 to 33 and free space at the end
    // for the scratch writes. The hwtest firmware has the protocol.
    const hwtest_pack = b.addRunArtifact(appfs_pack);
    const hwtest_apps = hwtest_pack.addOutputFileArg("weir-hwtest-test.img");
    hwtest_pack.addArg("EFI\\apps\\hwtest.efi");
    hwtest_pack.addFileArg(hwtest_efi);
    const hwtest_bin = testFirmware(b, mod, main_ld, "weir-hwtest-test", hwtest_apps, .{ .options = hwtest_options });
    const hwtest_disk = b.addSystemCommand(&.{
        "sh",
        "-c",
        "rm -f \"$0\" && truncate -s 8M \"$0\" && printf 'label: gpt\\nstart=2048, size=4096, type=uefi\\n' | sfdisk -q \"$0\" && " ++
            "mformat -i \"$0@@1M\" -T 4096 -h 1 -s 32 -v HWTEST :: && mmd -i \"$0@@1M\" ::/EFI ::/EFI/BOOT && " ++
            "mcopy -i \"$0@@1M\" \"$1\" ::/EFI/BOOT/BOOTRISCV64.EFI && " ++
            "sum=$(dd if=\"$0\" bs=512 skip=1 count=33 status=none | sha256sum | cut -c1-64) && " ++
            "sed \"s/@SHA256@/$sum/\" \"$2\" > \"$0.zon\" && mcopy -i \"$0@@1M\" \"$0.zon\" ::/hwtest.zon && rm -f \"$0.zon\"",
    });
    const hwtest_img = hwtest_disk.addOutputFileArg("hwtest.img");
    hwtest_disk.addFileArg(hwtest_efi);
    hwtest_disk.addFileArg(b.path("test/qemu/hwtest.zon"));
    // pe_reloc.script: argtest with a bad relocation block size as the default boot file.
    const pe_corrupt = b.addExecutable(.{
        .name = "pe_corrupt_reloc",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/pe_corrupt_reloc.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const pe_corrupt_run = b.addRunArtifact(pe_corrupt);
    pe_corrupt_run.addFileArg(argtest_efi);
    const pe_bad_efi = pe_corrupt_run.addOutputFileArg("bad.efi");
    const pe_reloc_disk = b.addSystemCommand(&.{
        "sh",
        "-c",
        "rm -f \"$0\" && truncate -s 4M \"$0\" && printf 'label: gpt\\nstart=2048, type=uefi\\n' | sfdisk -q \"$0\" && " ++
            "mformat -i \"$0@@1M\" -T 6110 -h 1 -s 32 -v PERELOC :: && mmd -i \"$0@@1M\" ::/EFI ::/EFI/BOOT && " ++
            "mcopy -i \"$0@@1M\" \"$1\" ::/EFI/BOOT/BOOTRISCV64.EFI",
    });
    const pe_reloc_img = pe_reloc_disk.addOutputFileArg("pe_reloc.img");
    pe_reloc_disk.addFileArg(pe_bad_efi);
    const disk_scripts = [_]struct { name: []const u8, image: std.Build.LazyPath }{
        .{ .name = "pe_reloc.script", .image = pe_reloc_img },
        .{ .name = "disk.script", .image = fat_img },
        .{ .name = "gpt.script", .image = gpt_img },
        .{ .name = "image.script", .image = image_esp_img },
        .{ .name = "image_efi.script", .image = image_efi_img },
        .{ .name = "smp.script", .image = smp_esp_img },
        .{ .name = "fault.script", .image = fault_esp_img },
        .{ .name = "aia.script", .image = aia_esp_img },
        .{ .name = "acpi_aia.script", .image = acpi_aia_img },
        .{ .name = "cppc.script", .image = cppc_esp_img },
        .{ .name = "hwtest.script", .image = hwtest_img },
    };

    // The variable scripts: a test firmware with the Weir Shell and vartest, a
    // blank flash for the store, and the GPT disk. The disk is read only, so
    // the scripts can share it. capsule_disk.script writes its own disk.
    const vars_pack = b.addRunArtifact(appfs_pack);
    const vars_apps = vars_pack.addOutputFileArg("weir-vars-test.img");
    vars_pack.addArg("EFI\\apps\\shell.efi");
    vars_pack.addFileArg(test_shell_efi);
    vars_pack.addArg("EFI\\apps\\vartest.efi");
    vars_pack.addFileArg(app_build.efi(b, "vartest", b.path("apps/vartest/main.zig")));
    vars_pack.addArg("EFI\\apps\\bootmgr.efi");
    vars_pack.addFileArg(app_build.efi(b, "bootmgr", b.path("apps/bootmgr/main.zig")));
    // capsuletest holds the capsule of the main firmware, which has the same tag-id.
    const capsule_src = b.addWriteFiles();
    _ = capsule_src.addCopyFile(capsule_file, "weir-firmware.cap");
    const capsule_mod = b.createModule(.{
        .root_source_file = capsule_src.add("capsule.zig", "pub const bytes = @embedFile(\"weir-firmware.cap\");\n"),
    });
    vars_pack.addArg("EFI\\apps\\capsuletest.efi");
    vars_pack.addFileArg(app_build.efiWith(b, "capsuletest", b.path("apps/capsuletest/main.zig"), &.{
        .{ .name = "capsule", .module = capsule_mod },
    }));
    const vars_bin = testFirmware(b, mod, main_ld, "weir-vars-test", vars_apps, .{ .capsule_test_region = true });
    // capsule_disk.script: an ESP with a capsule that Weir deletes, so each run makes it again.
    // NOTES.TXT is not a capsule and sorts before WEIR.CAP, so the good result is the last.
    const capsule_esp_disk = b.addSystemCommand(&.{
        "sh",
        "-c",
        "rm -f \"$0\" && truncate -s 8M \"$0\" && printf 'label: gpt\\nstart=2048, type=uefi\\n' | sfdisk -q \"$0\" && " ++
            "mformat -i \"$0@@1M\" -T 14302 -h 1 -s 32 -v CAPESP :: && mmd -i \"$0@@1M\" ::/EFI ::/EFI/UpdateCapsule && " ++
            "mcopy -i \"$0@@1M\" \"$1\" ::/EFI/UpdateCapsule/weir.cap && mcopy -i \"$0@@1M\" \"$2\" ::/EFI/UpdateCapsule/notes.txt",
    });
    capsule_esp_disk.has_side_effects = true;
    const capsule_esp_img = capsule_esp_disk.addOutputFileArg("capsule_esp.img");
    capsule_esp_disk.addFileArg(capsule_file);
    // Longer than a capsule header, so the check stops at the GUID.
    capsule_esp_disk.addFileArg(b.addWriteFiles().add("notes.txt", "This text file is not a capsule. Weir deletes it.\n"));
    // fwsetup.script: the variable store with the Weir Shell, vartest, argtest
    // and the setup app.
    const setup_pack = b.addRunArtifact(appfs_pack);
    const setup_apps = setup_pack.addOutputFileArg("weir-setup-test.img");
    setup_pack.addArg("EFI\\apps\\argtest.efi");
    setup_pack.addFileArg(argtest_efi);
    setup_pack.addArg("EFI\\apps\\fwsetup.efi");
    setup_pack.addFileArg(fwsetup_efi);
    setup_pack.addArg("EFI\\apps\\shell.efi");
    setup_pack.addFileArg(test_shell_efi);
    setup_pack.addArg("EFI\\apps\\vartest.efi");
    setup_pack.addFileArg(app_build.efi(b, "vartest", b.path("apps/vartest/main.zig")));
    const setup_bin = testFirmware(b, mod, main_ld, "weir-setup-test", setup_apps, .{});
    const var_scripts = [_][]const u8{ "vartest.script", "os_indications.script", "boot_options.script", "app_entries.script", "hotkey.script", "timeout.script", "bootmgr.script", "fwsetup.script", "fwsetup_gpu.script", "capsule.script", "capsule_disk.script" };
    // A tree with an APLIC runs the AIA scripts and no other script.
    const aia_tree = if (dtb_path) |p| switch (p) {
        .cwd_relative => |path| blk: {
            const bytes = std.Io.Dir.cwd().readFileAlloc(b.graph.io, path, b.allocator, .limited(16 << 20)) catch |err|
                std.debug.panic("cannot read {s}: {t}", .{ path, err });
            break :blk std.mem.indexOf(u8, bytes, "riscv,aplic") != null;
        },
        else => false,
    } else false;
    const aia_scripts = [_][]const u8{ "aia.script", "acpi_aia.script" };

    {
        var script_dir = b.root.root_dir.handle.openDir(b.graph.io, "test/qemu", .{ .iterate = true }) catch |err|
            std.debug.panic("cannot open test/qemu: {t}", .{err});
        defer script_dir.close(b.graph.io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = script_dir.iterate();
        while (it.next(b.graph.io) catch |err| std.debug.panic("cannot list test/qemu: {t}", .{err})) |entry| {
            if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".script"))
                names.append(b.allocator, b.dupe(entry.name)) catch @panic("OOM");
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lessThan(_: void, a: []const u8, c: []const u8) bool {
                return std.mem.lessThan(u8, a, c);
            }
        }.lessThan);
        for (names.items) |name| {
            const is_aia = for (aia_scripts) |s| {
                if (std.mem.eql(u8, name, s)) break true;
            } else false;
            if (is_aia != aia_tree) continue;
            const uses_vars = for (var_scripts) |s| {
                if (std.mem.eql(u8, name, s)) break true;
            } else false;
            if (uses_vars and !(disk_tools and dtb_path != null)) {
                continue;
            }
            const firmware = if (std.mem.eql(u8, name, "fwsetup.script") or std.mem.eql(u8, name, "fwsetup_gpu.script"))
                setup_bin
            else if (std.mem.eql(u8, name, "hwtest.script"))
                hwtest_bin
            else if (std.mem.eql(u8, name, "cppc.script"))
                cppc_bin
            else if (uses_vars)
                vars_bin
            else if (std.mem.eql(u8, name, "gpu.script") or std.mem.eql(u8, name, "pcigpu.script"))
                gpu_bin
            else if (std.mem.eql(u8, name, "pci_guard.script"))
                pci_bin
            else if (std.mem.eql(u8, name, "return.script"))
                return_bin
            else if (std.mem.eql(u8, name, "apps.script") or std.mem.eql(u8, name, "zurl.script") or std.mem.eql(u8, name, "services.script"))
                apps_bin
            else
                bin;
            if (std.mem.eql(u8, name, "zurl.script") and zurl_efi == null) {
                continue;
            }
            const disk: ?std.Build.LazyPath = for (disk_scripts) |d| {
                if (std.mem.eql(u8, name, d.name)) break d.image;
            } else null;
            if (disk != null and !(disk_tools and dtb_path != null)) {
                continue;
            }
            const pci_disk_script = for ([_][]const u8{ "pci.script", "pci_guard.script", "pcidisk.script", "pcimixed.script" }) |s| {
                if (std.mem.eql(u8, name, s)) break true;
            } else false;
            if (pci_disk_script and !(disk_tools and dtb_path != null)) {
                continue;
            }
            // reset.script needs the poweroff device of the QEMU virt tree,
            // gpu.script needs its virtio-mmio slots, and pcigpu.script its PCI host.
            if ((std.mem.eql(u8, name, "reset.script") or std.mem.eql(u8, name, "gpu.script") or std.mem.eql(u8, name, "pcigpu.script")) and dtb_path == null) {
                continue;
            }
            // These scripts boot the Weir Shell. The test firmware also takes
            // has_apps from this build.
            const needs_apps = uses_vars or for ([_][]const u8{ "apps.script", "boot.script", "disk.script", "esc.script", "gpt.script", "gpu.script", "other_key.script", "pe_reloc.script", "pci_guard.script", "pcigpu.script", "pcimixed.script", "reset.script", "return.script", "services.script", "shell.script", "sys.script", "zurl.script" }) |s| {
                if (std.mem.eql(u8, name, s)) break true;
            } else false;
            if (needs_apps and app_count == 0) {
                continue;
            }
            const run_script = b.addRunArtifact(qemu_console);
            run_script.has_side_effects = true;
            run_script.addArg("qemu-system-riscv64");
            run_script.addFileArg(firmware.getOutput());
            run_script.addFileArg(b.path(b.fmt("test/qemu/{s}", .{name})));
            if (disk) |img| {
                run_script.addArg("-drive");
                run_script.addPrefixedFileArg("format=raw,if=none,id=disk,file=", img);
                run_script.addArgs(&.{ "-device", "virtio-blk-device,drive=disk" });
            }
            if (std.mem.eql(u8, name, "gpu.script") or std.mem.eql(u8, name, "image.script") or std.mem.eql(u8, name, "fwsetup_gpu.script")) run_script.addArgs(&.{ "-device", "virtio-gpu-device" });
            if (std.mem.eql(u8, name, "pcigpu.script")) run_script.addArgs(&.{ "-device", "virtio-gpu-pci" });
            if (std.mem.eql(u8, name, "smp.script")) run_script.addArgs(&.{ "-smp", "2" });
            if (std.mem.eql(u8, name, "aia.script")) run_script.addArgs(&.{ "-machine", "virt,aia=aplic-imsic", "-cpu", "rv64,smaia=true,ssaia=true,smstateen=true" });
            if (std.mem.eql(u8, name, "acpi_aia.script")) run_script.addArgs(&.{ "-machine", "virt,aia=aplic-imsic,acpi=off", "-cpu", "rv64,smaia=true,ssaia=true,smstateen=true", "-smp", "2" });
            if (std.mem.eql(u8, name, "pci.script") or std.mem.eql(u8, name, "pci_guard.script")) {
                run_script.addArg("-drive");
                run_script.addPrefixedFileArg("format=raw,if=none,id=pcidisk,readonly=on,file=", fat_img);
                run_script.addArgs(&.{ "-device", "virtio-blk-pci,drive=pcidisk,disable-legacy=on", "-device", "virtio-gpu-pci" });
            }
            if (std.mem.eql(u8, name, "pcidisk.script")) {
                run_script.addArg("-drive");
                run_script.addPrefixedFileArg("format=raw,if=none,id=pcidisk,readonly=on,file=", pci_esp_img);
                run_script.addArgs(&.{ "-device", "virtio-blk-pci,drive=pcidisk,disable-legacy=on" });
            }
            if (std.mem.eql(u8, name, "pcimixed.script")) {
                run_script.addArg("-drive");
                run_script.addPrefixedFileArg("format=raw,if=none,id=disk,readonly=on,file=", fat_img);
                run_script.addArgs(&.{ "-device", "virtio-blk-device,drive=disk" });
                run_script.addArg("-drive");
                run_script.addPrefixedFileArg("format=raw,if=none,id=pcidisk,readonly=on,file=", gpt_img);
                run_script.addArgs(&.{ "-device", "virtio-blk-pci,drive=pcidisk,disable-legacy=off" });
            }
            if (uses_vars) {
                run_script.addArg("-drive");
                run_script.addPrefixedFileArg("if=pflash,unit=1,format=raw,file=", blankFlash(b, name));
                run_script.addArg("-drive");
                if (std.mem.eql(u8, name, "capsule_disk.script")) {
                    run_script.addPrefixedFileArg("format=raw,if=none,id=disk,file=", capsule_esp_img);
                } else {
                    run_script.addPrefixedFileArg("format=raw,if=none,id=disk,readonly=on,file=", gpt_img);
                }
                run_script.addArgs(&.{ "-device", "virtio-blk-device,drive=disk" });
            }
            qemu_test_step.dependOn(&run_script.step);
        }
    }

    // `zig build mirage-test` boots Weir in process on Mirage's River machine.
    // With no dtc it does nothing.
    const mirage_step = b.step("mirage-test", "Boot Weir on Mirage's River machine and run the console tests");
    mirage: {
        const dtc = b.findProgram(.{ .names = &.{"dtc"} }) orelse break :mirage;
        const mirage_dep = b.dependency("mirage", .{
            .target = b.graph.host,
            .optimize = .ReleaseFast,
        });
        const machine_mod = mirage_dep.module("mirage-machine");
        const paths = b.addOptions();
        const ctx: MirageCtx = .{
            .b = b,
            .paths = paths,
            .step = mirage_step,
            .harness = b.createModule(.{
                .root_source_file = b.path("test/mirage/harness.zig"),
                .target = b.graph.host,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "mirage-machine", .module = machine_mod },
                    .{ .name = "mirage_paths", .module = paths.createModule() },
                },
            }),
            .target = target,
            .optimize = optimize,
            .ld_gen = ld_gen,
            .conduit_mod = conduit_mod,
            .mod = mod,
            .tree_options = tree_options,
            .packer = packer,
        };
        const compile = b.addSystemCommand(&.{ dtc, "-I", "dts", "-O", "dtb", "-o" });
        const minimal_dtb = compile.addOutputFileArg("minimal.dtb");
        compile.addFileArg(b.path("test/mirage/minimal.dts"));

        const compile_reset = b.addSystemCommand(&.{ dtc, "-I", "dts", "-O", "dtb", "-o" });
        const reset_dtb = compile_reset.addOutputFileArg("reset.dtb");
        compile_reset.addFileArg(b.path("test/mirage/reset.dts"));

        const compile_storage = b.addSystemCommand(&.{ dtc, "-I", "dts", "-O", "dtb", "-o" });
        const storage_dtb = compile_storage.addOutputFileArg("storage.dtb");
        compile_storage.addFileArg(b.path("test/mirage/storage.dts"));

        const compile_hwtest = b.addSystemCommand(&.{ dtc, "-I", "dts", "-O", "dtb", "-o" });
        const hwtest_dtb = compile_hwtest.addOutputFileArg("hwtest.dtb");
        compile_hwtest.addFileArg(b.path("test/mirage/hwtest.dts"));

        if (app_count > 0 and disk_tools) {
            mirageImage(b, ctx, "storage", storage_dtb, apps_image, .{});
            mirageImage(b, ctx, "storage_vars", storage_dtb, vars_apps, .{});
            mirageDisk(ctx, "fat", fat_img);
            mirageDisk(ctx, "gpt", gpt_img);
            mirageDisk(ctx, "image_esp", image_esp_img);
            mirageDisk(ctx, "image_efi", image_efi_img);
            mirageImage(b, ctx, "hwtest", hwtest_dtb, hwtest_apps, .{ .options = hwtest_tree_options });
            mirageDisk(ctx, "hwtest", hwtest_img);
            mirageTests(b, ctx, "storage");
        }

        if (app_count > 0) {
            mirageImage(b, ctx, "minimal", minimal_dtb, apps_image, .{});
            mirageImage(b, ctx, "minimal_return", minimal_dtb, return_apps, .{});
            mirageImage(b, ctx, "minimal_apps", minimal_dtb, apps_apps, .{});
            mirageTests(b, ctx, "minimal");
            mirageImage(b, ctx, "reset", reset_dtb, apps_image, .{});
            mirageTests(b, ctx, "reset");
        }
    }

    // First-stage boot loader: a separate tiny image that runs from SRAM/flash
    // at reset, brings up DRAM, and loads the main firmware into it. Hardware
    // addresses come from the SoC device tree (the shared soc module, comptime);
    // only the flash layout policy and link base are options. `zig build fsbl`.
    // A tree without a `river-fsbl` partition has no FSBL.
    if (facts.has_fsbl) {
        const fbin = fsblBin(b, target, optimize, ld_gen, conduit_mod, soc_mod, dtb_path);
        const finstall = b.addInstallBinFile(fbin, "weir-fsbl.bin");

        b.getInstallStep().dependOn(&finstall.step);

        // `weir.img`: the single flash-and-go image. It lays the FSBL (XIP) and
        // the packed firmware into one flash-sized image at the `river-fsbl` and
        // `river-firmware` partition offsets. mkflash reads those offsets and the
        // flash size from the same DT the FSBL links against (tools/fdt_bases.zig),
        // so the image and the linker script cannot drift. Installed by default.
        const flash_packer = b.addExecutable(.{
            .name = "mkflash",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/mkflash.zig"),
                .target = b.graph.host,
                .optimize = .ReleaseFast,
                .imports = &.{
                    .{ .name = "dtree", .module = dtree_host },
                    .{ .name = "fdt_bases", .module = fdt_bases_mod },
                },
            }),
        });

        const make_img = b.addRunArtifact(flash_packer);
        if (dtb_path) |lp| make_img.addFileArg(lp) else make_img.addArg("");
        make_img.addFileArg(fbin);
        make_img.addFileArg(packed_bin);
        const weir_img = make_img.addOutputFileArg("weir.img");
        const install_img = b.addInstallBinFile(weir_img, "weir.img");
        b.getInstallStep().dependOn(&install_img.step);
        b.getInstallStep().dependOn(&b.addInstallArtifact(flash_packer, .{}).step);
    }
}
