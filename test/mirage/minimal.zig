const harness = @import("harness");

test "the shell lists volumes, runs its commands and exits" {
    const s = try harness.boot("minimal", null);
    defer s.deinit();
    try s.expect("Weir Shell");
    try s.expect("fs0:\\>");
    try s.send("map");
    try s.expect("fs0   WEIR");
    try s.send("ls fs0:\\EFI\\apps");
    try s.expect("shell.efi");
    try s.send("cat fs0:\\missing.txt");
    try s.expect("cat: not_found");
    try s.send("help");
    try s.expect("map    list the volumes, fsN and blkN");
    try s.expect("cd     change the directory, or show it");
    try s.expect("ls     list a directory");
    try s.expect("cat    print files");
    try s.expect("echo   print the arguments");
    try s.expect("set    list, set or remove (-d) variables");
    try s.expect("help   list the commands");
    try s.expect("exit   leave the shell with the last error");
    try s.send("cd EFI");
    try s.expect("fs0:\\EFI>");
    try s.send("cd ..\\EFI\\.\\apps");
    try s.expect("fs0:\\EFI\\apps>");
    try s.send("set name two words");
    try s.send("echo %name% done");
    try s.expect("two words done");
    try s.send("set -d name");
    try s.send("set -d name");
    try s.expect("set: not_found");
    try s.send("nosuchcmd");
    try s.expect("nosuchcmd: not_found");
    try s.send("exit");
    try s.expect("[boot] the image returned status 800000000000000e");
    try s.expect("[weir] no bootable payload found");
}

test "the shell starts when no disk boots" {
    const s = try harness.boot("minimal", null);
    defer s.deinit();
    try s.expect("RISC-V firmware");
    try s.expect("[boot] Weir Shell");
    try s.expect("Weir Shell");
    try s.expect("fs0:\\>");
    try s.send("exit");
    try s.expect("[boot] the image returned");
    try s.expect("[weir] no bootable payload found");
}

test "ESC at boot starts the shell first" {
    const s = try harness.boot("minimal", null);
    defer s.deinit();
    try s.sendUntil("1b", "[boot] ESC is waiting, the Weir Shell goes first");
    try s.expect("Weir Shell");
    try s.expect("fs0:\\>");
    try s.send("exit");
    try s.expect("[boot] the image returned");
    try s.expect("[boot] boot manager");
    try s.expect("[weir] no bootable payload found");
}

test "a key that is not ESC leaves the boot order" {
    const s = try harness.boot("minimal", null);
    defer s.deinit();
    try s.expect("RISC-V firmware");
    try s.bytes("78");
    try s.expect("[boot] boot manager");
    try s.expect("[boot] Weir Shell");
    try s.expect("fs0:\\>");
    try s.bytes("03");
    try s.expect("fs0:\\>");
    try s.send("exit");
    try s.expect("[boot] the image returned");
    try s.expect("[weir] no bootable payload found");
}

test "Exit from an app returns its status to the shell" {
    const s = try harness.boot("minimal_return", null);
    defer s.deinit();
    try s.expect("RISC-V firmware");
    try s.expect("[boot] Weir Shell");
    try s.expect("return test: direct image returned call gave -4");
    try s.expect("return test: start argtest");
    try s.expect("argc=2");
    try s.expect("return test: argtest gave 7");
    try s.expect("[boot] the image returned");
    try s.expect("[weir] no bootable payload found");
}

test "the shell runs startup.nsh and apps from the apps volume" {
    const s = try harness.boot("minimal_apps", null);
    defer s.deinit();
    try s.expect("Weir Shell");
    try s.expect("started");
    try s.expect("fs0:\\>");
    try s.send("argtest a \"b c\"");
    try s.expect("argc=3");
    try s.expect("a");
    try s.expect("b c");
    try s.expect("fs0:\\>");
    try s.send("argtest 7");
    try s.expect("argc=2");
    try s.expect("fs0:\\>");
    try s.send("echo lasterror=%lasterror%");
    try s.expect("lasterror=0x7");
    try s.send("cat missing.txt");
    try s.expect("cat: not_found");
    try s.send("echo lasterror=%lasterror%");
    try s.expect("lasterror=0x800000000000000e");
    try s.send("startup.nsh");
    try s.expect("startup.nsh: load_error");
    try s.send("cd EFI\\apps");
    try s.expect("fs0:\\EFI\\apps>");
    try s.send("argtest.efi 0x10");
    try s.expect("argc=2");
    try s.expect("fs0:\\EFI\\apps>");
    try s.send("echo lasterror=%lasterror%");
    try s.expect("lasterror=0x10");
    try s.send("cd \\");
    try s.expect("fs0:\\>");
    try s.send("fs0:\\EFI\\apps\\argtest 3");
    try s.expect("argc=2");
    try s.expect("fs0:\\>");
    try s.send("echo lasterror=%lasterror%");
    try s.expect("lasterror=0x3");
    try s.send("shell");
    try s.expect("Weir Shell");
    try s.expect("fs0:\\>");
    try s.send("exit");
    try s.expect("fs0:\\>");
    try s.send("argtest 0");
    try s.expect("argc=2");
    try s.expect("fs0:\\>");
    try s.send("argtest 0");
    try s.expect("argc=2");
    try s.expect("fs0:\\>");
    try s.send("argtest 0");
    try s.expect("argc=2");
    try s.expect("fs0:\\>");
    try s.send("argtest 0");
    try s.expect("argc=2");
    try s.expect("fs0:\\>");
    try s.send("argtest 0");
    try s.expect("argc=2");
    try s.expect("fs0:\\>");
    try s.send("argtest 0");
    try s.expect("argc=2");
    try s.expect("fs0:\\>");
    try s.send("argtest 0");
    try s.expect("argc=2");
    try s.expect("fs0:\\>");
    try s.send("argtest 0");
    try s.expect("argc=2");
    try s.expect("fs0:\\>");
    try s.send("argtest 0");
    try s.expect("argc=2");
    try s.expect("fs0:\\>");
    try s.send("argtest 0");
    try s.expect("argc=2");
    try s.expect("fs0:\\>");
    try s.send("echo lasterror=%lasterror%");
    try s.expect("lasterror=0x0");
    try s.send("exit");
    try s.expect("[boot] the image returned");
    try s.expect("[weir] no bootable payload found");
}

test "boot services serve a boot manager app" {
    const s = try harness.boot("minimal_apps", null);
    defer s.deinit();
    try s.expect("fs0:\\>");
    try s.send("argtest locate");
    try s.expect("argtest: locate same volume rest 04/04");
    try s.expect("fs0:\\>");
    try s.send("argtest uninstall");
    try s.expect("argtest: uninstall left 0 handles");
    try s.expect("fs0:\\>");
    try s.send("argtest ready");
    try s.expect("argtest: ready to boot notified 2");
    try s.expect("fs0:\\>");
    try s.send("exit");
    try s.expect("[boot] the image returned");
}

test "the system commands of the shell" {
    // The script reads the test device of QEMU virt at 0x100000.
    return error.SkipZigTest;
}

test "misaligned AMOs from S-mode go to the kernel as hardware would" {
    // The kernel loads from a card, and no Mirage image with a card has it yet.
    return error.SkipZigTest;
}

test "the SBI CPPC extension reads the clock of the board file" {
    // The kernel loads from a card, and no Mirage image with a card has it yet.
    return error.SkipZigTest;
}
