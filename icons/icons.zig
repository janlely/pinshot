// Compile-time icon assets. This file lives inside `icons/` so `@embedFile`
// can resolve the SVG files relative to it (they are outside the main module's
// `src/` package root, which Zig forbids embedding across).
pub const pen = @embedFile("pen.svg");
pub const square = @embedFile("square.svg");
pub const circle = @embedFile("circle.svg");
pub const slash = @embedFile("slash.svg");
pub const arrow = @embedFile("arrow.svg");
pub const mosaic = @embedFile("mosaic.svg");
pub const letter_a = @embedFile("letter-a.svg");
pub const recall = @embedFile("recall.svg");
pub const save = @embedFile("save.svg");
pub const copy = @embedFile("copy.svg");
pub const add = @embedFile("add.svg");
// `scroll.png` is misnamed — its content is actually an SVG (lucide gallery-vertical).
pub const scroll = @embedFile("scroll.png");