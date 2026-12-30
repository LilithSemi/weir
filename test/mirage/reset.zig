const harness = @import("harness");

test "reset reboots the machine and the first stage runs again" {
    const s = try harness.boot("reset", null);
    defer s.deinit();
    try s.expect("Weir FSBL");
    try s.expect("fs0:\\>");
    try s.send("reset");
    try s.expect("reset: cold");
    try s.expect("Weir FSBL");
    try s.expect("fs0:\\>");
    // The tree has no power off node, so `reset -s` stops the hart and Mirage has no shutdown to see.
}
