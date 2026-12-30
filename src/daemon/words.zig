//! Reads a command line word by word, like the shell does.

pub const Word = struct {
    start: usize,
    end: usize,
    /// The quote that's still open at the end of the line, or 0.
    open: u8 = 0,
    open_at: usize = 0,
    /// ";", "&&", "|": a new command starts after it.
    separator: bool = false,
};

/// Reads the word at `start`. Quotes keep a word together, like in the shell.
pub fn nextWord(line: []const u8, start: usize) Word {
    var i = start;
    if (isSeparator(line[i])) {
        while (i < line.len and isSeparator(line[i])) i += 1;
        return .{ .start = start, .end = i, .separator = true };
    }
    var quote: u8 = 0;
    var quote_at: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (quote == 0) {
            if (isBlank(c) or isSeparator(c)) break;
            if (c == '\\') {
                i += 1;
            } else if (c == '"' or c == '\'') {
                quote = c;
                quote_at = i;
            }
        } else if (c == quote) {
            quote = 0;
        } else if (c == '\\' and quote == '"') {
            i += 1;
        }
    }
    return .{ .start = start, .end = @min(i, line.len), .open = quote, .open_at = quote_at };
}

pub fn isBlank(c: u8) bool {
    return c == ' ' or c == '\t';
}

fn isSeparator(c: u8) bool {
    return c == ';' or c == '|' or c == '&' or c == '\n';
}
