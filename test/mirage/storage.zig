const harness = @import("harness");

const store_line = "[var] spi flash store @ e00000";

const option_one = "010000004c004f006e006500000004012a00010000000008000000000000de17000000000000443322116655887799aabbccddeeff00020204041e005c0041005200470054004500530054002e0045004600490000007fff04006f006e006500";
const option_two = "010000004c00540077006f00000004012a00010000000008000000000000de17000000000000443322116655887799aabbccddeeff00020204041e005c0041005200470054004500530054002e0045004600490000007fff0400740077006f00";
const option_three = "000000004c0054006800720065006500000004012a00010000000008000000000000de17000000000000443322116655887799aabbccddeeff00020204041e005c0041005200470054004500530054002e0045004600490000007fff040074006800720065006500";

test "a variable set in the shell is still there after the machine restarts" {
    const s = try harness.boot("storage_vars", "gpt");
    defer s.deinit();
    try s.expect(store_line);
    try s.expect("fs0:\\>");
    try s.send("vartest set WeirTest 7 0102");
    try s.expect("fs0:\\>");
    try s.restart();
    try s.expect(store_line);
    try s.expect("fs0:\\>");
    try s.send("vartest get WeirTest");
    try s.expect("WeirTest attributes 0x7 data 0102");
}

test "a non-volatile variable stays in the flash store over a reset" {
    const s = try harness.boot("storage_vars", "gpt");
    defer s.deinit();
    try s.expect(store_line);
    try s.expect("fs0:\\>");
    try s.send("vartest set WeirTest 7 0102");
    try s.expect("fs0:\\>");
    try s.send("vartest get WeirTest");
    try s.expect("WeirTest attributes 0x7 data 0102");
    try s.send("reset -c");
    try s.expect(store_line);
    try s.expect("fs0:\\>");
    try s.send("vartest get WeirTest");
    try s.expect("WeirTest attributes 0x7 data 0102");
    try s.send("vartest del WeirTest");
    try s.expect("fs0:\\>");
    try s.send("vartest get WeirTest");
    try s.expect("WeirTest not_found");
}

test "the firmware boots the Boot options of the store" {
    const s = try harness.boot("storage_vars", "gpt");
    defer s.deinit();
    try s.expect("fs0:\\>");
    try s.send("vartest set Boot0001 7 " ++ option_one);
    try s.expect("fs0:\\>");
    try s.send("vartest set Boot0002 7 " ++ option_two);
    try s.expect("fs0:\\>");
    try s.send("vartest set Boot0003 7 " ++ option_three);
    try s.expect("fs0:\\>");
    try s.send("vartest set BootOrder 7 03000200");
    try s.expect("fs0:\\>");
    try s.send("vartest set BootNext 7 0100");
    try s.expect("fs0:\\>");
    try s.send("reset -c");
    try s.expect("[boot] BootNext is Boot0001");
    try s.expect("[boot] Boot0001: One, \\ARGTEST.EFI");
    try s.expect("argtest: BootCurrent 0001");
    try s.expect("argtest: load options one");
    try s.expect("[boot] the image returned");
    try s.expect("[boot] Boot0003 is not active, skipped");
    try s.expect("[boot] Boot0002: Two, \\ARGTEST.EFI");
    try s.expect("argtest: BootCurrent 0002");
    try s.expect("argtest: load options two");
    try s.expect("fs0:\\>");
    try s.send("vartest get BootNext");
    try s.expect("BootNext not_found");
    try s.send("vartest get BootCurrent");
    try s.expect("BootCurrent not_found");
    try s.send("reset -c");
    s.absent("[boot] BootNext");
    try s.expect("[boot] Boot0003 is not active, skipped");
    try s.expect("argtest: BootCurrent 0002");
    try s.expect("argtest: load options two");
    try s.expect("fs0:\\>");
}

test "OsIndications bit 0 starts the setup entry and Weir clears it" {
    const s = try harness.boot("storage_vars", "gpt");
    defer s.deinit();
    try s.expect("fs0:\\>");
    try s.send("vartest get OsIndicationsSupported");
    try s.expect("OsIndicationsSupported attributes 0x6 data 0500000000000000");
    try s.send("vartest set OsIndications 7 0300000000000000");
    try s.expect("fs0:\\>");
    try s.send("reset -c");
    try s.expect("[boot] OsIndications asks for firmware setup");
    try s.expect("[boot] the apps volume has no \\EFI\\apps\\fwsetup.efi");
    try s.expect("[boot] no setup app");
    try s.expect("fs0:\\>");
    try s.send("vartest get OsIndications");
    try s.expect("OsIndications attributes 0x7 data 0200000000000000");
    try s.send("vartest set OsIndications 7 0100000000000000");
    try s.expect("fs0:\\>");
    try s.send("reset -c");
    try s.expect("[boot] OsIndications asks for firmware setup");
    try s.expect("fs0:\\>");
    try s.send("vartest get OsIndications");
    try s.expect("OsIndications not_found");
}

test "F12 at boot starts the Weir Boot Manager and Enter boots the option" {
    const s = try harness.boot("storage_vars", "gpt");
    defer s.deinit();
    try s.expect("fs0:\\>");
    try s.send("vartest set Boot0001 7 " ++ option_one);
    try s.expect("fs0:\\>");
    try s.send("vartest set Boot0002 7 " ++ option_two);
    try s.expect("fs0:\\>");
    try s.send("vartest set BootOrder 7 01000200");
    try s.expect("fs0:\\>");
    try s.send("reset -c");
    try s.sendUntil("1b5b32347e", "[boot] F12 is waiting, the boot manager goes first");
    try s.expect("Weir Boot Manager");
    try s.expect("> One");
    try s.expect("  Two");
    try s.expect("  Weir Shell");
    try s.bytes("1b");
    try s.bytes("5b");
    try s.bytes("42");
    try s.expect("> Two");
    try s.bytes("0d");
    try s.expect("argtest: load options two");
    try s.expect("bootmgr: the image returned success");
    try s.expect("Weir Boot Manager");
    try s.bytes("1b");
    try s.expect("[boot] the image returned");
    try s.expect("[boot] Boot0001: One, \\ARGTEST.EFI");
    try s.expect("argtest: load options one");
    try s.expect("fs0:\\>");
}

test "the firmware writes a hidden option for each boot app, once" {
    const s = try harness.boot("storage_vars", "gpt");
    defer s.deinit();
    try s.expect("[boot] wrote Boot0000 for \\EFI\\apps\\bootmgr.efi");
    try s.expect("fs0:\\>");
    try s.send("vartest get Boot0000");
    try s.expect("Boot0000 attributes 0x7 data 0901000048005700650069007200200042006f006f00740020004d0061006e006100670065007200000004031400142205a0627a1d439d558a21b357efa6040430005c004500460049005c0061007000700073005c0062006f006f0074006d00670072002e0065006600690000007fff0400");
    try s.send("vartest set BootNext 7 0000");
    try s.expect("fs0:\\>");
    try s.send("reset -c");
    s.absent("[boot] wrote Boot");
    try s.expect("[boot] BootNext is Boot0000");
    try s.expect("[boot] Boot0000: Weir Boot Manager, \\EFI\\apps\\bootmgr.efi");
    try s.expect("Weir Boot Manager");
    try s.expect("> Weir Shell");
    try s.bytes("1b");
    try s.expect("fs0:\\>");
}

test "keys at boot start setup, the boot manager and key options" {
    const s = try harness.boot("storage_vars", "gpt");
    defer s.deinit();
    try s.sendUntil("1b4f51", "[boot] F2 is waiting, setup goes first");
    try s.expect("[boot] no setup app");
    try s.expect("fs0:\\>");
    try s.bytes("03");
    try s.expect("fs0:\\>");
    try s.send("vartest set Timeout 7 0300");
    try s.expect("fs0:\\>");
    try s.send("vartest get Timeout");
    try s.expect("Timeout attributes 0x7 data 0300");
    try s.send("reset -c");
    try s.expect("[boot] press ESC for the Weir Shell, F12 for the boot manager");
    s.absent("F2 for setup");
    try s.bytes("1b");
    try s.expect("[boot] ESC is waiting, the Weir Shell goes first");
    try s.expect("fs0:\\>");
    try s.send("vartest del Timeout");
    try s.expect("fs0:\\>");
    try s.send("reset -c");
    try s.sendUntil("1b5b32347e", "[boot] F12 is waiting, the boot manager goes first");
    try s.expect("[boot] Weir Boot Manager: \\EFI\\apps\\bootmgr.efi from the apps volume");
    try s.expect("Weir Boot Manager");
    try s.bytes("1b");
    try s.expect("fs0:\\>");
    try s.bytes("03");
    try s.expect("fs0:\\>");
    try s.send("vartest set Key0001 7 000000400000000000000b000000");
    try s.expect("fs0:\\>");
    try s.send("vartest get Key0001");
    try s.expect("Key0001 attributes 0x7 data 000000400000000000000b000000");
    try s.send("reset -c");
    try s.sendUntil("1b4f50", "[boot] a key option for Boot0000 has an old CRC, it is ignored");
    try s.expect("[boot] Weir Shell");
    try s.expect("fs0:\\>");
    try s.bytes("03");
    try s.expect("fs0:\\>");
    try s.send("vartest set Key0001 7 00000040f09a21ad00000b000000");
    try s.expect("fs0:\\>");
    try s.send("vartest get Key0001");
    try s.expect("Key0001 attributes 0x7 data 00000040f09a21ad00000b000000");
    try s.send("reset -c");
    try s.sendUntil("1b4f50", "[boot] a key option is waiting, its boot option goes first");
    try s.expect("[boot] Boot0000: Weir Boot Manager, \\EFI\\apps\\bootmgr.efi");
    try s.expect("Weir Boot Manager");
    try s.bytes("1b");
}

test "a Timeout makes Weir wait for a key, and a plain byte ends a wait with no end" {
    const s = try harness.boot("storage_vars", "gpt");
    defer s.deinit();
    try s.expect("fs0:\\>");
    try s.send("vartest set Timeout 7 0100");
    try s.expect("fs0:\\>");
    try s.send("reset -c");
    try s.expect("[boot] press ESC for the Weir Shell, F12 for the boot manager");
    s.absent("F2 for setup");
    try s.expect("[boot] Weir Shell");
    try s.expect("fs0:\\>");
    try s.send("vartest set Timeout 7 ffff");
    try s.expect("fs0:\\>");
    try s.send("reset -c");
    try s.sendUntil("0d", "[boot] Weir Shell");
    try s.expect("fs0:\\>");
}

test "the shell sees a FAT disk with no partition table after the apps volume" {
    const s = try harness.boot("storage", "fat");
    defer s.deinit();
    try s.expect("[boot] Weir Shell: 1 block devices, 1 FAT volumes");
    try s.expect("fs0:\\>");
    try s.send("map");
    try s.expect("fs0   WEIR");
    try s.expect("fs1");
    try s.send("cat fs1:\\HELLO.TXT");
    try s.expect("hello from a disk");
    try s.send("fs1:");
    try s.expect("fs1:\\>");
    try s.send("ls");
    try s.expect("HELLO.TXT");
    try s.send("exit");
    try s.expect("[boot] the image returned");
}

test "the shell sees a GPT disk as blk0 and runs an app from its ESP" {
    const s = try harness.boot("storage", "gpt");
    defer s.deinit();
    try s.expect("[boot] Weir Shell: 1 block devices, 1 FAT volumes");
    try s.expect("fs0:\\>");
    try s.send("map");
    try s.expect("fs0   WEIR");
    try s.expect("fs1");
    try s.expect("blk0  8192 blocks of 512 bytes");
    try s.send("cat fs1:\\HELLO.TXT");
    try s.expect("hello from a disk");
    try s.send("fs1:\\ARGTEST.EFI 5");
    try s.expect("argc=2");
    try s.send("echo lasterror=%lasterror%");
    try s.expect("lasterror=0x5");
    try s.send("exit");
    try s.expect("[boot] the image returned");
}

test "Weir boots a Linux Image from the ESP when it has no BOOTRISCV64.EFI" {
    const s = try harness.boot("storage", "image_esp");
    defer s.deinit();
    try s.expect("[boot] device 0: \\EFI\\BOOT\\BOOTRISCV64.EFI not found on the ESP");
    try s.expect("[boot] booting \\EFI\\BOOT\\Image from device 0, read");
    try s.expect("[boot] Image: entry 84000000,");
    try s.expect("[boot] Image: initrd 12 bytes from \\EFI\\BOOT\\initrd");
    try s.expect("[boot] Image: cmdline console=hvc0 weir-image-test");
    try s.expect("[boot] Image: device tree at");
    try s.expect("[boot] Image: starting the kernel in S-mode");
    try s.expect("image: a0 0 satp 0 sie 0");
    try s.expect("image: bootargs console=hvc0 weir-image-test");
    try s.expect("image: initrd ok");
    try s.expect("image: reserved image ok");
    try s.expect("image: reserved fdt ok");
    try s.expect("image: reserved firmware ok");
    try s.expect("image: done");
}

test "with BOOTRISCV64.EFI and an Image on the ESP Weir boots the app" {
    const s = try harness.boot("storage", "image_efi");
    defer s.deinit();
    s.absent("[boot] booting \\EFI\\BOOT\\Image");
    try s.expect("[boot] booting \\EFI\\BOOT\\BOOTRISCV64.EFI from device 0, read");
    s.absent("[boot] booting \\EFI\\BOOT\\Image");
    try s.expect("argtest: load options");
    s.absent("[boot] booting \\EFI\\BOOT\\Image");
    try s.expect("[boot] the image returned status 0");
    s.absent("[boot] booting \\EFI\\BOOT\\Image");
    try s.expect("[boot] no device held a bootable image");
}

test "a capsule from the shell app is checked, written and shown in the ESRT" {
    // The capsule replaces the river-firmware partition, so the machine restarts into another firmware.
    return error.SkipZigTest;
}

test "a capsule on the ESP is applied at boot and its file is deleted" {
    // The capsule replaces the river-firmware partition, so the machine restarts into another firmware.
    return error.SkipZigTest;
}

// Mirage's SD model ends each ADMA transfer inside the CMD write, so this
// runs the raw read path but cannot show the race.
test "hwtest runs the raw sd reads and then waits for the host on rcp" {
    const s = try harness.boot("hwtest", "hwtest");
    defer s.deinit();
    try s.expect("[hwtest] profile production, seed 0x1234, part 0x5a17");
    try s.expect("[hwtest] sd device 0, harbor sd");
    s.absent("[hwtest] sd_dma skipped");
    try s.expect("[hwtest] sd_dma pass");
    try s.expect("[hwtest] sd_scratch pass 512 KiB");
    try s.expect("[hwtest] sd_hash pass lba 1 count 33");
    try s.expect("[hwtest] memtest pass 8 MiB");
    try s.expect("[hwtest] result pass 0/4");
    try s.expect("[hwtest] waiting for the host on rcp");
    try s.expect("[rcp] the host asked for rcp, serving 1 block devices");
}
