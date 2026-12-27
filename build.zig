const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const external_shape_counter = b.option(
        bool,
        "external-shape-counter",
        "Use host-provided extern fn zobject_next_shape_id() for multi-.o builds (default: false)",
    ) orelse false;

    const zobject_options = b.addOptions();
    zobject_options.addOption(bool, "external_shape_counter", external_shape_counter);
    const zobject_options_mod = zobject_options.createModule();

    // Create zobject module
    const zobject_module = b.addModule("zobject", .{
        .root_source_file = b.path("src/zobject.zig"),
        .target = target,
        .optimize = optimize,
    });
    zobject_module.addImport("zobject_options", zobject_options_mod);

    const ext_counter_stub: ?*std.Build.Step.Compile = if (external_shape_counter)
        b.addObject(.{
            .name = "external_shape_counter_stub",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/external_shape_counter_stub.zig"),
                .target = target,
                .optimize = optimize,
            }),
        })
    else
        null;

    const docs_library = b.addLibrary(.{
        .name = "zobject",
        .root_module = zobject_module,
        .linkage = .static,
    });
    const install_docs = b.addInstallDirectory(.{
        .source_dir = docs_library.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    b.step("docs", "Generate the Zig API documentation in zig-out/docs")
        .dependOn(&install_docs.step);

    // Test setup
    const test_step = b.step("test", "Run all tests");

    // Test files
    const test_files = [_][]const u8{
        "tests/basic_test.zig",
        "tests/static_test.zig",
        "tests/descriptor_test.zig",
        "tests/prototype_test.zig",
        "tests/iteration_test.zig",
    };

    // Add each test file
    inline for (test_files) |test_file| {
        const unit_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(test_file),
                .target = target,
                .optimize = optimize,
            }),
        });

        unit_tests.root_module.addImport("zobject", zobject_module);
        if (ext_counter_stub) |stub| unit_tests.root_module.addObject(stub);

        const run_unit_tests = b.addRunArtifact(unit_tests);
        test_step.dependOn(&run_unit_tests.step);
    }

    // Main zobject tests
    const zobject_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zobject.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    zobject_tests.root_module.addImport("zobject_options", zobject_options_mod);
    if (ext_counter_stub) |stub| zobject_tests.root_module.addObject(stub);

    const run_zobject_tests = b.addRunArtifact(zobject_tests);
    test_step.dependOn(&run_zobject_tests.step);

    // Make test the default step
    b.default_step = test_step;
}
