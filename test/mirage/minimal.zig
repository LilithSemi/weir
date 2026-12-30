const harness = @import("harness");

test "the shell starts on the apps volume" {
    const s = try harness.boot("minimal", null);
    defer s.deinit();
    try s.expect("Weir Shell");
    try s.expect("fs0:\\>");
}
