/// A value on its way into or out of SQLite. Text and blobs are borrowed: who makes the value says for how long.
pub const Value = union(enum) {
    null,
    boolean: bool,
    integer: i64,
    float: f64,
    text: []const u8,
    blob: []const u8,
};
