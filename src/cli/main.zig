//! The `zigmund` binary: the embeddable CLI runner driving the demo app.
//! Your own application should call `zigmund.cli.run(init, &app)` instead.
const std = @import("std");
const zigmund = @import("zigmund");

pub fn main(init: std.process.Init) !void {
    zigmund.runtime.io.set(init.io);
    var app = try zigmund.cli.demoApp(init.gpa);
    defer app.deinit();
    try zigmund.cli.run(init, &app);
}
