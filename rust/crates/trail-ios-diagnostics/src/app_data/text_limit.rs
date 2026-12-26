use trail_diagnostics::AppDataLimits;

/// `value` cut to the size of a cell, on a character boundary and marked with `…`; and whether it
/// was cut.
pub fn truncate_app_data_text(value: &str) -> (String, bool) {
    if value.len() <= AppDataLimits::MAXIMUM_CELL_BYTES {
        return (value.to_owned(), false);
    }
    let mut end = AppDataLimits::MAXIMUM_CELL_BYTES - "…".len();
    while !value.is_char_boundary(end) {
        end -= 1;
    }
    (format!("{}…", &value[..end]), true)
}
