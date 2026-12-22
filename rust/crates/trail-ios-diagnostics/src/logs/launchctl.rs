/// An application's host process id in the output of `launchctl list`.
///
/// The label is matched by an exact prefix, not a pattern, so no bundle identifier can change what
/// matches.
pub fn application_process_id(launchctl_output: &str, application_id: &str) -> Option<i64> {
    let label = format!("UIKitApplication:{application_id}[");
    launchctl_output.split('\n').find_map(|line| {
        let mut columns = line.splitn(3, '\t');
        let (process, _, name) = (columns.next()?, columns.next()?, columns.next()?);
        if !name.starts_with(&label) {
            return None;
        }
        process.parse::<i64>().ok().filter(|process| *process > 0)
    })
}
