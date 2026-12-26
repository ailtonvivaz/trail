/// An identifier as part of a record's file name.
pub(crate) fn sanitized(identifier: &str) -> String {
    identifier
        .chars()
        .map(|character| if character.is_alphanumeric() || matches!(character, '-' | '_') { character } else { '_' })
        .collect()
}
