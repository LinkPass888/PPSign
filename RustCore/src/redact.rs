//! Log redaction helpers. Logs must never carry an account email, team name,
//! team ID, or device UDID in plain text.

/// Masks an identifier (team ID, UDID) for logs: first two and last two
/// characters, matching Swift's `maskedTeamID`, or `***` when too short.
pub(crate) fn mask_id(value: &str) -> String {
    let value = value.trim();
    let chars: Vec<char> = value.chars().collect();
    if chars.is_empty() {
        return "?".to_string();
    }
    if chars.len() <= 4 {
        return "***".to_string();
    }
    let prefix: String = chars[..2].iter().collect();
    let suffix: String = chars[chars.len() - 2..].iter().collect();
    format!("{prefix}***{suffix}")
}

/// Masks a team name for logs: its first character only.
pub(crate) fn mask_name(value: Option<&str>) -> String {
    let name = value.map(str::trim).unwrap_or("");
    match name.chars().next() {
        Some(first) => format!("{first}***"),
        None => "***".to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn masks_ids_and_names() {
        assert_eq!(mask_id("ABCDE12345"), "AB***45");
        assert_eq!(mask_id("abc"), "***");
        assert_eq!(mask_id(""), "?");
        assert_eq!(mask_name(Some("Frizzle")), "F***");
        assert_eq!(mask_name(Some("  ")), "***");
        assert_eq!(mask_name(None), "***");
    }
}
